# Claude タスクボードの中身（画面を持たない部分）
# TaskBoard.ps1 から読み込む。自動の試験（tests\core-test.ps1）からも読み込む。
#
# 仕組み：
#   フック          → 各 PC の %USERPROFILE%\.claude-taskboard\state に書く（Dropbox には書かない）
#   常駐アプリ      → state を読み、1つのファイルにまとめて共有フォルダへ書く（snapshot-<PC名>.json）
#   ほかの PC の常駐アプリ → そのファイルを読むだけ。書き戻さない
# 「一覧から消す」は、読む側の PC の hidden.json にだけ覚える。

# 一覧の並び順。動いているものを上、完了をその下、人が確認したもの、閉じたセッション（終了）を一番下にする
$script:Order = @{ permission = 0; running = 1; background = 2; chat = 3; stale = 4; done = 5; stopped = 6; idle = 7; chatdone = 8; confirmed = 9; ended = 10 }

$script:pub = @{ init = $false; sig = ''; last = [datetime]::MinValue; error = '' }
$script:remoteCache = @{}   # ファイルの場所 -> @{ mtime; data }
$script:hidden = @{}        # session_id -> @{ updated; at }
$script:hiddenFile = ''
$script:confirmed = @{}     # session_id -> @{ finished; at }
$script:confirmedFile = ''
$script:staleState = @{}    # PC名 -> 連絡なしと判定済みか
$script:bridgeCache = @{}   # 会話ログの場所 -> @{ len; id; title; stoppedAt }

$script:ActiveEffs = @('running', 'permission', 'background')
$script:HeartbeatActiveSec = 60    # 実行中・許可待ちがあるときの最低限の書き出し間隔
$script:HeartbeatIdleSec = 300     # 何も動いていないとき（Dropbox の履歴を増やしすぎない）
$script:SyncMarginSec = 120        # 同期の遅れとして見込む余裕
$script:SnapshotMaxAgeDays = 7     # これより古いファイルは無視する（使わなくなった PC のものなど）

# ---------- Claude のアプリも起動するか ----------
# config.json の "startClaude": true の PC では、常駐アプリの起動のときに start-claude.ps1 を動かす
# （ロック中も回復できる設定で Claude のアプリを起動する。アプリが動いていれば何もしない。2026-11-12、利用者の要望）
function Test-StartClaudeEnabled([string]$baseDir) {
    $cfgPath = Join-Path $baseDir '.claude-taskboard\config.json'
    if (-not (Test-Path -LiteralPath $cfgPath)) { return $false }
    try {
        $cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
        # -eq は右を左の型に合わせるので、文字の "true" も true になる。型で確かめる
        return ($cfg.PSObject.Properties['startClaude'] -and $cfg.startClaude -is [bool] -and $cfg.startClaude)
    } catch { return $false }
}

# ---------- 新しい版への入れ替え（2026-11-14） ----------
# インストールしたフォルダの source.txt に、入れた元（Dropbox の ClaudeTaskBoard フォルダ）が書いてある（install.ps1 が書く）。
# 元のフォルダの release.json は、試験が通ったあとに scripts\make-release.ps1 で作る「出してよい版」の印で、
# 版の名前と、全部のファイルの SHA256 を持つ。版の名前が入っている版と違い、元のファイルが全部その SHA256 と同じとき
# だけ入れ替える（Dropbox の同期の途中や、直している途中のファイルを入れないため）。
$script:ReleaseFileName = 'release.json'
$script:UpdateCheckMinutes = 5

# ---------- 画面の倍率が変わったときの起動し直し（2026-11-20） ----------
# 常駐アプリは起動したときの倍率で字を描く（SetProcessDPIAware）。リモートデスクトップの間に起動したあと、
# メインPCの前の画面（倍率が違う）に戻ると、Windows が引き伸ばして字がにじむ。そこで、主の画面の今の倍率を
# 1 分ごとに見て、起動したときと違うのが 2 回続いたら（つなぎ替えの途中の一瞬を拾わないため）起動し直す。
$script:DpiCheckMinutes = 1
$script:DpiMismatchNeeded = 2
$script:dpiMismatch = 0
$script:nextDpiCheck = [datetime]::MinValue

# 主の画面の今の倍率（DPI）。このプロセスが倍率を引き伸ばされていても本当の値を読むため、
# 読む間だけ、このスレッドを「画面ごとの倍率に対応」にする。読めなければ 0
function Get-PrimaryMonitorDpi {
    try {
        if (-not ('ClaudeTaskBoard.Dpi' -as [type])) {
            Add-Type -Namespace ClaudeTaskBoard -Name Dpi -MemberDefinition @'
[DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr ctx);
[DllImport("user32.dll")] public static extern IntPtr MonitorFromPoint(POINT pt, uint flags);
[DllImport("shcore.dll")] public static extern int GetDpiForMonitor(IntPtr mon, int type, out uint x, out uint y);
[StructLayout(LayoutKind.Sequential)] public struct POINT { public int X; public int Y; }
'@
        }
        $old = [ClaudeTaskBoard.Dpi]::SetThreadDpiAwarenessContext([IntPtr](-4))
        try {
            $pt = New-Object ClaudeTaskBoard.Dpi+POINT
            $mon = [ClaudeTaskBoard.Dpi]::MonitorFromPoint($pt, 1)
            $x = [uint32]0; $y = [uint32]0
            if ([ClaudeTaskBoard.Dpi]::GetDpiForMonitor($mon, 0, [ref]$x, [ref]$y) -ne 0) { return 0 }
            return [int]$x
        } finally {
            if ($old -ne [IntPtr]::Zero) { [void][ClaudeTaskBoard.Dpi]::SetThreadDpiAwarenessContext($old) }
        }
    } catch { return 0 }
}

# 起動し直すときなら $true。$nowDpi が 0（読めない）なら数え直さない
function Test-DpiRestart([int]$startDpi, [int]$nowDpi) {
    if ($startDpi -le 0 -or $nowDpi -le 0) { return $false }
    if ($nowDpi -eq $startDpi) { $script:dpiMismatch = 0; return $false }
    $script:dpiMismatch++
    return ($script:dpiMismatch -ge $script:DpiMismatchNeeded)
}

