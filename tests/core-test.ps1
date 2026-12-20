# TaskBoardCore.ps1 とフックの自動の試験。Windows PowerShell 5.1 で動かす。
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\core-test.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\core-test.ps1 -TempRoot <一時フォルダ>
#
# 2台の PC は、関数に渡す PC 名（PC-A / PC-B）と一時の共有フォルダで見立てる。
# 本物の ~\.claude-taskboard と Dropbox の共有フォルダには書かない（項目 12 は info.json を読むだけ）。
# 一時データは Dropbox の外に置く（-TempRoot を省くと %TEMP%）。全部通ったら消す。NG のときは調べられるよう残す。

# -AppDir：試験する一式の場所（省くと ClaudeTaskBoard）。直す案を写しで試すときに使う。
param([string]$TempRoot = '', [string]$AppDir = '')

$here = $PSScriptRoot
$appDir = if ($AppDir) { $AppDir } else { Join-Path (Split-Path -Parent $here) 'ClaudeTaskBoard' }
. (Join-Path $appDir 'TaskBoardCore.ps1')

$savedOutEnc = $null
try { $savedOutEnc = [Console]::OutputEncoding; [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }

if (-not $TempRoot) { $TempRoot = [System.IO.Path]::GetTempPath() }
if ($TempRoot -match 'Dropbox') { Write-Host "一時フォルダが Dropbox の中です: $TempRoot"; exit 2 }
$script:work = Join-Path $TempRoot ('taskboard-core-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $script:work -Force | Out-Null
$script:utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:passed = 0
$script:failed = 0
$script:dirNo = 0

function Check([string]$id, [string]$label, [bool]$ok, [string]$detail = '') {
    if ($ok) { $script:passed++; Write-Host "PASS [$id] $label" }
    else { $script:failed++; Write-Host "FAIL [$id] $label  <<< $detail" }
}

function Section([string]$no, [string]$title, [scriptblock]$body) {
    Write-Host ''
    Write-Host "=== $no. $title"
    Reset-Core
    try { & $body }
    catch {
        $script:failed++
        Write-Host ("FAIL [$no] 例外で中断  <<< " + $_.Exception.Message + ' @ ' + $_.InvocationInfo.PositionMessage)
    }
}

function Reset-Core {
    $script:pub = @{ init = $false; sig = ''; last = [datetime]::MinValue; error = '' }
    $script:remoteCache = @{}
    $script:hidden = @{}
    $script:hiddenFile = ''
    $script:confirmed = @{}
    $script:confirmedFile = ''
    $script:staleState = @{}
    $script:bridgeCache = @{}
    # 本物の %TEMP%\claude を見ない（裏のコマンドの出力の置き場）
    $script:ClaudeTempRoot = Join-Path $script:work 'no-claude-temp'
    $script:BackgroundIdleMinutes = 30
    # 試験ではファイルを書き換えてすぐ結果を見るので、数え直しの間を空けない（Section 44 で間を確かめる）
    $script:BackgroundCheckSec = 0
    $script:bgIdleCache = @{}
    $script:rcNext = [datetime]::MinValue
    $script:rcCache = @{}
}

function Reset-Publisher { $script:pub = @{ init = $false; sig = ''; last = [datetime]::MinValue; error = '' } }

function New-TempDir([string]$name) {
    $script:dirNo++
    $d = Join-Path $script:work ('{0:00}-{1}' -f $script:dirNo, $name)
    New-Item -ItemType Directory -Path $d -Force | Out-Null
    return $d
}

function Write-Utf8([string]$path, [string]$text) { [System.IO.File]::WriteAllText($path, $text, $script:utf8NoBom) }
function Read-Utf8([string]$path) { return [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) }
function Read-Json([string]$path) { return (Read-Utf8 $path | ConvertFrom-Json) }

function Write-StateFile([string]$dir, [hashtable]$h) {
    $base = [ordered]@{
        session_id = 'x'; kind = 'code'; cwd = 'C:\work\現場'; project = '現場'; status = 'running'
        prompt = ''; result = ''; message = ''; started = (Get-Date).ToString('o'); updated = (Get-Date).ToString('o')
        finished = ''; notified = ''; transcript = ''
    }
    foreach ($k in $h.Keys) { $base[$k] = $h[$k] }
    Write-Utf8 (Join-Path $dir ($base.session_id + '.json')) (([pscustomobject]$base) | ConvertTo-Json -Depth 5)
}

function Make-Session([string]$id, [string]$eff, [string]$updated = 'u1', [hashtable]$extra = @{}) {
    $h = [ordered]@{
        session_id = $id; kind = 'code'; cwd = 'C:\work'; project = '案件'; eff = $eff; prompt = "指示 $id"; result = ''
        message = ''; started = ''; updated = $updated; finished = ''; notified = ''; pc = 'PC-A'; remote = $false; file = ''
    }
    foreach ($k in $extra.Keys) { $h[$k] = $extra[$k] }
    return [pscustomobject]$h
}

function Write-Snap([string]$share, [string]$fileName, [datetime]$publishedAt, [int]$hb, [object[]]$sessions) {
    $list = New-Object System.Collections.ArrayList
    foreach ($s in $sessions) { [void]$list.Add($s) }
    $json = [pscustomobject][ordered]@{
        version = 1; pc = 'x'; publishedAt = $publishedAt.ToString('o'); nextHeartbeatSec = $hb; sessions = $list
    } | ConvertTo-Json -Depth 5
    Write-Utf8 (Join-Path $share $fileName) $json
}

function Get-TmpLeft([string]$share) { return @(Get-ChildItem -LiteralPath $share -Filter '~snapshot-*' -Force -ErrorAction SilentlyContinue) }
function Get-PublishedStamp([string]$path) { return [string](Read-Json $path).publishedAt }

# ---------------------------------------------------------------------------
Section 1 '書き出し（中身）' {
    $state = New-TempDir 'state-a'; $share = New-TempDir 'share'
    $now = Get-Date
    $jpPrompt = '日本語の指示：請求書を確かめて、髙木さんに渡す表を作る（①②③）'
    $jpResult = '完了しました。表は「請求書 11月分」に置きました。'
    Write-StateFile $state @{ session_id = 'run1'; prompt = $jpPrompt; result = $jpResult; transcript = 'C:\fake\transcript.jsonl'; project = '現場の案件' }
    Write-StateFile $state @{ session_id = 'long1'; prompt = ('あ' * 2500) }
    Write-StateFile $state @{ session_id = 'chat1'; kind = 'chat'; status = 'chat'; prompt = 'チャットの手動タスク' }

    $items = @(Read-LocalStates $state 'PC-A')
    Publish-Snapshot $share 'PC-A' $items $now
    $path = Join-Path $share 'snapshot-PC-A.json'
    Check '1-a' 'snapshot-PC-A.json ができる' (Test-Path -LiteralPath $path)

    $bytes = [System.IO.File]::ReadAllBytes($path)
    Check '1-b' 'UTF-8 で BOM なし' (-not ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)) ('先頭 ' + $bytes[0])

    $j = Read-Json $path
    $sess = @($j.sessions)
    Check '1-c' 'チャットの手動タスクを含まない（2件）' ($sess.Count -eq 2 -and -not ($sess | Where-Object { $_.kind -eq 'chat' })) ("件数 " + $sess.Count)
    Check '1-d' '全部の行に eff がある' (@($sess | Where-Object { $_.eff -eq 'running' }).Count -eq 2)
    Check '1-e' 'transcript の欄が無い' (@($sess | Where-Object { $_.PSObject.Properties['transcript'] }).Count -eq 0)
    Check '1-f' 'ファイルの中に transcript の場所の文字が無い' (-not ((Read-Utf8 $path) -match 'transcript'))
    $long = @($sess | Where-Object { $_.session_id -eq 'long1' })[0]
    Check '1-g' '2000字を超える指示は切り詰め（2000字＋" …"）' ($long.prompt.Length -eq 2002 -and $long.prompt.EndsWith(' …')) ("長さ " + $long.prompt.Length)
    Check '1-h' 'pc・publishedAt・nextHeartbeatSec' ($j.pc -eq 'PC-A' -and [string]$j.publishedAt -eq $now.ToString('o') -and $j.nextHeartbeatSec -eq 60) ("pc=$($j.pc) hb=$($j.nextHeartbeatSec)")

    Reset-Core
    $snaps = @(Read-RemoteSnapshots $share 'PC-B' $now)
    Check '1-i' 'B から A が読める' ($snaps.Count -eq 1 -and $snaps[0].pc -eq 'PC-A') ("件数 " + $snaps.Count)
    $r = @($snaps[0].sessions | Where-Object { $_.session_id -eq 'run1' })[0]
    Check '1-j' 'B が読んでも日本語が化けない（指示・結果・プロジェクト）' ($r.prompt -ceq $jpPrompt -and $r.result -ceq $jpResult -and $r.project -ceq '現場の案件') ("prompt=" + $r.prompt)
}

Section 2 '一時ファイルと入れ替え' {
    $share = New-TempDir 'share'
    $t0 = Get-Date
    $path = Join-Path $share 'snapshot-PC-A.json'
    Publish-Snapshot $share 'PC-A' @(Make-Session 's1' 'running') $t0
    Check '2-a' '1回目：一時ファイルが残らない' ((Get-TmpLeft $share).Count -eq 0) ((Get-TmpLeft $share).Name -join ',')
    Check '2-b' '1回目：エラーなし' (-not $script:pub.error) $script:pub.error

    Publish-Snapshot $share 'PC-A' @(Make-Session 's1' 'done' 'u2') $t0.AddSeconds(1)
    Check '2-c' '2回目：エラーなし' (-not $script:pub.error) $script:pub.error
    Check '2-d' '2回目：一時ファイルが残らない' ((Get-TmpLeft $share).Count -eq 0) ((Get-TmpLeft $share).Name -join ',')
    $j = Read-Json $path
    Check '2-e' '2回目：既にあるファイルが新しい中身に入れ替わる' (@($j.sessions)[0].eff -eq 'done' -and [string]$j.publishedAt -eq $t0.AddSeconds(1).ToString('o')) ("eff=" + @($j.sessions)[0].eff)
    Check '2-f' '共有フォルダのファイルは1つだけ（予備のファイルを作らない）' (@(Get-ChildItem -LiteralPath $share -Force).Count -eq 1) ((Get-ChildItem -LiteralPath $share -Force).Name -join ',')
}

Section 3 '書き出しの頻度' {
    $share = New-TempDir 'share'
    $path = Join-Path $share 'snapshot-PC-A.json'
    $t0 = Get-Date
    $run = @(Make-Session 's1' 'running' 'u1')
    Publish-Snapshot $share 'PC-A' $run $t0
    Check '3-a' '実行中：最初は書く（nextHeartbeatSec=60）' ((Read-Json $path).nextHeartbeatSec -eq 60)
    Publish-Snapshot $share 'PC-A' $run $t0.AddSeconds(30)
    Check '3-b' '変化なし30秒：書かない' ((Get-PublishedStamp $path) -eq $t0.ToString('o'))
    Publish-Snapshot $share 'PC-A' $run $t0.AddSeconds(59)
    Check '3-c' '実行中59秒：書かない' ((Get-PublishedStamp $path) -eq $t0.ToString('o'))
    Publish-Snapshot $share 'PC-A' $run $t0.AddSeconds(60)
    Check '3-d' '実行中60秒：書く' ((Get-PublishedStamp $path) -eq $t0.AddSeconds(60).ToString('o')) (Get-PublishedStamp $path)

    $t1 = $t0.AddSeconds(61)
    Publish-Snapshot $share 'PC-A' @(Make-Session 's1' 'done' 'u1') $t1
    $j = Read-Json $path
    Check '3-e' 'eff が変わったらすぐ書く（nextHeartbeatSec=300）' ((Get-PublishedStamp $path) -eq $t1.ToString('o') -and $j.nextHeartbeatSec -eq 300) ("hb=" + $j.nextHeartbeatSec)
    $t2 = $t1.AddSeconds(1)
    $idle = @(Make-Session 's1' 'done' 'u2')
    Publish-Snapshot $share 'PC-A' $idle $t2
    Check '3-f' 'updated が変わったらすぐ書く' ((Get-PublishedStamp $path) -eq $t2.ToString('o'))
    Publish-Snapshot $share 'PC-A' $idle $t2.AddSeconds(60)
    Check '3-g' '動いていないとき60秒：書かない' ((Get-PublishedStamp $path) -eq $t2.ToString('o'))
    Publish-Snapshot $share 'PC-A' $idle $t2.AddSeconds(299)
    Check '3-h' '動いていないとき299秒：書かない' ((Get-PublishedStamp $path) -eq $t2.ToString('o'))
    Publish-Snapshot $share 'PC-A' $idle $t2.AddSeconds(300)
    Check '3-i' '動いていないとき300秒：書く' ((Get-PublishedStamp $path) -eq $t2.AddSeconds(300).ToString('o'))

    # セッションが無くなる → 空を1回だけ書く。そのあとは書かない
    $t3 = $t2.AddSeconds(301)
    Publish-Snapshot $share 'PC-A' @() $t3
    $j = Read-Json $path
    Check '3-j' 'セッションが消えたら空の内容を1回書く' ((Get-PublishedStamp $path) -eq $t3.ToString('o') -and @($j.sessions).Count -eq 0) ("件数 " + @($j.sessions).Count)
    Publish-Snapshot $share 'PC-A' @() $t3.AddSeconds(300)
    Publish-Snapshot $share 'PC-A' @() $t3.AddSeconds(5000)
    Check '3-k' '空を書いたあとは定期の書き出しをしない' ((Get-PublishedStamp $path) -eq $t3.ToString('o')) (Get-PublishedStamp $path)

    # 何も無く、ファイルも無い
    Reset-Publisher
    $empty = New-TempDir 'share-empty'
    Publish-Snapshot $empty 'PC-A' @() $t0
    Publish-Snapshot $empty 'PC-A' @() $t0.AddSeconds(5000)
    Check '3-l' 'セッションもファイルも無ければ何も書かない' (@(Get-ChildItem -LiteralPath $empty -Force).Count -eq 0)
}

Section 4 '書き出しの失敗（相手先がつかまれている）' {
    $share = New-TempDir 'share'
    $path = Join-Path $share 'snapshot-PC-A.json'
    $t0 = Get-Date
    Publish-Snapshot $share 'PC-A' @(Make-Session 's1' 'running' 'u1') $t0

    # 内容の変化を書こうとして失敗 → 放したら次の周回で通る
    $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    $escaped = $false
    try {
        try { Publish-Snapshot $share 'PC-A' @(Make-Session 's1' 'done' 'u2') $t0.AddSeconds(1) } catch { $escaped = $true }
    } finally { $fs.Close() }
    Check '4-a' '例外が外に出ない' (-not $escaped)
    Check '4-b' 'pub.error に入る' ([bool]$script:pub.error) '空のまま'
    Check '4-c' '中身は前のまま' (@((Read-Json $path).sessions)[0].eff -eq 'running')
    Publish-Snapshot $share 'PC-A' @(Make-Session 's1' 'done' 'u2') $t0.AddSeconds(2)
    Check '4-d' '放した次の周回で書ける（定期の時間を待たない）' (@((Read-Json $path).sessions)[0].eff -eq 'done' -and (Get-PublishedStamp $path) -eq $t0.AddSeconds(2).ToString('o')) (Get-PublishedStamp $path)
    Check '4-e' 'pub.error が消える' (-not $script:pub.error) $script:pub.error
    Check '4-f' '一時ファイルが残らない' ((Get-TmpLeft $share).Count -eq 0) ((Get-TmpLeft $share).Name -join ',')

    # 定期の書き出しで失敗 → 放したら次の周回で通る
    Reset-Publisher
    $share2 = New-TempDir 'share2'
    $path2 = Join-Path $share2 'snapshot-PC-A.json'
    $run = @(Make-Session 's2' 'running' 'u1')
    Publish-Snapshot $share2 'PC-A' $run $t0
    $fs = [System.IO.File]::Open($path2, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try { Publish-Snapshot $share2 'PC-A' $run $t0.AddSeconds(60) } finally { $fs.Close() }
    Check '4-g' '定期の書き出しの失敗も pub.error に入る' ([bool]$script:pub.error) '空のまま'
    Publish-Snapshot $share2 'PC-A' $run $t0.AddSeconds(61)
    Check '4-h' '定期の書き出しも次の周回で書ける' ((Get-PublishedStamp $path2) -eq $t0.AddSeconds(61).ToString('o') -and -not $script:pub.error) (Get-PublishedStamp $path2)
}

Section 5 'ほかの PC のファイルを読む' {
    $share = New-TempDir 'share'
    $now = Get-Date
    $sess = @(Make-Session 's1' 'running' 'u1' @{ prompt = '読める指示' })
    Write-Snap $share 'snapshot-PC-A.json' $now 60 $sess
    Write-Snap $share 'snapshot-PC-B.json' $now 60 @(Make-Session 'own' 'running')
    Write-Snap $share "snapshot-PC-A (PC-B's conflicted copy 2026-11-05).json" $now 60 @(Make-Session 'c1' 'running')
    Write-Snap $share 'snapshot-PC-A（競合コピー）.json' $now 60 @(Make-Session 'c2' 'running')
    $snaps = @(Read-RemoteSnapshots $share 'PC-B' $now)
    $names = (@($snaps | ForEach-Object { $_.pc }) -join ',')
    Check '5-a' 'A だけ読む（自分・競合コピーの名前は読まない）' ($names -eq 'PC-A') "読んだもの: $names"
    Check '5-b' '自分の名前は大文字小文字を問わず飛ばす' (@(Read-RemoteSnapshots $share 'pc-b' $now | Where-Object { $_.pc -ieq 'PC-B' }).Count -eq 0)

    Write-Snap $share 'snapshot-OLD.json' $now.AddDays(-8) 60 @(Make-Session 'o1' 'done')
    Write-Snap $share 'snapshot-WEEK.json' $now.AddDays(-6) 60 @(Make-Session 'w1' 'done')
    $names = (@(Read-RemoteSnapshots $share 'PC-B' $now | ForEach-Object { $_.pc } | Sort-Object) -join ',')
    Check '5-c' '7日より古いものは飛ばす（8日は飛ばす、6日は読む）' ($names -eq 'PC-A,WEEK') "読んだもの: $names"

    # 壊れた中身：前に読めていれば前の中身
    $pathA = Join-Path $share 'snapshot-PC-A.json'
    Write-Utf8 $pathA '{ "version": 1, "sessions": [ 壊れた'
    [System.IO.File]::SetLastWriteTimeUtc($pathA, (Get-Date).ToUniversalTime().AddSeconds(5))
    $threw = $false
    try { $snaps = @(Read-RemoteSnapshots $share 'PC-B' $now | Where-Object { $_.pc -eq 'PC-A' }) } catch { $threw = $true }
    Check '5-d' '壊れた JSON：前に読めた中身を使う' (-not $threw -and $snaps.Count -eq 1 -and @($snaps[0].sessions)[0].prompt -ceq '読める指示') ("例外=$threw 件数=" + $snaps.Count)

    # 同期の途中で空のファイルになったとき
    Write-Utf8 $pathA ''
    [System.IO.File]::SetLastWriteTimeUtc($pathA, (Get-Date).ToUniversalTime().AddSeconds(10))
    $threw = $false
    try { $snaps = @(Read-RemoteSnapshots $share 'PC-B' $now | Where-Object { $_.pc -eq 'PC-A' }) } catch { $threw = $true }
    Check '5-e' '空のファイル：前に読めた中身を使う' (-not $threw -and $snaps.Count -eq 1) ("例外=$threw 件数=" + $snaps.Count)
    # 空を読んだあとも、前の中身が残っている
    Write-Utf8 $pathA '{ 壊れた'
    [System.IO.File]::SetLastWriteTimeUtc($pathA, (Get-Date).ToUniversalTime().AddSeconds(15))
    $snaps = @(Read-RemoteSnapshots $share 'PC-B' $now | Where-Object { $_.pc -eq 'PC-A' })
    Check '5-f' '空や壊れたものが続いても前の中身が残る' ($snaps.Count -eq 1) ("件数=" + $snaps.Count)

    # 壊れた中身：前に読めていなければ飛ばす
    Write-Utf8 (Join-Path $share 'snapshot-BAD.json') '壊れたファイル {'
    $threw = $false
    try { $snaps = @(Read-RemoteSnapshots $share 'PC-B' $now) } catch { $threw = $true }
    Check '5-g' '壊れた JSON で前の中身なし：例外なしで飛ばす' (-not $threw -and -not ($snaps | Where-Object { $_.pc -eq 'BAD' })) "例外=$threw"
}

Section 6 '連絡なしの判定' {
    $share = New-TempDir 'share'
    $t0 = Get-Date
    $sess = @(
        (Make-Session 'run' 'running' 'u1' @{ prompt = '実行中の指示' }),
        (Make-Session 'perm' 'permission' 'u1'),
        (Make-Session 'fin' 'done' 'u1')
    )
    Write-Snap $share 'snapshot-PC-A.json' $t0 60 $sess

    $s = @(Read-RemoteSnapshots $share 'PC-B' $t0.AddSeconds(239))[0]
    Check '6-a' '実行中あり：239秒は連絡なしでない' (-not $s.stale -and $s.active) ("stale=$($s.stale)")
    $s = @(Read-RemoteSnapshots $share 'PC-B' $t0.AddSeconds(240))[0]
    Check '6-b' '実行中あり：ちょうど240秒は連絡なしでない' (-not $s.stale) ("stale=$($s.stale)")
    $s = @(Read-RemoteSnapshots $share 'PC-B' $t0.AddSeconds(241))[0]
    Check '6-c' '実行中あり：241秒で連絡なし' ([bool]$s.stale) ("stale=$($s.stale)")

    $items = @(Get-RemoteItems @($s))
    $byId = @{}; foreach ($i in $items) { $byId[$i.session_id] = $i }
    Check '6-d' '実行中の行は eff=stale' ($byId['run'].eff -eq 'stale') $byId['run'].eff
    Check '6-e' '許可待ちの行も eff=stale' ($byId['perm'].eff -eq 'stale') $byId['perm'].eff
    Check '6-f' '完了の行は done のまま' ($byId['fin'].eff -eq 'done') $byId['fin'].eff
    Check '6-g' 'lastContact・pc・remote が付く' ($byId['run'].lastContact -eq $s.publishedAt -and $byId['run'].pc -eq 'PC-A' -and $byId['run'].remote -eq $true) ("lastContact=" + $byId['run'].lastContact)

    # 同じファイル（キャッシュ）のまま、時刻だけ戻して読む：stale に書き換わっていないこと
    $s2 = @(Read-RemoteSnapshots $share 'PC-B' $t0.AddSeconds(10))[0]
    $items2 = @(Get-RemoteItems @($s2))
    $run2 = @($items2 | Where-Object { $_.session_id -eq 'run' })[0]
    Check '6-h' 'キャッシュの中身が書き換わっていない（eff=running に戻る）' ($run2.eff -eq 'running') $run2.eff

    # 連絡なしのあと、新しいファイルが届く
    $t1 = $t0.AddSeconds(300)
    $null = @(Get-RemoteItems @(Read-RemoteSnapshots $share 'PC-B' $t1))
    Write-Snap $share 'snapshot-PC-A.json' $t1 60 $sess
    [System.IO.File]::SetLastWriteTimeUtc((Join-Path $share 'snapshot-PC-A.json'), (Get-Date).ToUniversalTime().AddSeconds(30))
    $s3 = @(Read-RemoteSnapshots $share 'PC-B' $t1.AddSeconds(1))[0]
    $run3 = @(@(Get-RemoteItems @($s3)) | Where-Object { $_.session_id -eq 'run' })[0]
    Check '6-i' '新しいファイルが届くと実行中に戻る' (-not $s3.stale -and $run3.eff -eq 'running') ("stale=$($s3.stale) eff=$($run3.eff)")

    # 動いていないとき：300*2+120=720秒
    $share2 = New-TempDir 'share2'
    Reset-Core
    Write-Snap $share2 'snapshot-PC-A.json' $t0 300 @(Make-Session 'fin' 'done' 'u1')
    $s = @(Read-RemoteSnapshots $share2 'PC-B' $t0.AddSeconds(719))[0]
    Check '6-j' '動いていない：719秒は連絡なしでない' (-not $s.stale -and -not $s.active) ("stale=$($s.stale)")
    $s = @(Read-RemoteSnapshots $share2 'PC-B' $t0.AddSeconds(721))[0]
    Check '6-k' '動いていない：721秒で連絡なし' ([bool]$s.stale) ("stale=$($s.stale)")
}

Section 7 '許可待ち→実行中の判定' {
    $state = New-TempDir 'state'; $share = New-TempDir 'share'; $logs = New-TempDir 'logs'
    $now = Get-Date
    $notified = $now.AddMinutes(-10)

    $tNew = Join-Path $logs 'new.jsonl'; Write-Utf8 $tNew '{}'
    Write-StateFile $state @{ session_id = 'p-new'; status = 'permission'; notified = $notified.ToString('o'); transcript = $tNew; message = '許可してください' }
    $tOld = Join-Path $logs 'old.jsonl'; Write-Utf8 $tOld '{}'
    [System.IO.File]::SetLastWriteTime($tOld, $notified.AddMinutes(-1))
    Write-StateFile $state @{ session_id = 'p-old'; status = 'permission'; notified = $notified.ToString('o'); transcript = $tOld }
    $tNear = Join-Path $logs 'near.jsonl'; Write-Utf8 $tNear '{}'
    [System.IO.File]::SetLastWriteTime($tNear, $notified.AddSeconds(2))
    Write-StateFile $state @{ session_id = 'p-near'; status = 'permission'; notified = $notified.ToString('o'); transcript = $tNear }
    Write-StateFile $state @{ session_id = 'p-none'; status = 'permission'; notified = $notified.ToString('o'); transcript = (Join-Path $logs 'none.jsonl') }

    $items = @(Read-LocalStates $state 'PC-A')
    $byId = @{}; foreach ($i in $items) { $byId[$i.session_id] = $i }
    Check '7-a' '会話ログが新しい → eff=running' ($byId['p-new'].eff -eq 'running') $byId['p-new'].eff
    Check '7-b' '会話ログが古い → eff=permission（比較対象）' ($byId['p-old'].eff -eq 'permission') $byId['p-old'].eff
    Check '7-c' '会話ログが通知の2秒後 → eff=permission（3秒の余裕）' ($byId['p-near'].eff -eq 'permission') $byId['p-near'].eff
    Check '7-d' '会話ログが無い → eff=permission（例外なし）' ($byId['p-none'].eff -eq 'permission') $byId['p-none'].eff

    Publish-Snapshot $share 'PC-A' $items $now
    $pubNew = @((Read-Json (Join-Path $share 'snapshot-PC-A.json')).sessions | Where-Object { $_.session_id -eq 'p-new' })[0]
    Check '7-e' '書き出した eff も running' ($pubNew.eff -eq 'running') $pubNew.eff

    Reset-Core
    $viewer = @(Get-RemoteItems @(Read-RemoteSnapshots $share 'PC-B' $now))
    $v = @($viewer | Where-Object { $_.session_id -eq 'p-new' })[0]
    Check '7-f' '読む側は会話ログなしで書かれた eff を使う' ($v.eff -eq 'running' -and -not $v.PSObject.Properties['transcript']) ("eff=" + $v.eff)
    $v2 = @($viewer | Where-Object { $_.session_id -eq 'p-old' })[0]
    Check '7-g' '読む側の許可待ちは許可待ちのまま' ($v2.eff -eq 'permission') $v2.eff
}

Section 8 '通知（Get-Notifications）' {
    $now = Get-Date
    $prev = @{}
    $a = @(Make-Session 'a' 'running')
    $n = @(Get-Notifications @((Make-Session 'a' 'done' 'u' @{ finished = $now.ToString('o') })) $prev $true $now)
    Check '8-a' '最初の読み取りでは何も知らせない（完了があっても）' ($n.Count -eq 0) ("件数 " + $n.Count)

    $prev = @{}
    $null = @(Get-Notifications $a $prev $true $now)
    $d1 = @(Make-Session 'a' 'done' 'u2' @{ finished = $now.ToString('o') })
    $n = @(Get-Notifications $d1 $prev $false $now)
    Check '8-b' '実行中→完了で1回知らせる' ($n.Count -eq 1 -and $n[0].kind -eq 'done' -and $n[0].item.session_id -eq 'a') ("件数 " + $n.Count)
    $n = @(Get-Notifications $d1 $prev $false $now)
    Check '8-c' '次の周回では知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)

    $d2 = @(Make-Session 'a' 'done' 'u3' @{ finished = $now.AddSeconds(30).ToString('o') })
    $n = @(Get-Notifications $d2 $prev $false $now)
    Check '8-d' '完了→完了で finished が違えば知らせる（同期で実行中を飛ばした）' ($n.Count -eq 1 -and $n[0].kind -eq 'done') ("件数 " + $n.Count)

    $prev = @{}
    $null = @(Get-Notifications @(Make-Session 'b' 'running') $prev $true $now)
    $p1 = @(Make-Session 'b' 'permission' 'u2' @{ notified = $now.ToString('o'); message = '許可してください' })
    $n = @(Get-Notifications $p1 $prev $false $now)
    Check '8-e' '実行中→許可待ちで知らせる' ($n.Count -eq 1 -and $n[0].kind -eq 'permission') ("件数 " + $n.Count)
    $n = @(Get-Notifications $p1 $prev $false $now)
    Check '8-f' '許可待ちのままなら次の周回では知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)
    $p2 = @(Make-Session 'b' 'permission' 'u3' @{ notified = $now.AddSeconds(30).ToString('o') })
    $n = @(Get-Notifications $p2 $prev $false $now)
    Check '8-g' '許可待ち→許可待ちで notified が違えば知らせる' ($n.Count -eq 1 -and $n[0].kind -eq 'permission') ("件数 " + $n.Count)

    $prev = @{}
    $null = @(Get-Notifications @() $prev $true $now)
    $n = @(Get-Notifications @(Make-Session 'new5' 'done' 'u' @{ finished = $now.AddMinutes(-5).ToString('o') }) $prev $false $now)
    Check '8-h' '初めて見るセッションで5分前の完了は知らせる' ($n.Count -eq 1 -and $n[0].kind -eq 'done') ("件数 " + $n.Count)
    $n = @(Get-Notifications @(Make-Session 'new30' 'done' 'u' @{ finished = $now.AddMinutes(-30).ToString('o') }) $prev $false $now)
    Check '8-i' '初めて見るセッションで30分前の完了は知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)
}

Section 9 '連絡なしの知らせ（Get-StaleAlerts）' {
    $share = New-TempDir 'share'
    $t0 = Get-Date
    Write-Snap $share 'snapshot-PC-A.json' $t0 60 @(Make-Session 'r' 'running')

    $fresh = @(Read-RemoteSnapshots $share 'PC-B' $t0.AddSeconds(10))
    $late = @(Read-RemoteSnapshots $share 'PC-B' $t0.AddSeconds(300))
    $n = @(Get-StaleAlerts $late $true)
    Check '9-a' '最初の読み取りでは知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)

    $script:staleState = @{}
    $n = @(Get-StaleAlerts $fresh $true)
    Check '9-b' '連絡があるときは知らせない' ($n.Count -eq 0)
    $n = @(Get-StaleAlerts $late $false)
    Check '9-c' '連絡なしになったら知らせる' ($n.Count -eq 1 -and $n[0].pc -eq 'PC-A') ("件数 " + $n.Count)
    $n = @(Get-StaleAlerts $late $false)
    Check '9-d' '2回目は知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)
    $n = @(Get-StaleAlerts $fresh $false)
    Check '9-e' '回復では知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)
    $n = @(Get-StaleAlerts $late $false)
    Check '9-f' '回復のあとまた連絡なしになれば、また知らせる' ($n.Count -eq 1) ("件数 " + $n.Count)

    Reset-Core
    $share2 = New-TempDir 'share2'
    Write-Snap $share2 'snapshot-PC-A.json' $t0 300 @(Make-Session 'f' 'done')
    $null = @(Get-StaleAlerts @(Read-RemoteSnapshots $share2 'PC-B' $t0.AddSeconds(10)) $false)
    $n = @(Get-StaleAlerts @(Read-RemoteSnapshots $share2 'PC-B' $t0.AddSeconds(800)) $false)
    Check '9-g' '実行中も許可待ちも無ければ知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)
}

Section 10 '一覧から消す' {
    $d = New-TempDir 'viewer'; $share = New-TempDir 'share'
    $now = Get-Date
    Write-Snap $share 'snapshot-PC-A.json' $now 60 @(Make-Session 'r1' 'done')
    $snapFile = Join-Path $share 'snapshot-PC-A.json'
    $beforeHash = (Get-FileHash -LiteralPath $snapFile).Hash
    $beforeTime = (Get-Item -LiteralPath $snapFile).LastWriteTimeUtc

    $hf = Join-Path $d 'hidden.json'
    Initialize-Hidden $hf $now
    $r = Make-Session 'r1' 'done' 'u1' @{ remote = $true; prompt = '消す指示' }
    Remove-Item-FromBoard $r $now
    Check '10-a' 'ほかの PC の行を消すと hidden.json に書く' ((Test-Path -LiteralPath $hf) -and (Read-Json $hf).r1)
    Check '10-b' '一時ファイルが残らない' (-not (Test-Path -LiteralPath ($hf + '.tmp')))
    $after = @(Get-ChildItem -LiteralPath $share -Force)
    Check '10-c' '共有フォルダは触らない' ($after.Count -eq 1 -and (Get-FileHash -LiteralPath $snapFile).Hash -eq $beforeHash -and (Get-Item -LiteralPath $snapFile).LastWriteTimeUtc -eq $beforeTime)
    Check '10-d' 'Merge-Items で出なくなる' (@(Merge-Items @() @($r)).Count -eq 0)
    $r2 = Make-Session 'r1' 'running' 'u2' @{ remote = $true }
    Check '10-e' 'updated が変われば、また出る' (@(Merge-Items @() @($r2)).Count -eq 1)

    Initialize-Hidden $hf $now
    Check '10-f' 'Initialize-Hidden で読み直しても消えたまま' (@(Merge-Items @() @($r)).Count -eq 0 -and @(Merge-Items @() @($r2)).Count -eq 1)

    $hf2 = Join-Path $d 'hidden2.json'
    $json = [pscustomobject]@{
        old1 = [pscustomobject]@{ updated = 'u1'; at = $now.AddDays(-31).ToString('o') }
        new1 = [pscustomobject]@{ updated = 'u1'; at = $now.AddDays(-29).ToString('o') }
    } | ConvertTo-Json -Depth 3
    Write-Utf8 $hf2 $json
    Initialize-Hidden $hf2 $now
    Check '10-g' '30日より古いものは捨てる（31日は捨てる、29日は残す）' (-not $script:hidden.ContainsKey('old1') -and $script:hidden.ContainsKey('new1')) (($script:hidden.Keys) -join ',')

    $state = New-TempDir 'state'
    Write-StateFile $state @{ session_id = 'loc1'; status = 'done'; prompt = 'この PC の指示' }
    $local = @(Read-LocalStates $state 'PC-B')[0]
    Remove-Item-FromBoard $local $now
    Check '10-h' 'この PC の行は状態ファイルを消す' (-not (Test-Path -LiteralPath (Join-Path $state 'loc1.json')))
    Check '10-i' 'この PC の行は hidden に入れない' (-not $script:hidden.ContainsKey('loc1'))
}

Section 11 '並び順' {
    $order = @('permission', 'running', 'background', 'chat', 'stale', 'done', 'stopped', 'idle', 'chatdone', 'confirmed', 'ended')
    $shuffled = @('ended', 'confirmed', 'running', 'chatdone', 'permission', 'idle', 'background', 'chat', 'stale', 'stopped', 'done')
    $items = @($shuffled | ForEach-Object { Make-Session ('s-' + $_) $_ })
    $got = @(Merge-Items $items @() | ForEach-Object { $_.eff })
    Check '11-a' '許可待ち→実行中→裏で作業中→チャット→連絡なし→完了→中断→待機→チャット完了→確認済み→終了' (($got -join ',') -eq ($order -join ',')) ($got -join ',')
    $got = @(Merge-Items @($items[0..3]) @($items[4..10]) | ForEach-Object { $_.eff })
    Check '11-b' 'この PC とほかの PC を混ぜても同じ順' (($got -join ',') -eq ($order -join ',')) ($got -join ',')
    $same = @((Make-Session 'o' 'done' '2026-11-05T10:00:00'), (Make-Session 'n' 'done' '2026-11-05T12:00:00'))
    $got = @(Merge-Items $same @() | ForEach-Object { $_.session_id })
    Check '11-c' '同じ状態なら updated の新しい順' (($got -join ',') -eq 'n,o') ($got -join ',')
    Check '11-d' '0件で止まらない' (@(Merge-Items @() @()).Count -eq 0)
    Check '11-e' '1件で止まらない' (@(Merge-Items @(Make-Session 'x' 'running') @()).Count -eq 1)
    Check '11-f' '1件（ほかの PC 側）で止まらない' (@(Merge-Items @() @(Make-Session 'x' 'running')).Count -eq 1)
}

Section 12 '共有フォルダを決める（Get-ShareDir）' {
    $b = New-TempDir 'base-cfg'
    New-Item -ItemType Directory -Path (Join-Path $b '.claude-taskboard') -Force | Out-Null
    $cfg = Join-Path $b '.claude-taskboard\config.json'
    $jpPath = 'E:\共有の場所\タスク ボード'
    Write-Utf8 $cfg (([pscustomobject]@{ shareDir = $jpPath }) | ConvertTo-Json)
    Check '12-a' 'config.json の shareDir（日本語の道筋）' ((Get-ShareDir $b) -ceq $jpPath) (Get-ShareDir $b)
    Write-Utf8 $cfg '{ "shareDir": "" }'
    $v = Get-ShareDir $b
    Check '12-b' 'shareDir が空なら空（共有しない）' ($v -ceq '') "値=[$v]"

    $none = New-TempDir 'base-none'
    $info = Join-Path $env:LOCALAPPDATA 'Dropbox\info.json'
    if (-not (Test-Path -LiteralPath $info)) { $info = Join-Path $env:APPDATA 'Dropbox\info.json' }
    if (Test-Path -LiteralPath $info) {
        $v = Get-ShareDir $none
        Check '12-c' 'config なし：info.json の Dropbox の下の claude-taskboard-share' ($v -like '*\claude-taskboard-share') "値=[$v]"
    } else { Write-Host 'SKIP [12-c] この PC に Dropbox の info.json が無い' }

    $savedLocal = $env:LOCALAPPDATA; $savedRoam = $env:APPDATA
    try {
        $env:LOCALAPPDATA = New-TempDir 'empty-local'
        $env:APPDATA = New-TempDir 'empty-roam'
        $v = Get-ShareDir $none
        Check '12-d' 'Dropbox が無い PC では空' ($v -ceq '') "値=[$v]"
    } finally { $env:LOCALAPPDATA = $savedLocal; $env:APPDATA = $savedRoam }
    Check '12-e' '環境変数を元に戻した' ($env:LOCALAPPDATA -ceq $savedLocal -and $env:APPDATA -ceq $savedRoam)

    # Claude のアプリも起動するか（Test-StartClaudeEnabled）
    Write-Utf8 $cfg '{ "shareDir": "", "startClaude": true }'
    Check '12-f' 'startClaude が true なら起動する' ((Test-StartClaudeEnabled $b) -eq $true)
    Write-Utf8 $cfg '{ "shareDir": "", "startClaude": "true" }'
    Check '12-g' 'startClaude が文字の "true" なら起動しない' ((Test-StartClaudeEnabled $b) -eq $false)
    Write-Utf8 $cfg '{ "shareDir": "" }'
    Check '12-h' 'startClaude が無ければ起動しない' ((Test-StartClaudeEnabled $b) -eq $false)
    Write-Utf8 $cfg '{ 壊れた'
    Check '12-i' 'config.json が壊れていても止まらず、起動しない' ((Test-StartClaudeEnabled $b) -eq $false)
    Check '12-j' 'config.json が無ければ起動しない' ((Test-StartClaudeEnabled $none) -eq $false)
}

Section 13 '共有の状況の文（Get-ShareStatusText）' {
    $t = Get-Date '2026-11-05T09:08:07'
    $v = Get-ShareStatusText '' @()
    Check '13-a' '共有フォルダなし' ($v -ceq '共有なし（このPCだけ表示）') $v
    $v = Get-ShareStatusText 'C:\share' @()
    Check '13-b' 'ファイルなし' ($v -ceq 'ほかのPCの情報なし') $v
    $fresh = [pscustomobject]@{ pc = 'MAIN-PC'; publishedAt = $t; stale = $false }
    $v = Get-ShareStatusText 'C:\share' @($fresh)
    Check '13-c' '新しいものが1つ' ($v -ceq 'MAIN-PC：09:08:07 更新') $v
    $old = [pscustomobject]@{ pc = 'OLD-PC'; publishedAt = $t; stale = $true }
    $v = Get-ShareStatusText 'C:\share' @($old)
    Check '13-d' '連絡なしが1つ' ($v -ceq 'OLD-PC：09:08:07 更新（連絡なし）') $v
    $v = Get-ShareStatusText 'C:\share' @($old, $fresh)
    Check '13-e' '2つは名前の順に「　／　」で並ぶ' ($v -ceq 'MAIN-PC：09:08:07 更新　／　OLD-PC：09:08:07 更新（連絡なし）') $v
    $script:pub.error = 'ファイルが使用中'
    $v = Get-ShareStatusText 'C:\share' @($fresh)
    Check '13-f' '書き出しのエラー' ($v -ceq 'MAIN-PC：09:08:07 更新　／　※共有フォルダに書けません：ファイルが使用中') $v
    $script:pub.error = ''
}

function Invoke-Hook([string]$profileDir, [string]$json, [string]$entry = '', [hashtable]$extraEnv = @{}) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $appDir 'taskboard-hook.ps1') + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables['USERPROFILE'] = $profileDir
    # 試験を動かしている会話のアプリの種類を引き継がない（決めた値だけを渡す）
    foreach ($n in 'CLAUDE_CODE_ENTRYPOINT', 'T3CODE_THREAD_ID', 'ORCA_AGENT_SESSION_ID') { $psi.EnvironmentVariables.Remove($n) }
    if ($entry) { $psi.EnvironmentVariables['CLAUDE_CODE_ENTRYPOINT'] = $entry }
    foreach ($k in $extraEnv.Keys) { $psi.EnvironmentVariables[$k] = [string]$extraEnv[$k] }
    $p = [System.Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    # Claude Code と同じく UTF-8 のバイトで渡す
    $bytes = $script:utf8NoBom.GetBytes($json)
    $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    $p.StandardInput.BaseStream.Flush()
    $p.StandardInput.Close()
    if (-not $p.WaitForExit(30000)) { $p.Kill(); throw 'フックが30秒で終わらない' }
    return [pscustomobject]@{ exit = $p.ExitCode; out = $outTask.Result; err = $errTask.Result }
}

Section 14 'フックからの通し' {
    $prof = New-TempDir 'profile'; $share = New-TempDir 'share'
    $jpPrompt = 'ファイルを直して、結果を「報告書」にまとめて（髙木さん宛て）'
    $jpResult = '直しました。報告書は「11月分」に置きました。①②③'
    $transcript = Join-Path $prof 'transcript.jsonl'
    Write-Utf8 $transcript '{}'
    $common = @{ session_id = 'hook-sess-1'; cwd = 'D:\現場\案件の資料'; transcript_path = $transcript }

    $h1 = @{ hook_event_name = 'UserPromptSubmit'; prompt = $jpPrompt } + $common
    $r = Invoke-Hook $prof (([pscustomobject]$h1) | ConvertTo-Json)
    Check '14-a' 'UserPromptSubmit：終了コード0で何も出力しない' ($r.exit -eq 0 -and -not $r.out -and -not $r.err) ("exit=$($r.exit) out=[$($r.out)] err=[$($r.err)]")
    $stateDir = Join-Path $prof '.claude-taskboard\state'
    Check '14-b' 'USERPROFILE の下に状態ファイルができる' (Test-Path -LiteralPath (Join-Path $stateDir 'hook-sess-1.json'))
    $items = @(Read-LocalStates $stateDir 'PC-A')
    Check '14-c' 'status=running・eff=running' ($items.Count -eq 1 -and $items[0].status -eq 'running' -and $items[0].eff -eq 'running') ("件数 " + $items.Count)
    Check '14-d' '状態ファイルの指示の日本語が化けない' ($items[0].prompt -ceq $jpPrompt) $items[0].prompt

    $t0 = Get-Date
    Publish-Snapshot $share 'PC-A' $items $t0
    $viewer = @(Get-RemoteItems @(Read-RemoteSnapshots $share 'PC-B' $t0))
    Check '14-e' '読む側で実行中に見える' ($viewer.Count -eq 1 -and $viewer[0].eff -eq 'running') ("件数 " + $viewer.Count)

    Start-Sleep -Milliseconds 50
    $h2 = @{ hook_event_name = 'Stop'; last_assistant_message = $jpResult } + $common
    $r = Invoke-Hook $prof (([pscustomobject]$h2) | ConvertTo-Json)
    Check '14-f' 'Stop：終了コード0で何も出力しない' ($r.exit -eq 0 -and -not $r.out -and -not $r.err) ("exit=$($r.exit) out=[$($r.out)] err=[$($r.err)]")
    $items = @(Read-LocalStates $stateDir 'PC-A')
    Check '14-g' 'status=done で finished が入る' ($items[0].status -eq 'done' -and $items[0].finished) $items[0].status

    $t1 = $t0.AddSeconds(5)
    Publish-Snapshot $share 'PC-A' $items $t1
    Check '14-h' '書き出しにエラーなし' (-not $script:pub.error) $script:pub.error
    $j = Read-Utf8 (Join-Path $share 'snapshot-PC-A.json')
    Check '14-i' '書き出しに会話ログの場所が入らない' (-not ($j -match 'transcript'))

    $viewer = @(Get-RemoteItems @(Read-RemoteSnapshots $share 'PC-B' $t1))
    $v = $viewer[0]
    Check '14-j' '読む側で完了になる' ($viewer.Count -eq 1 -and $v.eff -eq 'done') ("eff=" + $v.eff)
    Check '14-k' '読む側で指示・結果・フォルダ・プロジェクトの日本語が化けない' ($v.prompt -ceq $jpPrompt -and $v.result -ceq $jpResult -and $v.cwd -ceq 'D:\現場\案件の資料' -and $v.project -ceq '案件の資料') ("result=" + $v.result)

    $prevMap = @{}
    $null = @(Get-Notifications @(@{ session_id = 'hook-sess-1'; eff = 'running'; finished = ''; notified = '' } | ForEach-Object { [pscustomobject]$_ }) $prevMap $true $t0)
    $n = @(Get-Notifications $viewer $prevMap $false $t1)
    Check '14-l' '読む側で完了の知らせが1回出る' ($n.Count -eq 1 -and $n[0].kind -eq 'done') ("件数 " + $n.Count)
}

Section 15 '確認済みの判定（Test-Confirmed）' {
    $at = (Get-Date).ToString('o')
    $script:confirmed['c1'] = @{ finished = 'F1'; at = $at }
    $script:confirmed['blank'] = @{ finished = ''; at = $at }
    Check '15-a' '完了で finished が同じ：確認済み' (Test-Confirmed (Make-Session 'c1' 'done' 'u1' @{ finished = 'F1' }))
    Check '15-b' 'finished が変わった：確認済みでない' (-not (Test-Confirmed (Make-Session 'c1' 'done' 'u2' @{ finished = 'F2' })))
    Check '15-c' '実行中は finished が同じでも確認済みでない' (-not (Test-Confirmed (Make-Session 'c1' 'running' 'u1' @{ finished = 'F1' })))
    Check '15-d' '許可待ち・終了は確認済みでない' (-not (Test-Confirmed (Make-Session 'c1' 'permission' 'u1' @{ finished = 'F1' })) -and -not (Test-Confirmed (Make-Session 'c1' 'ended' 'u1' @{ finished = 'F1' })))
    Check '15-g' '開き直して待機中でも finished が同じなら確認済みのまま' (Test-Confirmed (Make-Session 'c1' 'idle' 'u1' @{ finished = 'F1' }))
    Check '15-h' '待機中で finished が違う・空・覚えていないは確認済みでない' (-not (Test-Confirmed (Make-Session 'c1' 'idle' 'u1' @{ finished = 'F2' })) -and -not (Test-Confirmed (Make-Session 'c1' 'idle' 'u1' @{ finished = '' })) -and -not (Test-Confirmed (Make-Session 'other' 'idle' 'u1' @{ finished = 'F1' })))
    Check '15-e' 'finished が空は false（覚えた finished も空でも）' (-not (Test-Confirmed (Make-Session 'blank' 'done' 'u1' @{ finished = '' })))
    Check '15-f' '覚えていないセッションは false' (-not (Test-Confirmed (Make-Session 'other' 'done' 'u1' @{ finished = 'F1' })))
}

Section 16 '確認済みの保存（Add-Confirmed・Initialize-Confirmed）' {
    $d = New-TempDir 'viewer'
    $now = Get-Date
    $cf = Join-Path $d 'confirmed.json'
    Initialize-Confirmed $cf $now
    Check '16-a' 'ファイルが無くても読み込みで止まらない' ($script:confirmed.Count -eq 0)
    $fin = $now.AddMinutes(-3).ToString('o')
    $o = Make-Session 'c1' 'done' 'u1' @{ finished = $fin }
    Add-Confirmed $o $now
    Check '16-b' 'confirmed.json ができる' (Test-Path -LiteralPath $cf)
    Check '16-c' '一時ファイルが残らない' (-not (Test-Path -LiteralPath ($cf + '.tmp')))
    $j = Read-Json $cf
    Check '16-d' 'finished と at を書く' ([string]$j.c1.finished -eq $fin -and [string]$j.c1.at -eq $now.ToString('o')) ("finished=" + $j.c1.finished)
    Add-Confirmed (Make-Session 'c2' 'done' 'u1' @{ finished = $fin }) $now
    $j = Read-Json $cf
    Check '16-e' '2件目を足しても1件目が残る' ($j.c1 -and $j.c2)

    $script:confirmed = @{}
    Initialize-Confirmed $cf $now
    Check '16-f' '読み直すと確認済みのまま' ((Test-Confirmed $o) -and $script:confirmed.Count -eq 2) ("件数 " + $script:confirmed.Count)

    $cf2 = Join-Path $d 'confirmed2.json'
    $json = [pscustomobject]@{
        old1 = [pscustomobject]@{ finished = 'F'; at = $now.AddDays(-31).ToString('o') }
        new1 = [pscustomobject]@{ finished = 'F'; at = $now.AddDays(-29).ToString('o') }
    } | ConvertTo-Json -Depth 3
    Write-Utf8 $cf2 $json
    Initialize-Confirmed $cf2 $now
    Check '16-g' '30日より古いものは捨てる（31日は捨てる、29日は残す）' (-not $script:confirmed.ContainsKey('old1') -and $script:confirmed.ContainsKey('new1')) (($script:confirmed.Keys) -join ',')

    $n = 0
    foreach ($bad in @('{ "c1": { 壊れた', '', '[1,2,3]', '"文字"', '{ "c1": { "finished": "F", "at": "日付でない" } }', '{ "c1": 5 }')) {
        $n++
        $cf3 = Join-Path $d ("bad$n.json")
        Write-Utf8 $cf3 $bad
        $threw = $false
        try { Initialize-Confirmed $cf3 $now } catch { $threw = $true }
        Check "16-h$n" "壊れたファイルで例外が出ない（$bad）" (-not $threw)
    }
    # 壊れたファイルのあと、確認すれば書き直せる
    $cf4 = Join-Path $d 'bad-then-add.json'
    Write-Utf8 $cf4 '{ 壊れた'
    Initialize-Confirmed $cf4 $now
    Add-Confirmed $o $now
    Check '16-i' '壊れたファイルのあとに確認すると正しい JSON に直る' ([string](Read-Json $cf4).c1.finished -eq $fin)

    # 書けない場所でも止まらない（覚えているのはこの周回だけ）
    Initialize-Confirmed (Join-Path $d 'no-such-dir\confirmed.json') $now
    $threw = $false
    try { Add-Confirmed $o $now } catch { $threw = $true }
    Check '16-j' '書けない場所でも例外が出ない' (-not $threw -and (Test-Confirmed $o))
}

Section 17 '確認済みと Merge-Items' {
    $d = New-TempDir 'viewer'; $share = New-TempDir 'share'
    $now = Get-Date
    Initialize-Confirmed (Join-Path $d 'confirmed.json') $now
    $fin1 = $now.AddMinutes(-5).ToString('o')
    $fin2 = $now.AddMinutes(-1).ToString('o')

    $loc = Make-Session 'loc' 'done' 'u1' @{ finished = $fin1 }
    Check '17-a' '確認する前は done' (@(Merge-Items @($loc) @())[0].eff -eq 'done')
    Add-Confirmed $loc $now
    $m = @(Merge-Items @(Make-Session 'loc' 'done' 'u1' @{ finished = $fin1 }) @())
    Check '17-b' '確認した完了は eff=confirmed' ($m[0].eff -eq 'confirmed') $m[0].eff
    $m = @(Merge-Items @(Make-Session 'loc' 'done' 'u2' @{ finished = $fin2 }) @())
    Check '17-c' '新しい finished でまた done' ($m[0].eff -eq 'done') $m[0].eff
    $m = @(Merge-Items @(Make-Session 'loc' 'running' 'u3' @{ finished = '' }) @())
    Check '17-d' '新しい指示で実行中になれば running' ($m[0].eff -eq 'running') $m[0].eff

    # ほかの PC の行。読み込みのキャッシュを書き換えないこと
    Write-Snap $share 'snapshot-PC-A.json' $now 300 @(Make-Session 'rem' 'done' 'u1' @{ finished = $fin1 })
    $snapPath = Join-Path $share 'snapshot-PC-A.json'
    $r = @(Get-RemoteItems @(Read-RemoteSnapshots $share 'PC-B' $now))
    Add-Confirmed $r[0] $now
    $m = @(Merge-Items @() @($r))
    Check '17-e' 'ほかの PC の完了も eff=confirmed' ($m[0].eff -eq 'confirmed') $m[0].eff
    $cachedEff = @($script:remoteCache[$snapPath].data.sessions)[0].eff
    Check '17-f' '読み込みのキャッシュは done のまま' ($cachedEff -eq 'done') $cachedEff
    $script:confirmed = @{}
    $m = @(Merge-Items @() @(Get-RemoteItems @(Read-RemoteSnapshots $share 'PC-B' $now)))
    Check '17-g' '覚えていなければキャッシュからは done に見える' ($m[0].eff -eq 'done') $m[0].eff

    # 同じ状態の中の並びと、一番下
    Initialize-Confirmed (Join-Path $d 'confirmed2.json') $now
    $c1 = Make-Session 'c-old' 'done' '2026-11-05T09:00:00' @{ finished = 'F' }
    $c2 = Make-Session 'c-new' 'done' '2026-11-05T10:00:00' @{ finished = 'F' }
    Add-Confirmed $c1 $now; Add-Confirmed $c2 $now
    $e = Make-Session 'e' 'ended' '2026-01-01T00:00:00'
    $newer = Make-Session 'd' 'done' '2026-01-01T00:00:00' @{ finished = 'G' }
    $got = @(Merge-Items @($c1, $e, $c2, $newer) @() | ForEach-Object { $_.session_id })
    Check '17-h' '確認済みは終了より上（終了が一番下）・その中は updated の新しい順' (($got -join ',') -eq 'd,c-new,c-old,e') ($got -join ',')
}

Section 18 '確認済みは共有しない' {
    $d = New-TempDir 'viewer'; $share = New-TempDir 'share'; $state = New-TempDir 'state'
    $now = Get-Date
    $cf = Join-Path $d 'confirmed.json'
    Initialize-Confirmed $cf $now

    # ほかの PC の行を確認しても共有フォルダは触らない
    $fin = $now.AddMinutes(-5).ToString('o')
    Write-Snap $share 'snapshot-PC-B.json' $now 300 @(Make-Session 'rem' 'done' 'u1' @{ finished = $fin })
    $bPath = Join-Path $share 'snapshot-PC-B.json'
    $beforeHash = (Get-FileHash -LiteralPath $bPath).Hash
    $beforeTime = (Get-Item -LiteralPath $bPath).LastWriteTimeUtc
    $r = @(Get-RemoteItems @(Read-RemoteSnapshots $share 'PC-A' $now))
    Add-Confirmed $r[0] $now
    $null = @(Merge-Items @() @($r))
    Check '18-a' 'ほかの PC の行の確認：相手のファイルは変わらない' ((Get-FileHash -LiteralPath $bPath).Hash -eq $beforeHash -and (Get-Item -LiteralPath $bPath).LastWriteTimeUtc -eq $beforeTime)
    Check '18-b' 'ほかの PC の行の確認：共有フォルダに何も増えない' (@(Get-ChildItem -LiteralPath $share -Force).Count -eq 1) ((Get-ChildItem -LiteralPath $share -Force).Name -join ',')
    Check '18-c' 'confirmed.json は見ている側に書く' (Test-Path -LiteralPath $cf)

    # この PC の完了を確認：Refresh-All と同じ順（Publish → Merge）で周回する
    $share2 = New-TempDir 'share2'
    $aPath = Join-Path $share2 'snapshot-PC-A.json'
    $locFin = $now.AddMinutes(-2).ToString('o')
    Write-StateFile $state @{ session_id = 'loc'; status = 'done'; finished = $locFin; updated = $locFin; prompt = 'この PC の指示' }
    function Invoke-Tick([datetime]$at) {
        $local = @(Read-LocalStates $state 'PC-A')
        Publish-Snapshot $share2 'PC-A' $local $at
        return @(Merge-Items $local @())
    }
    $t0 = $now
    $m = @(Invoke-Tick $t0)
    Check '18-d' '1周目：画面は done・書き出しも done' ($m[0].eff -eq 'done' -and @((Read-Json $aPath).sessions)[0].eff -eq 'done') $m[0].eff
    $stamp0 = (Read-Json $aPath).publishedAt
    $mtime0 = (Get-Item -LiteralPath $aPath).LastWriteTimeUtc
    $hash0 = (Get-FileHash -LiteralPath $aPath).Hash

    Add-Confirmed $m[0] $t0
    $m = @(Invoke-Tick $t0.AddSeconds(2))
    Check '18-e' '2周目：画面は confirmed' ($m[0].eff -eq 'confirmed') $m[0].eff
    Check '18-f' '2周目：書き直さない（時刻も中身も同じ）' ((Read-Json $aPath).publishedAt -eq $stamp0 -and (Get-Item -LiteralPath $aPath).LastWriteTimeUtc -eq $mtime0 -and (Get-FileHash -LiteralPath $aPath).Hash -eq $hash0)
    $m = @(Invoke-Tick $t0.AddSeconds(4))
    Check '18-g' '3周目：まだ書き直さない' ((Get-Item -LiteralPath $aPath).LastWriteTimeUtc -eq $mtime0 -and (Get-FileHash -LiteralPath $aPath).Hash -eq $hash0)
    Check '18-h' '書き出しは done のまま' (@((Read-Json $aPath).sessions)[0].eff -eq 'done')

    # 定期の書き出しでも confirmed は出ない
    $m = @(Invoke-Tick $t0.AddSeconds(300))
    $j = Read-Json $aPath
    Check '18-i' '定期の書き出し：時刻は変わる・eff は done' ([string]$j.publishedAt -eq $t0.AddSeconds(300).ToString('o') -and @($j.sessions)[0].eff -eq 'done') ("eff=" + @($j.sessions)[0].eff)
    Check '18-j' '書き出しの中に confirmed の文字が無い' (-not ((Read-Utf8 $aPath) -match 'confirmed'))
    Check '18-k' '共有フォルダは snapshot だけ（confirmed.json を置かない）' (@(Get-ChildItem -LiteralPath $share2 -Force).Count -eq 1) ((Get-ChildItem -LiteralPath $share2 -Force).Name -join ',')
    Check '18-l' '画面は confirmed のまま' ($m[0].eff -eq 'confirmed') $m[0].eff

    # 読む側には完了のまま見える（確認は見ている PC ごと）
    $script:confirmed = @{}
    $script:remoteCache = @{}
    $viewer = @(Merge-Items @() @(Get-RemoteItems @(Read-RemoteSnapshots $share2 'PC-B' $t0.AddSeconds(300))))
    Check '18-m' 'ほかの PC からは完了のまま' ($viewer[0].eff -eq 'done') $viewer[0].eff
}

Section 19 '確認済みと通知' {
    $d = New-TempDir 'viewer'
    $now = Get-Date
    Initialize-Confirmed (Join-Path $d 'confirmed.json') $now
    $fin1 = $now.AddMinutes(-1).ToString('o')
    $fin2 = $now.ToString('o')
    function Tick-N($session, [hashtable]$prev, [bool]$first = $false) {
        $items = @(Merge-Items @($session) @())
        return @(Get-Notifications $items $prev $first $now)
    }
    $prev = @{}
    $null = @(Tick-N (Make-Session 'a' 'running' 'u0') $prev $true)
    $n = @(Tick-N (Make-Session 'a' 'done' 'u1' @{ finished = $fin1 }) $prev)
    Check '19-a' '実行中→完了で1回知らせる（比較対象）' ($n.Count -eq 1 -and $n[0].kind -eq 'done') ("件数 " + $n.Count)

    Add-Confirmed (Make-Session 'a' 'done' 'u1' @{ finished = $fin1 }) $now
    $n = @(Tick-N (Make-Session 'a' 'done' 'u1' @{ finished = $fin1 }) $prev)
    Check '19-b' '完了→確認済み：知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)
    Check '19-c' '前回の状態に confirmed を覚える' ($prev['a'].eff -eq 'confirmed') $prev['a'].eff
    $n = @(Tick-N (Make-Session 'a' 'done' 'u1' @{ finished = $fin1 }) $prev)
    Check '19-d' '確認済みのまま：知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)

    $n = @(Tick-N (Make-Session 'a' 'done' 'u2' @{ finished = $fin2 }) $prev)
    Check '19-e' '確認済み→新しい finished（eff=done）：1回知らせる' ($n.Count -eq 1 -and $n[0].kind -eq 'done' -and $n[0].item.eff -eq 'done') ("件数 " + $n.Count)
    $n = @(Tick-N (Make-Session 'a' 'done' 'u2' @{ finished = $fin2 }) $prev)
    Check '19-f' 'その次の周回では知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)

    # 起動し直し：確認済みは最初の読み取りでも、そのあとでも知らせない
    $prev = @{}
    Add-Confirmed (Make-Session 'b' 'done' 'u1' @{ finished = $fin1 }) $now
    $n = @(Tick-N (Make-Session 'b' 'done' 'u1' @{ finished = $fin1 }) $prev $true)
    Check '19-g' '起動直後の確認済み：知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)
    $n = @(Tick-N (Make-Session 'b' 'done' 'u1' @{ finished = $fin1 }) $prev)
    Check '19-h' '起動の次の周回：知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)

    # 初めて見るセッションが確認済みでも知らせない（同期で遅れて届いた、など）
    Add-Confirmed (Make-Session 'c' 'done' 'u1' @{ finished = $fin1 }) $now
    $n = @(Tick-N (Make-Session 'c' 'done' 'u1' @{ finished = $fin1 }) $prev)
    Check '19-i' '初めて見る確認済み：知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)
}

Section 20 '一覧から消すと確認済みの両方' {
    $d = New-TempDir 'viewer'
    $now = Get-Date
    Initialize-Hidden (Join-Path $d 'hidden.json') $now
    Initialize-Confirmed (Join-Path $d 'confirmed.json') $now
    $r = Make-Session 'r1' 'done' 'u1' @{ remote = $true; finished = 'F1' }
    Add-Confirmed $r $now
    Add-Hidden $r $now
    $threw = $false
    $m = @()
    try { $m = @(Merge-Items @() @($r)) } catch { $threw = $true }
    Check '20-a' '消して確認済み：消すほうが優先・例外なし' (-not $threw -and $m.Count -eq 0) ("例外=$threw 件数=" + $m.Count)
    Check '20-b' '消した行の eff は書き換えない' ($r.eff -eq 'done') $r.eff
    $m = @(Merge-Items @() @(Make-Session 'r1' 'done' 'u2' @{ remote = $true; finished = 'F1' }))
    Check '20-c' 'updated が変われば出る（finished が同じなら確認済み）' ($m.Count -eq 1 -and $m[0].eff -eq 'confirmed') ("件数=" + $m.Count)
    $m = @(Merge-Items @() @(Make-Session 'r1' 'done' 'u3' @{ remote = $true; finished = 'F2' }))
    Check '20-d' 'updated と finished が変われば未確認の完了で出る' ($m.Count -eq 1 -and $m[0].eff -eq 'done') ("件数=" + $m.Count)

    # 確認済みの行そのものを一覧から消す
    $c = @(Merge-Items @() @(Make-Session 'r2' 'done' 'u1' @{ remote = $true; finished = 'F1' }))[0]
    Add-Confirmed $c $now
    $c = @(Merge-Items @() @(Make-Session 'r2' 'done' 'u1' @{ remote = $true; finished = 'F1' }))[0]
    Remove-Item-FromBoard $c $now
    Check '20-e' '確認済みの行を消すと出なくなる' (@(Merge-Items @() @(Make-Session 'r2' 'done' 'u1' @{ remote = $true; finished = 'F1' })).Count -eq 0)

    $state = New-TempDir 'state'
    Write-StateFile $state @{ session_id = 'loc1'; status = 'done'; finished = 'F1'; prompt = 'この PC の指示' }
    $local = @(Read-LocalStates $state 'PC-B')[0]
    Add-Confirmed $local $now
    $local = @(Merge-Items @(Read-LocalStates $state 'PC-B') @())[0]
    Remove-Item-FromBoard $local $now
    Check '20-f' 'この PC の確認済みの行は状態ファイルを消す' (-not (Test-Path -LiteralPath (Join-Path $state 'loc1.json')))
}

Section 21 'Windows の通知のオンオフ' {
    $d = New-TempDir 'settings'
    $sf = Join-Path $d 'settings.json'
    Check '21-a' 'ファイルが無ければオン' ((Get-NotifyEnabled $sf) -eq $true)
    Set-NotifyEnabled $sf $false
    Check '21-b' 'オフにすると、読み直してもオフ' ((Get-NotifyEnabled $sf) -eq $false) (Read-Utf8 $sf)
    Check '21-c' '一時ファイルが残らない' (-not (Test-Path -LiteralPath ($sf + '.tmp')))
    Set-NotifyEnabled $sf $true
    Check '21-d' 'オンに戻せる' ((Get-NotifyEnabled $sf) -eq $true) (Read-Utf8 $sf)
    Write-Utf8 $sf '{ 壊れた'
    Check '21-e' '壊れたファイルならオン' ((Get-NotifyEnabled $sf) -eq $true)
    Write-Utf8 $sf ''
    Check '21-f' '空のファイルならオン' ((Get-NotifyEnabled $sf) -eq $true)
    Write-Utf8 $sf '{ "other": 1 }'
    Check '21-g' '項目が無ければオン' ((Get-NotifyEnabled $sf) -eq $true)
    $threw = $false
    try { Set-NotifyEnabled (Join-Path $d 'no-such-dir\settings.json') $false } catch { $threw = $true }
    Check '21-h' '書けない場所でも例外が外に出ない' (-not $threw)
}

Section 22 'Windows アプリで開くリンク' {
    $d = New-TempDir 'bridge'
    $log = Join-Path $d 'session.jsonl'
    $line1 = '{"type":"bridge-session","bridgeSessionId":"cse_01AAA","sessionId":"x"}'
    $line2 = '{"type":"bridge-session","bridgeSessionId":"cse_01BBB","sessionId":"x"}'
    Check '22-a' '会話ログの場所が空なら空' ((Get-BridgeId '') -ceq '')
    Check '22-b' '会話ログが無ければ空（例外なし）' ((Get-BridgeId (Join-Path $d 'none.jsonl')) -ceq '')
    Write-Utf8 $log "{`"type`":`"user`"}`n"
    Check '22-c' 'ID が無いログなら空' ((Get-BridgeId $log) -ceq '')
    [System.IO.File]::AppendAllText($log, "$line1`n$line2`n", $script:utf8NoBom)
    Check '22-d' '伸びたら読み直し、最後の ID を返す' ((Get-BridgeId $log) -ceq 'cse_01BBB') (Get-BridgeId $log)
    [System.IO.File]::AppendAllText($log, "{`"type`":`"user`",`"message`":`"日本語の行`"}`n", $script:utf8NoBom)
    Check '22-e' 'ID の無い行が増えても前の ID を返す' ((Get-BridgeId $log) -ceq 'cse_01BBB') (Get-BridgeId $log)
    # 前回の終わりをまたぐ行：途中まで書かれたあとに続きが届く
    $half = '{"type":"bridge-session","bridgeSess'
    [System.IO.File]::AppendAllText($log, $half, $script:utf8NoBom)
    $null = Get-BridgeId $log
    [System.IO.File]::AppendAllText($log, 'ionId":"cse_01CCC"}' + "`n", $script:utf8NoBom)
    Check '22-f' '前回の終わりをまたいだ行も読める' ((Get-BridgeId $log) -ceq 'cse_01CCC') (Get-BridgeId $log)
    # 読み直さないことの確かめ：長さが同じならファイルを見に行っても前の値
    $len = (Get-Item -LiteralPath $log).Length
    Check '22-g' '長さが同じなら覚えた値（読み直さない）' ($script:bridgeCache[$log].len -eq $len -and (Get-BridgeId $log) -ceq 'cse_01CCC')
    # 大きなログ：末尾の 1MB だけで見つかる
    $big = Join-Path $d 'big.jsonl'
    $fill = ('x' * 1000 + "`n")
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt 2000; $i++) { [void]$sb.Append($fill) }
    Write-Utf8 $big ('{"bridgeSessionId":"cse_01OLD"}' + "`n" + $sb.ToString() + $line2 + "`n" + $fill)
    Check '22-h' '2MB のログでも末尾の ID を返す' ((Get-BridgeId $big) -ceq 'cse_01BBB') (Get-BridgeId $big)
    # ログが縮んだ（作り直された）ときは読み直す
    Write-Utf8 $log ($line1 + "`n")
    Check '22-i' 'ログが縮んだら読み直す' ((Get-BridgeId $log) -ceq 'cse_01AAA') (Get-BridgeId $log)

    $mk = { param($b) [pscustomobject]@{ bridge = $b } }
    Check '22-j' 'cse_ を session_ に変えたリンクになる' ((Get-SessionLink (& $mk 'cse_01ExampleSessionId00000A')) -ceq 'claude://claude.ai/code/session_01ExampleSessionId00000A')
    Check '22-k' 'ID が無ければ空' ((Get-SessionLink (& $mk '')) -ceq '' -and (Get-SessionLink ([pscustomobject]@{ session_id = 'x' })) -ceq '')
    $bad = @('https://example.com', 'cse_01A&calc.exe', 'cse_01A/../x', "cse_01A`nx", "cse_01A`n", 'CSE_01A', 'xcse_01A', 'cse_')
    foreach ($b in $bad) { Check '22-l' "決まった形でない値はリンクにしない（$b）" ((Get-SessionLink (& $mk $b)) -ceq '') }

    # 記録する PC → 共有 → 読む PC
    $state = New-TempDir 'state'; $share = New-TempDir 'share'
    $now = Get-Date
    $logB = Join-Path $d 'share.jsonl'
    Write-Utf8 $logB ($line2 + "`n")
    Write-StateFile $state @{ session_id = 'b1'; transcript = $logB }
    Write-StateFile $state @{ session_id = 'b2'; transcript = '' }
    $items = @(Read-LocalStates $state 'PC-A')
    Publish-Snapshot $share 'PC-A' $items $now
    $raw = Read-Utf8 (Join-Path $share 'snapshot-PC-A.json')
    Check '22-m' '書き出しに会話ログの場所は入らない' (-not ($raw -match 'transcript') -and -not ($raw -match 'share\.jsonl'))
    Reset-Core
    $viewer = @(Get-RemoteItems @(Read-RemoteSnapshots $share 'PC-B' $now))
    $v1 = @($viewer | Where-Object { $_.session_id -eq 'b1' })[0]
    $v2 = @($viewer | Where-Object { $_.session_id -eq 'b2' })[0]
    Check '22-n' '読む PC でリンクが作れる' ((Get-SessionLink $v1) -ceq 'claude://claude.ai/code/session_01BBB') (Get-SessionLink $v1)
    Check '22-o' 'ID の無いセッションは読む PC でも空' ((Get-SessionLink $v2) -ceq '')

    # ID があとから分かったら、すぐ書き出す
    $share2 = New-TempDir 'share2'
    $t0 = Get-Date
    Publish-Snapshot $share2 'PC-A' @(Make-Session 's1' 'done' 'u1') $t0
    Publish-Snapshot $share2 'PC-A' @(Make-Session 's1' 'done' 'u1' @{ bridge = 'cse_01NEW' }) $t0.AddSeconds(1)
    $p = Join-Path $share2 'snapshot-PC-A.json'
    Check '22-p' 'ID が変わったらすぐ書き出す' (@((Read-Json $p).sessions)[0].bridge -ceq 'cse_01NEW' -and (Get-PublishedStamp $p) -eq $t0.AddSeconds(1).ToString('o')) (Get-PublishedStamp $p)
}

