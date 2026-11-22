# Claude タスクボード：切れたセッションの回復（打ち込みの係）
# 常駐アプリ（TaskBoardCore.ps1 の Start-ReviveWorker）から、別のプロセスで呼ばれる。
# Claude のアプリでセッションを開き、決まった確認の文を入力欄に入れて「送信」を押す。
# 画面の部品は UI オートメーションで探す（2026-11-06 にメインPCのアプリで確かめた形）：
#   セッションの画面   … Document。名前は「<セッション名> - Claude Code」
#   入力欄             … Edit。名前は「プロンプト」。ValuePattern で文を入れると「送信」のボタンが出る
#   送るボタン         … Button「送信」（返事の途中は「停止」になる。裏の作業が動いている間は「1 件の実行中タスク」も出る）
#   左の一覧           … Button。名前はセッション名（動いているものは後ろに「 実行中」が付く）
# 違うセッションに打ち込まないよう、開いた画面の名前がセッション名と同じことを、打ち込む前と送る前に確かめる。
# 結果は -ResultFile に { code, detail } で書く。code は TaskBoardCore.ps1 の $script:ReviveCodes のどれか。

# -DryRun は試験用：送信のボタンが押せる状態になるまで進めたら、入力欄を空に戻して送らずに終わる（code は sent、detail は dry run）。

# -SkipLockCheck も試験用：画面のロック中でも locked で止めずに進める（ロック中に打ち込めるかを試すため）。

param([string]$RequestFile, [string]$ResultFile, [switch]$DryRun, [switch]$SkipLockCheck)

$ErrorActionPreference = 'Stop'