function Get-FileSha256([string]$path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
        try { return ([System.BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() }
        finally { $fs.Dispose() }
    } finally { $sha.Dispose() }
}

function Read-Release([string]$dir) {
    $p = Join-Path $dir $script:ReleaseFileName
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try {
        $r = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
        if (-not $r.version -or -not $r.files) { return $null }
        return $r
    } catch { return $null }
}

# 入れた元のフォルダ。config.json の autoUpdate が false なら入れ替えない
function Get-UpdateSource([string]$installDir, [string]$baseDir) {
    $cfgPath = Join-Path $baseDir '.claude-taskboard\config.json'
    if (Test-Path -LiteralPath $cfgPath) {
        try {
            $cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
            if ($cfg.PSObject.Properties['autoUpdate'] -and $cfg.autoUpdate -is [bool] -and -not $cfg.autoUpdate) { return '' }
        } catch { }
    }
    $f = Join-Path $installDir 'source.txt'
    if (-not (Test-Path -LiteralPath $f)) { return '' }
    try { $src = ([System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8)).Trim() } catch { return '' }
    if (-not $src -or -not (Test-Path -LiteralPath $src)) { return '' }
    try {
        if ((Resolve-Path -LiteralPath $src).Path.TrimEnd('\') -eq (Resolve-Path -LiteralPath $installDir).Path.TrimEnd('\')) { return '' }
    } catch { return '' }
    return $src
}

# 入れ替えてよい新しい版があれば、その release を返す。無い・まだそろっていなければ $null
function Get-ReadyUpdate([string]$src, [string]$dst) {
    if (-not $src) { return $null }
    $rel = Read-Release $src
    if (-not $rel) { return $null }
    $cur = Read-Release $dst
    if ($cur -and [string]$cur.version -eq [string]$rel.version) { return $null }
    $names = @($rel.files.PSObject.Properties | ForEach-Object { $_.Name })
    if ($names.Count -eq 0) { return $null }
    foreach ($n in $names) {
        # 決まった形の名前だけ（ほかの場所に書かないため）
        if ($n -notmatch '\A[A-Za-z0-9._-]+\z' -or $n -eq $script:ReleaseFileName) { return $null }
        $p = Join-Path $src $n
        if (-not (Test-Path -LiteralPath $p)) { return $null }
        try { if ((Get-FileSha256 $p) -ne [string]$rel.files.$n) { return $null } } catch { return $null }
    }
    return $rel
}

# 新しい版のファイルを写す。写したものが release の SHA256 と違えば止める（例外）。
# 先に全部を .new に写して確かめてから、まとめて移す（途中で止まって古い版と新しい版が混ざらないように）。
# release.json は最後に書く（途中で止まっても、次の回にまた入れ替える）
function Install-Update([string]$src, [string]$dst, $rel) {
    $names = @($rel.files.PSObject.Properties | ForEach-Object { $_.Name })
    try {
        foreach ($n in $names) {
            $tmp = (Join-Path $dst $n) + '.new'
            Copy-Item -LiteralPath (Join-Path $src $n) -Destination $tmp -Force
            if ((Get-FileSha256 $tmp) -ne [string]$rel.files.$n) { throw "写したファイルが版の印と違います: $n" }
        }
    } catch {
        foreach ($n in $names) { Remove-Item -LiteralPath ((Join-Path $dst $n) + '.new') -Force -ErrorAction SilentlyContinue }
        throw
    }
    foreach ($n in $names) {
        $to = Join-Path $dst $n
        # フックが読んでいる瞬間などは移せないことがあるので、少し待って試し直す
        for ($i = 1; ; $i++) {
            try { Move-Item -LiteralPath ($to + '.new') -Destination $to -Force -ErrorAction Stop; break }
            catch { if ($i -ge 10) { throw }; Start-Sleep -Milliseconds 300 }
        }
    }
    $json = $rel | ConvertTo-Json -Depth 5
    [System.IO.File]::WriteAllText((Join-Path $dst $script:ReleaseFileName), $json, (New-Object System.Text.UTF8Encoding($false)))
}

# ---------- 共有フォルダを決める ----------
# 1) %USERPROFILE%\.claude-taskboard\config.json の shareDir（空文字なら共有しない）
# 2) Dropbox の info.json から、チームの自分のフォルダ（無ければ個人）の下の claude-taskboard-share
function Get-ShareDir([string]$baseDir) {
    $cfgPath = Join-Path $baseDir '.claude-taskboard\config.json'
    if (Test-Path -LiteralPath $cfgPath) {
        try {
            $cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
            if ($cfg.PSObject.Properties['shareDir']) { return [string]$cfg.shareDir }
        } catch { }
    }
    foreach ($root in @($env:LOCALAPPDATA, $env:APPDATA)) {
        if (-not $root) { continue }
        $info = Join-Path $root 'Dropbox\info.json'
        if (-not (Test-Path -LiteralPath $info)) { continue }
        try {
            $d = [System.IO.File]::ReadAllText($info, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
            foreach ($acct in @($d.business, $d.personal)) {
                if ($acct -and $acct.path) { return (Join-Path ([string]$acct.path) 'claude-taskboard-share') }
            }
        } catch { }
    }
    return ''
}

# ---------- Windows アプリでセッションを開くリンク ----------
# 会話ログに残るリモート操作の ID（cse_…）を読む。1.5 秒ごとに呼ばれるので、ログが伸びたときだけ、
# 増えた分（初回は末尾の 1MB）だけを読む。長い作業の途中で起動し直すと ID が 1MB より前にあって
# 読めないことがあるが、次の ID が記録されれば直る（それまではクリックしてもセッションは開かない）。
# 増えた分は画像付きの指示などで 1MB を超えるので、行の頭を読み落とさないよう 16MB までまとめて読む。
function Get-BridgeId([string]$path) {
    if (-not $path) { return '' }
    $cached = $script:bridgeCache[$path]
    $id = if ($cached) { [string]$cached.id } else { '' }
    $title = if ($cached) { [string]$cached.title } else { '' }
    $stoppedAt = if ($cached) { [string]$cached.stoppedAt } else { '' }
    $app = if ($cached) { [string]$cached.app } else { '' }
    try {
        $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $len = $fs.Length
            if ($cached -and $cached.len -eq $len) { return $id }
            $start = [Math]::Max([long]0, $len - 1048576)
            # 前回の終わりをまたいだ行も読めるよう、少し戻って読む（ログが縮んだときは読み直す）
            $skipped = $false
            if ($cached -and $cached.len -lt $len) {
                $start = [Math]::Max([long]0, [long]($cached.len - 512))
                if ($len - $start -gt 16777216) { $start = $len - 16777216; $skipped = $true }
            }
            [void]$fs.Seek($start, [System.IO.SeekOrigin]::Begin)
            $buf = New-Object byte[] ([int]($len - $start))
            $n = $fs.Read($buf, 0, $buf.Length)
        } finally { $fs.Close() }
        $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $n)
        $m = [regex]::Matches($text, '"bridgeSessionId"\s*:\s*"(cse_[A-Za-z0-9]+)"')
        if ($m.Count -gt 0) { $id = $m[$m.Count - 1].Groups[1].Value }
        # セッション名（アプリの一覧に出る名前）も同じ読み方で覚える。名前を変えると新しい行が足される
        $m = [regex]::Matches($text, '"customTitle"\s*:\s*"((?:[^"\\]|\\.)*)"')
        if ($m.Count -gt 0) {
            try { $title = [string](('"' + $m[$m.Count - 1].Groups[1].Value + '"') | ConvertFrom-Json -ErrorAction Stop) } catch { }
            if ($title.Length -gt 200) { $title = $title.Substring(0, 200) }
        }
        # どのアプリの会話か（会話の行ごとに入る "entrypoint"。フックが記録する前からある会話の分。2026-12-20）
        $m = [regex]::Matches($text, '"entrypoint"\s*:\s*"([A-Za-z0-9._-]{1,40})"')
        if ($m.Count -gt 0) { $app = $m[$m.Count - 1].Groups[1].Value }
        # 読み飛ばした分に次の指示があるかもしれないので、前の中断は引き継がない
        if ($skipped) { $stoppedAt = '' }
        $stoppedAt = Get-StoppedAt $text $stoppedAt
        $script:bridgeCache[$path] = @{ len = $len; id = $id; title = $title; stoppedAt = $stoppedAt; app = $app }
    } catch { }
    return $id
}

# 人が途中で止めると、会話ログに中断の印の行が残る（このとき Stop フックは呼ばれないことがある）。
# 印のあとに会話の行（人の指示か Claude の返答）が続いていなければ、止まったままとみなし、印の時刻を返す。
# 本文に引用された印はエスケープされて形が違うので当たらない。API の記録の行（api-request-blob）は "type":"user" が無いので除く。
# /model などのコマンドの行も "type":"user" だが、それだけでは Claude は動かないので会話の行に数えない
# （スキルのように Claude が動くコマンドなら、続く返答の行で実行中に戻る）
function Get-StoppedAt([string]$text, [string]$current) {
    $at = $current
    $from = 0
    $marks = [regex]::Matches($text, '"text":"\[Request interrupted by user( for tool use)?\]"')
    for ($i = $marks.Count - 1; $i -ge 0; $i--) {
        $start = $text.LastIndexOf("`n", $marks[$i].Index) + 1
        $end = $text.IndexOf("`n", $marks[$i].Index)
        if ($end -lt 0) { $end = $text.Length }
        $line = $text.Substring($start, $end - $start)
        if (-not $line.Contains('"type":"user"')) { continue }
        $t = [regex]::Match($line, '"timestamp":"([^"]+)"').Groups[1].Value
        $at = if ($t) { $t } else { 'unknown' }
        $from = $end
        break
    }
    if ($at) {
        $rest = $text.Substring($from)
        foreach ($m in [regex]::Matches($rest, '"type":"(user|assistant)"')) {
            $start = $rest.LastIndexOf("`n", $m.Index) + 1
            $end = $rest.IndexOf("`n", $m.Index)
            if ($end -lt 0) { $end = $rest.Length }
            if ([regex]::IsMatch($rest.Substring($start, $end - $start), '"content":"<(local-command-caveat|local-command-stdout|local-command-stderr|command-name|command-message|command-args)\b')) { continue }
            $at = ''
            break
        }
    }
    return $at
}

function Get-StoppedTime([string]$path) {
    if (-not $path) { return '' }
    $null = Get-BridgeId $path
    $cached = $script:bridgeCache[$path]
    if ($cached) { return [string]$cached.stoppedAt }
    return ''
}

function Get-SessionTitle([string]$path) {
    if (-not $path) { return '' }
    $null = Get-BridgeId $path
    $cached = $script:bridgeCache[$path]
    if ($cached) { return [string]$cached.title }
    return ''
}

function Get-SessionApp([string]$path) {
    if (-not $path) { return '' }
    $null = Get-BridgeId $path
    $cached = $script:bridgeCache[$path]
    if ($cached) { return [string]$cached.app }
    return ''
}

# アプリの種類（entrypoint の値）を、一覧に出す名前にする。web/public/core.js の appLabel と同じ。
# 知らない値はそのまま出す。決まった形でない値（ほかの PC のファイルから来たもの）は出さない
$script:AppLabel = @{ 'claude-desktop' = 'Claude アプリ'; 'orca' = 'Orca'; 't3-code' = 'T3 Code' }
function Get-AppLabel([string]$app) {
    if ($app -cnotmatch '\A[A-Za-z0-9._-]{1,40}\z') { return '' }
    # 大文字と小文字を区別する（携帯版と同じ。ハッシュの引き当ては区別しないので、名前の一覧で見る）
    if (@($script:AppLabel.Keys) -ccontains $app) { return $script:AppLabel[$app] }
    return $app
}

# 開くリンクを作る。ほかの PC のファイルから来た値なので、決まった形のときだけリンクにする。
# local_… の形は、そのセッションが動いている PC でしか開けない（リモートPC で試して確かめた）
function Get-SessionLink($o) {
    if ([string]$o.bridge -cmatch '\Acse_([A-Za-z0-9]+)\z') { return 'claude://claude.ai/code/session_' + $Matches[1] }
    # リモート操作につながっていないセッション（定期タスクの回など）は bridge が無い。
    # この PC のセッションなら、フックが記録した local_… で開ける（回復と同じ開き方。2026-11-14）
    if (-not $o.remote -and [string]$o.host -cmatch '\Alocal_[0-9a-fA-F-]{36}\z') { return 'claude://claude.ai/epitaxy/' + [string]$o.host }
    return ''
}

# ---------- Orca・T3 Code の会話を開く（2026-12-20、利用者の頼み） ----------
# この PC の行は、どのアプリの会話かで開き方を決める。ほかの PC の行は、今までどおり Get-SessionLink（Claude のアプリ）。
# T3 Code：t3code://threads/<環境の ID>/<スレッドの ID> を開くと、その会話に移る（T3 Code の中身で確かめた）。
# Orca：チャットを選ぶコマンドもリンクも無いので、Orca の窓を前に出すだけ（orca window focus main）。
$script:T3DataDir = Join-Path $(if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }) '.t3\userdata'
$script:OrcaCli = Join-Path ([string]$env:LOCALAPPDATA) 'Programs\orca\resources\bin\orca.exe'
$script:IdPattern = '\A[A-Za-z0-9-]{1,64}\z'

function Get-OpenKind($o) {
    if (-not $o.remote) {
        if ([string]$o.app -ceq 't3-code') { return 't3' }
        if ([string]$o.app -ceq 'orca') { return 'orca' }
    }
    return 'claude'
}

# T3 Code の記録（statev2.sqlite）から、Claude Code の会話の ID に当たるスレッドの ID を読む（読むだけ）。
# Windows に入っている winsqlite3.dll を使う。表の形が変わるなどで読めなければ空
function Get-T3ThreadFromDb([string]$sessionId, [string]$dbPath) {
    if ($sessionId -cnotmatch $script:IdPattern -or -not $dbPath -or -not (Test-Path -LiteralPath $dbPath)) { return '' }
    if (-not ('ClaudeTaskBoard.T3Db' -as [type])) {
        Add-Type -Namespace ClaudeTaskBoard -Name T3Db -MemberDefinition @'
[DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_open_v2(byte[] filename, out IntPtr db, int flags, IntPtr vfs);
[DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_busy_timeout(IntPtr db, int ms);
[DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_prepare_v2(IntPtr db, byte[] sql, int n, out IntPtr stmt, IntPtr tail);
[DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_bind_text(IntPtr stmt, int i, byte[] text, int n, IntPtr destructor);
[DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_step(IntPtr stmt);
[DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern IntPtr sqlite3_column_text(IntPtr stmt, int i);
[DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_finalize(IntPtr stmt);
[DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_close(IntPtr db);
static byte[] Z(string s) { return System.Text.Encoding.UTF8.GetBytes(s + "\0"); }
public static string First(string path, string sql, string param) {
    IntPtr db; IntPtr stmt = IntPtr.Zero;
    if (sqlite3_open_v2(Z(path), out db, 1, IntPtr.Zero) != 0) { if (db != IntPtr.Zero) sqlite3_close(db); return null; }
    try {
        sqlite3_busy_timeout(db, 500);
        if (sqlite3_prepare_v2(db, Z(sql), -1, out stmt, IntPtr.Zero) != 0) return null;
        byte[] p = System.Text.Encoding.UTF8.GetBytes(param);
        sqlite3_bind_text(stmt, 1, p, p.Length, new IntPtr(-1));
        if (sqlite3_step(stmt) != 100) return null;
        IntPtr t = sqlite3_column_text(stmt, 0);
        if (t == IntPtr.Zero) return null;
        int len = 0; while (System.Runtime.InteropServices.Marshal.ReadByte(t, len) != 0) len++;
        byte[] b = new byte[len]; System.Runtime.InteropServices.Marshal.Copy(t, b, 0, len);
        return System.Text.Encoding.UTF8.GetString(b);
    } finally {
        if (stmt != IntPtr.Zero) sqlite3_finalize(stmt);
        sqlite3_close(db);
    }
}
'@
    }
    # Claude Code の会話の ID は payload_json の nativeThreadRef.nativeId に入っている（2026-12-20 に本物で確かめた）。
    # ほかの欄に同じ ID が入っていても取り違えないよう、その欄だけで比べる。JSON の読み方が使えない部品なら、その欄の形ちょうどで探す。
    # 書き込み中の待ちは 0.5 秒まで（画面を止めない）
    $tbl = 'orchestration_v2_projection_provider_threads'
    $tries = @(
        @("select thread_id from $tbl where json_extract(payload_json, '`$.nativeThreadRef.nativeId') = ?1 order by updated_at desc limit 1", $sessionId),
        @("select thread_id from $tbl where instr(payload_json, ?1) > 0 order by updated_at desc limit 1", ('"nativeId":"' + $sessionId + '"'))
    )
    foreach ($q in $tries) {
        try { $t = [ClaudeTaskBoard.T3Db]::First($dbPath, $q[0], $q[1]) } catch { continue }
        if ([string]$t -cmatch $script:IdPattern) { return [string]$t }
    }
    return ''
}

function Get-T3Link($o) {
    $envFile = Join-Path $script:T3DataDir 'environment-id'
    $envId = ''
    try { $envId = ([System.IO.File]::ReadAllText($envFile)).Trim() } catch { return '' }
    if ($envId -cnotmatch $script:IdPattern) { return '' }
    # フックが記録したスレッドの ID（T3 Code が T3CODE_THREAD_ID を渡したとき）を先に使い、無ければ T3 Code の記録から読む
    $thread = [string]$o.t3thread
    if ($thread -cnotmatch $script:IdPattern) { $thread = Get-T3ThreadFromDb ([string]$o.session_id) (Join-Path $script:T3DataDir 'statev2.sqlite') }
    if (-not $thread) { return '' }
    return 't3code://threads/' + $envId + '/' + $thread
}

# ---------- 指示の欄に出す文 ----------
# 貼り付けや定期実行は目印のタグで囲まれて届くので、タグだけ外して中身を残す。
# コマンドはタグの組み合わせで届くので、人が打った形（/名前 引数）に戻す。
# 状態ファイルにはそのまま残し、読むときに直す（今あるファイルにも効き、ほかの PC にも直したものが届く）
function Get-WakeHumanText([string]$text) {
    $parts = foreach ($m in [regex]::Matches($text, '<message\b([^>]*)>(.*?)</message>', 'Singleline')) {
        if ($m.Groups[1].Value -match '\bfrom="human"') { [System.Net.WebUtility]::HtmlDecode($m.Groups[2].Value).Trim() }
    }
    return ((@($parts) | Where-Object { $_ }) -join "`n").Trim()
}

function Format-Prompt([string]$text) {
    # 古いフックが書いた状態ファイル用：先頭のお知らせを外し、残りが自動の連絡なら指示は無いものとして扱う
    $text = [regex]::Replace($text, '\A(\s*<system-reminder\b[^>]*>.*?</system-reminder>)+\s*', '', 'Singleline')
    if ($text -match '\A\s*(<(agent-message|cross-session-message|task-notification|side-sessions-event|ci-monitor-event)\b|\[Cross-session [^\]]*notice\])') { return '' }
    # チャンネルで呼ばれたとき（<wake reason="mention" …>）は、人の発言（from="human" の <message>）の中身だけを出す
    if ($text -match '\A\s*<wake\b') { return (Get-WakeHumanText $text) }
    if ($text -match '\A\s*<command-(name|message|args)\b') {
        $name = [regex]::Match($text, '<command-name>(.*?)</command-name>', 'Singleline').Groups[1].Value
        $cmdArgs = [regex]::Match($text, '<command-args>(.*?)</command-args>', 'Singleline').Groups[1].Value
        if ($name) { return ($name.Trim() + ' ' + $cmdArgs.Trim()).Trim() }
    }
    return ([regex]::Replace($text, '</?(pasted_content|scheduled-task)\b[^>]*>', '')).Trim()
}

# ---------- 定期実行の回 ----------
# 指示が <scheduled-task name="…"> で始まれば定期実行の回として、その名前を返す（違えば空）。
# 人がそのあと同じセッションに指示を出すと指示の欄が変わり、定期実行の回とは見なさなくなる（人が触った会話を消さないため）
function Get-ScheduledName([string]$text) {
    $text = [regex]::Replace($text, '\A(\s*<system-reminder\b[^>]*>.*?</system-reminder>)+\s*', '', 'Singleline')
    $m = [regex]::Match($text, '\A\s*<scheduled-task\b([^>]*)>')
    if (-not $m.Success) { return '' }
    $n = [regex]::Match($m.Groups[1].Value, '\bname="([^"]*)"').Groups[1].Value.Trim()
    if ($n) { return $n }
    return '定期実行'
}

# 「定期実行の回を消す」で消す行：定期実行の回のうち、動いていないもの（2026-11-17、利用者の要望。終了がたまるため）
$script:ScheduledClearEffs = @('done', 'stopped', 'ended', 'confirmed', 'idle')
function Get-ScheduledTargets([object[]]$items) {
    @($items | Where-Object { $_ -and $_.sched -and $_.eff -in $script:ScheduledClearEffs })
}

# ---------- リモート操作が切れた会話（2026-11-20、利用者の要望） ----------
# Claude のアプリは接続のオン・オフをファイルに残さない。アプリが起動し直すと全部の会話が切れ、
# 発言があるとつながり直す（つながっている間は会話ログが書き足される）。そこで、アプリが起動した時刻より
# あとに会話ログが書かれていない会話を「切断」とみなす。アプリの起動し直し以外で切れたものは分からない。
# 見に行くのは 30 分に 1 回（利用者の希望）。その間に新しい指示があれば（updated が変われば）印を外す
$script:RcCheckMinutes = 30
$script:rcNext = [datetime]::MinValue
$script:rcCache = @{}       # session_id -> @{ updated; off（アプリの起動の時刻。つながっていれば空） }

# Claude のアプリが起動した時刻（一番古い本体のプロセス）。動いていなければ $null
function Get-ClaudeAppStart {
    $first = $null
    try {
        foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='claude.exe'" -ErrorAction Stop)) {
            if ([string]$p.CommandLine -match '--type=') { continue }
            # Claude Code の CLI（claude.exe）と分けるため、デスクトップのアプリ（WindowsApps か AnthropicClaude）だけを見る
            if ([string]$p.ExecutablePath -notmatch '\\(WindowsApps|AnthropicClaude)\\') { continue }
            if ($null -eq $first -or $p.CreationDate -lt $first) { $first = $p.CreationDate }
        }
    } catch { return $null }
    return $first
}

# 会話ログが、アプリが起動したあとに書かれていなければ切れている（リモート操作につながる会話＝bridge があるものだけ）
function Test-RcOff($o, $appStart) {
    if ($o.kind -eq 'chat' -or $o.eff -eq 'ended' -or -not $o.bridge) { return $false }
    if ($null -eq $appStart) { return $true }   # アプリが動いていない
    $tr = [string]$o.transcript
    if (-not $tr -or -not (Test-Path -LiteralPath $tr)) { return $false }
    return ((Get-Item -LiteralPath $tr).LastWriteTime -lt $appStart)
}

# この PC の行に rcOff（切れていればアプリの起動の時刻の文字、つながっていれば空）を付ける
function Update-RcOff([object[]]$items, [datetime]$now) {
    $check = $now -ge $script:rcNext
    $appStart = $null
    if ($check) {
        $appStart = Get-ClaudeAppStart
        $script:rcNext = $now.AddMinutes($script:RcCheckMinutes)
        $script:rcCache = @{}
    }
    foreach ($o in $items) {
        if (-not $o) { continue }
        $sid = [string]$o.session_id
        $c = $script:rcCache[$sid]
        if ($check) {
            $off = ''
            if (Test-RcOff $o $appStart) { $off = if ($appStart) { $appStart.ToString('o') } else { 'noapp' } }
            $c = @{ updated = [string]$o.updated; off = $off }
            $script:rcCache[$sid] = $c
        }
        $val = ''
        # 見たあとに新しい動き（指示・返事）があれば、つながり直したとみなす
        if ($c -and $c.updated -eq [string]$o.updated -and $o.eff -ne 'ended') { $val = [string]$c.off }
        Set-Note $o 'rcOff' $val
    }
}

# 詳細欄の文
function Format-RcOff($o) {
    if (-not $o.rcOff) { return '' }
    if ($o.rcOff -eq 'noapp') { return '※リモート操作が切れています（Claude のアプリが動いていません）。' }
    $t = ''
    try { $t = ([datetime]$o.rcOff).ToString('M/d HH:mm') + ' に' } catch { }
    return ('※リモート操作が切れています（Claude のアプリが {0}起動し直したあと、この会話は動いていません）。右クリックの「回復」でつなぎ直せます。' -f $t)
}

# ---------- 裏で作業中が本当に動いているか ----------
# 何分のあいだ何も書かれなければ「動いていない」とみなすか
$script:BackgroundIdleMinutes = 30
# 裏のコマンドの出力の置き場（%TEMP%\claude\<番号>\<session_id>\tasks）。試験では差し替える
$script:ClaudeTempRoot = Join-Path ([System.IO.Path]::GetTempPath()) 'claude'

# このセッションで最後に何かが書かれた時刻。会話ログ・サブエージェントの記録（<会話ログの名前>\subagents）・
# 裏のコマンドとサブエージェントの出力（tasks\*.output）のうち一番新しいもの。どれも無ければ $null
function Get-LastActivity($o) {
    $latest = $null
    $paths = New-Object System.Collections.ArrayList
    $tr = [string]$o.transcript
    if ($tr -and (Test-Path -LiteralPath $tr)) {
        [void]$paths.Add((Get-Item -LiteralPath $tr))
        $sub = Join-Path ([System.IO.Path]::ChangeExtension($tr, $null).TrimEnd('.')) 'subagents'
        if (Test-Path -LiteralPath $sub) {
            foreach ($f in @(Get-ChildItem -LiteralPath $sub -File -Recurse -ErrorAction SilentlyContinue)) { [void]$paths.Add($f) }
        }
    }
    $sid = [string]$o.session_id
    if ($sid -match '^[0-9A-Za-z-]+$' -and $script:ClaudeTempRoot -and (Test-Path -LiteralPath $script:ClaudeTempRoot)) {
        foreach ($d in @(Get-ChildItem -LiteralPath $script:ClaudeTempRoot -Directory -ErrorAction SilentlyContinue)) {
            $tasks = Join-Path (Join-Path $d.FullName $sid) 'tasks'
            if (Test-Path -LiteralPath $tasks) {
                foreach ($f in @(Get-ChildItem -LiteralPath $tasks -File -ErrorAction SilentlyContinue)) { [void]$paths.Add($f) }
            }
        }
    }
    foreach ($f in $paths) { if ($null -eq $latest -or $f.LastWriteTime -gt $latest) { $latest = $f.LastWriteTime } }
    return $latest
}

# 裏で作業中の行が、最後の返事（updated）からも、最後に書かれたときからも、決めた分より長く何も無いか
# フォルダを数え直すのは BackgroundCheckSec 秒に 1 回（1.5 秒ごとに数えると 1 件 100ms ほどかかり、画面が引っかかった。2026-12-20）。
# 決まりは「30 分何も無ければ完了」なので、1 分遅れても変わらない。新しい動き（updated が変わった）があればすぐ数え直す
$script:BackgroundCheckSec = 60
$script:bgIdleCache = @{}   # session_id -> @{ updated; at; last }
function Test-BackgroundIdle($o, [datetime]$now) {
    try { $upd = [datetime]$o.updated } catch { return $false }
    $limit = $now.AddMinutes(-$script:BackgroundIdleMinutes)
    if ($upd -gt $limit) { return $false }
    $sid = [string]$o.session_id
    $c = $script:bgIdleCache[$sid]
    if ($c -and $script:BackgroundCheckSec -gt 0 -and $c.updated -eq [string]$o.updated -and $now -ge $c.at -and $now -lt $c.at.AddSeconds($script:BackgroundCheckSec)) {
        $last = $c.last
    } else {
        $last = Get-LastActivity $o
        $script:bgIdleCache[$sid] = @{ updated = [string]$o.updated; at = $now; last = $last }
    }
    return ($null -eq $last -or $last -le $limit)
}

# 行に項目を足す・置き換える。Add-Member は 1 回 0.3ms ほどかかり、1.5 秒ごとに数百回呼ぶと画面が引っかかった（2026-12-20）。
# 中身は Add-Member -NotePropertyName … -Force と同じ（あれば値を置き換え、無ければ足す）
function Set-Note($o, [string]$name, $value) {
    $p = $o.PSObject.Properties[$name]
    if ($p -and $p.MemberType -eq 'NoteProperty') { $p.Value = $value; return }
    if ($p) { $o.PSObject.Properties.Remove($name) }
    $o.PSObject.Properties.Add((New-Object System.Management.Automation.PSNoteProperty($name, $value)))
}

# いくつもの項目をまとめて足す（関数を呼ぶ手間も 1 回 0.1ms ほどかかるので、1 件に 1 回にする）
function Set-Notes($o, $values) {
    $props = $o.PSObject.Properties
    foreach ($k in $values.Keys) {
        $p = $props[$k]
        if ($p -and $p.MemberType -eq 'NoteProperty') { $p.Value = $values[$k]; continue }
        if ($p) { $props.Remove($k) }
        $props.Add((New-Object System.Management.Automation.PSNoteProperty($k, $values[$k])))
    }
}

# ---------- この PC のセッション ----------
function Read-LocalStates([string]$stateDir, [string]$pc) {
    foreach ($f in @(Get-ChildItem -LiteralPath $stateDir -Filter '*.json' -ErrorAction SilentlyContinue)) {
        try {
            $o = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
        } catch { continue }
        $eff = [string]$o.status
        # 会話の記録は 1 件につき 1 回だけ見る（ID・中断・名前・アプリを、覚えた中身からまとめて取る。2026-12-20）
        $tr = [string]$o.transcript
        $bridge = Get-BridgeId $tr
        $bc = if ($tr) { $script:bridgeCache[$tr] } else { $null }
        # 許可待ちのあと会話ログが更新されていれば、許可されて作業を再開したとみなす
        # （会話ログはこの PC にしかないので、ここで判定して結果を共有する）
        if ($eff -eq 'permission' -and $o.transcript -and $o.notified) {
            try {
                $lw = (Get-Item -LiteralPath $o.transcript -ErrorAction Stop).LastWriteTime
                if ($lw -gt ([datetime]$o.notified).AddSeconds(3)) { $eff = 'running' }
            } catch { }
        }
        # 実行中・許可待ちのまま、会話ログに止めた印が残っていれば「中断」にする（結果を共有する）
        if ($eff -in 'running', 'permission') {
            $stopped = if ($bc) { [string]$bc.stoppedAt } else { '' }
            if ($stopped) {
                $eff = 'stopped'
                if ($stopped -ne 'unknown') {
                    try { Set-Note $o 'finished' (([datetime]$stopped).ToString('o')) } catch { }
                }
            }
        }
        # 裏で作業中のまま、会話ログ・サブエージェントの記録・裏のコマンドの出力のどれも長く書かれていなければ完了にする（結果を共有する）。
        # サブエージェントの待ちのコマンドが裏に回されたまま終わらず残ると、Stop の background_tasks に出続けるため（2026-11-14）
        if ($eff -eq 'background' -and $o.updated) {
            if (Test-BackgroundIdle $o (Get-Date)) {
                $eff = 'done'
                Set-Note $o 'finished' ([string]$o.updated)
                Set-Note $o 'bgIdle' $true
            }
        }
        # 終了して1日以上たったものは自動で片付ける
        if ($eff -eq 'ended' -and $o.updated) {
            try {
                if (([datetime]$o.updated) -lt (Get-Date).AddDays(-1)) { Remove-Item -LiteralPath $f.FullName -Force; continue }
            } catch { }
        }
        # フックが記録した値を先に使い、無ければ会話の記録から読む
        $app = [string]$o.app
        if ($app -cnotmatch '\A[A-Za-z0-9._-]{1,40}\z') { $app = if ($bc) { [string]$bc.app } else { '' } }
        Set-Notes $o ([ordered]@{
                eff = $eff; sched = (Get-ScheduledName ([string]$o.prompt)); prompt = (Format-Prompt ([string]$o.prompt))
                bridge = $bridge; title = $(if ($bc) { [string]$bc.title } else { '' }); app = $app
                file = $f.FullName; pc = $pc; remote = $false
            })
        $o
    }
}

# ---------- 共有フォルダへ書く ----------
function New-SnapshotJson([string]$pc, [object[]]$sessions, [int]$heartbeatSec, [datetime]$now, [object[]]$revive = @()) {
    $list = New-Object System.Collections.ArrayList
    foreach ($o in $sessions) {
        $prompt = [string]$o.prompt
        if ($prompt.Length -gt 2000) { $prompt = $prompt.Substring(0, 2000) + ' …' }
        # 会話ログの場所など、ほかの PC で要らないものは入れない
        [void]$list.Add([pscustomobject][ordered]@{
                session_id = [string]$o.session_id; kind = [string]$o.kind; cwd = [string]$o.cwd
                project = [string]$o.project; eff = [string]$o.eff; prompt = $prompt
                result = [string]$o.result; message = [string]$o.message; started = [string]$o.started
                updated = [string]$o.updated; finished = [string]$o.finished; notified = [string]$o.notified
                bridge = [string]$o.bridge; background = [string]$o.background; title = [string]$o.title
                bgIdle = [bool]$o.bgIdle; sched = [string]$o.sched; rcOff = [string]$o.rcOff; app = [string]$o.app
            })
    }
    return ([pscustomobject][ordered]@{
            version = 1; pc = $pc; publishedAt = $now.ToString('o'); nextHeartbeatSec = $heartbeatSec
            sessions = $list; revive = @($revive)
        } | ConvertTo-Json -Depth 5)
}

function Publish-Snapshot([string]$shareDir, [string]$pc, [object[]]$items, [datetime]$now, [object[]]$revive = @()) {
    if (-not $shareDir) { return }
    # チャットの手動タスクは、追加した PC だけのものとして共有しない
    $code = @($items | Where-Object { $_.kind -ne 'chat' })
    $revive = @($revive | Where-Object { $_ })
    $active = @($code | Where-Object { $_.eff -in $script:ActiveEffs }).Count -gt 0
    $hb = if ($active) { $script:HeartbeatActiveSec } else { $script:HeartbeatIdleSec }
    $sig = ($code | ForEach-Object { '{0}|{1}|{2}|{3}|{4}|{5}|{6}' -f $_.session_id, $_.eff, $_.updated, $_.bridge, $_.title, $_.rcOff, $_.app }) -join ';'
    $sig += '#' + (($revive | ForEach-Object { '{0}|{1}' -f $_.id, $_.code }) -join ';')
    $path = Join-Path $shareDir ('snapshot-' + $pc + '.json')
    $exists = Test-Path -LiteralPath $path

    $changed = (-not $script:pub.init) -or ($sig -ne $script:pub.sig)
    if ($code.Count -eq 0 -and $revive.Count -eq 0 -and -not $exists) {
        # 何も無く、前に書いたものも無ければ、書く必要がない
        $script:pub.init = $true; $script:pub.sig = $sig; $script:pub.error = ''
        return
    }
    $due = ($code.Count -gt 0) -and (($now - $script:pub.last).TotalSeconds -ge $hb)
    if (-not $changed -and -not $due -and ($exists -or $code.Count -eq 0)) { return }

    try {
        if (-not (Test-Path -LiteralPath $shareDir)) { New-Item -ItemType Directory -Path $shareDir -Force -ErrorAction Stop | Out-Null }
        # 「~ で始まり .tmp で終わる」名前は Dropbox が同期しない
        $tmp = Join-Path $shareDir ('~snapshot-' + $pc + '.tmp')
        [System.IO.File]::WriteAllText($tmp, (New-SnapshotJson $pc $code $hb $now $revive), (New-Object System.Text.UTF8Encoding($false)))
        # 5.1 では $null が空文字に変わって失敗するので、[NullString]::Value を渡す
        if ($exists) { [System.IO.File]::Replace($tmp, $path, [NullString]::Value) }
        else { [System.IO.File]::Move($tmp, $path) }
        $script:pub.init = $true; $script:pub.sig = $sig; $script:pub.last = $now; $script:pub.error = ''
    } catch {
        # Dropbox がつかんでいるときなど。次の周回で書き直す
        $script:pub.error = $_.Exception.Message
    }
}

# ---------- ほかの PC のファイルを読む ----------
function Read-RemoteSnapshots([string]$shareDir, [string]$pc, [datetime]$now) {
    if (-not $shareDir -or -not (Test-Path -LiteralPath $shareDir)) { return }
    foreach ($f in @(Get-ChildItem -LiteralPath $shareDir -Filter 'snapshot-*.json' -File -ErrorAction SilentlyContinue)) {
        # 「(… conflicted copy …)」「（競合コピー）」のような名前は読まない
        if ($f.Name -notmatch '^snapshot-([^\s()（）]+)\.json$') { continue }
        $name = $Matches[1]
        if ($name -ieq $pc) { continue }

        $cached = $script:remoteCache[$f.FullName]
        $data = $null
        if ($cached -and $cached.mtime -eq $f.LastWriteTimeUtc) {
            $data = $cached.data
        } else {
            try {
                $data = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
                # 5.1 は空のファイルを読むと例外を出さず $null を返す
                if ($null -eq $data) { throw 'empty snapshot' }
                $script:remoteCache[$f.FullName] = @{ mtime = $f.LastWriteTimeUtc; data = $data }
            } catch {
                # 同期の途中で読めなかったときは、前に読めた中身を使う
                if ($cached) { $data = $cached.data }
            }
        }
        if (-not $data) { continue }

        try { $published = [datetime]$data.publishedAt } catch { continue }
        $age = ($now - $published).TotalSeconds
        if ($age -gt ($script:SnapshotMaxAgeDays * 86400)) { continue }
        $next = 300
        if ($data.nextHeartbeatSec) { $next = [int]$data.nextHeartbeatSec }
        $sessions = @($data.sessions)
        [pscustomobject]@{
            pc          = $name
            publishedAt = $published
            ageSec      = $age
            stale       = ($age -gt ($next * 2 + $script:SyncMarginSec))
            active      = (@($sessions | Where-Object { $_.eff -in $script:ActiveEffs }).Count -gt 0)
            sessions    = $sessions
            revive      = @(if ($data.PSObject.Properties['revive']) { @($data.revive) | Where-Object { $_ } })
        }
    }
}

# ファイルの中身を一覧の行に直す。連絡が途絶えた PC の「実行中」「許可待ち」「裏で作業中」は当てにならないので stale にする
function Get-RemoteItems([object[]]$snaps) {
    foreach ($snap in $snaps) {
        foreach ($s in $snap.sessions) {
            $o = $s.PSObject.Copy()
            if ($snap.stale -and $s.eff -in $script:ActiveEffs) {
                Set-Note $o 'eff' 'stale'
            }
            Set-Note $o 'file' ''
            Set-Note $o 'pc' $snap.pc
            Set-Note $o 'remote' $true
            Set-Note $o 'lastContact' $snap.publishedAt
            $o
        }
    }
}

# ---------- 一覧から消す（読む側の PC だけに覚える） ----------
function Initialize-Hidden([string]$path, [datetime]$now) {
    $script:hiddenFile = $path
    $script:hidden = @{}
    if (-not (Test-Path -LiteralPath $path)) { return }
    try {
        $d = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
        foreach ($p in $d.PSObject.Properties) {
            $at = [datetime]$p.Value.at
            if ($at -ge $now.AddDays(-30)) {
                $script:hidden[$p.Name] = @{ updated = [string]$p.Value.updated; at = [string]$p.Value.at }
            }
        }
    } catch { }
}

function Add-Hidden($o, [datetime]$now) {
    $script:hidden[[string]$o.session_id] = @{ updated = [string]$o.updated; at = $now.ToString('o') }
    try {
        $tmp = $script:hiddenFile + '.tmp'
        [System.IO.File]::WriteAllText($tmp, ($script:hidden | ConvertTo-Json -Depth 3), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $script:hiddenFile -Force
    } catch { }
}

# 消したあと新しい指示があれば（updated が変われば）また出す
function Test-Hidden($o) {
    $h = $script:hidden[[string]$o.session_id]
    return ($null -ne $h -and $h.updated -eq [string]$o.updated)
}

# 一覧から消す。この PC のものは状態ファイルを消し、ほかの PC のものは自分の hidden.json に覚える
function Remove-Item-FromBoard($o, [datetime]$now) {
    if ($o.remote) { Add-Hidden $o $now }
    else { Remove-Item -LiteralPath $o.file -Force -ErrorAction SilentlyContinue }
}

# ---------- 確認済み（見ている PC だけに覚える。共有しない） ----------
function Initialize-Confirmed([string]$path, [datetime]$now) {
    $script:confirmedFile = $path
    $script:confirmed = @{}
    if (-not (Test-Path -LiteralPath $path)) { return }
    try {
        $d = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
        foreach ($p in $d.PSObject.Properties) {
            $at = [datetime]$p.Value.at
            if ($at -ge $now.AddDays(-30)) {
                $script:confirmed[$p.Name] = @{ finished = [string]$p.Value.finished; at = [string]$p.Value.at }
            }
        }
    } catch { }
}

function Add-Confirmed($o, [datetime]$now) {
    $script:confirmed[[string]$o.session_id] = @{ finished = [string]$o.finished; at = $now.ToString('o') }
    Save-Confirmed
}

# 未確認の完了をまとめて確認済みにする（2026-11-12、利用者の要望。2台で見ていると、もう一方で見た完了がたまるため）。
# ファイルは最後に1回だけ書く。確認済みにした件数を返す
function Confirm-AllDone([object[]]$items, [datetime]$now) {
    $n = 0
    foreach ($o in @($items | Where-Object { $_ -and $_.eff -eq 'done' -and $_.finished })) {
        $script:confirmed[[string]$o.session_id] = @{ finished = [string]$o.finished; at = $now.ToString('o') }
        $n++
    }
    if ($n -gt 0) { Save-Confirmed }
    return $n
}

function Save-Confirmed {
    try {
        $tmp = $script:confirmedFile + '.tmp'
        [System.IO.File]::WriteAllText($tmp, ($script:confirmed | ConvertTo-Json -Depth 3), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $script:confirmedFile -Force
    } catch { }
}

# 確認したときの完了時刻と同じ間だけ確認済み。新しい指示のあとの完了は、また未確認になる
# 確認済みのセッションを開き直して待機中になっても、確認済みのまま（2026-11-07、利用者の要望）。
# 開き直し（SessionStart）では finished が残り、新しい指示（UserPromptSubmit）で消えるので、finished で見分けられる
function Test-Confirmed($o) {
    if ($o.eff -notin 'done', 'idle' -or -not $o.finished) { return $false }
    $h = $script:confirmed[[string]$o.session_id]
    return ($null -ne $h -and $h.finished -eq [string]$o.finished)
}

# ---------- Windows の通知のオンオフ（見ている PC ごと。共有しない） ----------
# ファイルが無い・読めないときはオン（知らせが黙って消えないように）
function Get-NotifyEnabled([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $true }
    try {
        $d = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
        if ($d -and $d.PSObject.Properties['notifyEnabled']) { return [bool]$d.notifyEnabled }
    } catch { }
    return $true
}

function Set-NotifyEnabled([string]$path, [bool]$on) {
    try {
        $tmp = $path + '.tmp'
        [System.IO.File]::WriteAllText($tmp, (([pscustomobject]@{ notifyEnabled = $on }) | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $path -Force
    } catch { }
}

function Merge-Items([object[]]$localItems, [object[]]$remoteItems) {
    @(@($localItems) + @($remoteItems)) |
        Where-Object { $_ -and -not (Test-Hidden $_) } |
        ForEach-Object {
            if (Test-Confirmed $_) { Set-Note $_ 'eff' 'confirmed' }
            $_
        } |
        Sort-Object @{ Expression = { $r = $script:Order[[string]$_.eff]; if ($null -eq $r) { 11 } else { $r } } }, @{ Expression = { [string]$_.updated }; Descending = $true }
}

# ---------- 一覧の並び替え（列の見出しのクリック。見ている PC ごと、覚えない） ----------
# state：状態の順（いつもの並び。Merge-Items の並びのまま）
# project：プロジェクト名の順。名前の中の数字は数の大きさで比べる（「10 …」「90 …」「101 …」の順）。
#          名前の無い行は最後。同じプロジェクトの中は、いつもの状態の順
function Sort-Items([object[]]$items, [string]$key) {
    $items = @($items | Where-Object { $_ })
    if ($key -ne 'project') { return $items }
    $i = 0
    $indexed = foreach ($o in $items) { [pscustomobject]@{ o = $o; i = $i++ } }
    @($indexed | Sort-Object @{ Expression = { -not [string]$_.o.project } },
        @{ Expression = { [regex]::Replace([string]$_.o.project, '\d+', { param($m) $m.Value.PadLeft(12, '0') }) } },
        @{ Expression = { $_.i } } | ForEach-Object { $_.o })
}

# ---------- 通知の判定 ----------
# 同期の遅れで「実行中」を飛ばして完了→完了と見えることがあるので、状態だけでなく
# 完了時刻・許可待ちの時刻の変化でも知らせる。
function Get-Notifications([object[]]$items, [hashtable]$prev, [bool]$firstScan, [datetime]$now) {
    foreach ($o in $items) {
        $id = [string]$o.session_id
        $before = $prev[$id]
        if (-not $firstScan) {
            if ($o.eff -eq 'done') {
                $fire = $false
                if ($null -eq $before) {
                    # 初めて見るセッション。古い完了をまとめて知らせないよう、最近のものだけ
                    try { $fire = ($o.finished -and ([datetime]$o.finished) -ge $now.AddMinutes(-10)) } catch { }
                } elseif ($before.eff -ne 'done' -or $before.finished -ne [string]$o.finished) {
                    $fire = $true
                }
                if ($fire) { [pscustomobject]@{ kind = 'done'; item = $o } }
            } elseif ($o.eff -eq 'permission') {
                if ($null -eq $before -or $before.eff -ne 'permission' -or $before.notified -ne [string]$o.notified) {
                    [pscustomobject]@{ kind = 'permission'; item = $o }
                }
            }
        }
        $prev[$id] = @{ eff = [string]$o.eff; finished = [string]$o.finished; notified = [string]$o.notified }
    }
}

# 実行中・許可待ちのセッションがある PC から連絡が途絶えたら、一度だけ知らせる
function Get-StaleAlerts([object[]]$snaps, [bool]$firstScan) {
    foreach ($snap in $snaps) {
        $was = [bool]$script:staleState[$snap.pc]
        if ($snap.stale -and $snap.active -and -not $was -and -not $firstScan) { $snap }
        $script:staleState[$snap.pc] = [bool]$snap.stale
    }
}

function Get-ShareStatusText([string]$shareDir, [object[]]$snaps) {
    if (-not $shareDir) { return '共有なし（このPCだけ表示）' }
    $parts = New-Object System.Collections.ArrayList
    foreach ($snap in ($snaps | Sort-Object pc)) {
        $t = $snap.pc + '：' + $snap.publishedAt.ToString('HH:mm:ss') + ' 更新'
        if ($snap.stale) { $t += '（連絡なし）' }
        [void]$parts.Add($t)
    }
    $s = if ($parts.Count -gt 0) { $parts -join '　／　' } else { 'ほかのPCの情報なし' }
    if ($script:pub.error) { $s += '　／　※共有フォルダに書けません：' + $script:pub.error }
    return $s
}

# ---------- 切れたセッションの回復 ----------
# リモート操作が切れたセッションは、発言を送ると戻る（2026-11-05 に確かめた）。
# 行を右クリックして「回復」を選ぶと、共有フォルダの revive-<自分のPC名>.json に頼みを書く。
# 読む側が共有フォルダに書く唯一のファイル。PC ごとに分けるので、2台で同じファイルに書くことはない。
# セッションが動いている PC の常駐アプリがそれを読み、Claude のアプリでセッションを開いて、決まった確認の文を送る
# （打ち込みは別のプロセスの revive-send.ps1）。結果は、その PC の snapshot の revive に入れて返す。
# 送る文・開くセッションの ID・名前は、頼みのファイルからは受け取らず、動いている PC が自分の状態ファイルから決める。
$script:ReviveText = '接続の確認です。作業はせず、「確認しました」とだけ返事してください。'
$script:ReviveExpireMin = 15        # これより古い頼みは扱わない
$script:ReviveIntervalMin = 5       # 同じセッションに送るのは、この間に1回まで
$script:ReviveResultHours = 1       # 結果を snapshot に載せておく間・自分の頼みを覚えておく間
$script:ReviveWorkerTimeoutSec = 90
$script:ReviveWorkerExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:ReviveCodes = @('working', 'sent', 'busy', 'not_found', 'no_title', 'too_soon', 'window', 'mismatch', 'locked', 'draft', 'nosend', 'error')
$script:ReviveMessages = @{
    requested = '頼みました。セッションのある PC からの返事を待っています'
    working   = 'セッションのある PC で、確認の文を打ち込んでいます'
    sent      = '確認の文を送りました。少し待ってから開いてみてください'
    busy      = '動いているか許可待ちなので、送りませんでした'
    not_found = 'セッションのある PC で、このセッションが見つかりませんでした'
    no_title  = 'セッション名が分からないので、送りませんでした'
    too_soon  = '少し前に送ったばかりなので、送りませんでした（同じセッションには5分に1回まで）'
    window    = 'Claude のアプリでセッションを開けませんでした'
    mismatch  = '開いたセッションの名前が違ったので、送りませんでした'
    locked    = 'セッションのある PC の画面が見えない状態なので、打ち込めませんでした。ロックを外す（リモートデスクトップでつなぐ）と回復できます'
    draft    = '入力欄に書きかけの文があったので、送りませんでした'
    nosend    = '送信できませんでした'
    error     = 'うまくいきませんでした'
    timeout   = '返事がありませんでした（セッションのある PC か Dropbox が止まっているかもしれません）'
}
$script:revivePc = ''
$script:reviveSent = New-Object System.Collections.ArrayList   # この PC が出した頼み @{ id; target; session_id; title; at; shown }
$script:reviveSentFile = ''
$script:reviveError = ''
$script:reviveDone = @{}        # 扱った頼みの id -> @{ id; session_id; from; code; detail; at }
$script:reviveDoneFile = ''
$script:reviveWorker = $null    # 打ち込み中 @{ req; proc; requestFile; resultFile; started }
$script:reviveFileCache = @{}   # 頼みのファイルの場所 -> @{ mtime; data }

function Initialize-Revive([string]$shareDir, [string]$pc, [string]$donePath, [datetime]$now) {
    $script:revivePc = $pc
    $script:reviveSent = New-Object System.Collections.ArrayList
    $script:reviveDone = @{}
    $script:reviveDoneFile = $donePath
    $script:reviveWorker = $null
    $script:reviveFileCache = @{}
    $script:reviveError = ''
    $script:reviveSentFile = if ($shareDir) { Join-Path $shareDir ('revive-' + $pc + '.json') } else { '' }
    # 自分が出した頼み（起動し直しても結果を見られるように、共有フォルダの自分のファイルから戻す）
    if ($script:reviveSentFile -and (Test-Path -LiteralPath $script:reviveSentFile)) {
        try {
            $d = [System.IO.File]::ReadAllText($script:reviveSentFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
            foreach ($r in @($d.requests)) {
                if (-not $r) { continue }
                try { $at = [datetime]$r.at } catch { continue }
                if ($at -lt $now.AddHours(-$script:ReviveResultHours)) { continue }
                [void]$script:reviveSent.Add(@{ id = [string]$r.id; target = [string]$r.target; session_id = [string]$r.session_id; title = [string]$r.title; at = [string]$r.at; shown = $true })
            }
        } catch { }
    }
    # 扱った頼み（同じ頼みを二度扱わない・5分に1回の判定・結果を返す）
    if ($donePath -and (Test-Path -LiteralPath $donePath)) {
        try {
            $d = [System.IO.File]::ReadAllText($donePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
            foreach ($p in $d.PSObject.Properties) {
                $v = $p.Value
                try { $at = [datetime]$v.at } catch { continue }
                if ($at -lt $now.AddDays(-1)) { continue }
                $script:reviveDone[$p.Name] = @{ id = $p.Name; session_id = [string]$v.session_id; from = [string]$v.from; code = [string]$v.code; detail = [string]$v.detail; at = [string]$v.at }
            }
        } catch { }
    }
}

function Save-ReviveSent([datetime]$now) {
    if (-not $script:reviveSentFile) { return }
    $keep = @($script:reviveSent | Where-Object {
            $t = [datetime]::MinValue
            try { $t = [datetime]$_.at } catch { }
            $t -ge $now.AddHours(-$script:ReviveResultHours)
        } | Select-Object -Last 20)
    $list = @($keep | ForEach-Object { [pscustomobject][ordered]@{ id = $_.id; target = $_.target; session_id = $_.session_id; title = $_.title; at = $_.at } })
    $json = [pscustomobject][ordered]@{ version = 1; from = $script:revivePc; requests = $list } | ConvertTo-Json -Depth 4
    try {
        $dir = Split-Path -Parent $script:reviveSentFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null }
        # 「~ で始まり .tmp で終わる」名前は Dropbox が同期しない
        $tmp = Join-Path $dir ('~revive-' + $script:revivePc + '.tmp')
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        if (Test-Path -LiteralPath $script:reviveSentFile) { [System.IO.File]::Replace($tmp, $script:reviveSentFile, [NullString]::Value) }
        else { [System.IO.File]::Move($tmp, $script:reviveSentFile) }
        $script:reviveError = ''
    } catch {
        $script:reviveError = $_.Exception.Message
    }
}

function Save-ReviveDone([datetime]$now) {
    if (-not $script:reviveDoneFile) { return }
    foreach ($k in @($script:reviveDone.Keys)) {
        $t = [datetime]::MinValue
        try { $t = [datetime]$script:reviveDone[$k].at } catch { }
        if ($t -lt $now.AddDays(-1)) { $script:reviveDone.Remove($k) }
    }
    try {
        $tmp = $script:reviveDoneFile + '.tmp'
        [System.IO.File]::WriteAllText($tmp, ($script:reviveDone | ConvertTo-Json -Depth 3), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $script:reviveDoneFile -Force
    } catch { }
}

# 回復してよい行か（右クリックのメニューを出すかどうか）。動いている・許可待ちには送らない
function Test-ReviveAllowed($o) {
    if (-not $o -or [string]$o.kind -eq 'chat') { return $false }
    if ([string]$o.eff -in $script:ActiveEffs) { return $false }
    if (-not [string]$o.title -or -not [string]$o.pc) { return $false }
    return $true
}

# 頼みを出す（この PC の行でも同じ形で出し、Step-Revive が自分あての分として拾う）
function Add-ReviveRequest($o, [datetime]$now) {
    $req = @{ id = [guid]::NewGuid().ToString(); target = [string]$o.pc; session_id = [string]$o.session_id; title = [string]$o.title; at = $now.ToString('o'); shown = $false }
    [void]$script:reviveSent.Add($req)
    while ($script:reviveSent.Count -gt 20) { $script:reviveSent.RemoveAt(0) }
    Save-ReviveSent $now
    return $req
}

# この PC あての、まだ扱っていない頼み（古い順）
function Get-PendingRevives([string]$shareDir, [string]$pc, [datetime]$now) {
    $reqs = New-Object System.Collections.ArrayList
    foreach ($r in $script:reviveSent) {
        [void]$reqs.Add([pscustomobject]@{ id = $r.id; target = $r.target; session_id = $r.session_id; at = $r.at; from = $pc })
    }
    if ($shareDir -and (Test-Path -LiteralPath $shareDir)) {
        foreach ($f in @(Get-ChildItem -LiteralPath $shareDir -Filter 'revive-*.json' -File -ErrorAction SilentlyContinue)) {
            # 「(… conflicted copy …)」のような名前は読まない
            if ($f.Name -notmatch '^revive-([^\s()（）]+)\.json$') { continue }
            $from = $Matches[1]
            if ($from -ieq $pc) { continue }
            $cached = $script:reviveFileCache[$f.FullName]
            $data = $null
            if ($cached -and $cached.mtime -eq $f.LastWriteTimeUtc) {
                $data = $cached.data
            } else {
                try {
                    $data = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
                    if ($null -ne $data) { $script:reviveFileCache[$f.FullName] = @{ mtime = $f.LastWriteTimeUtc; data = $data } }
                } catch { if ($cached) { $data = $cached.data } }
            }
            if (-not $data) { continue }
            foreach ($r in @(@($data.requests) | Where-Object { $_ } | Select-Object -Last 20)) {
                [void]$reqs.Add([pscustomobject]@{ id = [string]$r.id; target = [string]$r.target; session_id = [string]$r.session_id; at = [string]$r.at; from = $from })
            }
        }
    }
    $out = foreach ($r in $reqs) {
        if ([string]$r.target -ine $pc) { continue }
        if ([string]$r.id -notmatch '\A[0-9a-fA-F-]{36}\z') { continue }
        if (-not [string]$r.session_id) { continue }
        if ($script:reviveDone.ContainsKey([string]$r.id)) { continue }
        if ($script:reviveWorker -and $script:reviveWorker.req.id -eq [string]$r.id) { continue }
        try { $at = [datetime]$r.at } catch { continue }
        # PC の時計のずれを少し見込む
        if ($at -lt $now.AddMinutes(-$script:ReviveExpireMin) -or $at -gt $now.AddMinutes(5)) { continue }
        $r
    }
    @($out | Sort-Object { [string]$_.at })
}

# 頼みを確かめる。送ってよければ code が空で、item にこの PC の行が入る
function Test-ReviveRequest($req, [object[]]$localItems, [datetime]$now) {
    $item = @($localItems | Where-Object { $_ -and [string]$_.session_id -eq [string]$req.session_id -and [string]$_.kind -ne 'chat' }) | Select-Object -First 1
    if (-not $item) { return @{ code = 'not_found' } }
    if ([string]$item.eff -in $script:ActiveEffs) { return @{ code = 'busy' } }
    if (-not [string]$item.title) { return @{ code = 'no_title' } }
    foreach ($d in $script:reviveDone.Values) {
        if ($d.session_id -ne [string]$req.session_id -or $d.code -ne 'sent') { continue }
        try { if ([datetime]$d.at -gt $now.AddMinutes(-$script:ReviveIntervalMin)) { return @{ code = 'too_soon' } } } catch { }
    }
    return @{ code = ''; item = $item }
}

function Add-ReviveResult($req, [string]$code, [string]$detail, [datetime]$now) {
    if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) }
    $script:reviveDone[[string]$req.id] = @{ id = [string]$req.id; session_id = [string]$req.session_id; from = [string]$req.from; code = $code; detail = $detail; at = $now.ToString('o') }
    Save-ReviveDone $now
}

# 打ち込みは時間がかかる（アプリを開いて待つ）ので、画面が固まらないよう別のプロセスで行う
function Start-ReviveWorker($req, $item, [string]$scriptPath, [string]$workDir, [datetime]$now) {
    if (-not (Test-Path -LiteralPath $workDir)) { New-Item -ItemType Directory -Path $workDir -Force -ErrorAction Stop | Out-Null }
    $base = Join-Path $workDir ('revive-' + [string]$req.id)
    $reqFile = $base + '.req.json'
    $resFile = $base + '.res.json'
    Remove-Item -LiteralPath $resFile -Force -ErrorAction SilentlyContinue
    $hostId = if ([string]$item.host -match '\Alocal_[0-9a-fA-F-]{36}\z') { [string]$item.host } else { '' }
    $body = [pscustomobject][ordered]@{ host = $hostId; title = [string]$item.title; text = $script:ReviveText } | ConvertTo-Json
    [System.IO.File]::WriteAllText($reqFile, $body, (New-Object System.Text.UTF8Encoding($false)))
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', ('"' + $scriptPath + '"'), '-RequestFile', ('"' + $reqFile + '"'), '-ResultFile', ('"' + $resFile + '"'))
    $proc = Start-Process -FilePath $script:ReviveWorkerExe -ArgumentList $argList -WindowStyle Hidden -PassThru -ErrorAction Stop
    $script:reviveWorker = @{ req = $req; proc = $proc; requestFile = $reqFile; resultFile = $resFile; started = $now }
}

# 打ち込みが終わったら結果を記録する。終わっていなければ何もしない
function Update-ReviveWorker([datetime]$now) {
    $w = $script:reviveWorker
    if (-not $w) { return }
    $exited = $true
    try { $exited = $w.proc.HasExited } catch { }
    if (-not $exited -and ($now - $w.started).TotalSeconds -lt $script:ReviveWorkerTimeoutSec) { return }
    $code = 'error'; $detail = ''
    if (-not $exited) {
        try { $w.proc.Kill() } catch { }
        $detail = '時間がかかりすぎたので止めました'
    } elseif (Test-Path -LiteralPath $w.resultFile) {
        try {
            $r = [System.IO.File]::ReadAllText($w.resultFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
            $code = [string]$r.code; $detail = [string]$r.detail
        } catch { $detail = '結果が読めませんでした' }
    } else {
        $detail = '結果がありませんでした'
    }
    if ($code -notin $script:ReviveCodes -or $code -eq 'working') { $code = 'error' }
    Add-ReviveResult $w.req $code $detail $now
    Remove-Item -LiteralPath $w.requestFile, $w.resultFile -Force -ErrorAction SilentlyContinue
    $script:reviveWorker = $null
}

# 常駐アプリの周回ごとに呼ぶ。この PC あての頼みを1件ずつ扱う
function Step-Revive([object[]]$localItems, [string]$shareDir, [string]$pc, [string]$scriptPath, [string]$workDir, [datetime]$now) {
    Update-ReviveWorker $now
    if ($script:reviveWorker) { return }
    foreach ($req in @(Get-PendingRevives $shareDir $pc $now)) {
        $t = Test-ReviveRequest $req $localItems $now
        if ($t.code) { Add-ReviveResult $req $t.code '' $now; continue }
        try {
            Start-ReviveWorker $req $t.item $scriptPath $workDir $now
        } catch {
            Add-ReviveResult $req 'error' $_.Exception.Message $now
            continue
        }
        break
    }
}

# snapshot に載せる結果（最近のものと、打ち込み中のもの）
function Get-ReviveResults([datetime]$now) {
    $list = New-Object System.Collections.ArrayList
    foreach ($d in $script:reviveDone.Values) {
        $t = [datetime]::MinValue
        try { $t = [datetime]$d.at } catch { }
        if ($t -lt $now.AddHours(-$script:ReviveResultHours)) { continue }
        [void]$list.Add([pscustomobject][ordered]@{ id = $d.id; session_id = $d.session_id; code = $d.code; detail = $d.detail; at = $d.at })
    }
    if ($script:reviveWorker) {
        $w = $script:reviveWorker
        [void]$list.Add([pscustomobject][ordered]@{ id = [string]$w.req.id; session_id = [string]$w.req.session_id; code = 'working'; detail = ''; at = $w.started.ToString('o') })
    }
    @($list | Sort-Object id)
}

# 頼みの結果を探す。この PC あてなら自分の記録、ほかの PC あてならその PC の snapshot から
function Find-ReviveResult($req, [object[]]$snaps) {
    if ([string]$req.target -ieq $script:revivePc) {
        $d = $script:reviveDone[[string]$req.id]
        if ($d) { return [pscustomobject]$d }
        if ($script:reviveWorker -and $script:reviveWorker.req.id -eq [string]$req.id) { return [pscustomobject]@{ code = 'working'; detail = '' } }
        return $null
    }
    foreach ($snap in $snaps) {
        if ([string]$snap.pc -ine [string]$req.target) { continue }
        foreach ($r in @($snap.revive)) {
            if ($r -and [string]$r.id -eq [string]$req.id) { return $r }
        }
    }
    return $null
}

# この行に出した最後の頼みと、その結果。頼んでいなければ $null
function Get-ReviveStatus($o, [object[]]$snaps, [datetime]$now) {
    $req = $null
    for ($i = $script:reviveSent.Count - 1; $i -ge 0; $i--) {
        $r = $script:reviveSent[$i]
        if ($r.session_id -eq [string]$o.session_id -and $r.target -ieq [string]$o.pc) { $req = $r; break }
    }
    if (-not $req) { return $null }
    $res = Find-ReviveResult $req $snaps
    $code = ''; $detail = ''
    if ($res) {
        $code = [string]$res.code; $detail = [string]$res.detail
        if (-not $script:ReviveMessages.ContainsKey($code) -or $code -in 'requested', 'timeout') { $code = 'error' }
    } else {
        $code = 'requested'
        try {
            # 同期の遅れの分だけ余裕を見てから、返事なしとする
            if ([datetime]$req.at -lt $now.AddMinutes(-$script:ReviveExpireMin).AddSeconds(-$script:SyncMarginSec)) { $code = 'timeout' }
        } catch { $code = 'timeout' }
    }
    $atText = ''
    try { $atText = ([datetime]$req.at).ToString('HH:mm') } catch { }
    $text = '回復（' + $atText + ' に頼んだもの）：' + $script:ReviveMessages[$code]
    if ($detail) { $text += '（' + $detail + '）' }
    return [pscustomobject]@{ req = $req; code = $code; detail = $detail; text = $text }
}

# 結果が届いた頼みを一度だけ返す（Windows の通知に使う）
function Get-ReviveNotices([object[]]$snaps, [datetime]$now) {
    foreach ($req in @($script:reviveSent)) {
        if ($req.shown) { continue }
        $st = Get-ReviveStatus ([pscustomobject]@{ session_id = $req.session_id; pc = $req.target }) $snaps $now
        if (-not $st -or $st.req.id -ne $req.id) { $req.shown = $true; continue }
        if ($st.code -in 'requested', 'working') { continue }
        $req.shown = $true
        $st
    }
}

# ---------- タスク一覧（claude space\00_タスク一覧.json） ----------
# どのアプリから頼まれた Claude も、自分の作業をこのファイルに書く（共通の CLAUDE.md の「タスク一覧への記録ルール」）。
# 常駐アプリは読むだけ。書きかけを読んだとき・読めないときは、前に読めた中身のまま出し、次の回にまた読む
$script:TaskStaleHours = 2      # 作業中のまま、これだけ更新が無ければ「止まっているかも」
$script:TaskShowDays = 3        # 完了・中断は、ふだんはこの日数のぶんだけ出す
$script:TaskOrder = @{ waiting = 0; running = 1; stopped = 2; done = 3 }
$script:TaskLabel = @{ waiting = '確認待ち'; running = '作業中'; stopped = '中断'; done = '完了' }
$script:taskCache = @{ stamp = ''; tasks = $null; error = ''; readAt = [datetime]::MinValue }

# ファイルの場所。config.json の taskListFile があればそれ。無ければ Dropbox の info.json の場所の下の
# claude space（PC によって info.json の場所の深さが違うので、1 つ下のフォルダの claude space も探す）
function Get-TaskListFile([string]$baseDir) {
    $cfgPath = Join-Path $baseDir '.claude-taskboard\config.json'
    if (Test-Path -LiteralPath $cfgPath) {
        try {
            $cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
            if ($cfg.PSObject.Properties['taskListFile'] -and $cfg.taskListFile) { return [string]$cfg.taskListFile }
        } catch { }
    }
    foreach ($root in @($env:LOCALAPPDATA, $env:APPDATA)) {
        if (-not $root) { continue }
        $info = Join-Path $root 'Dropbox\info.json'
        if (-not (Test-Path -LiteralPath $info)) { continue }
        try {
            $d = [System.IO.File]::ReadAllText($info, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
            foreach ($acct in @($d.business, $d.personal)) {
                if (-not ($acct -and $acct.path)) { continue }
                $p = [string]$acct.path
                $dirs = @(Join-Path $p 'claude space')
                try { $dirs += @(Get-ChildItem -LiteralPath $p -Directory -ErrorAction Stop | ForEach-Object { Join-Path $_.FullName 'claude space' }) } catch { }
                foreach ($dir in $dirs) {
                    if (Test-Path -LiteralPath $dir -PathType Container) { return (Join-Path $dir '00_タスク一覧.json') }
                }
            }
        } catch { }
    }
    return ''
}

function ConvertTo-TaskTime($v) {
    if (-not $v) { return $null }
    try { return ([System.DateTimeOffset]::Parse([string]$v, [System.Globalization.CultureInfo]::InvariantCulture)).LocalDateTime } catch { return $null }
}

# 読み込み。ファイルの時刻と大きさが前と同じなら読み直さない。
# 読めないとき（書き換えの途中・壊れた中身・見つからない）は、前に読めた中身を返し、error に理由を入れる
function Read-TaskList([string]$file, [datetime]$now) {
    $c = $script:taskCache
    if (-not $file) { $c.error = 'タスク一覧のファイルの場所が分かりません'; return @($c.tasks | Where-Object { $_ }) }
    $fi = $null
    try { $fi = New-Object System.IO.FileInfo($file); if (-not $fi.Exists) { $fi = $null } } catch { $fi = $null }
    if (-not $fi) { $c.error = 'タスク一覧のファイルが見つかりません'; $c.stamp = ''; return @($c.tasks | Where-Object { $_ }) }
    $stamp = '{0}|{1}' -f $fi.LastWriteTimeUtc.Ticks, $fi.Length
    if ($stamp -eq $c.stamp -and $null -ne $c.tasks) { return @($c.tasks) }
    try {
        $fs = New-Object System.IO.FileStream($file, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        try {
            $sr = New-Object System.IO.StreamReader($fs, (New-Object System.Text.UTF8Encoding($false)), $true)
            $text = $sr.ReadToEnd()
        } finally { $fs.Dispose() }
        $d = $text | ConvertFrom-Json -ErrorAction Stop
        # tasks が配列でないもの（null・{}）は、壊れた中身として扱う（空の一覧として受け取ると、直ったときに全部を知らせてしまう）
        if (-not $d -or -not $d.PSObject.Properties['tasks'] -or $d.tasks -isnot [array]) { throw 'tasks が配列ではありません' }
        $list = foreach ($t in @($d.tasks)) {
            if (-not $t -or -not $t.PSObject.Properties['id'] -or -not [string]$t.id) { continue }
            $get = { param($n) if ($t.PSObject.Properties[$n]) { [string]$t.$n } else { '' } }
            [pscustomobject]@{
                id = [string]$t.id; title = (& $get 'title'); project = (& $get 'project'); app = (& $get 'app')
                status = (& $get 'status'); summary = (& $get 'summary'); next = (& $get 'next')
                created = (ConvertTo-TaskTime (& $get 'created_at')); updated = (ConvertTo-TaskTime (& $get 'updated_at'))
            }
        }
        $c.tasks = @($list | Where-Object { $_ })
        $c.stamp = $stamp
        $c.error = ''
        $c.readAt = $now
    } catch {
        # stamp は変えない（次の回にまた読む）
        $c.error = 'タスク一覧を読めませんでした（書き換えの途中かもしれません）'
    }
    return @($c.tasks | Where-Object { $_ })
}

function Test-TaskStale($t, [datetime]$now) {
    return ($t.status -eq 'running' -and $t.updated -and $t.updated -le $now.AddHours(-$script:TaskStaleHours))
}

# 出す行を選んで並べる。$project・$app は '' ならすべて。$showOld が無ければ、完了・中断は直近 3 日だけ。
# 並びは 確認待ち→作業中→中断→完了（知らない状態は最後）、同じ状態の中は更新の新しい順。
# $key が 'project' ならプロジェクト名の順（中の数字は数の大きさで比べる。名前の無い行は最後）を先にする
function Get-TaskView([object[]]$tasks, [datetime]$now, [string]$project, [string]$app, [bool]$showOld, [string]$key = 'state') {
    $from = $now.AddDays(-$script:TaskShowDays)
    $rows = @($tasks | Where-Object {
        $_ -and
        (-not $project -or $_.project -eq $project) -and
        (-not $app -or $_.app -eq $app) -and
        ($showOld -or $_.status -notin 'done', 'stopped' -or ($_.updated -and $_.updated -ge $from))
    })
    $sorts = @()
    if ($key -eq 'project') {
        $sorts += @{ Expression = { -not [string]$_.project } }
        $sorts += @{ Expression = { [regex]::Replace([string]$_.project, '\d+', { param($m) $m.Value.PadLeft(12, '0') }) } }
    }
    $sorts += @{ Expression = { $o = $script:TaskOrder[[string]$_.status]; if ($null -eq $o) { 9 } else { $o } } }
    $sorts += @{ Expression = { if ($_.updated) { $_.updated } else { [datetime]::MinValue } }; Descending = $true }
    return @($rows | Sort-Object $sorts)
}

# 前に読んだときと比べて、確認待ち・完了に変わったタスクを返す。$prev（id → 状態）は中で入れ替える。
# 最初の読み込みでは知らせない。初めて見るタスクは、確認待ち・完了で、更新が 10 分以内のものだけ知らせる
# （書いてすぐ状態が変わった分。ほかの PC の古いタスクが同期で届いたときに、まとめて知らせないため）
function Get-TaskNotifications([object[]]$tasks, [hashtable]$prev, [bool]$first, [datetime]$now) {
    $out = @(foreach ($t in @($tasks | Where-Object { $_ })) {
        if ($first -or $t.status -notin 'waiting', 'done') { continue }
        if ($prev.ContainsKey($t.id)) { if ($prev[$t.id] -ne $t.status) { $t } }
        elseif ($t.updated -and $t.updated -ge $now.AddMinutes(-10)) { $t }
    })
    $prev.Clear()
    foreach ($t in @($tasks | Where-Object { $_ })) { $prev[$t.id] = $t.status }
    return $out
}

function Format-TaskTime($t, [datetime]$now) {
    if (-not $t.updated) { return '' }
    if ($t.updated.Date -eq $now.Date) { return $t.updated.ToString('HH:mm') }
    return $t.updated.ToString('M/d HH:mm')
}

function Get-TaskLabel($t, [datetime]$now) {
    $l = $script:TaskLabel[[string]$t.status]
    if (-not $l) { $l = if ($t.status) { [string]$t.status } else { '不明' } }
    if (Test-TaskStale $t $now) { $l += '・止まっているかも' }
    return $l
}

function Get-TaskStatusText([string]$file, [object[]]$tasks) {
    $c = $script:taskCache
    if ($c.error) { return $c.error + $(if ($file) { '：' + $file } else { '' }) }
    $s = 'タスク一覧：{0} 件' -f @($tasks).Count
    if ($c.readAt -ne [datetime]::MinValue) { $s += '（' + $c.readAt.ToString('HH:mm:ss') + ' に読み込み）' }
    return $s
}