Section 23 '人の指示でない連絡で指示の欄を上書きしない（フックを実際に動かす）' {
    $prof = New-TempDir 'profile'
    $stateDir = Join-Path $prof '.claude-taskboard\state'
    $script:hookCalls = 0
    $script:hookBad = New-Object System.Collections.ArrayList

    # Claude Code と同じく < > をそのまま入れた JSON で渡す（5.1 の ConvertTo-Json は \u003c などに変えるので戻す）
    function Send-HookEvent([string]$sid, [hashtable]$fields) {
        $h = @{ session_id = $sid; cwd = 'D:\現場\案件の資料' } + $fields
        $json = (([pscustomobject]$h) | ConvertTo-Json).Replace('\u003c', '<').Replace('\u003e', '>').Replace('\u0027', "'").Replace('\u0026', '&')
        $r = Invoke-Hook $prof $json
        $script:hookCalls++
        if ($r.exit -ne 0 -or $r.out -or $r.err) { [void]$script:hookBad.Add("$sid $($fields.hook_event_name) exit=$($r.exit) out=[$($r.out)] err=[$($r.err)]") }
    }
    function Send-Prompt([string]$sid, [string]$text) { Send-HookEvent $sid @{ hook_event_name = 'UserPromptSubmit'; prompt = $text } }
    function Get-HookState([string]$sid) { return (Read-Json (Join-Path $stateDir ($sid + '.json'))) }

    $forms = [ordered]@{
        'agent-message'         = "<agent-message from=`"a123`">`n[Subagent hand-back] 試験は全部通りました`n</agent-message>"
        'cross-session-message' = "<cross-session-message from=`"uds:\\.\pipe\LOCAL\x`" from-session=`"local_a`" from-name=`"n`" from-mode=`"prompting`">`n別のセッションからの連絡`n</cross-session-message>"
        'task-notification'     = "<task-notification>`n<task-id>b1</task-id>`n<status>completed</status>`n</task-notification>"
        'side-sessions-event'   = "<side-sessions-event session=`"local_b`" state=`"idle`">`n終わりました`n</side-sessions-event>"
        'ci-monitor-event'      = "<ci-monitor-event pr=`"12`" conclusion=`"success`">`nCI が通りました`n</ci-monitor-event>"
        'Cross-session notice'  = '[Cross-session idle notice] "x" is idle now'
        '前に空白と改行（タグ）'    = " `r`n`t<agent-message from=`"a9`">`n報告`n</agent-message>"
        '前に改行（お知らせ）'      = "`n`n[Cross-session idle notice] `"x`" is idle now"
    }

    # 1. 人の指示のあとに自動の連絡が届く
    $sid = 'fix23-auto'
    $human = "請求書を確かめて（髙木さん宛て）`n<b>太字</b> と & も残す"
    Send-Prompt $sid $human
    $s = Get-HookState $sid
    Check '23-a' '人の指示が記録される（比較対象）' ($s.prompt -ceq $human -and $s.status -eq 'running') $s.prompt

    $n = 0
    foreach ($k in $forms.Keys) {
        $n++
        # 前の回の完了と許可待ちの記録がある状態を作ってから、自動の連絡を送る
        Send-HookEvent $sid @{ hook_event_name = 'Notification'; message = '許可してください'; notification_type = 'permission_prompt' }
        Send-HookEvent $sid @{ hook_event_name = 'Stop'; last_assistant_message = "回答 $n" }
        $before = Get-HookState $sid
        Send-Prompt $sid $forms[$k]
        $s = Get-HookState $sid
        Check "23-b$n" "${k}：指示は人のもののまま" ($s.prompt -ceq $human) $s.prompt
        Check "23-c$n" "${k}：status=running" ($s.status -ceq 'running') $s.status
        $hadAll = [bool]($before.status -eq 'done' -and $before.finished -and $before.result -and $before.message -and $before.notified)
        Check "23-d$n" "${k}：finished・result・message・notified が消える" ($hadAll -and $s.finished -ceq '' -and $s.result -ceq '' -and $s.message -ceq '' -and $s.notified -ceq '') ("前提=$hadAll finished=[$($s.finished)] result=[$($s.result)] message=[$($s.message)] notified=[$($s.notified)]")
        Check "23-e$n" "${k}：started と updated が新しくなる" (([datetime]$s.started) -gt ([datetime]$before.started) -and ([datetime]$s.updated) -gt ([datetime]$before.updated)) ("started $($before.started) -> $($s.started)")
    }

    # 2. そのあとの Stop
    $jpResult = '直しました。報告書は「11月分」に置きました。'
    Send-HookEvent $sid @{ hook_event_name = 'Stop'; last_assistant_message = $jpResult }
    $s = Get-HookState $sid
    Check '23-f' 'Stop：status=done で finished が入る' ($s.status -ceq 'done' -and [bool]$s.finished) ("status=$($s.status) finished=[$($s.finished)]")
    Check '23-g' 'Stop：指示は人のもののまま・結果が入る' ($s.prompt -ceq $human -and $s.result -ceq $jpResult) ("prompt=$($s.prompt) result=$($s.result)")

    # 3. 新しい人の指示
    $human2 = '次の指示：表を作り直して'
    Send-Prompt $sid $human2
    $s = Get-HookState $sid
    Check '23-h' '新しい人の指示で入れ替わる' ($s.prompt -ceq $human2 -and $s.status -ceq 'running' -and $s.finished -ceq '' -and $s.result -ceq '') ("prompt=$($s.prompt)")
    Send-Prompt $sid $forms['task-notification']
    $s = Get-HookState $sid
    Check '23-i' '次の自動の連絡では、新しいほうの指示が残る' ($s.prompt -ceq $human2) $s.prompt

    # 4. 最初の指示が自動の連絡のセッション
    $n = 0
    foreach ($k in $forms.Keys) {
        $n++
        $first = "fix23-first-$n"
        Send-Prompt $first $forms[$k]
        $s = Get-HookState $first
        Check "23-j$n" "最初が ${k}：指示は空で status=running" ($s.prompt -ceq '' -and $s.status -ceq 'running' -and $s.session_id -ceq $first) ("status=$($s.status) prompt=[$($s.prompt)]")
    }
    Send-HookEvent 'fix23-start' @{ hook_event_name = 'SessionStart' }
    Send-Prompt 'fix23-start' $forms['agent-message']
    $s = Get-HookState 'fix23-start'
    Check '23-k' 'SessionStart のあと自動の連絡：指示は空で status=running' ($s.prompt -ceq '' -and $s.status -ceq 'running') ("status=$($s.status) prompt=[$($s.prompt)]")
    Send-HookEvent 'fix23-start' @{ hook_event_name = 'Stop'; last_assistant_message = '報告を受けました' }
    $s = Get-HookState 'fix23-start'
    Check '23-l' 'そのあとの Stop：指示は空のまま done' ($s.prompt -ceq '' -and $s.status -ceq 'done' -and $s.result -ceq '報告を受けました') ("status=$($s.status)")
    Send-Prompt 'fix23-start' $human2
    Check '23-m' 'そのあとの人の指示は記録される' ((Get-HookState 'fix23-start').prompt -ceq $human2)

    # 5. 人の指示として記録するもの（空も記録する。直前の指示とは必ず違う値にする）
    $sid = 'fix23-human'
    Send-Prompt $sid '最初の指示'
    $humans = @(
        '<pasted_content id="x">貼り付けた中身</pasted_content> これを見て',
        '<command-name>/foo</command-name>',
        '<agent-messages の話',
        'agent-message について教えて',
        '[メモ] これを直して',
        "1行目の指示`n2行目の指示`r`n3行目：日本語の複数行",
        '',
        '<agent-messageの話',
        '<cross-session-messages',
        '<task-notifications',
        '<side-sessions-events',
        '<ci-monitor-events',
        '説明：<agent-message from="a1"> が届いた',
        '[Cross-session] notice の話',
        '[Cross-session idle notice',
        '[メモ] [Cross-session idle notice] の話'
    )
    $n = 0
    foreach ($t in $humans) {
        $n++
        Send-Prompt $sid $t
        $s = Get-HookState $sid
        $label = if ($t) { $t -replace '\s+', ' ' } else { '（空の指示）' }
        Check "23-n$n" "人の指示として記録：$label" ($s.prompt -ceq $t -and $s.status -ceq 'running') ("prompt=[$($s.prompt)]")
    }

    # \b の境目。「-」は単語の切れ目なので自動の連絡に数える（受け入れた動き）
    Send-Prompt $sid '切れ目の確かめの前の指示'
    Send-Prompt $sid '<agent-message-x について'
    $s = Get-HookState $sid
    Check '23-o' '<agent-message-x は自動の連絡に数える（\b の動き）' ($s.prompt -ceq '切れ目の確かめの前の指示' -and $s.status -ceq 'running') $s.prompt

    # 6. どの場合も、何も出力せず終了コード0
    Check '23-p' "全部の呼び出し（$($script:hookCalls) 回）：終了コード0で何も出力しない" ($script:hookCalls -gt 50 -and $script:hookBad.Count -eq 0) ($script:hookBad -join ' / ')
    Check '23-q' '状態フォルダに一時ファイルが残らない' (@(Get-ChildItem -LiteralPath $stateDir -Filter '*.tmp' -Force).Count -eq 0)
    $items = @(Read-LocalStates $stateDir 'PC-A')
    $bad = @($items | Where-Object { $_.session_id -like 'fix23-first-*' -and ($_.eff -ne 'running' -or $_.prompt -cne '') })
    Check '23-r' 'Read-LocalStates で読める（最初が自動の連絡の行は eff=running・指示は空）' ($items.Count -eq 11 -and $bad.Count -eq 0) ("件数 $($items.Count) 外れ $($bad.Count)")
}