$script:ScreenOff = ''
function Write-Result([string]$code, [string]$detail = '') {
    # 画面が見えない状態で、画面の読み取りがうまくいかなかったときは、理由が分かるように locked で返す
    if ($script:ScreenOff -and $code -in @('mismatch', 'nosend')) {
        $detail = $script:ScreenOff + '（' + $detail + '）'
        $code = 'locked'
    }
    $json = [pscustomobject][ordered]@{ code = $code; detail = $detail } | ConvertTo-Json
    [System.IO.File]::WriteAllText($ResultFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    exit 0
}

try {
    $req = [System.IO.File]::ReadAllText($RequestFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $title = [string]$req.title
    $text = [string]$req.text
    $hostId = [string]$req.host
    if (-not $title) { Write-Result 'no_title' }
    if (-not $text) { Write-Result 'error' '送る文がありません' }
    if ($hostId -and $hostId -notmatch '\Alocal_[0-9a-fA-F-]{36}\z') { $hostId = '' }

    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    Add-Type -Namespace TbRevive -Name Win -MemberDefinition @'
[DllImport("user32.dll")] public static extern System.IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(System.IntPtr hWnd);
'@
    $A = [System.Windows.Automation.AutomationElement]
    $TS = [System.Windows.Automation.TreeScope]
    $CT = [System.Windows.Automation.ControlType]
    $want = $title + ' - Claude Code'
    $prevFg = [TbRevive.Win]::GetForegroundWindow()

    function Get-ClaudeWindows {
        @(Get-Process claude -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [System.IntPtr]::Zero })
    }
    function Find-ByType($root, $type) {
        try { return @($root.FindAll($TS::Descendants, (New-Object System.Windows.Automation.PropertyCondition($A::ControlTypeProperty, $type)))) }
        catch { return @() }
    }
    function Get-Name($e) { try { return [string]$e.Current.Name } catch { return '' } }
    # 開いている画面が、このセッションのものなら Document を返す
    function Find-Doc {
        foreach ($p in Get-ClaudeWindows) {
            try { $root = $A::FromHandle($p.MainWindowHandle) } catch { continue }
            foreach ($d in (Find-ByType $root $CT::Document)) {
                if ((Get-Name $d) -ceq $want) { return $d }
            }
        }
        return $null
    }
    function Find-Edit($doc) {
        foreach ($e in (Find-ByType $doc $CT::Edit)) { if ((Get-Name $e) -ceq 'プロンプト') { return $e } }
        return $null
    }
    # 入力欄のまわりのボタン（同じ名前のボタンがほかの場所、たとえば左の一覧にあっても拾わないように）
    # $above：入力欄の上をどこまで見るか（ピクセル）。裏の作業のボタンは入力欄の 200px ほど上に出る
    function Find-ButtonNear($doc, $edit, [string]$pattern, [int]$above = 120) {
        $er = $edit.Current.BoundingRectangle
        foreach ($b in (Find-ByType $doc $CT::Button)) {
            if ((Get-Name $b) -cnotmatch $pattern) { continue }
            try { $br = $b.Current.BoundingRectangle } catch { continue }
            if ($br.Y -gt $er.Y - $above -and $br.Y -lt $er.Bottom + 150 -and $br.X -ge $er.X - 60 -and $br.Right -le $er.Right + 60) { return $b }
        }
        return $null
    }

    # ---- 画面が見えているか ----
    # 画面のロック中は、アプリが画面を描き直さないので、開いても切り替わったことが読めない（2026-11-12 に確かめた）。
    # リモートデスクトップが切れている間も同じと見ている。待たずに locked で返す。
    # ただし、アプリを start-claude.ps1（隠れていても描き直す設定）で起動していれば、ロック中でも打ち込めた
    # （2026-11-12 に確かめた）ので、止めずに進める。うまくいかなければ Write-Result が locked にして返す
    $sid = (Get-Process -Id $PID).SessionId
    if (@(Get-Process LogonUI -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $sid }).Count -gt 0) {
        $script:ScreenOff = '画面がロック中です'
    }
    try {
        Add-Type -Namespace TbRevive -Name Wts -MemberDefinition @'
[DllImport("wtsapi32.dll", SetLastError = true)] public static extern bool WTSQuerySessionInformationW(System.IntPtr hServer, int sessionId, int infoClass, out System.IntPtr buffer, out int bytes);
[DllImport("wtsapi32.dll")] public static extern void WTSFreeMemory(System.IntPtr p);
'@
        $buf = [System.IntPtr]::Zero; $n = 0
        # 8 = WTSConnectState。4 = WTSDisconnected（リモートデスクトップが切れている）
        if ([TbRevive.Wts]::WTSQuerySessionInformationW([System.IntPtr]::Zero, $sid, 8, [ref]$buf, [ref]$n)) {
            $state = [System.Runtime.InteropServices.Marshal]::ReadInt32($buf)
            [TbRevive.Wts]::WTSFreeMemory($buf)
            if ($state -eq 4 -and -not $script:ScreenOff) { $script:ScreenOff = 'リモートデスクトップが切れています' }
        }
    } catch { }
    if ($script:ScreenOff -and -not $SkipLockCheck) {
        $awake = $false
        try {
            $awake = @(Get-CimInstance Win32_Process -Filter "Name='claude.exe'" -ErrorAction Stop |
                Where-Object { $_.SessionId -eq $sid -and $_.CommandLine -notmatch '--type=' -and $_.CommandLine -match 'CalculateNativeWinOcclusion' }).Count -gt 0
        } catch { }
        if (-not $awake) { Write-Result 'locked' $script:ScreenOff }
    }

    # ---- セッションを開く ----
    if ($hostId) {
        # アプリが動いていなければ、このリンクでアプリも起動する
        Start-Process ('claude://claude.ai/epitaxy/' + $hostId)
    } else {
        # ID を記録する前のセッションは、左の一覧から名前が同じものを1つだけ選ぶ
        $wins = Get-ClaudeWindows
        if ($wins.Count -eq 0) { Write-Result 'window' 'Claude のアプリが動いていません' }
        $hits = @()
        # アプリの画面の読み取りは、1回目は眠っていて少ししか返さないので、少し待って数えなおす
        for ($i = 0; $i -lt 3; $i++) {
            $hits = @()
            foreach ($p in $wins) {
                try { $root = $A::FromHandle($p.MainWindowHandle) } catch { continue }
                foreach ($b in (Find-ByType $root $CT::Button)) {
                    if ((Get-Name $b) -cne $title) { continue }
                    try { $ip = $b.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern) } catch { continue }
                    $hits += , @($b, $ip)
                }
            }
            if ($hits.Count -gt 0) { break }
            Start-Sleep -Milliseconds 700
        }
        if ($hits.Count -eq 0) { Write-Result 'window' 'アプリの一覧にこのセッションが見つかりません（一覧のフォルダが閉じているかもしれません）' }
        if ($hits.Count -gt 1) { Write-Result 'window' '同じ名前のセッションが一覧に複数あります' }
        $hits[0][1].Invoke()
    }

    # ---- 開いた画面がこのセッションか確かめる ----
    $doc = $null
    for ($i = 0; $i -lt 70; $i++) {
        Start-Sleep -Milliseconds 300
        $doc = Find-Doc
        if ($doc) { break }
    }
    if (-not $doc) {
        if ((Get-ClaudeWindows).Count -eq 0) { Write-Result 'window' 'Claude のアプリが開きませんでした' }
        Write-Result 'mismatch' 'このセッションの画面になりませんでした'
    }
    # 画面の中身が切り替わり終わるのを少し待ってから、入力欄を探しなおす
    Start-Sleep -Milliseconds 800
    $edit = $null
    for ($i = 0; $i -lt 20; $i++) {
        $doc = Find-Doc
        if ($doc) { $edit = Find-Edit $doc }
        if ($edit) { break }
        Start-Sleep -Milliseconds 300
    }
    if (-not $doc) { Write-Result 'mismatch' '途中で別の画面に変わりました' }
    if (-not $edit) { Write-Result 'window' '入力欄が見つかりません' }

    # 返事の途中は「停止」、裏の作業が動いている間は「1 件の実行中タスク」のボタンが入力欄のまわりに出る（2026-11-06 に確かめた）
    if (Find-ButtonNear $doc $edit '\A停止\z') { Write-Result 'busy' 'アプリでは返事の途中の表示でした' }
    if (Find-ButtonNear $doc $edit '件の実行中タスク\z' 450) { Write-Result 'busy' 'アプリでは裏の作業が動いている表示でした' }
    $vp = $edit.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    if (([string]$vp.Current.Value).Trim()) { Write-Result 'draft' }

    # ---- 打ち込んで送る ----
    $vp.SetValue($text)
    $send = $null
    for ($i = 0; $i -lt 15; $i++) {
        Start-Sleep -Milliseconds 200
        $send = Find-ButtonNear $doc $edit '\A送信\z'
        if ($send -and $send.Current.IsEnabled -and [string]$vp.Current.Value -ceq $text) { break }
        $send = $null
    }
    # 送る直前にもう一度、画面がこのセッションのままか確かめる
    $docNow = Find-Doc
    if (-not $send -or -not $docNow) {
        try { $vp.SetValue('') } catch { }
        if (-not $docNow) { Write-Result 'mismatch' '送る前に別の画面に変わりました' }
        Write-Result 'nosend' '送信のボタンが押せる状態になりませんでした'
    }
    if ($DryRun) {
        $vp.SetValue('')
        Start-Sleep -Milliseconds 300
        $left = [string]$vp.Current.Value
        Write-Result 'sent' ('dry run' + $(if ($left.Trim()) { '（入力欄が空に戻りませんでした）' } else { '' }))
    }
    $send.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    $cleared = $false
    for ($i = 0; $i -lt 25; $i++) {
        Start-Sleep -Milliseconds 200
        if (-not ([string]$vp.Current.Value).Trim()) { $cleared = $true; break }
    }
    if (-not $cleared) {
        try { $vp.SetValue('') } catch { }
        Write-Result 'nosend' '送信のボタンを押しても、入力欄の文が残りました'
    }

    # メインPCで人がほかのウィンドウを使っていたら、そのウィンドウを手前に戻す（できないこともある）
    $claudeHandles = @((Get-ClaudeWindows) | ForEach-Object { $_.MainWindowHandle })
    if ($prevFg -ne [System.IntPtr]::Zero -and $claudeHandles -notcontains $prevFg) {
        try { [void][TbRevive.Win]::SetForegroundWindow($prevFg) } catch { }
    }
    Write-Result 'sent'
} catch {
    try { Write-Result 'error' $_.Exception.Message } catch { }
    exit 1
}