Section 24 '裏で作業中（フックを実際に動かす）' {
    $prof = New-TempDir 'profile24'
    $stateDir = Join-Path $prof '.claude-taskboard\state'
    function Send-Stop([string]$sid, [string]$tasksJson, [string]$msg = '報告は後で') {
        $tasks = if ($tasksJson) { ',"background_tasks":' + $tasksJson } else { '' }
        $null = Invoke-Hook $prof ('{"session_id":"' + $sid + '","cwd":"C:\\work","hook_event_name":"Stop","last_assistant_message":"' + $msg + '"' + $tasks + '}')
    }
    function Send-Ev([string]$sid, [string]$ev, [string]$prompt = '') {
        $null = Invoke-Hook $prof ('{"session_id":"' + $sid + '","cwd":"C:\\work","hook_event_name":"' + $ev + '","prompt":"' + $prompt + '"}')
    }
    function Get-St([string]$sid) { return (Read-Json (Join-Path $stateDir ($sid + '.json'))) }
    $sub = '{"id":"a1","type":"subagent","status":"running","description":"画面の試験","agent_type":"general-purpose"}'
    $sh = '{"id":"b1","type":"shell","status":"running","description":"試験を流す","command":"x"}'
    $mon = '{"id":"m1","type":"monitor","status":"running","description":"CI を見張る"}'

    Send-Ev 's1' 'UserPromptSubmit' '試験して'
    Send-Stop 's1' ('[' + $sub + ',' + $sh + ']')
    $s = Get-St 's1'
    Check '24-a' 'サブエージェントが動いていれば裏で作業中' ($s.status -eq 'background') $s.status
    Check '24-b' '完了の時刻を入れない' (-not $s.finished) $s.finished
    Check '24-c' '最後の返答は残す' ($s.result -ceq '報告は後で') $s.result
    Check '24-d' '動いている作業の名前を残す' ($s.background -ceq "画面の試験`n試験を流す") $s.background
    Check '24-e' '指示の欄を消さない' ($s.prompt -ceq '試験して') $s.prompt

    Send-Ev 's1' 'SessionStart'
    Check '24-f' 'SessionStart（要約のあとなど）で裏で作業中のまま' ((Get-St 's1').status -eq 'background') (Get-St 's1').status

    Send-Ev 's1' 'UserPromptSubmit' '<task-notification>終わった</task-notification>'
    $s = Get-St 's1'
    Check '24-g' '報告が届くと実行中に戻り、名前を消す' ($s.status -eq 'running' -and -not $s.background) ($s.status + '/' + $s.background)
    Send-Stop 's1' ('[' + $sh + ']')
    Check '24-h' 'まだ1つ残っていれば裏で作業中' ((Get-St 's1').status -eq 'background') (Get-St 's1').status
    Send-Stop 's1' '[]' '全部終わりました'
    $s = Get-St 's1'
    Check '24-i' '空の一覧なら完了' ($s.status -eq 'done' -and $s.finished -and -not $s.background) ($s.status + '/' + $s.finished + '/' + $s.background)

    Send-Stop 's2' ''
    Check '24-j' '項目が無ければ完了（古い Claude Code）' ((Get-St 's2').status -eq 'done') (Get-St 's2').status
    Send-Stop 's3' ('[' + $mon + ']')
    Check '24-k' 'monitor だけなら完了' ((Get-St 's3').status -eq 'done') (Get-St 's3').status
    Send-Stop 's3' ('[' + $mon + ',' + $sub + ']')
    $s = Get-St 's3'
    Check '24-l' 'monitor と一緒なら裏で作業中で、monitor は名前に出さない' ($s.status -eq 'background' -and $s.background -ceq '画面の試験') ($s.status + '/' + $s.background)

    $many = (1..7 | ForEach-Object { '{"id":"a' + $_ + '","type":"subagent","status":"running","description":"作業' + $_ + '"}' }) -join ','
    Send-Stop 's4' ('[' + $many + ']')
    $lines = @((Get-St 's4').background -split "`n")
    Check '24-m' '名前は5件まで＋残りの数' ($lines.Count -eq 6 -and $lines[5] -ceq 'ほか 2 件') ($lines -join '/')
    $long = 'あ' * 300
    Send-Stop 's5' ('[{"id":"a","type":"subagent","status":"running","description":"' + $long + '"}]')
    Check '24-n' '長い名前は切る' ((Get-St 's5').background.Length -eq 202) ([string](Get-St 's5').background.Length)
    Send-Stop 's6' '[{"id":"a","type":"shell","status":"running","description":""}]'
    Check '24-o' '名前が空なら種類を出す' ((Get-St 's6').background -ceq 'shell') (Get-St 's6').background

    Send-Ev 's3' 'SessionEnd'
    $s = Get-St 's3'
    Check '24-p' '終了で名前を消す' ($s.status -eq 'ended' -and -not $s.background) ($s.status + '/' + $s.background)
}

Section 25 '裏で作業中（一覧・通知・共有）' {
    $d = New-TempDir 'viewer25'
    $now = Get-Date
    Initialize-Confirmed (Join-Path $d 'confirmed.json') $now
    $fin = $now.ToString('o')
    $prev = @{}
    $null = @(Get-Notifications @(Make-Session 'a' 'running' 'u0') $prev $true $now)
    $n = @(Get-Notifications @(Make-Session 'a' 'background' 'u1') $prev $false $now)
    Check '25-a' '実行中→裏で作業中：知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)
    $n = @(Get-Notifications @(Make-Session 'a' 'done' 'u2' @{ finished = $fin }) $prev $false $now)
    Check '25-b' '裏で作業中→完了：知らせる' ($n.Count -eq 1 -and $n[0].kind -eq 'done') ("件数 " + $n.Count)

    Add-Confirmed (Make-Session 'b' 'done' 'u1' @{ finished = $fin }) $now
    Check '25-c' '裏で作業中は確認済みにならない' (-not (Test-Confirmed (Make-Session 'b' 'background' 'u2')))
    $fin2 = $now.AddMinutes(1).ToString('o')
    Check '25-d' '確認済みのあと次の完了は未確認' (-not (Test-Confirmed (Make-Session 'b' 'done' 'u3' @{ finished = $fin2 })))

    $json = New-SnapshotJson 'PC-A' @(Make-Session 'c' 'background' 'u1' @{ background = '画面の試験' }) 60 $now
    $o = @(($json | ConvertFrom-Json).sessions)[0]
    Check '25-e' '共有のファイルに状態と作業の名前が入る' ($o.eff -eq 'background' -and $o.background -ceq '画面の試験') $json

    $snap = [pscustomobject]@{ pc = 'PC-B'; publishedAt = $now; stale = $true; sessions = @(Make-Session 'c' 'background') }
    $o = @(Get-RemoteItems @($snap))[0]
    Check '25-f' '連絡が途絶えた PC の裏で作業中は連絡なし' ($o.eff -eq 'stale') $o.eff
    $snap.stale = $false
    $o = @(Get-RemoteItems @($snap))[0]
    Check '25-g' '連絡があれば裏で作業中のまま' ($o.eff -eq 'background') $o.eff
    Check '25-h' '書き出しは実行中と同じ間隔' ($script:ActiveEffs -contains 'background')
}

Section 26 'セッション名' {
    $d = New-TempDir 'title'
    $log = Join-Path $d 'session.jsonl'
    $line1 = '{"type":"custom-title","customTitle":"請求書作成","sessionId":"x"}'
    $line2 = '{"type":"custom-title","customTitle":"月末 請求書（髙の字）","sessionId":"x"}'
    Check '26-a' '会話ログの場所が空なら空' ((Get-SessionTitle '') -ceq '')
    Check '26-b' '会話ログが無ければ空（例外なし）' ((Get-SessionTitle (Join-Path $d 'none.jsonl')) -ceq '')
    Write-Utf8 $log "{`"type`":`"user`"}`n"
    Check '26-c' '名前の無いログなら空' ((Get-SessionTitle $log) -ceq '')
    [System.IO.File]::AppendAllText($log, "$line1`n", $script:utf8NoBom)
    Check '26-d' '日本語の名前を読む' ((Get-SessionTitle $log) -ceq '請求書作成') (Get-SessionTitle $log)
    [System.IO.File]::AppendAllText($log, "$line2`n", $script:utf8NoBom)
    Check '26-e' '名前を変えたら新しい名前' ((Get-SessionTitle $log) -ceq '月末 請求書（髙の字）') (Get-SessionTitle $log)
    [System.IO.File]::AppendAllText($log, "{`"type`":`"user`",`"message`":`"日本語の行`"}`n", $script:utf8NoBom)
    Check '26-f' '名前の無い行が増えても前の名前' ((Get-SessionTitle $log) -ceq '月末 請求書（髙の字）') (Get-SessionTitle $log)
    [System.IO.File]::AppendAllText($log, '{"type":"custom-title","customTitle":"引用\"符と\\記号"}' + "`n", $script:utf8NoBom)
    Check '26-g' 'エスケープされた文字を戻す' ((Get-SessionTitle $log) -ceq '引用"符と\記号') (Get-SessionTitle $log)
    # 指示の中に文字として書かれたものは拾わない（ログの中ではエスケープされている）
    [System.IO.File]::AppendAllText($log, '{"type":"user","message":"{\"type\":\"custom-title\",\"customTitle\":\"偽物\"}"}' + "`n", $script:utf8NoBom)
    Check '26-h' '会話の本文の中の文字は名前にしない' ((Get-SessionTitle $log) -ceq '引用"符と\記号') (Get-SessionTitle $log)
    # 途中まで書かれた行
    $half = '{"type":"custom-title","customTitle":"途中'
    [System.IO.File]::AppendAllText($log, $half, $script:utf8NoBom)
    Check '26-i' '書きかけの行では変えない' ((Get-SessionTitle $log) -ceq '引用"符と\記号') (Get-SessionTitle $log)
    [System.IO.File]::AppendAllText($log, 'まで"}' + "`n", $script:utf8NoBom)
    Check '26-j' '続きが届けば読める' ((Get-SessionTitle $log) -ceq '途中まで') (Get-SessionTitle $log)
    # ID も一緒に読めること（読み方を変えたので）
    [System.IO.File]::AppendAllText($log, '{"type":"bridge-session","bridgeSessionId":"cse_01TTT"}' + "`n", $script:utf8NoBom)
    Check '26-k' 'ID と名前を両方読む' ((Get-BridgeId $log) -ceq 'cse_01TTT' -and (Get-SessionTitle $log) -ceq '途中まで')
    $long = 'あ' * 300
    [System.IO.File]::AppendAllText($log, '{"type":"custom-title","customTitle":"' + $long + '"}' + "`n", $script:utf8NoBom)
    Check '26-l' '長い名前は切る' ((Get-SessionTitle $log).Length -eq 200) ([string](Get-SessionTitle $log).Length)

    $states = New-TempDir 'title-states'
    $log2 = Join-Path $d 'session2.jsonl'
    Write-Utf8 $log2 ($line1 + "`n")
    Write-StateFile $states @{ session_id = 't1'; kind = 'code'; status = 'done'; transcript = $log2; updated = 'u1' }
    $o = @(Read-LocalStates $states 'PC-A')[0]
    Check '26-m' 'この PC の行に名前が入る' ($o.title -ceq '請求書作成') $o.title
    $json = New-SnapshotJson 'PC-A' @($o) 60 (Get-Date)
    Check '26-n' '共有のファイルに名前が入る' (@(($json | ConvertFrom-Json).sessions)[0].title -ceq '請求書作成') $json

    # 名前だけが変わっても書き出す
    Reset-Publisher
    $share = New-TempDir 'title-share'
    $t0 = Get-Date
    Publish-Snapshot $share 'PC-A' @(Make-Session 's' 'done' 'u1' @{ title = '前の名前' }) $t0
    $path = Join-Path $share 'snapshot-PC-A.json'
    Publish-Snapshot $share 'PC-A' @(Make-Session 's' 'done' 'u1' @{ title = '新しい名前' }) $t0.AddSeconds(1)
    Check '26-o' '名前が変わったら書き出す' (@((Read-Json $path).sessions)[0].title -ceq '新しい名前') (Read-Utf8 $path)
    Check '26-p' '会話ログの場所は共有しない' ((Read-Utf8 $path) -notmatch 'transcript')
}

Section 27 '指示の欄に出す文（Format-Prompt）' {
    $paste = "`n`n<pasted_content id=`"193a`">`n家計簿のツールを作りたいです。`n2行目`n</pasted_content id=`"193a`">`n"
    Check '27-a' '貼り付けのタグを外し、中身と改行を残す' ((Format-Prompt $paste) -ceq "家計簿のツールを作りたいです。`n2行目") (Format-Prompt $paste)
    $mixed = "これを見て`n<pasted_content id=`"a1`">`n中身1`n</pasted_content id=`"a1`">`nと`n<pasted_content id=`"b2`">`n中身2`n</pasted_content id=`"b2`">"
    Check '27-b' '人の文と2つの貼り付け' ((Format-Prompt $mixed) -ceq "これを見て`n`n中身1`n`nと`n`n中身2") (Format-Prompt $mixed)
    Check '27-c' '閉じるタグが無くても外す' ((Format-Prompt '<pasted_content id="x">途中') -ceq '途中') (Format-Prompt '<pasted_content id="x">途中')
    $sch = "<scheduled-task name=`"koutei`" file=`"C:\x\SKILL.md`">`n定期の作業です`n</scheduled-task>"
    Check '27-d' '定期実行のタグを外す' ((Format-Prompt $sch) -ceq '定期の作業です') (Format-Prompt $sch)
    $cmd1 = "<command-name>/exit</command-name>`n            <command-message>exit</command-message>`n            <command-args></command-args>"
    Check '27-e' 'コマンドは /名前 に戻す' ((Format-Prompt $cmd1) -ceq '/exit') (Format-Prompt $cmd1)
    $cmd2 = "<command-message>run-skill</command-message>`n<command-name>/run-skill</command-name>`n<command-args>請求書 11月</command-args>"
    Check '27-f' '順番が違っても、引数も出す' ((Format-Prompt $cmd2) -ceq '/run-skill 請求書 11月') (Format-Prompt $cmd2)
    Check '27-g' 'ふつうの指示は変えない' ((Format-Prompt '試作を作って') -ceq '試作を作って')
    Check '27-h' '空なら空' ((Format-Prompt '') -ceq '')
    $tags = 'List<string> と <b>太字</b> と <pasted は残す'
    Check '27-i' 'ほかの < > は残す' ((Format-Prompt $tags) -ceq $tags) (Format-Prompt $tags)
    $talk = '<command-name> タグについて教えて'
    Check '27-j' 'タグの名前で書き始めた文は消さない' ((Format-Prompt $talk) -ceq $talk) (Format-Prompt $talk)

    $states = New-TempDir 'prompt-states'
    Write-StateFile $states @{ session_id = 'p1'; kind = 'code'; status = 'done'; prompt = $paste; updated = 'u1' }
    $file = Join-Path $states 'p1.json'
    $before = Read-Utf8 $file
    $o = @(Read-LocalStates $states 'PC-A')[0]
    Check '27-k' '今ある状態ファイルでも直る' ($o.prompt -ceq "家計簿のツールを作りたいです。`n2行目") $o.prompt
    Check '27-l' '状態ファイルは書き換えない' ((Read-Utf8 $file) -ceq $before)
    $json = New-SnapshotJson 'PC-A' @($o) 60 (Get-Date)
    Check '27-m' 'ほかの PC へはタグなしで届く' ($json -notmatch 'pasted_content') $json
}

Section 28 '途中で止めたセッション（中断）' {
    $d = New-TempDir 'stopped'
    $states = New-TempDir 'stopped-states'
    $log = Join-Path $d 'session.jsonl'
    $mark = '{"parentUuid":"p","isSidechain":false,"promptId":"q","type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]},"uuid":"u","timestamp":"2026-11-05T05:48:14.314Z","sessionId":"x"}'
    $markTool = $mark.Replace('by user]', 'by user for tool use]')
    $userLine = '{"parentUuid":"p","isSidechain":false,"type":"user","message":{"role":"user","content":"次の指示"},"timestamp":"2026-11-05T05:49:00.000Z"}'
    $asstLine = '{"parentUuid":"p","isSidechain":false,"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"返答"}]},"timestamp":"2026-11-05T05:49:30.000Z"}'
    $noise = '{"type":"queue-operation","operation":"dequeue","timestamp":"2026-11-05T05:48:14.322Z"}' + "`n" + '{"type":"custom-title","customTitle":"名前","sessionId":"x"}' + "`n" + '{"type":"last-prompt","lastPrompt":"x"}'
    function Add-Log([string]$line) { [System.IO.File]::AppendAllText($log, $line + "`n", $script:utf8NoBom) }
    function Get-Row([string]$status) {
        Write-StateFile $states @{ session_id = 's'; status = $status; transcript = $log; started = '2026-11-05T14:00:00'; updated = '2026-11-05T14:00:00'; notified = '' }
        return @(Read-LocalStates $states 'PC-A')[0]
    }

    Write-Utf8 $log ($asstLine + "`n")
    Check '28-a' '印が無ければ実行中のまま' ((Get-Row 'running').eff -eq 'running') (Get-Row 'running').eff
    Add-Log $mark
    $o = Get-Row 'running'
    Check '28-b' '印があれば中断' ($o.eff -eq 'stopped') $o.eff
    Check '28-c' '中断の時刻は印の時刻' (([datetime]$o.finished) -eq ([datetime]'2026-11-05T05:48:14.314Z')) $o.finished
    Check '28-d' '許可待ちでも中断' ((Get-Row 'permission').eff -eq 'stopped') (Get-Row 'permission').eff
    Check '28-e' '完了は変えない（Stop が呼ばれた場合）' ((Get-Row 'done').eff -eq 'done') (Get-Row 'done').eff
    Check '28-f' '裏で作業中は変えない' ((Get-Row 'background').eff -eq 'background') (Get-Row 'background').eff
    $null = Get-Row 'running'
    Check '28-g' '状態ファイルは running のまま' ((Read-Json (Join-Path $states 's.json')).status -eq 'running')
    Add-Log $noise
    Check '28-h' '印のあとに付随の行だけなら中断のまま' ((Get-Row 'running').eff -eq 'stopped') (Get-Row 'running').eff
    Add-Log $userLine
    Check '28-i' '次の指示の行が来れば実行中' ((Get-Row 'running').eff -eq 'running') (Get-Row 'running').eff
    Add-Log $markTool
    Check '28-j' '「for tool use」の印も中断' ((Get-Row 'running').eff -eq 'stopped') (Get-Row 'running').eff
    Add-Log $asstLine
    Check '28-k' 'Claude の返答が来れば実行中' ((Get-Row 'running').eff -eq 'running') (Get-Row 'running').eff

    # 本文に書かれた印は当たらない
    Add-Log '{"type":"user","message":{"role":"user","content":"ログに \"text\":\"[Request interrupted by user]\" とある"}}'
    Check '28-l' '本文に引用された印は中断にしない' ((Get-Row 'running').eff -eq 'running') (Get-Row 'running').eff
    Add-Log '{"type":"api-request-blob","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}'
    Check '28-m' 'API の記録の行は中断にしない' ((Get-Row 'running').eff -eq 'running') (Get-Row 'running').eff
    Add-Log '{"parentUuid":"p","type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]},"sessionId":"x"}'
    $o = Get-Row 'running'
    Check '28-n' '時刻の無い印でも中断（時刻は空のまま）' ($o.eff -eq 'stopped' -and -not $o.finished) ($o.eff + '/' + $o.finished)
    Add-Log $userLine

    # 書きかけの行、前回の終わりをまたぐ行
    $half = $mark.Substring(0, 60)
    [System.IO.File]::AppendAllText($log, $half, $script:utf8NoBom)
    Check '28-o' '書きかけの印では変えない' ((Get-Row 'running').eff -eq 'running') (Get-Row 'running').eff
    Add-Log $mark.Substring(60)
    Check '28-p' '続きが届けば中断' ((Get-Row 'running').eff -eq 'stopped') (Get-Row 'running').eff

    # 起動し直し（覚えた値が無い）でも読める
    $script:bridgeCache = @{}
    Check '28-q' '読み直しても中断' ((Get-Row 'running').eff -eq 'stopped') (Get-Row 'running').eff
    Add-Log $userLine
    $script:bridgeCache = @{}
    Check '28-r' '読み直しても、次の指示のあとは実行中' ((Get-Row 'running').eff -eq 'running') (Get-Row 'running').eff

    # 通知と共有
    $now = Get-Date
    $prev = @{}
    $null = @(Get-Notifications @(Make-Session 'a' 'running' 'u0') $prev $true $now)
    $n = @(Get-Notifications @(Make-Session 'a' 'stopped' 'u0') $prev $false $now)
    Check '28-s' '実行中→中断：知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)
    Initialize-Confirmed (Join-Path $d 'confirmed.json') $now
    Check '28-t' '中断は確認済みにならない' (-not (Test-Confirmed (Make-Session 'a' 'stopped' 'u0' @{ finished = $now.ToString('o') })))
    $json = New-SnapshotJson 'PC-A' @(Make-Session 'a' 'stopped' 'u0' @{ finished = '2026-11-05T14:48:14' }) 60 $now
    $o = @(($json | ConvertFrom-Json).sessions)[0]
    Check '28-u' '共有のファイルに中断と時刻が入る' ($o.eff -eq 'stopped' -and $o.finished -ceq '2026-11-05T14:48:14') $json
    Check '28-v' '中断は動いているものに数えない' ($script:ActiveEffs -notcontains 'stopped')
    $snap = [pscustomobject]@{ pc = 'PC-B'; publishedAt = $now; stale = $true; sessions = @(Make-Session 'c' 'stopped') }
    Check '28-w' '連絡が途絶えても中断は中断のまま' (@(Get-RemoteItems @($snap))[0].eff -eq 'stopped')

    # コマンドの行（/model など）は会話の行に数えない
    Add-Log $mark
    Check '28-x' 'コマンドの前は中断' ((Get-Row 'running').eff -eq 'stopped') (Get-Row 'running').eff
    Add-Log '{"parentUuid":"p","isMeta":true,"type":"user","message":{"role":"user","content":"<local-command-caveat>Caveat</local-command-caveat>"},"timestamp":"2026-11-05T05:50:00.000Z"}'
    Add-Log '{"parentUuid":"p","type":"user","message":{"role":"user","content":"<command-name>/model</command-name>\n            <command-message>model</command-message>\n            <command-args>x</command-args>"},"timestamp":"2026-11-05T05:50:00.000Z"}'
    Add-Log '{"parentUuid":"p","type":"user","message":{"role":"user","content":"<local-command-stdout>Set model</local-command-stdout>"},"timestamp":"2026-11-05T05:50:00.000Z"}'
    Check '28-y' '/model の行では中断のまま' ((Get-Row 'running').eff -eq 'stopped') (Get-Row 'running').eff
    $script:bridgeCache = @{}
    Check '28-z' '読み直しても /model の行では中断のまま' ((Get-Row 'running').eff -eq 'stopped') (Get-Row 'running').eff
    Add-Log '{"parentUuid":"p","type":"user","message":{"role":"user","content":"<command-name> について教えて"},"timestamp":"2026-11-05T05:51:00.000Z"}'
    Add-Log $userLine
    Check '28-aa' 'コマンドの行のあとに指示が来れば実行中' ((Get-Row 'running').eff -eq 'running') (Get-Row 'running').eff
    Add-Log $mark
    Add-Log '{"parentUuid":"p","type":"user","message":{"role":"user","content":"<command-message>skill</command-message>\n<command-name>/skill</command-name>"},"timestamp":"2026-11-05T05:52:00.000Z"}'
    Add-Log $asstLine
    Check '28-ab' 'スキルのコマンドは返答の行で実行中' ((Get-Row 'running').eff -eq 'running') (Get-Row 'running').eff

    # 1 回の読みで 1MB を超える行が届く
    $big = 'あ' * 600000
    Add-Log $mark
    $null = Get-Row 'running'
    Add-Log ('{"parentUuid":"p","type":"user","message":{"role":"user","content":[{"type":"text","text":"' + $big + '"}]},"timestamp":"2026-11-05T05:53:00.000Z"}')
    Check '28-ac' '中断のあと 1MB を超える指示が届けば実行中' ((Get-Row 'running').eff -eq 'running') (Get-Row 'running').eff
    Add-Log $mark
    $null = Get-Row 'running'
    Add-Log ('{"type":"api-request-blob","data":"' + $big + '"}')
    Check '28-ad' '中断のあと 1MB を超える API の記録が届いても中断のまま' ((Get-Row 'running').eff -eq 'stopped') (Get-Row 'running').eff
    Add-Log ('{"type":"api-request-blob","data":"' + ('あ' * 6000000) + '"}')
    Check '28-ae' '16MB を超えて増えたら読み飛ばした分があるので実行中' ((Get-Row 'running').eff -eq 'running') (Get-Row 'running').eff
}

Section 29 '指示の先頭に付くお知らせ（system-reminder）' {
    $rem = "<system-reminder>`nThe session `"x`" finished a turn.`n</system-reminder>"
    Check '29-a' 'お知らせを外し、人の指示を残す' ((Format-Prompt ($rem + "`n`n普通に発言")) -ceq '普通に発言') (Format-Prompt ($rem + "`n`n普通に発言"))
    Check '29-b' '2 つ続いても外す' ((Format-Prompt ($rem + "`n" + $rem + "`n指示")) -ceq '指示') (Format-Prompt ($rem + "`n" + $rem + "`n指示"))
    Check '29-c' '残りが自動の連絡なら空' ((Format-Prompt ($rem + "`n<side-sessions-event>x</side-sessions-event>")) -ceq '') (Format-Prompt ($rem + "`n<side-sessions-event>x</side-sessions-event>"))
    Check '29-d' 'お知らせだけなら空' ((Format-Prompt $rem) -ceq '') (Format-Prompt $rem)
    Check '29-e' 'お知らせのあとの貼り付けもタグを外す' ((Format-Prompt ($rem + "`n<pasted_content id=`"a`">`n中身`n</pasted_content id=`"a`">")) -ceq '中身') (Format-Prompt ($rem + "`n<pasted_content id=`"a`">`n中身`n</pasted_content id=`"a`">"))
    Check '29-f' 'お知らせのあとのコマンドも /名前 に戻す' ((Format-Prompt ($rem + "`n<command-name>/exit</command-name>")) -ceq '/exit') (Format-Prompt ($rem + "`n<command-name>/exit</command-name>"))
    $talk = '<system-reminder> タグについて教えて'
    Check '29-g' '閉じていないタグの文は消さない' ((Format-Prompt $talk) -ceq $talk) (Format-Prompt $talk)
    $mid = "指示の途中に <system-reminder>x</system-reminder> と書いた"
    Check '29-h' '文の途中のタグは消さない' ((Format-Prompt $mid) -ceq $mid) (Format-Prompt $mid)

    $prof = New-TempDir 'reminder-profile'
    $stateDir = Join-Path $prof '.claude-taskboard\state'
    function Send-Reminder([string]$text) {
        $json = (([pscustomobject]@{ session_id = 'r1'; cwd = 'D:\x'; hook_event_name = 'UserPromptSubmit'; prompt = $text }) | ConvertTo-Json).Replace('\u003c', '<').Replace('\u003e', '>').Replace('\u0027', "'").Replace('\u0026', '&')
        $null = Invoke-Hook $prof $json
        return (Read-Json (Join-Path $stateDir 'r1.json'))
    }
    $o = Send-Reminder ($rem + "`n`n最初の指示")
    Check '29-i' 'フック：お知らせ付きの人の指示を、お知らせなしで残す' ($o.prompt -ceq '最初の指示' -and $o.status -eq 'running') $o.prompt
    $o = Send-Reminder ($rem + "`n<side-sessions-event>x</side-sessions-event>")
    Check '29-j' 'フック：お知らせ付きの自動の連絡では前の指示を残す' ($o.prompt -ceq '最初の指示' -and $o.status -eq 'running') $o.prompt
    $o = Send-Reminder ($rem + "`n<cross-session-message from=`"a`">x</cross-session-message>")
    Check '29-k' 'フック：別のセッションからの連絡でも前の指示を残す' ($o.prompt -ceq '最初の指示') $o.prompt
    $o = Send-Reminder $rem
    Check '29-l' 'フック：お知らせだけなら前の指示を残す' ($o.prompt -ceq '最初の指示' -and $o.status -eq 'running') $o.prompt
    $o = Send-Reminder '<system-reminder> について教えて'
    Check '29-m' 'フック：閉じていないタグの文は人の指示' ($o.prompt -ceq '<system-reminder> について教えて') $o.prompt
}

Section 30 '切れたセッションの回復' {
    $prof = New-TempDir 'revive-profile'; $share = New-TempDir 'revive-share'
    $stateDir = Join-Path $prof '.claude-taskboard\state'
    $hostA = 'local_0a1b2c3d-1111-2222-3333-444455556666'

    # --- フックが Windows アプリのセッションの ID を記録する ---
    function Invoke-HookEnv([string]$json, [string]$hostId) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $appDir 'taskboard-hook.ps1') + '"'
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['USERPROFILE'] = $prof
        $psi.EnvironmentVariables['CLAUDE_CODE_HOST_SESSION_ID'] = $hostId
        $p = [System.Diagnostics.Process]::Start($psi)
        $null = $p.StandardError.ReadToEndAsync(); $null = $p.StandardOutput.ReadToEndAsync()
        $bytes = $script:utf8NoBom.GetBytes($json)
        $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length); $p.StandardInput.Close()
        if (-not $p.WaitForExit(30000)) { $p.Kill(); throw 'フックが30秒で終わらない' }
    }
    $ev = '{"session_id":"h1","cwd":"D:\\x","hook_event_name":"SessionStart"}'
    Invoke-HookEnv $ev $hostA
    Check '30-a' 'フック：local_ の ID を host に記録する' ((Read-Json (Join-Path $stateDir 'h1.json')).host -ceq $hostA) (Read-Json (Join-Path $stateDir 'h1.json')).host
    Invoke-HookEnv $ev ''
    Check '30-b' 'フック：ID が無いときは前の値を残す' ((Read-Json (Join-Path $stateDir 'h1.json')).host -ceq $hostA) (Read-Json (Join-Path $stateDir 'h1.json')).host
    Invoke-HookEnv '{"session_id":"h2","cwd":"D:\\x","hook_event_name":"SessionStart"}' 'local_../../evil'
    Check '30-c' 'フック：形の違う値は記録しない' ([string](Read-Json (Join-Path $stateDir 'h2.json')).host -eq '') (Read-Json (Join-Path $stateDir 'h2.json')).host

    $now = Get-Date
    $doneA = Join-Path $prof 'revive-done-A.json'
    $doneB = Join-Path $prof 'revive-done-B.json'

    # --- 頼む側（PC-B）：共有フォルダの自分のファイルに書く ---
    Initialize-Revive $share 'PC-B' $doneB $now
    $row = Make-Session 's1' 'ended' 'u1' @{ pc = 'PC-A'; remote = $true; title = '在庫アプリ' }
    Check '30-d' '終了の行は回復できる' (Test-ReviveAllowed $row)
    Check '30-e' '実行中・許可待ち・裏で作業中の行は回復できない' (-not (Test-ReviveAllowed (Make-Session 'x' 'running' 'u' @{ title = 't' })) -and -not (Test-ReviveAllowed (Make-Session 'x' 'permission' 'u' @{ title = 't' })) -and -not (Test-ReviveAllowed (Make-Session 'x' 'background' 'u' @{ title = 't' })))
    Check '30-f' 'セッション名が無い行・チャットの行は回復できない' (-not (Test-ReviveAllowed (Make-Session 'x' 'done' 'u' @{ title = '' })) -and -not (Test-ReviveAllowed (Make-Session 'x' 'chatdone' 'u' @{ title = 't'; kind = 'chat' })))
    $req = Add-ReviveRequest $row $now
    $fileB = Join-Path $share 'revive-PC-B.json'
    $d = Read-Json $fileB
    Check '30-g' '頼みのファイルに書く' ((Test-Path -LiteralPath $fileB) -and $d.from -eq 'PC-B' -and @($d.requests).Count -eq 1 -and $d.requests[0].id -eq $req.id -and $d.requests[0].target -eq 'PC-A' -and $d.requests[0].session_id -eq 's1') (Read-Utf8 $fileB)
    Check '30-h' '一時ファイルが残らない' (@(Get-ChildItem -LiteralPath $share -Filter '~revive-*' -Force).Count -eq 0)
    $st = Get-ReviveStatus $row @() $now
    Check '30-i' '返事が来るまでは「頼みました」' ($st.code -eq 'requested' -and $st.text -like '*頼みました*') $st.text
    $sentB = @($script:reviveSent)

    # --- セッションのある PC（PC-A）：頼みを拾う ---
    # 余計な頼みも混ぜる：ほかの PC あて・古い・ID の形が違う・競合コピーのファイル・送る文を入れたもの
    $other = [pscustomobject][ordered]@{ version = 1; from = 'PC-C'; requests = @(
            [pscustomobject]@{ id = [guid]::NewGuid().ToString(); target = 'PC-B'; session_id = 's1'; title = 't'; at = $now.ToString('o') },
            [pscustomobject]@{ id = [guid]::NewGuid().ToString(); target = 'PC-A'; session_id = 's1'; title = 't'; at = $now.AddMinutes(-20).ToString('o') },
            [pscustomobject]@{ id = 'bad-id'; target = 'PC-A'; session_id = 's1'; title = 't'; at = $now.ToString('o') }
        ) } | ConvertTo-Json -Depth 4
    Write-Utf8 (Join-Path $share 'revive-PC-C.json') $other
    Write-Utf8 (Join-Path $share 'revive-PC-D (競合コピー).json') (([pscustomobject]@{ requests = @([pscustomobject]@{ id = [guid]::NewGuid().ToString(); target = 'PC-A'; session_id = 's1'; at = $now.ToString('o') }) }) | ConvertTo-Json -Depth 4)
    $raw = Read-Utf8 $fileB
    Write-Utf8 $fileB ($raw -replace '"session_id":\s*"s1"', '"session_id": "s1", "text": "rm -rf", "host": "local_ffffffff-ffff-ffff-ffff-ffffffffffff"')

    Initialize-Revive $share 'PC-A' $doneA $now
    $pend = @(Get-PendingRevives $share 'PC-A' $now)
    Check '30-j' 'この PC あての新しい頼みだけ拾う' ($pend.Count -eq 1 -and $pend[0].id -eq $req.id -and $pend[0].from -eq 'PC-B') (($pend | ForEach-Object { $_.id + '/' + $_.from }) -join ',')

    # --- 頼みを確かめる ---
    $local = @(
        (Make-Session 's1' 'ended' 'u1' @{ title = '在庫アプリ'; host = $hostA }),
        (Make-Session 's2' 'running' 'u1' @{ title = '動いている' }),
        (Make-Session 's3' 'done' 'u1' @{ title = '' })
    )
    $r = [pscustomobject]@{ id = 'x'; session_id = 'nothing' }
    Check '30-k' '無いセッションは not_found' ((Test-ReviveRequest $r $local $now).code -eq 'not_found')
    $r = [pscustomobject]@{ id = 'x'; session_id = 's2' }
    Check '30-l' '動いているセッションは busy' ((Test-ReviveRequest $r $local $now).code -eq 'busy')
    foreach ($e in 'permission', 'background') {
        Check "30-l-$e" "$e は busy" ((Test-ReviveRequest $r @(Make-Session 's2' $e 'u1' @{ title = 't' }) $now).code -eq 'busy')
    }
    $r = [pscustomobject]@{ id = 'x'; session_id = 's3' }
    Check '30-m' 'セッション名が無いと no_title' ((Test-ReviveRequest $r $local $now).code -eq 'no_title')
    foreach ($e in 'done', 'idle', 'stopped', 'ended', 'confirmed') {
        $t = Test-ReviveRequest ([pscustomobject]@{ id = 'x'; session_id = 's1' }) @(Make-Session 's1' $e 'u1' @{ title = 't' }) $now
        Check "30-n-$e" "$e は送ってよい" ($t.code -eq '' -and $t.item.session_id -eq 's1') $t.code
    }

    # --- 打ち込みの係（本物の代わりに、頼みの中身を写して結果を書く台本） ---
    $fakeDir = New-TempDir 'revive-fake'
    $fakeOk = Join-Path $fakeDir 'fake-ok.ps1'
    Write-Utf8 $fakeOk "param([string]`$RequestFile, [string]`$ResultFile)`r`nCopy-Item -LiteralPath `$RequestFile -Destination (`$RequestFile + '.seen')`r`n[System.IO.File]::WriteAllText(`$ResultFile, '{`"code`":`"sent`",`"detail`":`"`"}')`r`n"
    $workDir = Join-Path $prof '.claude-taskboard\revive'
    Step-Revive $local $share 'PC-A' $fakeOk $workDir $now
    Check '30-o' '打ち込みの係を起動する' ($null -ne $script:reviveWorker -and $script:reviveWorker.req.id -eq $req.id)
    $res = @(Get-ReviveResults $now)
    Check '30-p' '打ち込み中は working を返す' ($res.Count -eq 1 -and $res[0].code -eq 'working' -and $res[0].id -eq $req.id) (($res | ForEach-Object { $_.code }) -join ',')
    Check '30-q' '打ち込み中の頼みは、もう一度は拾わない' (@(Get-PendingRevives $share 'PC-A' $now).Count -eq 0)
    $null = $script:reviveWorker.proc.WaitForExit(30000)
    $seenFile = $script:reviveWorker.requestFile + '.seen'
    Step-Revive $local $share 'PC-A' $fakeOk $workDir $now
    $seen = Read-Json $seenFile
    Check '30-r' '送る文・ID・名前は自分の状態から決める（頼みのファイルの値は使わない）' ($seen.text -ceq $script:ReviveText -and $seen.host -ceq $hostA -and $seen.title -ceq '在庫アプリ') (Read-Utf8 $seenFile)
    Check '30-s' '終わったら結果を記録する' ($null -eq $script:reviveWorker -and $script:reviveDone[$req.id].code -eq 'sent' -and $script:reviveDone[$req.id].from -eq 'PC-B') ($script:reviveDone[$req.id] | ConvertTo-Json -Compress)
    Check '30-t' '頼みと結果の一時ファイルを消す' (@(Get-ChildItem -LiteralPath $workDir -Filter '*.json' -ErrorAction SilentlyContinue).Count -eq 0) ((Get-ChildItem -LiteralPath $workDir -Name) -join ',')
    Check '30-u' '扱った頼みは保存する' ((Test-Path -LiteralPath $doneA) -and (Read-Json $doneA).($req.id).code -eq 'sent')

    # --- 結果を snapshot で返し、頼んだ PC で読む ---
    Reset-Publisher
    Publish-Snapshot $share 'PC-A' $local $now @(Get-ReviveResults $now)
    $snapA = Read-Json (Join-Path $share 'snapshot-PC-A.json')
    Check '30-v' 'snapshot に結果を載せる' (@($snapA.revive).Count -eq 1 -and $snapA.revive[0].id -eq $req.id -and $snapA.revive[0].code -eq 'sent') (Read-Utf8 (Join-Path $share 'snapshot-PC-A.json'))
    $doneAState = $script:reviveDone
    Initialize-Revive $share 'PC-B' $doneB $now
    # 起動し直して戻した頼みは、通知を出し済みとして扱う
    Check '30-w' '自分の頼みを共有フォルダのファイルから戻す' ($script:reviveSent.Count -eq 1 -and $script:reviveSent[0].id -eq $req.id -and $script:reviveSent[0].shown)
    $script:reviveSent[0].shown = $false
    $snaps = @(Read-RemoteSnapshots $share 'PC-B' $now)
    $snapRead = @($snaps | Where-Object { $_.pc -eq 'PC-A' })[0]
    Check '30-x' 'ほかの PC の snapshot から結果を読む' (@($snapRead.revive).Count -eq 1)
    $st = Get-ReviveStatus $row $snaps $now
    Check '30-y' '頼んだ PC で「送りました」と出る' ($st.code -eq 'sent' -and $st.text -like '*送りました*') $st.text
    $n1 = @(Get-ReviveNotices $snaps $now)
    $n2 = @(Get-ReviveNotices $snaps $now)
    Check '30-z' '結果の通知は一度だけ' ($n1.Count -eq 1 -and $n1[0].code -eq 'sent' -and $n2.Count -eq 0) ("{0}/{1}" -f $n1.Count, $n2.Count)
    $snapOld = [pscustomobject]@{ pc = 'PC-A'; revive = @() }
    $st = Get-ReviveStatus $row @($snapOld) $now.AddMinutes(20)
    Check '30-aa' '返事が来ないまま時間がたつと timeout' ($st.code -eq 'timeout') $st.code
    $st = Get-ReviveStatus (Make-Session 's1' 'ended' 'u1' @{ pc = 'PC-X' }) $snaps $now
    Check '30-ab' 'ほかの PC の同じ ID の行には出さない' ($null -eq $st)
    $bad = [pscustomobject]@{ pc = 'PC-A'; revive = @([pscustomobject]@{ id = $req.id; code = '<script>'; detail = '' }) }
    $st = Get-ReviveStatus $row @($bad) $now
    Check '30-ac' '知らない結果の印は error として出す' ($st.code -eq 'error') $st.code

    # --- 5分に1回まで・起動し直したあとも同じ頼みを二度扱わない ---
    Initialize-Revive $share 'PC-A' $doneA $now.AddMinutes(1)
    Check '30-ad' '起動し直しても、扱った頼みは拾わない' (@(Get-PendingRevives $share 'PC-A' $now.AddMinutes(1)).Count -eq 0)
    $r2 = [pscustomobject]@{ id = [guid]::NewGuid().ToString(); session_id = 's1'; from = 'PC-B' }
    Check '30-ae' '送ってから5分のうちは too_soon' ((Test-ReviveRequest $r2 $local $now.AddMinutes(4)).code -eq 'too_soon')
    Check '30-af' '5分たてば送ってよい' ((Test-ReviveRequest $r2 $local $now.AddMinutes(6)).code -eq '')

    # --- 打ち込みの係が終わらない・結果を書かない ---
    $fakeSleep = Join-Path $fakeDir 'fake-sleep.ps1'
    Write-Utf8 $fakeSleep "param([string]`$RequestFile, [string]`$ResultFile)`r`nStart-Sleep -Seconds 60`r`n"
    $fakeCrash = Join-Path $fakeDir 'fake-crash.ps1'
    Write-Utf8 $fakeCrash "param([string]`$RequestFile, [string]`$ResultFile)`r`nexit 3`r`n"
    $t0 = $now.AddMinutes(10)
    Initialize-Revive $share 'PC-A' (Join-Path $prof 'revive-done-A2.json') $t0
    $q = @{ id = [guid]::NewGuid().ToString(); session_id = 's1'; from = 'PC-B' }
    Start-ReviveWorker $q $local[0] $fakeSleep $workDir $t0
    $proc = $script:reviveWorker.proc
    Update-ReviveWorker $t0.AddSeconds(5)
    Check '30-ag' '時間内なら待つ' ($null -ne $script:reviveWorker)
    Update-ReviveWorker $t0.AddSeconds($script:ReviveWorkerTimeoutSec + 1)
    $null = $proc.WaitForExit(5000)
    Check '30-ah' '時間がかかりすぎたら止めて error' ($null -eq $script:reviveWorker -and $script:reviveDone[$q.id].code -eq 'error' -and $proc.HasExited) ($script:reviveDone[$q.id] | ConvertTo-Json -Compress)
    $q = @{ id = [guid]::NewGuid().ToString(); session_id = 's1'; from = 'PC-B' }
    Start-ReviveWorker $q $local[0] $fakeCrash $workDir $t0
    $null = $script:reviveWorker.proc.WaitForExit(30000)
    Update-ReviveWorker $t0
    Check '30-ai' '結果を書かずに終わったら error' ($script:reviveDone[$q.id].code -eq 'error' -and $script:reviveDone[$q.id].detail) ($script:reviveDone[$q.id] | ConvertTo-Json -Compress)
    # 画面のロック中（2026-11-12）：locked はそのまま受け取り、知らせの文もある
    $fakeLocked = Join-Path $fakeDir 'fake-locked.ps1'
    Write-Utf8 $fakeLocked "param([string]`$RequestFile, [string]`$ResultFile)`r`n[System.IO.File]::WriteAllText(`$ResultFile, '{`"code`":`"locked`",`"detail`":`"lock`"}')`r`n"
    $q = @{ id = [guid]::NewGuid().ToString(); session_id = 's1'; from = 'PC-B' }
    Start-ReviveWorker $q $local[0] $fakeLocked $workDir $t0
    $null = $script:reviveWorker.proc.WaitForExit(30000)
    Update-ReviveWorker $t0
    Check '30-ai-2' 'ロック中は locked のまま記録する' ($script:reviveDone[$q.id].code -eq 'locked' -and $script:reviveDone[$q.id].detail -eq 'lock' -and $script:ReviveMessages['locked']) ($script:reviveDone[$q.id] | ConvertTo-Json -Compress)

    # --- この PC の行への回復（共有フォルダが無くても動く） ---
    Initialize-Revive '' 'PC-A' (Join-Path $prof 'revive-done-A3.json') $now
    $mine = Make-Session 's1' 'ended' 'u1' @{ title = '在庫アプリ'; host = $hostA; pc = 'PC-A' }
    $q = Add-ReviveRequest $mine $now
    Step-Revive @($mine) '' 'PC-A' $fakeOk $workDir $now
    $st = Get-ReviveStatus $mine @() $now
    Check '30-aj' 'この PC の行も、打ち込み中と出る' ($st.code -eq 'working') $st.code
    $null = $script:reviveWorker.proc.WaitForExit(30000)
    Step-Revive @($mine) '' 'PC-A' $fakeOk $workDir $now
    $st = Get-ReviveStatus $mine @() $now
    Check '30-ak' 'この PC の行も、結果が出る' ($st.code -eq 'sent') $st.code
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
}

Section 31 'チャンネルで呼ばれたときの指示（<wake …>）' {
    # 2026-11-06 に実際に届いた形（ID は差し替え）
    $wake = @"
<wake reason="mention" current-time="2026-11-06T21:49:20Z">
  <project id="chan_X" type="project">
    <message trigger="true" from="human" trust="principal" author-id="user_X" id="cmsg_X" sent-at="2026-11-06T21:49:06Z" mention="true">今週の作業の記録を読んで、週報の下書きを作ってください。</message>
  </project>
</wake>
"@
    $want = '今週の作業の記録を読んで、週報の下書きを作ってください。'
    Check '31-a' '人の発言の中身だけを出す' ((Format-Prompt $wake) -ceq $want) (Format-Prompt $wake)
    $two = "<wake reason=`"mention`">`n<message from=`"human`">一つ目</message>`n<message from=`"bot`">機械の文</message>`n<message from=`"human`">二つ目 &lt;b&gt; &amp;</message>`n</wake>"
    Check '31-b' '人の発言が2つなら両方、ほかの発言は出さない、&lt; などは戻す' ((Format-Prompt $two) -ceq "一つ目`n二つ目 <b> &") (Format-Prompt $two)
    $none = "<wake reason=`"schedule`">`n<message from=`"bot`">機械の文</message>`n</wake>"
    Check '31-c' '人の発言が無ければ空' ((Format-Prompt $none) -ceq '') (Format-Prompt $none)
    $rem = "<system-reminder>`nx`n</system-reminder>"
    Check '31-d' '先頭のお知らせを外してから見る' ((Format-Prompt ($rem + "`n" + $wake)) -ceq $want) (Format-Prompt ($rem + "`n" + $wake))
    $talk = 'wake の話：<wake> タグについて'
    Check '31-e' '文の途中の <wake> は変えない' ((Format-Prompt $talk) -ceq $talk) (Format-Prompt $talk)

    $prof = New-TempDir 'wake-profile'
    $stateDir = Join-Path $prof '.claude-taskboard\state'
    function Send-Wake([string]$text) {
        $json = (([pscustomobject]@{ session_id = 'w1'; cwd = 'D:\x'; hook_event_name = 'UserPromptSubmit'; prompt = $text }) | ConvertTo-Json).Replace('\u003c', '<').Replace('\u003e', '>').Replace('\u0027', "'").Replace('\u0026', '&')
        $null = Invoke-Hook $prof $json
        return (Read-Json (Join-Path $stateDir 'w1.json'))
    }
    $o = Send-Wake '最初の指示'
    $o = Send-Wake $wake
    Check '31-f' 'フック：人の発言の入った wake は指示として残す（読むときに中身にする）' ($o.status -eq 'running' -and (Format-Prompt $o.prompt) -ceq $want) $o.prompt
    $o = Send-Wake '次の指示'
    $o = Send-Wake $none
    Check '31-g' 'フック：人の発言の無い wake では前の指示を残す' ($o.prompt -ceq '次の指示' -and $o.status -eq 'running') $o.prompt
}

Section 32 '一覧の並び替え（Sort-Items）' {
    $merged = @(Merge-Items @(
        (Make-Session 'a' 'confirmed' '2026-11-07T01:00:00' @{ project = '101 アプリ開発' }),
        (Make-Session 'b' 'running' '2026-11-07T02:00:00' @{ project = 'utility-app' }),
        (Make-Session 'c' 'done' '2026-11-07T03:00:00' @{ project = '90 資料づくり' }),
        (Make-Session 'd' 'permission' '2026-11-07T04:00:00' @{ project = '' }),
        (Make-Session 'e' 'idle' '2026-11-07T05:00:00' @{ project = '10 見積' }),
        (Make-Session 'f' 'running' '2026-11-07T06:00:00' @{ project = '101 アプリ開発' }),
        (Make-Session 'g' 'ended' '2026-11-07T07:00:00' @{ project = 'Claude練習' }),
        (Make-Session 'h' 'done' '2026-11-07T08:00:00' @{ project = '101 アプリ開発' })
    ) @())
    $ids = { param($list) (@($list) | ForEach-Object { $_.session_id }) -join '' }
    $state = & $ids $merged
    Check '32-a' 'いつもの並び（状態の順）' ($state -ceq 'dfbhceag') $state
    $s = & $ids (Sort-Items $merged 'state')
    Check '32-b' 'state は並びを変えない' ($s -ceq $state) $s
    $p = & $ids (Sort-Items $merged 'project')
    # 10 見積 → 90 資料づくり → 101 アプリ開発（実行中 f → 完了 h → 確認済み a）→ Claude練習 → utility-app → 名前なし
    Check '32-c' 'プロジェクトの順。数字は数の大きさ、同じプロジェクトの中は状態の順、名前なしは最後' ($p -ceq 'ecfhagbd') $p
    $again = & $ids (Sort-Items $merged 'project')
    Check '32-d' 'プロジェクトの順にしても、元の一覧の並びは変わらない' ((& $ids $merged) -ceq $state -and $again -ceq $p) ((& $ids $merged) + ' / ' + $again)
    Check '32-e' '空の一覧' (@(Sort-Items @() 'project').Count -eq 0)
    $one = @(Sort-Items @((Make-Session 'z' 'done')) 'project')
    Check '32-f' '1 行だけでも配列で返す' ($one.Count -eq 1 -and $one[0].session_id -eq 'z')
}

Section 33 '携帯版（web/public）が書く回復の頼みを受け付ける' {
    $share = New-TempDir 'mobile-share'
    $prof = New-TempDir 'mobile-profile'
    # 携帯版の core.js の mergeRequestFile と同じ形。時刻は toISOString（UTC・ミリ秒3桁・Z）、JSON.stringify(…, null, 2)
    $now = Get-Date
    $id = [guid]::NewGuid().ToString()
    $atUtc = $now.AddMinutes(-1).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'")
    $json = "{`n  `"version`": 1,`n  `"from`": `"MOBILE`",`n  `"requests`": [`n    {`n      `"id`": `"$id`",`n      `"target`": `"PC-A`",`n      `"session_id`": `"s1`",`n      `"title`": `"月末 請求書作成`",`n      `"at`": `"$atUtc`"`n    }`n  ]`n}"
    [System.IO.File]::WriteAllText((Join-Path $share 'revive-MOBILE.json'), $json, (New-Object System.Text.UTF8Encoding($false)))
    Initialize-Revive $share 'PC-A' (Join-Path $prof 'revive-done.json') $now
    $pend = @(Get-PendingRevives $share 'PC-A' $now)
    Check '33-a' '携帯の頼みを拾う（from は MOBILE）' ($pend.Count -eq 1 -and $pend[0].id -eq $id -and $pend[0].from -eq 'MOBILE') (($pend | ForEach-Object { $_.id + '/' + $_.from }) -join ',')
    $at = [datetime]$pend[0].at
    Check '33-b' 'UTC の時刻を正しく読む（15 分の期限の判定に使う）' ([Math]::Abs(($at - $now.AddMinutes(-1)).TotalSeconds) -lt 2) ($at.ToString('o'))
    $old = $now.AddMinutes(-16).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'")
    [System.IO.File]::WriteAllText((Join-Path $share 'revive-MOBILE.json'), $json.Replace($atUtc, $old), (New-Object System.Text.UTF8Encoding($false)))
    $script:reviveFileCache = @{}
    Check '33-c' '16 分前の頼みは拾わない' (@(Get-PendingRevives $share 'PC-A' $now).Count -eq 0)
}

Section 34 '確認済みのセッションを開き直しても確認済みのまま（フックを実際に動かす）' {
    $prof = New-TempDir 'profile'
    $stateDir = Join-Path $prof '.claude-taskboard\state'
    $script:confirmedFile = Join-Path (New-TempDir 'viewer') 'confirmed.json'
    $script:confirmed = @{}
    $script:hidden = @{}
    $common = @{ session_id = 'reopen-1'; cwd = 'D:\現場\開き直し' }
    $null = Invoke-Hook $prof (([pscustomobject](@{ hook_event_name = 'UserPromptSubmit'; prompt = '直して' } + $common)) | ConvertTo-Json)
    Start-Sleep -Milliseconds 50
    $null = Invoke-Hook $prof (([pscustomobject](@{ hook_event_name = 'Stop'; last_assistant_message = '直しました' } + $common)) | ConvertTo-Json)
    $items = @(Read-LocalStates $stateDir 'PC-A')
    Add-Confirmed $items[0] (Get-Date)
    $m = @(Merge-Items $items @())
    Check '34-a' '完了を確認すると確認済み' ($m[0].eff -eq 'confirmed') $m[0].eff

    # アプリの起動し直しなどで開き直す（SessionStart）
    Start-Sleep -Milliseconds 50
    $null = Invoke-Hook $prof (([pscustomobject](@{ hook_event_name = 'SessionStart'; source = 'resume' } + $common)) | ConvertTo-Json)
    $items = @(Read-LocalStates $stateDir 'PC-A')
    Check '34-b' '状態ファイルは待機中で、finished は残る' ($items[0].status -eq 'idle' -and $items[0].finished) ("status=" + $items[0].status)
    $idle = Make-Session 'other-idle' 'idle' '2000-01-01T00:00:00'
    $m = @(Merge-Items @($items + $idle) @())
    Check '34-c' '開き直しても確認済みのまま、待機中より下' ($m.Count -eq 2 -and $m[0].session_id -eq 'other-idle' -and $m[1].eff -eq 'confirmed') (($m | ForEach-Object { $_.session_id + ':' + $_.eff }) -join ',')

    # 新しい指示を出すと実行中、次の完了は未確認
    Start-Sleep -Milliseconds 50
    $null = Invoke-Hook $prof (([pscustomobject](@{ hook_event_name = 'UserPromptSubmit'; prompt = 'もう一つ' } + $common)) | ConvertTo-Json)
    $m = @(Merge-Items @(Read-LocalStates $stateDir 'PC-A') @())
    Check '34-d' '新しい指示で実行中' ($m[0].eff -eq 'running') $m[0].eff
    Start-Sleep -Milliseconds 50
    $null = Invoke-Hook $prof (([pscustomobject](@{ hook_event_name = 'SessionStart'; source = 'resume' } + $common)) | ConvertTo-Json)
    $null = Invoke-Hook $prof (([pscustomobject](@{ hook_event_name = 'Stop'; last_assistant_message = 'できました' } + $common)) | ConvertTo-Json)
    $m = @(Merge-Items @(Read-LocalStates $stateDir 'PC-A') @())
    Check '34-e' '次の完了は未確認' ($m[0].eff -eq 'done') $m[0].eff
}

Section 35 '完了をすべて確認済みにする（Confirm-AllDone）' {
    $d = New-TempDir 'viewer'
    $now = Get-Date
    $cf = Join-Path $d 'confirmed.json'
    Initialize-Confirmed $cf $now
    $f1 = $now.AddMinutes(-30).ToString('o'); $f2 = $now.AddMinutes(-5).ToString('o')
    $local = @(
        (Make-Session 'd1' 'done' 'u1' @{ finished = $f1 }),
        (Make-Session 'run' 'running' 'u1'),
        (Make-Session 'perm' 'permission' 'u1'),
        (Make-Session 'stop' 'stopped' 'u1' @{ finished = $f1 }),
        (Make-Session 'bg' 'background' 'u1'),
        (Make-Session 'idle' 'idle' 'u1')
    )
    $remote = @((Make-Session 'd2' 'done' 'u1' @{ finished = $f2; remote = $true; pc = 'PC-B' }), (Make-Session 'nofin' 'done' 'u1' @{ finished = '' }))
    $items = @(Merge-Items $local $remote)
    $n = Confirm-AllDone $items $now
    Check '35-a' '完了だけ数える（finished の無い完了は数えない）' ($n -eq 2) ("件数 " + $n)
    $m = @(Merge-Items $local $remote)
    $eff = @{}; foreach ($x in $m) { $eff[[string]$x.session_id] = [string]$x.eff }
    Check '35-b' 'この PC・ほかの PC の完了が確認済みになる' ($eff['d1'] -eq 'confirmed' -and $eff['d2'] -eq 'confirmed') (($m | ForEach-Object { $_.session_id + ':' + $_.eff }) -join ',')
    Check '35-c' '実行中・許可待ち・中断・裏で作業中・待機中は変わらない' ($eff['run'] -eq 'running' -and $eff['perm'] -eq 'permission' -and $eff['stop'] -eq 'stopped' -and $eff['bg'] -eq 'background' -and $eff['idle'] -eq 'idle') (($m | ForEach-Object { $_.session_id + ':' + $_.eff }) -join ',')
    $j = Read-Json $cf
    Check '35-d' 'confirmed.json に書く' ([string]$j.d1.finished -eq $f1 -and [string]$j.d2.finished -eq $f2) ("d1=" + $j.d1.finished)
    Check '35-e' '一時ファイルが残らない' (-not (Test-Path -LiteralPath ($cf + '.tmp')))
    $script:confirmed = @{}
    Initialize-Confirmed $cf $now
    Check '35-f' '読み直しても確認済みのまま' ((@(Merge-Items $local $remote) | Where-Object { $_.eff -eq 'confirmed' }).Count -eq 2)
    $n2 = Confirm-AllDone @(Merge-Items $local $remote) $now
    Check '35-g' '未確認の完了が無ければ 0 件' ($n2 -eq 0) ("件数 " + $n2)
    $script:confirmed = @{}
    $threw = $false
    try { $n3 = Confirm-AllDone @() $now } catch { $threw = $true }
    Check '35-h' '空の一覧でも例外が出ない' (-not $threw -and $n3 -eq 0)
    # 確認したあとにまた完了したら未確認に戻る
    Initialize-Confirmed $cf $now
    $again = Make-Session 'd1' 'done' 'u2' @{ finished = $now.ToString('o') }
    Check '35-i' '次の完了は未確認' (@(Merge-Items @($again) @())[0].eff -eq 'done')
}

Section 36 '裏で作業中のまま残った会話（終わらない待ちのコマンド）' {
    $prof = New-TempDir 'profile36'
    $stateDir = Join-Path $prof '.claude-taskboard\state'
    $logs = New-TempDir 'logs36'
    $tempRoot = New-TempDir 'claude-temp36'
    $script:ClaudeTempRoot = $tempRoot
    $now = Get-Date
    $old = $now.AddMinutes(-45)
    $sh = '{"id":"b1","type":"shell","status":"running","description":"Wait until both runs finish","command":"until false; do sleep 2; done"}'
    function Send-Hook([string]$sid, [string]$json) { $null = Invoke-Hook $prof $json }
    function Start-Turn([string]$sid, [string]$promptJson) {
        Send-Hook $sid ('{"session_id":"' + $sid + '","cwd":"C:\\work","hook_event_name":"UserPromptSubmit","prompt":' + $promptJson + '}')
    }
    function Stop-Turn([string]$sid, [string]$tasksJson) {
        $t = if ($tasksJson) { ',"background_tasks":' + $tasksJson } else { '' }
        Send-Hook $sid ('{"session_id":"' + $sid + '","cwd":"C:\\work","hook_event_name":"Stop","last_assistant_message":"終わりました"' + $t + '}')
    }
    # 状態ファイルの updated と会話ログを、指定の時刻にする（時間がたったことにする）
    function Set-Age([string]$sid, [datetime]$updated, [datetime]$logTime) {
        $f = Join-Path $stateDir ($sid + '.json')
        $j = Read-Json $f
        $tr = Join-Path $logs ($sid + '.jsonl')
        Write-Utf8 $tr ('{"type":"assistant","message":{"content":[{"type":"text","text":"終わりました"}]}}' + "`n")
        (Get-Item -LiteralPath $tr).LastWriteTime = $logTime
        $j.updated = $updated.ToString('o')
        $j | Add-Member -NotePropertyName transcript -NotePropertyValue $tr -Force
        Write-Utf8 $f ($j | ConvertTo-Json -Depth 5)
        return $tr
    }
    function Get-Item36([string]$sid) { return (@(Read-LocalStates $stateDir 'PC-A') | Where-Object { $_.session_id -eq $sid } | Select-Object -First 1) }

    # 1. サブエージェントの知らせで始まった回
    Start-Turn 'notice' '"Background (from the session that started this one):\n週報の下書きづくり"'
    Stop-Turn 'notice' ('[' + $sh + ']')
    Check '36-a' 'フック：知らせで始まった回も、裏のコマンドが残れば裏で作業中' ((Read-Json (Join-Path $stateDir 'notice.json')).status -eq 'background')
    $null = Set-Age 'notice' $old $old
    $o = Get-Item36 'notice'
    Check '36-b' '知らせで始まった回：30 分以上何も無ければ完了' ($o.eff -eq 'done' -and $o.bgIdle) ("eff=" + $o.eff)
    Check '36-c' '完了の時刻は最後の返事（updated）' ([string]$o.finished -eq $old.ToString('o')) ("finished=" + $o.finished)
    Check '36-d' '状態ファイルは書き換えない' ((Read-Json (Join-Path $stateDir 'notice.json')).status -eq 'background')

    # 2. 定期タスクで始まった回
    Start-Turn 'sched' '"<scheduled-task name=\"kabutrade-auto-loop\">This is an automated run of a scheduled task</scheduled-task>"'
    Stop-Turn 'sched' ('[' + $sh + ']')
    $null = Set-Age 'sched' $old $old
    $o = Get-Item36 'sched'
    Check '36-e' '定期タスクで始まった回：30 分以上何も無ければ完了' ($o.eff -eq 'done' -and $o.bgIdle) ("eff=" + $o.eff)

    # 裏の作業が無い Stop は、どちらで始まった回でもすぐ完了（今までどおり）
    Start-Turn 'notice2' '"Background (from the session that started this one): x"'
    Stop-Turn 'notice2' '[]'
    Start-Turn 'sched2' '"<scheduled-task name=\"a\">This is an automated run</scheduled-task>"'
    Stop-Turn 'sched2' ''
    Check '36-f' '裏の作業が無ければ、知らせ・定期タスクの回もすぐ完了' ((Get-Item36 'notice2').eff -eq 'done' -and (Get-Item36 'sched2').eff -eq 'done' -and -not (Get-Item36 'notice2').bgIdle)

    # 3. 本当に裏で動いている会話
    Start-Turn 'real1' '"試験して"'
    Stop-Turn 'real1' ('[' + $sh + ']')
    $tr = Set-Age 'real1' $old $old
    $subDir = Join-Path ([System.IO.Path]::ChangeExtension($tr, $null).TrimEnd('.')) 'subagents'
    New-Item -ItemType Directory -Path $subDir -Force | Out-Null
    Write-Utf8 (Join-Path $subDir 'agent-x.jsonl') '{}'
    Check '36-g' 'サブエージェントの記録が今も書かれていれば裏で作業中のまま' ((Get-Item36 'real1').eff -eq 'background') (Get-Item36 'real1').eff
    (Get-Item -LiteralPath (Join-Path $subDir 'agent-x.jsonl')).LastWriteTime = $old
    Check '36-h' 'サブエージェントの記録も古くなれば完了' ((Get-Item36 'real1').eff -eq 'done')

    Start-Turn 'real2' '"試験して"'
    Stop-Turn 'real2' ('[' + $sh + ']')
    $null = Set-Age 'real2' $old $old
    $tasks = Join-Path (Join-Path (Join-Path $tempRoot '64afde1f194ce8dd') 'real2') 'tasks'
    New-Item -ItemType Directory -Path $tasks -Force | Out-Null
    Write-Utf8 (Join-Path $tasks 'bxyz.output') '進み具合 50%'
    Check '36-i' '裏のコマンドの出力が今も書かれていれば裏で作業中のまま' ((Get-Item36 'real2').eff -eq 'background') (Get-Item36 'real2').eff
    (Get-Item -LiteralPath (Join-Path $tasks 'bxyz.output')).LastWriteTime = $old
    Check '36-j' '出力も古くなれば完了' ((Get-Item36 'real2').eff -eq 'done')

    Start-Turn 'real3' '"試験して"'
    Stop-Turn 'real3' ('[' + $sh + ']')
    $null = Set-Age 'real3' $now.AddMinutes(-10) $old
    Check '36-k' '最後の返事から 30 分たっていなければ裏で作業中のまま' ((Get-Item36 'real3').eff -eq 'background') (Get-Item36 'real3').eff
    $null = Set-Age 'real3' $old $now.AddMinutes(-5)
    Check '36-l' '会話ログが最近書かれていれば裏で作業中のまま' ((Get-Item36 'real3').eff -eq 'background') (Get-Item36 'real3').eff

    # 会話ログが無い（場所が分からない）古い裏で作業中は完了
    $f = Join-Path $stateDir 'nolog.json'
    Write-StateFile $stateDir @{ session_id = 'nolog'; status = 'background'; updated = $old.ToString('o'); background = 'x' }
    Check '36-m' '会話ログが無くても、古ければ完了' ((Get-Item36 'nolog').eff -eq 'done')

    # 共有・確認済み・知らせ
    $items = @(Read-LocalStates $stateDir 'PC-A')
    $json = New-SnapshotJson 'PC-A' $items 60 $now
    $s = @(($json | ConvertFrom-Json).sessions) | Where-Object { $_.session_id -eq 'notice' }
    Check '36-n' '共有のファイルでも完了で、印（bgIdle）と完了の時刻が入る' ($s.eff -eq 'done' -and $s.bgIdle -eq $true -and [string]$s.finished -eq $old.ToString('o')) ("eff=" + $s.eff + " bgIdle=" + $s.bgIdle)
    $r = @(Get-RemoteItems @([pscustomobject]@{ pc = 'PC-A'; publishedAt = $now; stale = $false; sessions = @($s) }))[0]
    Check '36-o' '読む側でも完了で印が残る' ($r.eff -eq 'done' -and $r.bgIdle) $r.eff
    $other = @(($json | ConvertFrom-Json).sessions) | Where-Object { $_.session_id -eq 'real3' }
    Check '36-p' '本当に動いている会話は共有のファイルでも裏で作業中、印なし' ($other.eff -eq 'background' -and -not $other.bgIdle) $other.eff

    Initialize-Confirmed (Join-Path (New-TempDir 'viewer36') 'confirmed.json') $now
    $o = Get-Item36 'notice'
    Add-Confirmed $o $now
    $m = @(Merge-Items @(Get-Item36 'notice') @())
    Check '36-q' '完了にした行は確認済みにでき、読み直しても確認済みのまま' ($m[0].eff -eq 'confirmed') $m[0].eff

    $prev = @{}
    $null = @(Get-Notifications @(Make-Session 'z' 'background' 'u1') $prev $true $now)
    $n = @(Get-Notifications @(Make-Session 'z' 'done' 'u1' @{ finished = $old.ToString('o'); bgIdle = $true }) $prev $false $now)
    Check '36-r' '裏で作業中→（30 分で）完了：完了の知らせが1回出る' ($n.Count -eq 1 -and $n[0].kind -eq 'done') ("件数 " + $n.Count)
    $n = @(Get-Notifications @(Make-Session 'z' 'done' 'u1' @{ finished = $old.ToString('o'); bgIdle = $true }) $prev $false $now)
    Check '36-s' '2回目は知らせない' ($n.Count -eq 0) ("件数 " + $n.Count)
}

Section 37 'リモート操作につながっていないセッションを開く（定期タスクの回など）' {
    $h = 'local_0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d'
    $local = Make-Session 'sched' 'background' 'u1' @{ host = $h }
    Check '37-a' 'この PC のセッションで bridge が無ければ local_… で開く' ((Get-SessionLink $local) -ceq ('claude://claude.ai/epitaxy/' + $h)) (Get-SessionLink $local)
    $both = Make-Session 'both' 'done' 'u1' @{ host = $h; bridge = 'cse_01ABC' }
    Check '37-b' 'bridge があればそちらを使う' ((Get-SessionLink $both) -ceq 'claude://claude.ai/code/session_01ABC') (Get-SessionLink $both)
    $remote = Make-Session 'r' 'done' 'u1' @{ host = $h; remote = $true }
    Check '37-c' 'ほかの PC のセッションは local_… で開かない' ((Get-SessionLink $remote) -ceq '') (Get-SessionLink $remote)
    foreach ($b in @('local_abc', 'local_0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d&x=1', 'LOCAL_0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d', "local_0a1b2c3d-4e5f-4a6b-8c7d-9e0f1a2b3c4d`n")) {
        Check '37-d' "決まった形でない host はリンクにしない（$($b.Trim())）" ((Get-SessionLink (Make-Session 'x' 'done' 'u1' @{ host = $b })) -ceq '')
    }
    # 共有のファイルには host を入れないので、読む側の PC では開かない
    $json = New-SnapshotJson 'PC-A' @($local) 60 (Get-Date)
    $r = @(Get-RemoteItems @([pscustomobject]@{ pc = 'PC-A'; publishedAt = (Get-Date); stale = $false; sessions = @(($json | ConvertFrom-Json).sessions) }))[0]
    Check '37-e' '読む側の PC では空' ((Get-SessionLink $r) -ceq '') (Get-SessionLink $r)
}

Section 38 '新しい版への入れ替え（release.json）' {
    $abc = Join-Path (New-TempDir 'sha38') 'abc.txt'
    Write-Utf8 $abc 'abc'
    Check '38-a' 'SHA256 が正しい' ((Get-FileSha256 $abc) -ceq 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad') (Get-FileSha256 $abc)

    $src = New-TempDir 'src38'
    $dst = New-TempDir 'dst38'
    $prof = New-TempDir 'prof38'
    New-Item -ItemType Directory -Path (Join-Path $prof '.claude-taskboard') -Force | Out-Null
    Write-Utf8 (Join-Path $src 'TaskBoard.ps1') 'new board'
    Write-Utf8 (Join-Path $src 'README.txt') 'new readme'
    Write-Utf8 (Join-Path $dst 'TaskBoard.ps1') 'old board'
    Write-Utf8 (Join-Path $dst 'README.txt') 'old readme'
    function Write-Rel([string]$dir, [string]$ver, [System.Collections.IDictionary]$files) {
        Write-Utf8 (Join-Path $dir 'release.json') (([pscustomobject]@{ version = $ver; files = [pscustomobject]$files }) | ConvertTo-Json -Depth 5)
    }
    $good = @{ 'TaskBoard.ps1' = (Get-FileSha256 (Join-Path $src 'TaskBoard.ps1')); 'README.txt' = (Get-FileSha256 (Join-Path $src 'README.txt')) }

    # 入れた元
    Check '38-b' 'source.txt が無ければ入れ替えない' ((Get-UpdateSource $dst $prof) -eq '')
    Write-Utf8 (Join-Path $dst 'source.txt') ($src + "`r`n")
    Check '38-c' 'source.txt の場所を読む' ((Get-UpdateSource $dst $prof) -eq $src) (Get-UpdateSource $dst $prof)
    $cfg = Join-Path $prof '.claude-taskboard\config.json'
    Write-Utf8 $cfg '{"autoUpdate": false}'
    Check '38-d' 'config.json の autoUpdate が false なら入れ替えない' ((Get-UpdateSource $dst $prof) -eq '')
    Write-Utf8 $cfg '{"autoUpdate": "false"}'
    Check '38-e' '文字の "false" は効かない（入れ替える）' ((Get-UpdateSource $dst $prof) -eq $src)
    Remove-Item -LiteralPath $cfg -Force
    Write-Utf8 (Join-Path $dst 'source.txt') (Join-Path $src 'no-such')
    Check '38-f' '元の場所が無ければ入れ替えない' ((Get-UpdateSource $dst $prof) -eq '')
    Write-Utf8 (Join-Path $dst 'source.txt') $dst
    Check '38-g' '元が自分の場所なら入れ替えない' ((Get-UpdateSource $dst $prof) -eq '')
    Write-Utf8 (Join-Path $dst 'source.txt') $src

    # 入れ替えてよいか
    Check '38-h' '元に release.json が無ければ入れ替えない' ($null -eq (Get-ReadyUpdate $src $dst))
    Write-Rel $src 'v2' $good
    $r = Get-ReadyUpdate $src $dst
    Check '38-i' '元のファイルが全部印と同じなら入れ替える' ($r -and $r.version -eq 'v2')
    Write-Rel $dst 'v2' $good
    Check '38-j' '入っている版と同じなら入れ替えない' ($null -eq (Get-ReadyUpdate $src $dst))
    Write-Rel $dst 'v1' $good
    Write-Utf8 (Join-Path $src 'README.txt') 'still syncing'
    Check '38-k' '印と違うファイルがあれば（同期の途中・直している途中）入れ替えない' ($null -eq (Get-ReadyUpdate $src $dst))
    Write-Utf8 (Join-Path $src 'README.txt') 'new readme'
    Write-Rel $src 'v2' (@{ 'TaskBoard.ps1' = $good['TaskBoard.ps1']; 'README.txt' = $good['README.txt']; 'missing.ps1' = 'aa' })
    Check '38-l' '印にあるファイルが元に無ければ入れ替えない' ($null -eq (Get-ReadyUpdate $src $dst))
    foreach ($bad in @('..\TaskBoard.ps1', 'sub\x.ps1', 'release.json')) {
        Write-Rel $src 'v2' (@{ 'TaskBoard.ps1' = $good['TaskBoard.ps1']; $bad = 'aa' })
        Check '38-m' "決まった形でない名前があれば入れ替えない（$bad）" ($null -eq (Get-ReadyUpdate $src $dst))
    }
    Write-Rel $src 'v2' @{}
    Check '38-n' 'ファイルが1つも無い印では入れ替えない' ($null -eq (Get-ReadyUpdate $src $dst))
    Write-Utf8 (Join-Path $src 'release.json') '{ こわれた'
    Check '38-o' '読めない印では入れ替えない' ($null -eq (Get-ReadyUpdate $src $dst))
    Check '38-p' '元の場所が空なら入れ替えない' ($null -eq (Get-ReadyUpdate '' $dst))

    # 写す
    Write-Rel $src 'v2' $good
    $r = Get-ReadyUpdate $src $dst
    Install-Update $src $dst $r
    Check '38-q' '新しいファイルに入れ替わる' ((Read-Utf8 (Join-Path $dst 'TaskBoard.ps1')) -eq 'new board' -and (Read-Utf8 (Join-Path $dst 'README.txt')) -eq 'new readme')
    Check '38-r' '入っている版の印が新しくなる' ((Read-Release $dst).version -eq 'v2')
    Check '38-s' '写し途中のファイル（.new）が残らない' (@(Get-ChildItem -LiteralPath $dst -Filter '*.new').Count -eq 0)
    Check '38-t' '入れ替えたあとは、もう入れ替えない' ($null -eq (Get-ReadyUpdate $src $dst))

    # 確かめたあとで元が変わったときは、途中で止めて版の印を進めない
    Write-Utf8 (Join-Path $src 'TaskBoard.ps1') 'newer board'
    $g3 = @{ 'TaskBoard.ps1' = (Get-FileSha256 (Join-Path $src 'TaskBoard.ps1')); 'README.txt' = $good['README.txt'] }
    Write-Rel $src 'v3' $g3
    $r3 = Get-ReadyUpdate $src $dst
    Write-Utf8 (Join-Path $src 'TaskBoard.ps1') 'changed again'
    $threw = $false
    try { Install-Update $src $dst $r3 } catch { $threw = $true }
    Check '38-u' '写したものが印と違えば止める' $threw
    Check '38-v' 'そのときは版の印を進めず、ファイルも入れ替えない' ((Read-Release $dst).version -eq 'v2' -and (Read-Utf8 (Join-Path $dst 'TaskBoard.ps1')) -eq 'new board' -and @(Get-ChildItem -LiteralPath $dst -Filter '*.new').Count -eq 0)

    # 2つ目のファイルで止まったときも、1つ目を入れ替えない（古い版と新しい版を混ぜない）
    Write-Utf8 (Join-Path $src 'README.txt') 'readme v4'
    Write-Utf8 (Join-Path $src 'TaskBoard.ps1') 'board v4'
    $g4 = [ordered]@{ 'README.txt' = (Get-FileSha256 (Join-Path $src 'README.txt')); 'TaskBoard.ps1' = (Get-FileSha256 (Join-Path $src 'TaskBoard.ps1')) }
    Write-Rel $src 'v4' $g4
    $r4 = Get-ReadyUpdate $src $dst
    Write-Utf8 (Join-Path $src 'TaskBoard.ps1') 'board v4 changed'
    $threw = $false
    try { Install-Update $src $dst $r4 } catch { $threw = $true }
    Check '38-v2' '後ろのファイルで止まったら、前のファイルも入れ替えない' ($r4 -and $threw -and (Read-Utf8 (Join-Path $dst 'README.txt')) -eq 'new readme' -and (Read-Release $dst).version -eq 'v2' -and @(Get-ChildItem -LiteralPath $dst -Filter '*.new').Count -eq 0)

    # 版の印を作る台本（scripts\make-release.ps1）で作った印を、常駐アプリが受け付ける
    $pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
    $savedModPath = $env:PSModulePath
    $env:PSModulePath = ''   # 5.1 の場所を pwsh に引き継がない
    if ($pwsh) {
        $proj = New-TempDir 'proj38'
        New-Item -ItemType Directory -Path (Join-Path $proj 'scripts'), (Join-Path $proj 'ClaudeTaskBoard') -Force | Out-Null
        Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $appDir) 'scripts\make-release.ps1') -Destination (Join-Path $proj 'scripts')
        $app = Join-Path $proj 'ClaudeTaskBoard'
        Write-Utf8 (Join-Path $app 'TaskBoard.ps1') '$x = 1'
        Write-Utf8 (Join-Path $app 'README.txt') 'readme'
        $out = & $pwsh.Source -NoProfile -File (Join-Path $proj 'scripts\make-release.ps1') 2>&1
        $rel = Read-Release $app
        Check '38-w' '台本で印を作れる（全部のファイルが入る）' ($rel -and @($rel.files.PSObject.Properties).Count -eq 2) ([string]$out)
        $d2 = New-TempDir 'dst38b'
        Check '38-x' '台本で作った印を受け付ける' ($null -ne (Get-ReadyUpdate $app $d2))
        Write-Utf8 (Join-Path $app 'Broken.ps1') 'if ('
        $out = & $pwsh.Source -NoProfile -File (Join-Path $proj 'scripts\make-release.ps1') 2>&1
        Check '38-y' '文法の誤りがある .ps1 があれば印を作らない（前の印のまま）' ((Read-Release $app).version -eq $rel.version -and @((Read-Release $app).files.PSObject.Properties).Count -eq 2) ([string]$out)
        # pwsh 7 でしか通らない書き方（??）も、常駐アプリの 5.1 では動かないので印を作らない
        Write-Utf8 (Join-Path $app 'Broken.ps1') '$a = $null ?? 1'
        $out = & $pwsh.Source -NoProfile -File (Join-Path $proj 'scripts\make-release.ps1') 2>&1
        Check '38-z' '5.1 で通らない書き方があれば印を作らない' ((Read-Release $app).version -eq $rel.version) ([string]$out)
        Remove-Item -LiteralPath (Join-Path $app 'Broken.ps1') -Force
        Start-Sleep -Milliseconds 1100   # 版の名前は秒まで
        $out = & $pwsh.Source -NoProfile -File (Join-Path $proj 'scripts\make-release.ps1') 2>&1
        Check '38-z2' '直せば印を作れる' ((Read-Release $app).version -ne $rel.version) ([string]$out)
    } else {
        Check '38-w' 'pwsh が無いので台本の試験を飛ばした' $false
    }
    $env:PSModulePath = $savedModPath
}

Section 39 '定期実行の回を消す（Get-ScheduledName・Get-ScheduledTargets）' {
    Reset-Core
    $sch = "<scheduled-task name=`"kabutrade-auto-loop`" file=`"C:\x\SKILL.md`">`n定期の作業です`n</scheduled-task>"
    Check '39-a' '定期実行の指示から名前を取る' ((Get-ScheduledName $sch) -ceq 'kabutrade-auto-loop') (Get-ScheduledName $sch)
    Check '39-b' 'ふつうの指示は定期実行ではない' ((Get-ScheduledName '試作を作って') -ceq '')
    Check '39-c' '途中に書かれたタグでは定期実行にしない' ((Get-ScheduledName '次の <scheduled-task name="a"> を見て') -ceq '')
    $rem = "<system-reminder>お知らせ</system-reminder>`n" + $sch
    Check '39-d' '先頭のお知らせを外して見る' ((Get-ScheduledName $rem) -ceq 'kabutrade-auto-loop') (Get-ScheduledName $rem)
    Check '39-e' '名前が無いタグでも定期実行にする' ((Get-ScheduledName '<scheduled-task>中身</scheduled-task>') -ceq '定期実行')
    Check '39-f' '空なら空' ((Get-ScheduledName '') -ceq '')

    $states = New-TempDir 'sched-states'
    Write-StateFile $states @{ session_id = 'sc1'; status = 'ended'; prompt = $sch; updated = (Get-Date).ToString('o') }
    Write-StateFile $states @{ session_id = 'hu1'; status = 'ended'; prompt = '人の指示'; updated = (Get-Date).ToString('o') }
    $items = @(Read-LocalStates $states 'PC-A')
    $sc = $items | Where-Object { $_.session_id -eq 'sc1' }
    $hu = $items | Where-Object { $_.session_id -eq 'hu1' }
    Check '39-g' '状態ファイルから定期実行の名前を付ける' ($sc.sched -ceq 'kabutrade-auto-loop') ([string]$sc.sched)
    Check '39-h' '人の指示の行には付けない' ([string]$hu.sched -ceq '')
    $json = New-SnapshotJson 'PC-A' $items 60 (Get-Date)
    $shared = @((ConvertFrom-Json $json).sessions) | Where-Object { $_.session_id -eq 'sc1' }
    Check '39-i' 'ほかの PC へも定期実行の名前が届く' ($shared.sched -ceq 'kabutrade-auto-loop') $json

    $list = @(
        (Make-Session 'a' 'ended' 'u1' @{ sched = 'x' }),
        (Make-Session 'b' 'done' 'u1' @{ sched = 'x' }),
        (Make-Session 'c' 'confirmed' 'u1' @{ sched = 'y' }),
        (Make-Session 'd' 'stopped' 'u1' @{ sched = 'y' }),
        (Make-Session 'e' 'idle' 'u1' @{ sched = 'y' }),
        (Make-Session 'f' 'running' 'u1' @{ sched = 'x' }),
        (Make-Session 'g' 'permission' 'u1' @{ sched = 'x' }),
        (Make-Session 'h' 'background' 'u1' @{ sched = 'x' }),
        (Make-Session 'i' 'stale' 'u1' @{ sched = 'x' }),
        (Make-Session 'j' 'ended' 'u1'),
        (Make-Session 'k' 'done' 'u1' @{ sched = '' })
    )
    $ids = (@(Get-ScheduledTargets $list) | ForEach-Object { $_.session_id }) -join ','
    Check '39-j' '動いていない定期実行の回だけを選ぶ（実行中・許可待ち・裏で作業中・連絡なし・人の会話は選ばない）' ($ids -ceq 'a,b,c,d,e') $ids
    Check '39-k' '古い版の snapshot（sched が無い）は選ばない' (@(Get-ScheduledTargets @([pscustomobject]@{ session_id = 'z'; eff = 'ended' })).Count -eq 0)
    Check '39-l' '何も無ければ 0 件' (@(Get-ScheduledTargets @()).Count -eq 0)

    # 消すとこの PC の状態ファイルは消え、人の会話は残る
    foreach ($o in @(Get-ScheduledTargets $items)) { Remove-Item-FromBoard $o (Get-Date) }
    Check '39-m' '定期実行の回の状態ファイルだけを消す' (-not (Test-Path (Join-Path $states 'sc1.json')) -and (Test-Path (Join-Path $states 'hu1.json')))
}

Section 40 'リモート操作が切れた会話（Update-RcOff・Format-RcOff）' {
    $d = New-TempDir 'rcoff'
    $old = Join-Path $d 'old.jsonl'; $new = Join-Path $d 'new.jsonl'
    Write-Utf8 $old '{}'; Write-Utf8 $new '{}'
    $app = Get-Date '2026-11-20 09:19:30'
    (Get-Item -LiteralPath $old).LastWriteTime = $app.AddHours(-2)
    (Get-Item -LiteralPath $new).LastWriteTime = $app.AddMinutes(10)

    # 本物のアプリを見ないよう、起動の時刻を差し替える（最後に戻す）
    $real = ${function:Get-ClaudeAppStart}
    $script:fakeApp = $app
    ${function:script:Get-ClaudeAppStart} = { return $script:fakeApp }
    try {
        $mk = {
            param($id, $eff, $tr, $extra = @{})
            $h = @{ bridge = 'cse_abc'; transcript = $tr }
            foreach ($k in $extra.Keys) { $h[$k] = $extra[$k] }
            Make-Session $id $eff 'u1' $h
        }
        $items = @(
            (& $mk 'off' 'done' $old),
            (& $mk 'on' 'done' $new),
            (& $mk 'nobridge' 'done' $old @{ bridge = '' }),
            (& $mk 'ended' 'ended' $old),
            (& $mk 'chat' 'chat' $old @{ kind = 'chat' }),
            (& $mk 'notr' 'idle' (Join-Path $d 'none.jsonl'))
        )
        $now = Get-Date '2026-11-20 10:00:00'
        Update-RcOff $items $now
        $get = { param($id) [string](@($items | Where-Object { $_.session_id -eq $id })[0].rcOff) }
        Check '40-a' 'アプリの起動より前で止まった会話に印を付ける（起動の時刻）' ((& $get 'off') -ceq $app.ToString('o')) (& $get 'off')
        Check '40-b' '起動のあとに会話ログが書かれた会話には付けない' ((& $get 'on') -ceq '')
        Check '40-c' 'リモート操作につながらない会話（bridge なし。定期実行の回など）には付けない' ((& $get 'nobridge') -ceq '')
        Check '40-d' '終了した会話には付けない' ((& $get 'ended') -ceq '')
        Check '40-e' 'チャットの手動タスクには付けない' ((& $get 'chat') -ceq '')
        Check '40-f' '会話ログが無ければ付けない' ((& $get 'notr') -ceq '')
        Check '40-g' '次に見るのは 30 分後' ($script:rcNext -eq $now.AddMinutes(30)) ([string]$script:rcNext)

        # 30 分の間は見に行かない（アプリが起動し直しても、前の結果のまま）
        $script:fakeApp = $app.AddHours(-5)
        $items2 = @((& $mk 'off' 'done' $old), (& $mk 'on' 'done' $new))
        Update-RcOff $items2 $now.AddMinutes(20)
        Check '40-h' '30 分の間は前に見た結果を使う' (([string]$items2[0].rcOff) -ceq $app.ToString('o') -and ([string]$items2[1].rcOff) -ceq '') (([string]$items2[0].rcOff) + '/' + ([string]$items2[1].rcOff))

        # 新しい動き（updated が変わった）があれば、すぐ印を外す
        $items3 = @((& $mk 'off' 'running' $old))
        $items3[0].updated = 'u2'
        Update-RcOff $items3 $now.AddMinutes(21)
        Check '40-i' '見たあとに新しい動きがあれば印を外す' (([string]$items3[0].rcOff) -ceq '')

        # 30 分たてば見直す
        $items4 = @((& $mk 'off' 'done' $old), (& $mk 'on' 'done' $new))
        Update-RcOff $items4 $now.AddMinutes(30)
        Check '40-j' '30 分たてば見直す（アプリが前の起動のままならつながっている）' (([string]$items4[0].rcOff) -ceq '' -and ([string]$items4[1].rcOff) -ceq '')

        # アプリが動いていない
        $script:fakeApp = $null
        $items5 = @((& $mk 'on' 'done' $new), (& $mk 'nobridge' 'done' $new @{ bridge = '' }))
        Update-RcOff $items5 $now.AddMinutes(61)
        Check '40-k' 'アプリが動いていなければ、つながる会話は全部切断（noapp）' (([string]$items5[0].rcOff) -ceq 'noapp' -and ([string]$items5[1].rcOff) -ceq '')

        # ほかの PC へ届く・変われば書き直す
        $json = New-SnapshotJson 'PC-A' $items 60 $now
        $shared = @((ConvertFrom-Json $json).sessions) | Where-Object { $_.session_id -eq 'off' }
        Check '40-l' 'ほかの PC へ印が届く' ([string]$shared.rcOff -ceq $app.ToString('o')) $json
        $share = New-TempDir 'rcoff-share'
        Reset-Publisher
        $one = @((& $mk 'p1' 'done' $old))
        $one[0] | Add-Member -NotePropertyName rcOff -NotePropertyValue '' -Force
        Publish-Snapshot $share 'PC-A' $one $now
        $one[0].rcOff = $app.ToString('o')
        Publish-Snapshot $share 'PC-A' $one $now.AddSeconds(5)
        $snap = Read-Json (Join-Path $share 'snapshot-PC-A.json')
        Check '40-m' '印が付いたらすぐ書き直す（5 分を待たない）' ([string]@($snap.sessions)[0].rcOff -ceq $app.ToString('o'))

        # 詳細欄の文
        $txt = Format-RcOff ([pscustomobject]@{ rcOff = (Get-Date '2026-11-20 09:19:30').ToString('o') })
        Check '40-n' '詳細欄にアプリが起動し直した時刻と回復のことを出す' ($txt -match '11/20 09:19 に起動し直した' -and $txt -match '回復') $txt
        Check '40-o' 'アプリが動いていないときの文' ((Format-RcOff ([pscustomobject]@{ rcOff = 'noapp' })) -match 'アプリが動いていません')
        Check '40-p' '印が無ければ何も出さない' ((Format-RcOff ([pscustomobject]@{ rcOff = '' })) -ceq '')
    } finally {
        ${function:script:Get-ClaudeAppStart} = $real
    }

    # 本物の関数は、日時か $null を返し、例外を出さない
    $r = Get-ClaudeAppStart
    Check '40-q' '本物のアプリの起動の時刻を読める（日時か、動いていなければ $null）' ($null -eq $r -or $r -is [datetime]) ([string]$r)
}

Section 41 '画面の倍率が変わったときの起動し直し（Test-DpiRestart・Get-PrimaryMonitorDpi）' {
    $script:dpiMismatch = 0
    Check '41-a' '倍率が同じなら起動し直さない' (-not (Test-DpiRestart 96 96))
    Check '41-b' '違うのが 1 回目では起動し直さない' (-not (Test-DpiRestart 144 96))
    Check '41-c' '違うのが 2 回続いたら起動し直す' (Test-DpiRestart 144 96)
    $script:dpiMismatch = 0
    [void](Test-DpiRestart 144 96)
    [void](Test-DpiRestart 144 144)
    Check '41-d' '間に同じ倍率が入ったら数え直す' (-not (Test-DpiRestart 144 96))
    $script:dpiMismatch = 0
    [void](Test-DpiRestart 144 96)
    Check '41-e' '倍率が読めない（0）回は数えない・起動し直さない' (-not (Test-DpiRestart 144 0))
    Check '41-f' '読めない回をはさんでも、違うのが 2 回目なら起動し直す' (Test-DpiRestart 144 96)
    Check '41-g' '起動したときの倍率が 0 なら起動し直さない' (-not (Test-DpiRestart 0 96))
    $script:dpiMismatch = 0

    # 本物の画面の倍率を読む。例外を出さず、読めれば 96 以上
    $d = Get-PrimaryMonitorDpi
    Check '41-h' '本物の主の画面の倍率を読める（96 以上か、読めなければ 0）' ($d -is [int] -and ($d -eq 0 -or $d -ge 96)) ([string]$d)
    # 読んだあと、このスレッドの倍率の扱いが元に戻っている（字の大きさの計算を狂わせない）
    Add-Type -AssemblyName System.Drawing
    $g =[System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
    $before = $g.DpiX; $g.Dispose()
    [void](Get-PrimaryMonitorDpi)
    $g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
    $after = $g.DpiX; $g.Dispose()
    Check '41-i' '読んだあとも、このプロセスの字の倍率は変わらない' ($before -eq $after) ("$before → $after")
}

# ---------------------------------------------------------------------------
Section '42' 'タスク一覧（00_タスク一覧.json）の読み込み・並び・知らせ' {
    $script:taskCache = @{ stamp = ''; tasks = $null; error = ''; readAt = [datetime]::MinValue }
    $dir = New-TempDir 'tasklist'
    $f = Join-Path $dir '00_タスク一覧.json'
    $now = [datetime]'2026-12-18T15:00:00'
    $j = @'
{"version":1,"updated_at":"2026-12-18T14:00:00+09:00","extra":1,"tasks":[
 {"id":"a","title":"作業A","project":"10 案件","app":"Orca","status":"running","created_at":"2026-12-18T14:00:00+09:00","updated_at":"2026-12-18T14:30:00+09:00","summary":"","next":"","newField":"x"},
 {"id":"b","title":"作業B","project":"2 案件","app":"T3 Code","status":"waiting","created_at":"2026-12-18T10:00:00+09:00","updated_at":"2026-12-18T11:00:00+09:00","summary":"","next":"確認して"},
 {"id":"c","title":"作業C","project":"10 案件","app":"不明","status":"done","created_at":"2026-12-10T10:00:00+09:00","updated_at":"2026-12-10T11:00:00+09:00","summary":"古い完了","next":""},
 {"id":"d","title":"作業D","project":"2 案件","app":"Orca","status":"done","created_at":"2026-12-18T09:00:00+09:00","updated_at":"2026-12-18T13:00:00+09:00","summary":"済み","next":""},
 {"id":"e","title":"作業E","project":"","app":"","status":"stopped","created_at":"2026-12-18T09:00:00+09:00","updated_at":"2026-12-18T12:00:00+09:00","summary":"","next":""},
 {"id":"f","title":"止まった","project":"10 案件","app":"Orca","status":"running","created_at":"2026-12-18T09:00:00+09:00","updated_at":"2026-12-18T12:30:00+09:00","summary":"","next":""},
 {"id":"g","title":"知らない状態","project":"10 案件","app":"Orca","status":"paused","created_at":"2026-12-18T09:00:00+09:00","updated_at":"2026-12-18T14:59:00+09:00","summary":"","next":""},
 {"title":"番号なし","status":"running"}
]}
'@
    [System.IO.File]::WriteAllText($f, $j, (New-Object System.Text.UTF8Encoding($true)))
    $t = @(Read-TaskList $f $now)
    Check '42-a' 'BOM 付きの中身を読め、番号（id）の無いものは外す・知らない項目は無視する' ($t.Count -eq 7 -and -not $script:taskCache.error) ("$($t.Count) $($script:taskCache.error)")
    $a = $t | Where-Object id -eq 'a'
    Check '42-b' '日時を日本時間の時刻として読む' ($a.updated -eq [datetime]'2026-12-18T14:30:00' -or $a.updated.ToUniversalTime() -eq ([datetimeoffset]'2026-12-18T14:30:00+09:00').UtcDateTime) ([string]$a.updated)

    $v = @(Get-TaskView $t $now '' '' $false)
    Check '42-c' '並びは 確認待ち→作業中→中断→完了→知らない状態、同じ状態は更新の新しい順。3日より前の完了は出さない' (($v.id -join ',') -eq 'b,a,f,e,d,g') ($v.id -join ',')
    $v = @(Get-TaskView $t $now '' '' $true)
    Check '42-d' '「3日より前も出す」なら古い完了も出す' (($v.id -join ',') -eq 'b,a,f,e,d,c,g') ($v.id -join ',')
    $v = @(Get-TaskView $t $now '2 案件' '' $false)
    Check '42-e' 'プロジェクトで絞る' (($v.id -join ',') -eq 'b,d') ($v.id -join ',')
    $v = @(Get-TaskView $t $now '' 'Orca' $false)
    Check '42-f' 'アプリで絞る' (($v.id -join ',') -eq 'a,f,d,g') ($v.id -join ',')
    $v = @(Get-TaskView $t $now '' '' $false 'project')
    Check '42-g' 'プロジェクトの順（数字は数の大きさ、名前の無い行は最後）' (($v.id -join ',') -eq 'b,d,a,f,g,e') ($v.id -join ',')

    $f1 = $t | Where-Object id -eq 'f'
    Check '42-h' '作業中のまま2時間以上更新が無ければ「止まっているかも」' ((Get-TaskLabel $f1 $now) -eq '作業中・止まっているかも' -and (Get-TaskLabel $a $now) -eq '作業中') (Get-TaskLabel $f1 $now)
    Check '42-i' '知らない状態はそのまま出す' ((Get-TaskLabel ($t | Where-Object id -eq 'g') $now) -eq 'paused')
    Check '42-j' '更新の時刻は今日なら時刻だけ、ほかの日は日付も' ((Format-TaskTime $a $now) -eq '14:30' -and (Format-TaskTime ($t | Where-Object id -eq 'c') $now) -eq '12/10 11:00')

    # 知らせ
    $prev = @{}
    $n = @(Get-TaskNotifications $t $prev $true $now)
    Check '42-k' '最初の読み込みでは知らせない' ($n.Count -eq 0 -and $prev['b'] -eq 'waiting')
    $n = @(Get-TaskNotifications $t $prev $false $now)
    Check '42-l' '変わっていなければ知らせない' ($n.Count -eq 0)

    # 書き換え：a が確認待ち、f が完了、新しい h が完了、b は確認待ちのまま
    $j2 = $j.Replace('"id":"a","title":"作業A","project":"10 案件","app":"Orca","status":"running"', '"id":"a","title":"作業A","project":"10 案件","app":"Orca","status":"waiting"')
    $j2 = $j2.Replace('"id":"f","title":"止まった","project":"10 案件","app":"Orca","status":"running"', '"id":"f","title":"止まった","project":"10 案件","app":"Orca","status":"done"')
    $j2 = $j2.Replace('{"title":"番号なし","status":"running"}', '{"id":"h","title":"新しい","status":"done","updated_at":"2026-12-18T14:59:00+09:00"}')
    [System.IO.File]::WriteAllText($f, $j2, (New-Object System.Text.UTF8Encoding($false)))
    (Get-Item $f).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddSeconds(5)
    $t2 = @(Read-TaskList $f $now)
    $n = @(Get-TaskNotifications $t2 $prev $false $now)
    Check '42-m' '確認待ち・完了に変わったもの（新しく出た完了も）だけ知らせる' ((($n.id | Sort-Object) -join ',') -eq 'a,f,h') (($n.id | Sort-Object) -join ',')

    # 初めて見るタスクでも、更新が 10 分より前のもの（ほかの PC から同期で届いた古い完了）は知らせない
    $old = [pscustomobject]@{ id = 'z'; status = 'done'; updated = $now.AddMinutes(-30) }
    $new = [pscustomobject]@{ id = 'y'; status = 'waiting'; updated = $now.AddMinutes(-2) }
    $n = @(Get-TaskNotifications @($t2 + $old + $new) $prev $false $now)
    Check '42-m2' '初めて見るタスクは、更新が 10 分以内のものだけ知らせる' ((($n.id) -join ',') -eq 'y') (($n.id) -join ',')
    $n = @(Get-TaskNotifications @($t2 + $old + $new) $prev $false $now)
    Check '42-m3' '同じ状態のままなら二度は知らせない' ($n.Count -eq 0)
    $s1 = [pscustomobject]@{ status = 'running'; updated = $now.AddHours(-2) }
    Check '42-h2' 'ちょうど2時間でも「止まっているかも」' (Test-TaskStale $s1 $now)

    # tasks が配列でない中身は、壊れた中身として前の中身のまま
    foreach ($bad in '{"version":1,"tasks":null}', '{"version":1,"tasks":{}}') {
        [System.IO.File]::WriteAllText($f, $bad, (New-Object System.Text.UTF8Encoding($false)))
        (Get-Item $f).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddSeconds(7)
        $tb = @(Read-TaskList $f $now)
        Check '42-m4' ('tasks が配列でない（' + $bad + '）ときは前の中身のまま') ($tb.Count -eq 8 -and $script:taskCache.error) ("$($tb.Count) $($script:taskCache.error)")
        $script:taskCache.stamp = ''
    }
    # 空の配列はふつうに読む（あとで元に戻す）
    [System.IO.File]::WriteAllText($f, '{"version":1,"tasks":[]}', (New-Object System.Text.UTF8Encoding($false)))
    (Get-Item $f).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddSeconds(8)
    $te = @(Read-TaskList $f $now)
    Check '42-m5' '空の配列は 0 件として読む' ($te.Count -eq 0 -and -not $script:taskCache.error)
    [System.IO.File]::WriteAllText($f, $j2, (New-Object System.Text.UTF8Encoding($false)))
    (Get-Item $f).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddSeconds(9)
    $null = @(Read-TaskList $f $now)

    # 書きかけ（壊れた中身）を読んだら、前の中身のまま・理由を出す。直ったら読み直す
    [System.IO.File]::WriteAllText($f, '{"version":1,"tasks":[{"id":"x"', (New-Object System.Text.UTF8Encoding($false)))
    (Get-Item $f).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddSeconds(10)
    $t3 = @(Read-TaskList $f $now)
    Check '42-n' '壊れた中身のときは前に読めた中身を返し、理由を出す' ($t3.Count -eq 8 -and $script:taskCache.error -and (Get-TaskStatusText $f $t3) -like '*読めませんでした*') ("$($t3.Count) $($script:taskCache.error)")
    [System.IO.File]::WriteAllText($f, $j2, (New-Object System.Text.UTF8Encoding($false)))
    (Get-Item $f).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddSeconds(15)
    $t4 = @(Read-TaskList $f $now)
    Check '42-o' '直ったら読み直し、理由を消す' ($t4.Count -eq 8 -and -not $script:taskCache.error -and (Get-TaskStatusText $f $t4) -like 'タスク一覧：8 件*')
    Remove-Item -LiteralPath $f
    $t5 = @(Read-TaskList $f $now)
    Check '42-p' 'ファイルが無いときも前の中身のまま、理由を出す' ($t5.Count -eq 8 -and $script:taskCache.error -like '*見つかりません*')

    # 開いたまま書いている途中（共有の許しで開いている）でも読める
    [System.IO.File]::WriteAllText($f, $j, (New-Object System.Text.UTF8Encoding($false)))
    $fs = [System.IO.File]::Open($f, 'Open', 'ReadWrite', 'ReadWrite')
    try { $t6 = @(Read-TaskList $f $now) } finally { $fs.Dispose() }
    Check '42-q' 'ほかのプロセスが開いていても読める' ($t6.Count -eq 7 -and -not $script:taskCache.error) $script:taskCache.error

    # ファイルの場所：config.json の指定 → info.json の下の claude space（1 つ下のフォルダも探す）
    $home1 = New-TempDir 'taskhome'
    New-Item -ItemType Directory -Path (Join-Path $home1 '.claude-taskboard') -Force | Out-Null
    $savedLocal = $env:LOCALAPPDATA; $savedApp = $env:APPDATA
    try {
        $la = New-TempDir 'tasklocal'
        $env:LOCALAPPDATA = $la; $env:APPDATA = ''
        $dbx = New-TempDir 'taskdbx'
        New-Item -ItemType Directory -Path (Join-Path $dbx 'someone\claude space') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $la 'Dropbox') -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $la 'Dropbox\info.json'), (@{ business = @{ path = $dbx } } | ConvertTo-Json), $script:utf8NoBom)
        $p = Get-TaskListFile $home1
        Check '42-r' 'info.json の場所の1つ下の claude space を見つける' ($p -eq (Join-Path $dbx 'someone\claude space\00_タスク一覧.json')) $p
        New-Item -ItemType Directory -Path (Join-Path $dbx 'claude space') -Force | Out-Null
        $p = Get-TaskListFile $home1
        Check '42-s' 'info.json の場所のすぐ下に claude space があればそちら' ($p -eq (Join-Path $dbx 'claude space\00_タスク一覧.json')) $p
        [System.IO.File]::WriteAllText((Join-Path $home1 '.claude-taskboard\config.json'), '{"taskListFile":"X:\\tasks.json"}', $script:utf8NoBom)
        $p = Get-TaskListFile $home1
        Check '42-t' 'config.json の taskListFile が先' ($p -eq 'X:\tasks.json') $p
    } finally { $env:LOCALAPPDATA = $savedLocal; $env:APPDATA = $savedApp }
}

Section 43 'どのアプリの会話か（アプリの列）' {
    Check '43-a' 'Claude のアプリ' ((Get-AppLabel 'claude-desktop') -ceq 'Claude アプリ')
    Check '43-b' 'Orca' ((Get-AppLabel 'orca') -ceq 'Orca')
    Check '43-c' 'T3 Code' ((Get-AppLabel 't3-code') -ceq 'T3 Code')
    Check '43-d' '知らない値はそのまま' ((Get-AppLabel 'cli') -ceq 'cli')
    Check '43-e' '空は空' ((Get-AppLabel '') -ceq '')
    Check '43-t' '大文字は別の値として、そのまま（携帯版と同じ）' ((Get-AppLabel 'ORCA') -ceq 'ORCA')
    Check '43-f' '決まった形でない値は出さない' ((Get-AppLabel '<b>x</b>') -ceq '' -and (Get-AppLabel ('a' * 41)) -ceq '')

    # 会話の記録から読む（フックが記録する前からある会話）
    $d = New-TempDir 'app'
    $log = Join-Path $d 'session.jsonl'
    Check '43-g' '会話の記録の場所が空なら空' ((Get-SessionApp '') -ceq '')
    Write-Utf8 $log ('{"type":"user","entrypoint":"orca","message":"x"}' + "`n")
    Check '43-h' '会話の記録の entrypoint を読む' ((Get-SessionApp $log) -ceq 'orca') (Get-SessionApp $log)
    # 本文に引用された文字はエスケープされているので拾わない
    [System.IO.File]::AppendAllText($log, '{"type":"user","message":"{\"entrypoint\":\"偽物\"}"}' + "`n", $script:utf8NoBom)
    Check '43-i' '本文の中の文字は拾わない' ((Get-SessionApp $log) -ceq 'orca') (Get-SessionApp $log)
    [System.IO.File]::AppendAllText($log, '{"type":"bridge-session","bridgeSessionId":"cse_01APP"}' + "`n", $script:utf8NoBom)
    Check '43-j' 'ID も一緒に読める' ((Get-BridgeId $log) -ceq 'cse_01APP' -and (Get-SessionApp $log) -ceq 'orca')

    $states = New-TempDir 'app-states'
    Write-StateFile $states @{ session_id = 'a1'; kind = 'code'; status = 'done'; transcript = $log; updated = 'u1' }
    Write-StateFile $states @{ session_id = 'a2'; kind = 'code'; status = 'done'; transcript = $log; updated = 'u1'; app = 't3-code' }
    Write-StateFile $states @{ session_id = 'a3'; kind = 'code'; status = 'done'; transcript = $log; updated = 'u1'; app = 'bad value' }
    $items = @(Read-LocalStates $states 'PC-A')
    $a1 = $items | Where-Object { $_.session_id -eq 'a1' }
    $a2 = $items | Where-Object { $_.session_id -eq 'a2' }
    $a3 = $items | Where-Object { $_.session_id -eq 'a3' }
    Check '43-k' 'フックの記録が無ければ会話の記録から' ($a1.app -ceq 'orca') $a1.app
    Check '43-l' 'フックの記録を先に使う' ($a2.app -ceq 't3-code') $a2.app
    Check '43-m' '形のおかしい記録は使わず会話の記録から' ($a3.app -ceq 'orca') $a3.app
    $json = New-SnapshotJson 'PC-A' @($a2) 60 (Get-Date)
    Check '43-n' '共有のファイルに入る' (@(($json | ConvertFrom-Json).sessions)[0].app -ceq 't3-code') $json

    # アプリの種類だけが変わっても書き出す
    Reset-Publisher
    $share = New-TempDir 'app-share'
    $t0 = Get-Date
    Publish-Snapshot $share 'PC-A' @(Make-Session 's' 'done' 'u1' @{ app = '' }) $t0
    $path = Join-Path $share 'snapshot-PC-A.json'
    Publish-Snapshot $share 'PC-A' @(Make-Session 's' 'done' 'u1' @{ app = 'orca' }) $t0.AddSeconds(1)
    Check '43-o' 'アプリの種類が変わったら書き出す' (@((Read-Json $path).sessions)[0].app -ceq 'orca') (Read-Utf8 $path)
    $viewer = @(Get-RemoteItems @(Read-RemoteSnapshots $share 'PC-B' $t0.AddSeconds(1)))
    Check '43-p' 'ほかの PC からも読める' ($viewer.Count -eq 1 -and $viewer[0].app -ceq 'orca')

    # フックが環境変数を記録する
    $prof = New-TempDir 'app-profile'
    $tr = Join-Path $prof 'transcript.jsonl'
    Write-Utf8 $tr '{}'
    $stateFile = Join-Path $prof '.claude-taskboard\state\app-hook.json'
    $h = @{ hook_event_name = 'UserPromptSubmit'; prompt = 'x'; session_id = 'app-hook'; cwd = 'D:\x'; transcript_path = $tr }
    $r = Invoke-Hook $prof (([pscustomobject]$h) | ConvertTo-Json) 'orca'
    Check '43-q' 'フックが CLAUDE_CODE_ENTRYPOINT を記録する' ($r.exit -eq 0 -and (Read-Json $stateFile).app -ceq 'orca') (Read-Utf8 $stateFile)
    $h.hook_event_name = 'Stop'
    $r = Invoke-Hook $prof (([pscustomobject]$h) | ConvertTo-Json)
    Check '43-r' '環境変数が無いときは前の記録を残す' ((Read-Json $stateFile).app -ceq 'orca') (Read-Utf8 $stateFile)
    $h.session_id = 'app-hook2'
    $r = Invoke-Hook $prof (([pscustomobject]$h) | ConvertTo-Json) 'a b<c>'
    Check '43-s' '形のおかしい値は記録しない' ((Read-Json (Join-Path $prof '.claude-taskboard\state\app-hook2.json')).app -ceq '')
}

Section 44 '軽くするための直し（数え直しの間・Set-Note）' {
    # Set-Note は Add-Member -Force と同じ
    $o = '{"eff":"running","n":1}' | ConvertFrom-Json
    Set-Note $o 'eff' 'done'
    Set-Note $o 'pc' 'PC-A'
    Check '44-a' 'あれば置き換え、無ければ足す' ($o.eff -ceq 'done' -and $o.pc -ceq 'PC-A' -and @($o.PSObject.Properties).Count -eq 3)
    $c = $o.PSObject.Copy()
    Set-Note $c 'eff' 'stale'
    Check '44-b' '写しを変えても元は変わらない' ($o.eff -ceq 'done' -and $c.eff -ceq 'stale')
    Set-Note $o 'n' 'text'
    Check '44-c' '値の種類が変わってもよい' ($o.n -ceq 'text')

    # 裏で作業中の見張り：数え直しは決めた秒数に 1 回。updated が変われば、すぐ数え直す
    $tempRoot = New-TempDir 'claude-temp44'
    $script:ClaudeTempRoot = $tempRoot
    $script:BackgroundCheckSec = 60
    $script:bgIdleCache = @{}
    $logs = New-TempDir 'logs44'
    $tr = Join-Path $logs 'b44.jsonl'
    Write-Utf8 $tr '{}'
    $now = Get-Date
    $old = $now.AddMinutes(-45)
    (Get-Item -LiteralPath $tr).LastWriteTime = $old
    $o = [pscustomobject]@{ session_id = 'b44'; updated = $old.ToString('o'); transcript = $tr }
    Check '44-d' '何も書かれていなければ完了とみなす' (Test-BackgroundIdle $o $now)
    (Get-Item -LiteralPath $tr).LastWriteTime = $now
    Check '44-e' '60 秒たつまでは前の数え方のまま' (Test-BackgroundIdle $o $now.AddSeconds(30))
    Check '44-f' '60 秒たてば数え直す（書かれていたので作業中）' (-not (Test-BackgroundIdle $o $now.AddSeconds(61)))
    (Get-Item -LiteralPath $tr).LastWriteTime = $old
    $script:bgIdleCache = @{}
    $null = Test-BackgroundIdle $o $now
    (Get-Item -LiteralPath $tr).LastWriteTime = $now
    $o2 = [pscustomobject]@{ session_id = 'b44'; updated = $old.AddSeconds(1).ToString('o'); transcript = $tr }
    Check '44-g' 'updated が変われば、すぐ数え直す' (-not (Test-BackgroundIdle $o2 $now.AddSeconds(5)))
    Check '44-h' '時計が戻ったら数え直す' (-not (Test-BackgroundIdle $o2 $now.AddSeconds(-30)))
    $script:BackgroundCheckSec = 0
    $script:bgIdleCache = @{}
}

Section 45 'Orca・T3 Code の会話を開く' {
    $loc = { param($app) Make-Session 'x' 'done' 'u1' @{ app = $app } }
    Check '45-a' 'この PC の T3 Code の行は T3 Code で開く' ((Get-OpenKind (& $loc 't3-code')) -ceq 't3')
    Check '45-b' 'この PC の Orca の行は Orca を前に出す' ((Get-OpenKind (& $loc 'orca')) -ceq 'orca')
    Check '45-c' 'Claude のアプリ・分からない行は今までどおり' ((Get-OpenKind (& $loc 'claude-desktop')) -ceq 'claude' -and (Get-OpenKind (& $loc '')) -ceq 'claude')
    $r = Make-Session 'x' 'done' 'u1' @{ app = 't3-code' }
    Set-Note $r 'remote' $true
    Check '45-d' 'ほかの PC の行は今までどおり' ((Get-OpenKind $r) -ceq 'claude')
    Check '45-e' '大文字が違えば別の値' ((Get-OpenKind (& $loc 'ORCA')) -ceq 'claude')

    # T3 Code の記録を読む（試しのデータベースを作る）
    $saved = $script:T3DataDir
    try {
        $dir = New-TempDir 't3data'
        $script:T3DataDir = $dir
        $sid = '11111111-2222-3333-4444-555555555555'
        $o = Make-Session $sid 'done' 'u1' @{ app = 't3-code' }
        Check '45-f' '環境の ID のファイルが無ければ空' ((Get-T3Link $o) -ceq '')
        Write-Utf8 (Join-Path $dir 'environment-id') "env-0001`n"
        Check '45-g' '記録が無ければ空（例外なし）' ((Get-T3Link $o) -ceq '')
        if (-not ('CtbTest.Sqlite' -as [type])) {
            Add-Type -Namespace CtbTest -Name Sqlite -MemberDefinition @'
[DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_open_v2(byte[] f, out IntPtr db, int flags, IntPtr vfs);
[DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_exec(IntPtr db, byte[] sql, IntPtr cb, IntPtr arg, IntPtr err);
[DllImport("winsqlite3.dll", CallingConvention = CallingConvention.StdCall)] static extern int sqlite3_close(IntPtr db);
public static int Exec(string path, string sql) {
    IntPtr db; int rc = sqlite3_open_v2(System.Text.Encoding.UTF8.GetBytes(path + "\0"), out db, 6, IntPtr.Zero);
    if (rc != 0) { if (db != IntPtr.Zero) sqlite3_close(db); return rc; }
    rc = sqlite3_exec(db, System.Text.Encoding.UTF8.GetBytes(sql + "\0"), IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
    sqlite3_close(db); return rc;
}
'@
        }
        $db = Join-Path $dir 'statev2.sqlite'
        $rc = [CtbTest.Sqlite]::Exec($db, ("create table orchestration_v2_projection_provider_threads (thread_id text, payload_json text, updated_at text);" +
                "insert into orchestration_v2_projection_provider_threads values ('thread-old', '{""nativeThreadRef"":{""driver"":""claudeAgent"",""nativeId"":""$sid""}}', '2026-12-01');" +
                "insert into orchestration_v2_projection_provider_threads values ('thread-new', '{""nativeThreadRef"":{""driver"":""claudeAgent"",""nativeId"":""$sid""}}', '2026-12-20');" +
                "insert into orchestration_v2_projection_provider_threads values ('thread-other', '{""nativeThreadRef"":{""nativeId"":""99999999-0000-0000-0000-000000000000""},""note"":""$sid""}', '2026-12-21');"))
        Check '45-h' '試しのデータベースを作れた' ($rc -eq 0) ("rc=$rc")
        Check '45-i' '記録から新しいほうのスレッドを引いてリンクにする' ((Get-T3Link $o) -ceq 't3code://threads/env-0001/thread-new') (Get-T3Link $o)
        $o2 = Make-Session $sid 'done' 'u1' @{ app = 't3-code'; t3thread = 'thread-env' }
        Check '45-r' 'ほかの欄に同じ ID があっても取り違えない' ((Get-T3Link $o) -cnotmatch 'thread-other')
        Check '45-j' 'フックが記録したスレッドの ID を先に使う' ((Get-T3Link $o2) -ceq 't3code://threads/env-0001/thread-env') (Get-T3Link $o2)
        $o3 = Make-Session 'aaaaaaaa-0000-0000-0000-000000000000' 'done' 'u1' @{ app = 't3-code' }
        Check '45-k' '記録に無い会話は空' ((Get-T3Link $o3) -ceq '')
        $o4 = Make-Session "x' or 1=1 --" 'done' 'u1' @{ app = 't3-code' }
        Check '45-l' '形のおかしい会話の ID では読まない' ((Get-T3Link $o4) -ceq '')
        $o5 = Make-Session $sid 'done' 'u1' @{ app = 't3-code'; t3thread = 'a/b' }
        Check '45-m' '形のおかしいスレッドの ID は使わず記録から' ((Get-T3Link $o5) -ceq 't3code://threads/env-0001/thread-new') (Get-T3Link $o5)
        Write-Utf8 (Join-Path $dir 'environment-id') 'env/../x'
        Check '45-n' '形のおかしい環境の ID ではリンクにしない' ((Get-T3Link $o) -ceq '')
        Write-Utf8 (Join-Path $dir 'environment-id') 'env-0001'
        $rc = [CtbTest.Sqlite]::Exec($db, 'drop table orchestration_v2_projection_provider_threads;')
        Check '45-o' '表が無ければ空（T3 Code の形が変わったとき）' ((Get-T3Link $o) -ceq '')
    } finally { $script:T3DataDir = $saved }

    # フックが T3 Code のスレッドの ID と Orca の会話の番号を記録する
    $prof = New-TempDir 'open-profile'
    $tr = Join-Path $prof 'transcript.jsonl'
    Write-Utf8 $tr '{}'
    $h = @{ hook_event_name = 'UserPromptSubmit'; prompt = 'x'; session_id = 'open-hook'; cwd = 'D:\x'; transcript_path = $tr }
    $r = Invoke-Hook $prof (([pscustomobject]$h) | ConvertTo-Json) 't3-code' @{ T3CODE_THREAD_ID = 'thread-abc'; ORCA_AGENT_SESSION_ID = '25bccfdb-0000-0000-0000-000000000000' }
    $st = Read-Json (Join-Path $prof '.claude-taskboard\state\open-hook.json')
    Check '45-p' 'フックがスレッドの ID と Orca の番号を記録する' ($r.exit -eq 0 -and $st.t3thread -ceq 'thread-abc' -and $st.orca -ceq '25bccfdb-0000-0000-0000-000000000000') (Read-Utf8 (Join-Path $prof '.claude-taskboard\state\open-hook.json'))
    $h.session_id = 'open-hook2'
    $r = Invoke-Hook $prof (([pscustomobject]$h) | ConvertTo-Json) '' @{ T3CODE_THREAD_ID = 'a b'; ORCA_AGENT_SESSION_ID = '<x>' }
    $st = Read-Json (Join-Path $prof '.claude-taskboard\state\open-hook2.json')
    Check '45-q' '形のおかしい値は記録しない' ($st.t3thread -ceq '' -and $st.orca -ceq '')
}

# ---------------------------------------------------------------------------
Write-Host ''
Write-Host ("結果：PASS {0} / FAIL {1}" -f $script:passed, $script:failed)
if ($script:failed -eq 0) {
    Remove-Item -LiteralPath $script:work -Recurse -Force -ErrorAction SilentlyContinue
} else {
    Write-Host ("一時データを残しました: " + $script:work)
}
if ($savedOutEnc) { try { [Console]::OutputEncoding = $savedOutEnc } catch { } }
if ($script:failed -gt 0) { exit 1 }
exit 0
