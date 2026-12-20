# Claude タスクボード（タスクトレイ常駐アプリ）
# Claude Code の各セッションの状態を一覧表示し、完了・許可待ちを通知する。

# 表示スケール（125%・150% など）に対応する。これが無いと Windows が画面を引き伸ばし、文字がにじむ。
# ウィンドウを作る前に呼ぶ必要がある。
# アプリの ID は、タスクバーで powershell.exe の仲間として束ねられず、ウィンドウのアイコンで出るようにするため。
Add-Type -Namespace ClaudeTaskBoard -Name Native -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
[DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string id);
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
[DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
[DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
[DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
[DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
[DllImport("user32.dll")] public static extern bool AllowSetForegroundWindow(int dwProcessId);
'@
[void][ClaudeTaskBoard.Native]::SetProcessDPIAware()
[void][ClaudeTaskBoard.Native]::SetCurrentProcessExplicitAppUserModelID('ClaudeTaskBoard.App')

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

# 字の大きさ（ポイント）はスケールに合わせて自動で大きくなるが、ピクセルで指定した幅や高さは
# 大きくならない。字がはみ出さないよう、ピクセルの指定はすべて Px() を通す。
$g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
$script:dpiScale = $g.DpiX / 96.0
$g.Dispose()
function Px([int]$n) { return [int][Math]::Round($n * $script:dpiScale) }

# 二重起動防止
$script:mutex = New-Object System.Threading.Mutex($false, 'Local\ClaudeTaskBoard')
# 新しい版への入れ替えのあとは、古い版が終わりきるまで少し待つ（すぐ諦めると、どちらも動いていない状態になりうる）
$gotMutex = $false
try { $gotMutex = $script:mutex.WaitOne(15000) } catch [System.Threading.AbandonedMutexException] { $gotMutex = $true }
if (-not $gotMutex) { exit }

$base = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
$script:stateDir = Join-Path $base '.claude-taskboard\state'
New-Item -ItemType Directory -Path $script:stateDir -Force | Out-Null

. (Join-Path $PSScriptRoot 'TaskBoardCore.ps1')

$script:pcName = $env:COMPUTERNAME
$script:shareDir = Get-ShareDir $base
# タスク一覧（claude space\00_タスク一覧.json）の場所。見つからなければ 5 分ごとに探し直す
$script:taskFile = Get-TaskListFile $base
$script:nextTaskFileTry = (Get-Date).AddMinutes(5)
if (Test-StartClaudeEnabled $base) {
    try {
        Start-Process 'powershell.exe' -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + (Join-Path $PSScriptRoot 'start-claude.ps1') + '"'))
    } catch { }
}
Initialize-Hidden (Join-Path $base '.claude-taskboard\hidden.json') (Get-Date)
Initialize-Confirmed (Join-Path $base '.claude-taskboard\confirmed.json') (Get-Date)
Initialize-Revive $script:shareDir $script:pcName (Join-Path $base '.claude-taskboard\revive-done.json') (Get-Date)
$script:reviveScript = Join-Path $PSScriptRoot 'revive-send.ps1'
$script:reviveWorkDir = Join-Path $base '.claude-taskboard\revive'
$script:settingsFile = Join-Path $base '.claude-taskboard\settings.json'
# 新しい版への入れ替え（TaskBoardCore.ps1 の「新しい版への入れ替え」）。起動の 1 分後から、5 分ごとに見る
$script:installDir = $PSScriptRoot
$script:nextUpdateCheck = (Get-Date).AddMinutes(1)
$script:updateLog = Join-Path $base '.claude-taskboard\update.log'
$script:updatedFile = Join-Path $base '.claude-taskboard\updated.txt'
$script:notifyOn = Get-NotifyEnabled $script:settingsFile

$script:Label = @{
    running = '実行中'; background = '裏で作業中'; permission = '許可待ち'; done = '完了'; stopped = '中断'; idle = '待機中'
    ended = '終了'; chat = 'チャット待ち'; chatdone = 'チャット完了'; stale = '連絡なし'; confirmed = '確認済み'
}
$script:RowColor = @{
    running    = [System.Drawing.Color]::FromArgb(219, 234, 254)
    background = [System.Drawing.Color]::FromArgb(238, 244, 255)
    permission = [System.Drawing.Color]::FromArgb(255, 222, 178)
    done       = [System.Drawing.Color]::FromArgb(209, 245, 214)
    stopped    = [System.Drawing.Color]::FromArgb(245, 240, 225)
    idle       = [System.Drawing.Color]::White
    ended      = [System.Drawing.Color]::FromArgb(235, 235, 235)
    chat       = [System.Drawing.Color]::FromArgb(255, 247, 196)
    chatdone   = [System.Drawing.Color]::FromArgb(209, 245, 214)
    stale      = [System.Drawing.Color]::FromArgb(225, 225, 225)
    confirmed  = [System.Drawing.Color]::White
}

$script:prev = @{}          # session_id -> 前回の状態
$script:firstScan = $true
$script:quitting = $false
$script:lastSig = ''
$script:items = @()
$script:snaps = @()

$uiFont = New-Object System.Drawing.Font('Yu Gothic UI', 10)
$uiFontBold = New-Object System.Drawing.Font('Yu Gothic UI', 10, [System.Drawing.FontStyle]::Bold)

# ---------- トレイアイコン（色で全体の状態を表す） ----------
function New-DotIcon([System.Drawing.Color]$color) {
    $bmp = New-Object System.Drawing.Bitmap(32, 32)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.Clear([System.Drawing.Color]::Transparent)
    $brush = New-Object System.Drawing.SolidBrush($color)
    $g.FillEllipse($brush, 2, 2, 28, 28)
    $f = New-Object System.Drawing.Font('Segoe UI', 15, [System.Drawing.FontStyle]::Bold, [System.Drawing.GraphicsUnit]::Pixel)
    $sf = New-Object System.Drawing.StringFormat
    $sf.Alignment = 'Center'; $sf.LineAlignment = 'Center'
    $g.DrawString('C', $f, [System.Drawing.Brushes]::White, (New-Object System.Drawing.RectangleF(0, 1, 32, 32)), $sf)
    $g.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}
$script:Icons = @{
    idle       = New-DotIcon ([System.Drawing.Color]::FromArgb(120, 120, 120))
    running    = New-DotIcon ([System.Drawing.Color]::FromArgb(37, 99, 235))
    done       = New-DotIcon ([System.Drawing.Color]::FromArgb(22, 163, 74))
    permission = New-DotIcon ([System.Drawing.Color]::FromArgb(234, 88, 12))
}
$script:curIcon = ''

function Format-Time($o) {
    $now = Get-Date
    try {
        switch ($o.eff) {
            'running' {
                $span = $now - [datetime]$o.started
                return ('経過 {0}' -f (Format-Span $span))
            }
            'permission' {
                $t = if ($o.notified) { [datetime]$o.notified } else { [datetime]$o.updated }
                return ('{0} から待機' -f $t.ToString('HH:mm'))
            }
            'background' {
                return ('{0} から' -f ([datetime]$o.updated).ToString('HH:mm'))
            }
            'stopped' {
                $t = if ($o.finished) { [datetime]$o.finished } else { [datetime]$o.updated }
                return ('{0} 中断' -f $t.ToString('HH:mm'))
            }
            { $_ -in 'done', 'chatdone', 'ended', 'confirmed' } {
                if (-not $o.finished) { return '' }
                $fin = [datetime]$o.finished
                $s = $fin.ToString('HH:mm') + ' 完了'
                if ($o.started -and $_ -ne 'ended') { $s += ('（{0}）' -f (Format-Span ($fin - [datetime]$o.started))) }
                return $s
            }
            'chat' {
                $span = $now - [datetime]$o.started
                return ('経過 {0}' -f (Format-Span $span))
            }
            'stale' {
                return ('{0} から連絡なし' -f ([datetime]$o.lastContact).ToString('HH:mm'))
            }
            default {
                if ($o.updated) { return ([datetime]$o.updated).ToString('HH:mm') }
            }
        }
    } catch { }
    return ''
}

function Format-Span([TimeSpan]$t) {
    if ($t.TotalHours -ge 1) { return ('{0}時間{1}分' -f [int][Math]::Floor($t.TotalHours), $t.Minutes) }
    if ($t.TotalMinutes -ge 1) { return ('{0}分{1:00}秒' -f [int][Math]::Floor($t.TotalMinutes), $t.Seconds) }
    return ('{0}秒' -f [int]$t.TotalSeconds)
}

function One-Line([string]$s, [int]$max) {
    if (-not $s) { return '' }
    $t = ($s -replace '\s+', ' ').Trim()
    if ($t.Length -gt $max) { $t = $t.Substring(0, $max) + '…' }
    return $t
}

# ---------- 一覧ウィンドウ ----------
$form = New-Object System.Windows.Forms.Form
$form.Text = 'Claude タスクボード'
# 画面より大きくならないようにする
$workArea = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$form.Size = New-Object System.Drawing.Size([Math]::Min((Px 1150), $workArea.Width), [Math]::Min((Px 680), $workArea.Height))
$form.StartPosition = 'CenterScreen'
$form.Font = $uiFont
$form.ShowInTaskbar = $true

$split = New-Object System.Windows.Forms.SplitContainer
$split.Dock = 'Fill'
$split.Orientation = 'Horizontal'

$lv = New-Object System.Windows.Forms.ListView
$lv.Dock = 'Fill'
$lv.View = 'Details'
$lv.FullRowSelect = $true
$lv.GridLines = $true
$lv.HideSelection = $false
$lv.MultiSelect = $false
# 描き直しのチカチカを防ぐ。DoubleBuffered は外から直接は触れない項目なので、リフレクションで入れる
[System.Windows.Forms.ListView].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'NonPublic,Instance').SetValue($lv, $true, $null)
[void]$lv.Columns.Add('状態', (Px 130))
[void]$lv.Columns.Add('プロジェクト', (Px 140))
[void]$lv.Columns.Add('セッション名', (Px 200))
[void]$lv.Columns.Add('アプリ', (Px 100))
[void]$lv.Columns.Add('指示', (Px 240))
[void]$lv.Columns.Add('時間', (Px 180))
[void]$lv.Columns.Add('結果（最後の返答）', (Px 190))
# PC の列は一番うしろ（2026-12-20、利用者はメインPCでしか動かさないので、ほとんど同じ名前が並ぶ）
[void]$lv.Columns.Add('PC', (Px 100))
$split.Panel1.Controls.Add($lv)

# 並び替え：「状態」の見出しで状態の順（いつもの並び）、「プロジェクト」の見出しでプロジェクト名の順。
# 今の並びの見出しに ▼ を付ける。起動したときは状態の順
$script:sortKey = 'state'
function Set-SortKey([string]$key) {
    $script:sortKey = $key
    $lv.Columns[0].Text = '状態' + $(if ($key -eq 'state') { ' ▼' } else { '' })
    $lv.Columns[1].Text = 'プロジェクト' + $(if ($key -eq 'project') { ' ▼' } else { '' })
}
Set-SortKey 'state'
$lv.Add_ColumnClick({
    param($s, $e)
    $key = switch ($e.Column) { 0 { 'state' } 1 { 'project' } default { $null } }
    if ($key -and $key -ne $script:sortKey) {
        Set-SortKey $key
        Refresh-All
    }
})

$detail = New-Object System.Windows.Forms.TextBox
$detail.Dock = 'Fill'
$detail.Multiline = $true
$detail.ReadOnly = $true
$detail.ScrollBars = 'Vertical'
$detail.BackColor = [System.Drawing.Color]::White
$split.Panel2.Controls.Add($detail)

$bar = New-Object System.Windows.Forms.FlowLayoutPanel
$bar.Dock = 'Bottom'
$bar.Height = Px 46
$bar.Padding = New-Object System.Windows.Forms.Padding((Px 6), (Px 6), (Px 6), (Px 4))
# 窓が狭いときは2段に折り返す（右端のボタンが切れないように）
$bar.WrapContents = $true
$bar.AutoSize = $true
$bar.AutoSizeMode = 'GrowAndShrink'

function New-Btn([string]$text, [int]$w) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text; $b.Width = Px $w; $b.Height = Px 32
    return $b
}
$btnFolder = New-Btn 'フォルダを開く' 120
$btnRemove = New-Btn '一覧から消す' 110
$btnConfirmAll = New-Btn '完了をすべて確認済みにする' 210
$btnConfirmAll.Enabled = $false
$btnClear = New-Btn '完了・終了をまとめて消す' 190
$btnClearSched = New-Btn '定期実行の回を消す' 150
# タスク一覧のタブだけで出す絞り込み
function New-BarLabel([string]$text) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text; $l.AutoSize = $true
    $l.Margin = New-Object System.Windows.Forms.Padding((Px 8), (Px 12), (Px 2), (Px 3))
    return $l
}
function New-BarCombo([int]$w) {
    $c = New-Object System.Windows.Forms.ComboBox
    $c.DropDownStyle = 'DropDownList'; $c.Width = Px $w
    $c.Margin = New-Object System.Windows.Forms.Padding((Px 2), (Px 8), (Px 3), (Px 3))
    [void]$c.Items.Add('すべて'); $c.SelectedIndex = 0
    return $c
}
$lblProj = New-BarLabel 'プロジェクト'
$cmbProj = New-BarCombo 200
$lblApp = New-BarLabel 'アプリ'
$cmbApp = New-BarCombo 130
$chkOld = New-Object System.Windows.Forms.CheckBox
$chkOld.Text = '3日より前の完了・中断も出す'
$chkOld.AutoSize = $true
$chkOld.Margin = New-Object System.Windows.Forms.Padding((Px 16), (Px 10), (Px 3), (Px 3))
$sessCtrls = @($btnFolder, $btnRemove, $btnConfirmAll, $btnClear, $btnClearSched)
$taskCtrls = @($lblProj, $cmbProj, $lblApp, $cmbApp, $chkOld)
foreach ($c in $taskCtrls) { $c.Visible = $false }
$chkTop = New-Object System.Windows.Forms.CheckBox
$chkTop.Text = '常に手前'
$chkTop.AutoSize = $true
$chkTop.Margin = New-Object System.Windows.Forms.Padding((Px 16), (Px 10), (Px 3), (Px 3))
$chkNotify = New-Object System.Windows.Forms.CheckBox
$chkNotify.Text = 'Windows の通知'
$chkNotify.AutoSize = $true
$chkNotify.Margin = New-Object System.Windows.Forms.Padding((Px 16), (Px 10), (Px 3), (Px 3))
$chkNotify.Checked = $script:notifyOn
$bar.Controls.AddRange(@($sessCtrls + $taskCtrls + @($chkTop, $chkNotify)))

# ほかの PC からの最終更新を出す（同期や相手の PC が止まっても気づけるように）
$statusStrip = New-Object System.Windows.Forms.StatusStrip
$statusText = New-Object System.Windows.Forms.ToolStripStatusLabel
$statusText.Spring = $true
$statusText.TextAlign = 'MiddleLeft'
[void]$statusStrip.Items.Add($statusText)

# セッション（フックで拾ったもの）と、タスク一覧（Claude が自分で書いたもの）はタブで分ける。
# 同じ作業が両方に出ることがあるので、混ぜない
$tabs = New-Object System.Windows.Forms.TabControl
$tabs.Dock = 'Fill'
$pageSess = New-Object System.Windows.Forms.TabPage
$pageSess.Text = 'セッション'
$pageSess.Controls.Add($split)
$pageTask = New-Object System.Windows.Forms.TabPage
$pageTask.Text = 'タスク一覧'

$split2 = New-Object System.Windows.Forms.SplitContainer
$split2.Dock = 'Fill'
$split2.Orientation = 'Horizontal'
$lvTask = New-Object System.Windows.Forms.ListView
$lvTask.Dock = 'Fill'
$lvTask.View = 'Details'
$lvTask.FullRowSelect = $true
$lvTask.GridLines = $true
$lvTask.HideSelection = $false
$lvTask.MultiSelect = $false
[System.Windows.Forms.ListView].GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'NonPublic,Instance').SetValue($lvTask, $true, $null)
[void]$lvTask.Columns.Add('状態', (Px 190))
[void]$lvTask.Columns.Add('プロジェクト', (Px 150))
[void]$lvTask.Columns.Add('作業', (Px 260))
[void]$lvTask.Columns.Add('アプリ', (Px 90))
[void]$lvTask.Columns.Add('更新', (Px 100))
[void]$lvTask.Columns.Add('結果', (Px 220))
[void]$lvTask.Columns.Add('次にやること', (Px 200))
$split2.Panel1.Controls.Add($lvTask)
$detailTask = New-Object System.Windows.Forms.TextBox
$detailTask.Dock = 'Fill'
$detailTask.Multiline = $true
$detailTask.ReadOnly = $true
$detailTask.ScrollBars = 'Vertical'
$detailTask.BackColor = [System.Drawing.Color]::White
$split2.Panel2.Controls.Add($detailTask)
$pageTask.Controls.Add($split2)
$tabs.TabPages.AddRange(@($pageSess, $pageTask))
$form.Controls.Add($tabs)
$form.Controls.Add($bar)
$form.Controls.Add($statusStrip)
# 一覧と詳細の境目。大きさが決まってから指定する（先に指定すると小さい値に丸められる）
$split.SplitterDistance = [int]($split.Height * 0.68)
$script:split2Set = $false

function Get-Selected {
    if ($lv.SelectedItems.Count -eq 0) { return $null }
    $id = [string]$lv.SelectedItems[0].Tag
    return ($script:items | Where-Object { $_.session_id -eq $id } | Select-Object -First 1)
}

function Show-Detail {
    $o = Get-Selected
    if (-not $o) { $detail.Text = ''; return }
    $nl = "`r`n"
    $t = '状態: ' + $script:Label[$o.eff] + '    ' + (Format-Time $o) + $nl
    if ($o.title) { $t += 'セッション名: ' + $o.title + $nl }
    $ap = Get-AppLabel ([string]$o.app)
    if ($ap) { $t += 'アプリ: ' + $ap + $nl }
    $t += 'PC: ' + $o.pc + $nl
    if ($o.sched) { $t += '定期実行: ' + $o.sched + $nl }
    if ($o.rcOff) { $t += (Format-RcOff $o) + $nl }
    if ($o.eff -eq 'stale') { $t += '※この PC からの連絡が途絶えています。実際の状態は分かりません。' + $nl }
    if ($o.cwd) { $t += 'フォルダ: ' + $o.cwd + $nl }
    if ($o.eff -eq 'permission' -and $o.message) { $t += '通知: ' + $o.message + $nl }
    $rs = Get-ReviveStatus $o $script:snaps (Get-Date)
    if ($rs) { $t += $rs.text + $nl }
    if ($o.eff -eq 'background' -and $o.background) { $t += $nl + '■ 裏で動いている作業' + $nl + (([string]$o.background) -replace "`r?`n", $nl) + $nl }
    if ($o.bgIdle) {
        $t += ('※裏の作業が残っていましたが、{0} 分以上何も書かれていないので完了にしました（終わらずに残った待ちのコマンドなど）。' -f $script:BackgroundIdleMinutes) + $nl
        if ($o.background) { $t += '  残っていた作業：' + ((([string]$o.background) -replace "`r?`n", ' ／ ')) + $nl }
    }
    $t += $nl + '■ 指示' + $nl + (([string]$o.prompt) -replace "`r?`n", $nl) + $nl
    if ($o.result) { $t += $nl + '■ 結果（最後の返答）' + $nl + (([string]$o.result) -replace "`r?`n", $nl) + $nl }
    $detail.Text = $t
}

function Update-List([object[]]$items) {
    $sig = ($items | ForEach-Object { '{0}|{1}|{2}|{3}|{4}|{5}' -f $_.session_id, $_.eff, $_.updated, $_.title, $_.rcOff, $_.app }) -join ';'
    if ($sig -eq $script:lastSig -and $lv.Items.Count -eq $items.Count) {
        # 並びが同じなら時間の列だけ更新。文字が変わらない行は触らない（入れるだけで描き直される）
        for ($i = 0; $i -lt $items.Count; $i++) {
            $text = Format-Time $items[$i]
            $cell = $lv.Items[$i].SubItems[5]
            if ($cell.Text -cne $text) { $cell.Text = $text }
        }
        return
    }
    $script:lastSig = $sig
    $selId = $null
    if ($lv.SelectedItems.Count -gt 0) { $selId = [string]$lv.SelectedItems[0].Tag }
    # 一覧を作り直してもスクロールの位置を保つ
    $topIndex = if ($lv.TopItem) { $lv.TopItem.Index } else { 0 }
    $lv.BeginUpdate()
    $lv.Items.Clear()
    foreach ($o in $items) {
        $label = $script:Label[$o.eff]; if (-not $label) { $label = [string]$o.eff }
        if ($o.rcOff) { $label += '・切断' }
        $proj = if ($o.project) { [string]$o.project } else { '' }
        $it = New-Object System.Windows.Forms.ListViewItem($label)
        [void]$it.SubItems.Add($proj)
        [void]$it.SubItems.Add((One-Line ([string]$o.title) 120))
        [void]$it.SubItems.Add((Get-AppLabel ([string]$o.app)))
        [void]$it.SubItems.Add((One-Line ([string]$o.prompt) 120))
        [void]$it.SubItems.Add((Format-Time $o))
        [void]$it.SubItems.Add((One-Line ([string]$o.result) 120))
        [void]$it.SubItems.Add([string]$o.pc)
        $it.Tag = [string]$o.session_id
        $c = $script:RowColor[$o.eff]; if ($c) { $it.BackColor = $c }
        if ($o.eff -in 'permission', 'done') { $it.Font = $uiFontBold }
        [void]$lv.Items.Add($it)
        if ($selId -and $selId -eq [string]$o.session_id) { $it.Selected = $true }
    }
    $lv.EndUpdate()
    if ($topIndex -gt 0 -and $lv.Items.Count -gt 0) {
        $lv.TopItem = $lv.Items[[Math]::Min($topIndex, $lv.Items.Count - 1)]
    }
    Show-Detail
}

# ---------- タスク一覧のタブ ----------
$script:allTasks = @()
$script:taskRows = @()
$script:taskPrev = @{}
$script:taskFirst = $true
$script:taskSig = ''
$script:taskSortKey = 'state'
$script:fillingCombo = $false
$script:TaskColor = @{
    waiting = $script:RowColor.permission; running = $script:RowColor.running
    stopped = $script:RowColor.ended; done = $script:RowColor.done
}

function Set-TaskSortKey([string]$key) {
    $script:taskSortKey = $key
    $lvTask.Columns[0].Text = '状態' + $(if ($key -eq 'state') { ' ▼' } else { '' })
    $lvTask.Columns[1].Text = 'プロジェクト' + $(if ($key -eq 'project') { ' ▼' } else { '' })
}
Set-TaskSortKey 'state'

function Get-TaskFilter([System.Windows.Forms.ComboBox]$c) {
    if ($c.SelectedIndex -le 0) { return '' }
    return [string]$c.SelectedItem
}

# 選ぶ欄の中身を、今あるプロジェクト・アプリにそろえる。選んでいたものが無くなったら「すべて」に戻す
function Set-ComboItems([System.Windows.Forms.ComboBox]$c, [string[]]$values) {
    $want = @('すべて') + @($values | Where-Object { $_ })
    $have = @($c.Items | ForEach-Object { [string]$_ })
    if (($want -join "`n") -ceq ($have -join "`n")) { return }
    $sel = [string]$c.SelectedItem
    $script:fillingCombo = $true
    try {
        $c.BeginUpdate(); $c.Items.Clear(); [void]$c.Items.AddRange([object[]]$want); $c.EndUpdate()
        $i = [array]::IndexOf($want, $sel); if ($i -lt 0) { $i = 0 }
        $c.SelectedIndex = $i
    } finally { $script:fillingCombo = $false }
}

function Get-SelectedTask {
    if ($lvTask.SelectedItems.Count -eq 0) { return $null }
    $id = [string]$lvTask.SelectedItems[0].Tag
    return ($script:taskRows | Where-Object { $_.id -eq $id } | Select-Object -First 1)
}

function Show-TaskDetail {
    $o = Get-SelectedTask
    if (-not $o) {
        $t = if ($lvTask.Items.Count -eq 0) { 'ここに出すタスクはありません。Claude が作業を受けると、ここに出ます（絞り込みと「3日より前の完了・中断も出す」も確かめてください）。' } else { '' }
        if ($detailTask.Text -cne $t) { $detailTask.Text = $t }
        return
    }
    $now = Get-Date
    $nl = "`r`n"
    $t = '状態: ' + (Get-TaskLabel $o $now) + $nl
    $t += '作業: ' + $o.title + $nl
    if ($o.project) { $t += 'プロジェクト: ' + $o.project + $nl }
    if ($o.app) { $t += 'アプリ: ' + $o.app + $nl }
    if ($o.created) { $t += '始めた日時: ' + $o.created.ToString('M/d HH:mm') + $nl }
    if ($o.updated) { $t += '最後の更新: ' + $o.updated.ToString('M/d HH:mm') + $nl }
    if (Test-TaskStale $o $now) { $t += ('※作業中のまま {0} 時間以上、更新がありません。止まっているかもしれません。' -f $script:TaskStaleHours) + $nl }
    if ($o.summary) { $t += $nl + '■ 結果' + $nl + $o.summary + $nl }
    if ($o.next) { $t += $nl + '■ 次にやること' + $nl + $o.next + $nl }
    if ($detailTask.Text -cne $t) { $detailTask.Text = $t }
}

function Update-TaskList {
    $now = Get-Date
    $rows = @(Get-TaskView $script:allTasks $now (Get-TaskFilter $cmbProj) (Get-TaskFilter $cmbApp) $chkOld.Checked $script:taskSortKey)
    $script:taskRows = $rows
    $sig = ($rows | ForEach-Object { @($_.id, (Get-TaskLabel $_ $now), (Format-TaskTime $_ $now), $_.title, $_.project, $_.app, $_.summary, $_.next) -join '|' }) -join "`n"
    if ($sig -ceq $script:taskSig -and $lvTask.Items.Count -eq $rows.Count) { Show-TaskDetail; return }
    $script:taskSig = $sig
    $selId = $null
    if ($lvTask.SelectedItems.Count -gt 0) { $selId = [string]$lvTask.SelectedItems[0].Tag }
    $topIndex = if ($lvTask.TopItem) { $lvTask.TopItem.Index } else { 0 }
    $lvTask.BeginUpdate()
    $lvTask.Items.Clear()
    foreach ($o in $rows) {
        $it = New-Object System.Windows.Forms.ListViewItem((Get-TaskLabel $o $now))
        [void]$it.SubItems.Add([string]$o.project)
        [void]$it.SubItems.Add((One-Line $o.title 120))
        [void]$it.SubItems.Add([string]$o.app)
        [void]$it.SubItems.Add((Format-TaskTime $o $now))
        [void]$it.SubItems.Add((One-Line $o.summary 120))
        [void]$it.SubItems.Add((One-Line $o.next 120))
        $it.Tag = [string]$o.id
        $c = $script:TaskColor[[string]$o.status]; if ($c) { $it.BackColor = $c }
        if ($o.status -eq 'waiting') { $it.Font = $uiFontBold }
        [void]$lvTask.Items.Add($it)
        if ($selId -and $selId -eq [string]$o.id) { $it.Selected = $true }
    }
    $lvTask.EndUpdate()
    if ($topIndex -gt 0 -and $lvTask.Items.Count -gt 0) {
        $lvTask.TopItem = $lvTask.Items[[Math]::Min($topIndex, $lvTask.Items.Count - 1)]
    }
    Show-TaskDetail
}

# タスク一覧を読み、確認待ち・完了に変わったものを知らせる（Refresh-All から呼ぶ）
function Refresh-Tasks([datetime]$now) {
    if (-not $script:taskFile -and $now -ge $script:nextTaskFileTry) {
        $script:nextTaskFileTry = $now.AddMinutes(5)
        $script:taskFile = Get-TaskListFile $base
    }
    $all = @(Read-TaskList $script:taskFile $now)
    $script:allTasks = $all
    # 一度も読めていない間は知らせない（あとで読めたとき、前からの確認待ち・完了をまとめて知らせないように）
    $loaded = $null -ne $script:taskCache.tasks
    foreach ($t in @(Get-TaskNotifications $all $script:taskPrev (-not $loaded -or $script:taskFirst) $now)) {
        $kind = if ($t.status -eq 'waiting') { '確認待ち' } else { '完了' }
        $sub = @(@($t.project, $t.app) | Where-Object { $_ })
        $body = if ($sub.Count) { '（' + ($sub -join '／') + '）' } else { '' }
        $extra = if ($t.status -eq 'waiting' -and $t.next) { $t.next } else { $t.summary }
        if ($extra) { $body += "`n" + (One-Line $extra 80) }
        if (-not $body) { $body = $kind }
        $icon = if ($t.status -eq 'waiting') { [System.Windows.Forms.ToolTipIcon]::Warning } else { [System.Windows.Forms.ToolTipIcon]::Info }
        Show-Balloon 8000 ($kind + '：' + (One-Line $t.title 50)) $body $icon
    }
    if ($loaded) { $script:taskFirst = $false }
    $nWait = @($all | Where-Object { $_.status -eq 'waiting' }).Count
    $pt = if ($nWait -gt 0) { "タスク一覧（確認待ち $nWait）" } else { 'タスク一覧' }
    if ($pageTask.Text -cne $pt) { $pageTask.Text = $pt }
    if ($form.Visible) {
        $projs = @($all | ForEach-Object { [string]$_.project } | Where-Object { $_ } | Select-Object -Unique | Sort-Object { [regex]::Replace($_, '\d+', { param($m) $m.Value.PadLeft(12, '0') }) })
        $apps = @($all | ForEach-Object { [string]$_.app } | Where-Object { $_ } | Select-Object -Unique | Sort-Object)
        Set-ComboItems $cmbProj $projs
        Set-ComboItems $cmbApp $apps
        if ($tabs.SelectedTab -eq $pageTask) {
            $statusText.Text = Get-TaskStatusText $script:taskFile $all
            Update-TaskList
        }
    }
}

# ---------- タスクトレイ ----------
$notify = New-Object System.Windows.Forms.NotifyIcon
$notify.Icon = $script:Icons.idle
$notify.Text = 'Claude タスクボード'
$notify.Visible = $true

$menu = New-Object System.Windows.Forms.ContextMenuStrip
$miOpen = $menu.Items.Add('一覧を開く')
$miOpen.Font = New-Object System.Drawing.Font($menu.Font, [System.Drawing.FontStyle]::Bold)
$miConfirmAll = $menu.Items.Add('完了をすべて確認済みにする')
$miConfirmAll.Enabled = $false
$miClear = $menu.Items.Add('完了・終了をまとめて消す')
$miClearSched = $menu.Items.Add('定期実行の回を消す')
$miNotify = $menu.Items.Add('Windows の通知を出す')
$miNotify.CheckOnClick = $true
$miNotify.Checked = $script:notifyOn
[void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$miExit = $menu.Items.Add('終了')
$notify.ContextMenuStrip = $menu

# Windows の通知はここからだけ出す。オフのときは出さない（トレイの色と一覧は変わる）
function Show-Balloon([int]$ms, [string]$title, [string]$body, [System.Windows.Forms.ToolTipIcon]$icon) {
    if ($script:notifyOn) { $notify.ShowBalloonTip($ms, $title, $body, $icon) }
}

function Set-NotifyOn([bool]$on) {
    if ($script:notifyOn -eq $on) { return }
    $script:notifyOn = $on
    Set-NotifyEnabled $script:settingsFile $on
    $chkNotify.Checked = $on
    $miNotify.Checked = $on
}

# 確かめの画面を出している間は、新しい版への入れ替えをしない（画面の裏でアプリが終わらないように）
$script:dialogOpen = 0
function Show-Box([scriptblock]$sb) {
    $script:dialogOpen++
    try { & $sb } finally { $script:dialogOpen-- }
}

function Open-Board {
    $form.Show()
    if ($form.WindowState -eq 'Minimized') { $form.WindowState = 'Normal' }
    $form.Activate()
    Refresh-All
}

# まとめて消す前に、件数を出して確かめる（2026-11-12、利用者の要望。消すと「回復」を選べる行が無くなるため）。
# 既定のボタンは「キャンセル」（Enter の押し間違いで消さない）
function Clear-Rows([object[]]$targets, [string]$title, [string]$none, [string]$msg) {
    $targets = @($targets | Where-Object { $_ })
    if ($targets.Count -eq 0) {
        $ok = [System.Windows.Forms.MessageBoxButtons]::OK
        $info = [System.Windows.Forms.MessageBoxIcon]::Information
        Show-Box {
            if ($form.Visible) { [void][System.Windows.Forms.MessageBox]::Show($form, $none, $title, $ok, $info) }
            else { [void][System.Windows.Forms.MessageBox]::Show($none, $title, $ok, $info) }
        }
        return
    }
    $btns = [System.Windows.Forms.MessageBoxButtons]::OKCancel
    $icon = [System.Windows.Forms.MessageBoxIcon]::Warning
    $def = [System.Windows.Forms.MessageBoxDefaultButton]::Button2
    # 一覧が開いていれば一覧の上に出す（「常に手前」のときに後ろに隠れないように）
    $ans = Show-Box {
        if ($form.Visible) { [System.Windows.Forms.MessageBox]::Show($form, $msg, $title, $btns, $icon, $def) }
        else { [System.Windows.Forms.MessageBox]::Show($msg, $title, $btns, $icon, $def) }
    }
    if ($ans -ne [System.Windows.Forms.DialogResult]::OK) { return }
    foreach ($o in $targets) {
        Remove-Item-FromBoard $o (Get-Date)
    }
    Refresh-All
}

function Clear-Finished {
    $targets = @($script:items | Where-Object { $_.eff -in 'done', 'stopped', 'ended', 'chatdone', 'confirmed' })
    $msg = "完了・中断・終了・確認済みの {0} 件を、一覧から消します。`r`n`r`n消した行は、右クリックの「回復」も選べなくなります（同じセッションに新しい指示が出ると、また出ます）。`r`n`r`n消しますか？" -f $targets.Count
    Clear-Rows $targets '完了・終了をまとめて消す' '消す行（完了・中断・終了・確認済み）はありません。' $msg
}

# 定期実行の回（指示が定期タスクのもの）のうち、動いていないものだけを消す（2026-11-17、利用者の要望。終了がたまるため）。
# 人が指示を出した会話・動いている回は消さない
function Clear-Scheduled {
    $targets = @(Get-ScheduledTargets $script:items)
    $names = @($targets | Group-Object sched | Sort-Object Name | ForEach-Object { '・{0}（{1} 件）' -f $_.Name, $_.Count })
    $msg = "定期実行の回の {0} 件を、一覧から消します。`r`n`r`n{1}`r`n`r`n動いている回と、人が指示を出した会話は消しません。消した回は、右クリックの「回復」も選べなくなります。`r`n`r`n消しますか？" -f $targets.Count, ($names -join "`r`n")
    Clear-Rows $targets '定期実行の回を消す' '消す定期実行の回（動いていないもの）はありません。' $msg
}

# 未確認の完了をまとめて確認済みにする（見ている PC だけ。共有しない）
function Confirm-All {
    $null = Confirm-AllDone $script:items (Get-Date)
    Refresh-All
}

function Refresh-All {
    $now = Get-Date
    $localItems = @(Read-LocalStates $script:stateDir $script:pcName)
    # リモート操作が切れた会話の印（見に行くのは 30 分に 1 回）
    Update-RcOff $localItems $now
    # この PC あての回復の頼みを扱う（打ち込みは別のプロセス。結果は snapshot で返す）
    Step-Revive $localItems $script:shareDir $script:pcName $script:reviveScript $script:reviveWorkDir $now
    Publish-Snapshot $script:shareDir $script:pcName $localItems $now @(Get-ReviveResults $now)
    $snaps = @(Read-RemoteSnapshots $script:shareDir $script:pcName $now)
    $script:snaps = $snaps
    $items = @(Sort-Items @(Merge-Items $localItems @(Get-RemoteItems $snaps)) $script:sortKey)
    $script:items = $items

    # 自分が出した回復の頼みの結果
    foreach ($st in @(Get-ReviveNotices $snaps $now)) {
        $icon = if ($st.code -eq 'sent') { [System.Windows.Forms.ToolTipIcon]::Info } else { [System.Windows.Forms.ToolTipIcon]::Warning }
        Show-Balloon 8000 ('回復：' + (One-Line ([string]$st.req.title) 40)) ($script:ReviveMessages[$st.code]) $icon
    }

    # 状態の変化を通知
    foreach ($n in @(Get-Notifications $items $script:prev $script:firstScan $now)) {
        $o = $n.item
        $proj = if ($o.project) { [string]$o.project } else { 'Claude Code' }
        if ($n.kind -eq 'done') {
            $body = One-Line ([string]$o.prompt) 60
            if ($o.result) { $body += "`n→ " + (One-Line ([string]$o.result) 80) }
            if (-not $body) { $body = '作業が終わりました' }
            Show-Balloon 6000 ('完了：' + $proj) $body ([System.Windows.Forms.ToolTipIcon]::Info)
        }
        else {
            $body = if ($o.message) { One-Line ([string]$o.message) 100 } else { '確認が必要です' }
            Show-Balloon 8000 ('許可待ち：' + $proj) $body ([System.Windows.Forms.ToolTipIcon]::Warning)
        }
    }
    foreach ($s in @(Get-StaleAlerts $snaps $script:firstScan)) {
        $body = '{0} の時点から更新が届いていません。PC の電源・スリープ・Dropbox の同期を確かめてください。' -f $s.publishedAt.ToString('HH:mm')
        Show-Balloon 8000 ('連絡なし：' + $s.pc) $body ([System.Windows.Forms.ToolTipIcon]::Warning)
    }
    $script:firstScan = $false

    # アイコンとツールチップ
    $nRun = @($items | Where-Object { $_.eff -in 'running', 'chat' }).Count
    $nBg = @($items | Where-Object { $_.eff -eq 'background' }).Count
    $nPerm = @($items | Where-Object { $_.eff -eq 'permission' }).Count
    $nDone = @($items | Where-Object { $_.eff -eq 'done' }).Count
    $hasDone = $nDone -gt 0
    if ($btnConfirmAll.Enabled -ne $hasDone) { $btnConfirmAll.Enabled = $hasDone }
    if ($miConfirmAll.Enabled -ne $hasDone) { $miConfirmAll.Enabled = $hasDone }
    $key = 'idle'
    if ($nPerm -gt 0) { $key = 'permission' }
    elseif ($nDone -gt 0) { $key = 'done' }
    elseif (($nRun + $nBg) -gt 0) { $key = 'running' }
    if ($key -ne $script:curIcon) {
        # タスクバーとタイトルバーも、トレイと同じ色のアイコンにする
        $notify.Icon = $script:Icons[$key]
        $form.Icon = $script:Icons[$key]
        $script:curIcon = $key
    }
    $tip = "実行中 $nRun / 裏で作業中 $nBg / 許可待ち $nPerm / 未確認の完了 $nDone"
    if ($tip.Length -gt 63) { $tip = $tip.Substring(0, 63) }
    $notify.Text = $tip
    $form.Text = "Claude タスクボード　（$tip）"
    $statusText.Text = Get-ShareStatusText $script:shareDir $snaps
    # タスク一覧で何か起きても、セッションの一覧の更新は止めない
    try { Refresh-Tasks $now }
    catch {
        if ($_.Exception.Message -ne $script:lastTaskError) {
            $script:lastTaskError = $_.Exception.Message
            try { Add-Content -LiteralPath (Join-Path $base '.claude-taskboard\error.log') -Value ('{0} タスク一覧: {1} ({2})' -f (Get-Date).ToString('o'), $_.Exception.Message, $_.InvocationInfo.PositionMessage) -Encoding UTF8 } catch { }
        }
    }

    if ($form.Visible) {
        Update-List $items
        # 回復の結果など、行の並びが変わらなくても詳細が変わることがある（同じ文字なら WinForms が省く）
        Show-Detail
    }
}

# ---------- イベント ----------
$notify.Add_DoubleClick({ Open-Board })
$notify.Add_BalloonTipClicked({ Open-Board })
$miOpen.Add_Click({ Open-Board })
$miClear.Add_Click({ Clear-Finished })
$miClearSched.Add_Click({ Clear-Scheduled })
$miConfirmAll.Add_Click({ Confirm-All })
function Exit-App {
    $script:quitting = $true
    $timer.Stop()
    $notify.Visible = $false
    $notify.Dispose()
    $form.Close()
    $script:ctx.ExitThread()
}
$miExit.Add_Click({ Exit-App })

# ---------- 新しい版への入れ替え ----------
function Write-UpdateLog([string]$msg) {
    try { Add-Content -LiteralPath $script:updateLog -Value ((Get-Date).ToString('o') + ' ' + $msg) -Encoding UTF8 } catch { }
}
function Invoke-UpdateCheck {
    if ((Get-Date) -lt $script:nextUpdateCheck) { return }
    # 回復の打ち込みの途中（結果を受け取れなくなる）と、確かめの画面を出している間は、1 分後にまた見る
    if ($script:reviveWorker -or $script:dialogOpen -gt 0) { $script:nextUpdateCheck = (Get-Date).AddMinutes(1); return }
    $script:nextUpdateCheck = (Get-Date).AddMinutes($script:UpdateCheckMinutes)
    $src = Get-UpdateSource $script:installDir $base
    $rel = Get-ReadyUpdate $src $script:installDir
    if (-not $rel) { return }
    try { Install-Update $src $script:installDir $rel }
    catch { Write-UpdateLog ('入れ替えに失敗: ' + $_.Exception.Message); return }
    Write-UpdateLog ('入れ替えた: ' + $rel.version + '（元：' + $src + '）')
    Restart-Self ([string]$rel.version)
}

# 起動し直す。$first は updated.txt の 1 行目（版の名前。倍率で起動し直すときは 'dpi'）。
# 新しく起動したほうが、版の名前なら知らせ、一覧を開いていたら新しいほうでも開く
function Restart-Self([string]$first) {
    $lines = @($first)
    if ($form.Visible) { $lines += 'open' }
    try { [System.IO.File]::WriteAllText($script:updatedFile, ($lines -join "`n")) } catch { }
    # 自分が終わるのを待ってから新しい版を起動する（二重起動防止があるので、先に起動すると新しい版が止まる）
    $wscript = Join-Path $env:WINDIR 'System32\wscript.exe'
    $vbs = (Join-Path $script:installDir 'start-taskboard.vbs').Replace("'", "''")
    $cmd = "Wait-Process -Id $PID -ErrorAction SilentlyContinue; Start-Process -FilePath '$wscript' -ArgumentList ('`"' + '$vbs' + '`"')"
    $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($cmd))
    try {
        Start-Process 'powershell.exe' -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $enc)
    } catch { Write-UpdateLog ('起動し直しに失敗: ' + $_.Exception.Message); return }
    Exit-App
}

# 画面の倍率が起動したときと変わったら（リモートデスクトップとメインPCの前の画面の行き来）、起動し直して字のにじみを消す
$script:startDpi = [int][Math]::Round($script:dpiScale * 96)
function Invoke-DpiCheck {
    $now = Get-Date
    if ($script:dpiRestartOff -or $now -lt $script:nextDpiCheck) { return }
    $script:nextDpiCheck = $now.AddMinutes($script:DpiCheckMinutes)
    $cur = Get-PrimaryMonitorDpi
    if (-not (Test-DpiRestart $script:startDpi $cur)) { return }
    # 回復の打ち込みの途中と、確かめの画面を出している間は待つ（次の回にまた見る）
    if ($script:reviveWorker -or $script:dialogOpen -gt 0) { return }
    Write-UpdateLog ('画面の倍率が変わったので起動し直す: ' + $script:startDpi + ' → ' + $cur)
    Restart-Self ('dpi:' + $cur)
}

$form.Add_FormClosing({
    param($s, $e)
    if (-not $script:quitting -and $e.CloseReason -eq [System.Windows.Forms.CloseReason]::UserClosing) {
        $e.Cancel = $true
        $form.Hide()
    }
})

$lv.Add_SelectedIndexChanged({ Show-Detail })
$lvTask.Add_SelectedIndexChanged({ Show-TaskDetail })
$lvTask.Add_ColumnClick({
    param($s, $e)
    $key = switch ($e.Column) { 0 { 'state' } 1 { 'project' } default { $null } }
    if ($key -and $key -ne $script:taskSortKey) { Set-TaskSortKey $key; Update-TaskList }
})
$cmbProj.Add_SelectedIndexChanged({ if (-not $script:fillingCombo) { Update-TaskList } })
$cmbApp.Add_SelectedIndexChanged({ if (-not $script:fillingCombo) { Update-TaskList } })
$chkOld.Add_CheckedChanged({ Update-TaskList })
# タブを切り替えたら、下のボタンもそのタブのものにする
$tabs.Add_SelectedIndexChanged({
    $isTask = $tabs.SelectedTab -eq $pageTask
    foreach ($c in $sessCtrls) { $c.Visible = -not $isTask }
    foreach ($c in $taskCtrls) { $c.Visible = $isTask }
    # 見えていないタブの境目は大きさが決まらないので、初めて開いたときに決める
    if ($isTask -and -not $script:split2Set -and $split2.Height -gt 0) {
        $split2.SplitterDistance = [int]($split2.Height * 0.68)
        $script:split2Set = $true
    }
    $script:lastSig = ''; $script:taskSig = ''
    Refresh-All
})

# 行をクリックしたら Windows アプリのそのセッションを開き、完了の行なら確認済みにする。
# 確認済みにすると行が下へ動き、同じ場所に別の行が来る。直後のクリック（ゆっくりした
# ダブルクリックの2回目）でその行まで開かないよう、少しの間は無視する。
$script:lastMoved = [datetime]::MinValue
# ---------- セッションを開いたあと、タスクボードを手前に戻す ----------
# リンクを開くと Claude のアプリが手前に出るので、アプリが出たのを見てから手前に戻す（出ること自体は止められない）。
# アプリは少し遅れてもう一度手前に出ることがあるので、4 秒の間は見続ける。
# 手前に来たのが Claude のアプリのときだけ戻す。人がクリックや Alt+Tab をしたら見るのをやめる（自分でアプリに移ったときに引き戻さない）
function Test-ClaudeInFront {
    $h = [ClaudeTaskBoard.Native]::GetForegroundWindow()
    if ($h -eq [IntPtr]::Zero -or $h -eq $form.Handle) { return $false }
    [uint32]$procId = 0
    [void][ClaudeTaskBoard.Native]::GetWindowThreadProcessId($h, [ref]$procId)
    try { return ((Get-Process -Id $procId -ErrorAction Stop).ProcessName -eq 'claude') } catch { return $false }
}

# 左・右のボタン、Alt、Windows キー。押している間か、前回調べたあとに押されていれば 0 以外になる
function Test-UserActed {
    # 途中で抜けない（読むと「押された」印が消えるので、古い印を残さないよう全部読む）
    $acted = $false
    foreach ($vk in 0x01, 0x02, 0x12, 0x5B) {
        if ([ClaudeTaskBoard.Native]::GetAsyncKeyState($vk) -ne 0) { $acted = $true }
    }
    return $acted
}

function Restore-Front {
    if ([ClaudeTaskBoard.Native]::SetForegroundWindow($form.Handle) -and
        [ClaudeTaskBoard.Native]::GetForegroundWindow() -eq $form.Handle) { return }
    # Windows に断られたときは、手前のウィンドウの入力に一時的につないでから移す
    [uint32]$procId = 0
    $other = [ClaudeTaskBoard.Native]::GetWindowThreadProcessId([ClaudeTaskBoard.Native]::GetForegroundWindow(), [ref]$procId)
    $me = [ClaudeTaskBoard.Native]::GetCurrentThreadId()
    $attached = [ClaudeTaskBoard.Native]::AttachThreadInput($me, $other, $true)
    try {
        [void][ClaudeTaskBoard.Native]::BringWindowToTop($form.Handle)
        [void][ClaudeTaskBoard.Native]::SetForegroundWindow($form.Handle)
    } finally {
        if ($attached) { [void][ClaudeTaskBoard.Native]::AttachThreadInput($me, $other, $false) }
    }
}

$script:refocusUntil = [datetime]::MinValue
$refocusTimer = New-Object System.Windows.Forms.Timer
$refocusTimer.Interval = 100
$refocusTimer.Add_Tick({
    $now = Get-Date
    if ($now -gt $script:refocusUntil -or (Test-UserActed)) { $refocusTimer.Stop(); return }
    if (Test-ClaudeInFront) { Restore-Front }
})

$lv.Add_MouseClick({
    param($s, $e)
    if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
    if (((Get-Date) - $script:lastMoved).TotalMilliseconds -lt 1000) { return }
    $o = Get-Selected
    if (-not $o) { return }
    # この PC の T3 Code・Orca の会話は、そのアプリで開く（その窓を前に出す。タスクボードは前に戻さない）
    $kind = Get-OpenKind $o
    $link = ''
    if ($kind -eq 't3') {
        $t3 = Get-T3Link $o
        if ($t3) {
            try { [void][ClaudeTaskBoard.Native]::AllowSetForegroundWindow(-1); Start-Process $t3 } catch { }
        } else {
            Show-Balloon 6000 'T3 Code' 'この会話を T3 Code の記録から見つけられませんでした。' ([System.Windows.Forms.ToolTipIcon]::Warning)
        }
    } elseif ($kind -eq 'orca') {
        if (Test-Path -LiteralPath $script:OrcaCli) {
            try { [void][ClaudeTaskBoard.Native]::AllowSetForegroundWindow(-1); Start-Process -FilePath $script:OrcaCli -ArgumentList @('window', 'focus', 'main') -WindowStyle Hidden } catch { }
        } else {
            Show-Balloon 6000 'Orca' 'Orca のコマンドが見つかりませんでした。' ([System.Windows.Forms.ToolTipIcon]::Warning)
        }
    } else {
        $link = Get-SessionLink $o
    }
    if ($link) {
        try {
            Start-Process $link
            $null = Test-UserActed   # このクリックの分を消す
            $script:refocusUntil = (Get-Date).AddSeconds(4)
            $refocusTimer.Start()
        } catch { }
    }
    if ($o.eff -eq 'done') {
        Add-Confirmed $o (Get-Date)
        $script:lastMoved = Get-Date
        Refresh-All
    }
})

# ---------- 行の右クリック：切れたセッションの回復 ----------
# セッションのある PC の常駐アプリが、Claude のアプリでそのセッションを開いて確認の文を送る（TaskBoardCore.ps1 の「切れたセッションの回復」）
$rowMenu = New-Object System.Windows.Forms.ContextMenuStrip
$miRevive = $rowMenu.Items.Add('回復（確認の文を送ってつなぎ直す）')
$rowMenu.Add_Opening({
    param($s, $e)
    # 行の無いところで右クリックしたときは出さない（前に選んだ行に送らないように）
    if (-not $lv.HitTest($lv.PointToClient([System.Windows.Forms.Cursor]::Position)).Item) { $e.Cancel = $true; return }
    $o = Get-Selected
    if (-not $o) { $e.Cancel = $true; return }
    $miRevive.Enabled = Test-ReviveAllowed $o
    $miRevive.Text = if ($miRevive.Enabled) { '回復（確認の文を送ってつなぎ直す）' }
    elseif ($o.eff -in $script:ActiveEffs) { '回復（動いている・許可待ちのセッションには送りません）' }
    else { '回復（セッション名が分からないので送れません）' }
})
$miRevive.Add_Click({
    $o = Get-Selected
    if (-not $o -or -not (Test-ReviveAllowed $o)) { return }
    $msg = "「{0}」（{1}）に、次の確認の文を送ります。`r`n`r`n{2}`r`n`r`nリモート操作が切れたセッションは、これでつながりが戻ります。会話に確認のやりとりが残り、利用量も少し使います。送りますか？" -f $o.title, $o.pc, $script:ReviveText
    $ans = Show-Box { [System.Windows.Forms.MessageBox]::Show($form, $msg, '回復', [System.Windows.Forms.MessageBoxButtons]::OKCancel, [System.Windows.Forms.MessageBoxIcon]::Question) }
    if ($ans -ne [System.Windows.Forms.DialogResult]::OK) { return }
    $null = Add-ReviveRequest $o (Get-Date)
    if ($script:reviveError) {
        Show-Box { [System.Windows.Forms.MessageBox]::Show($form, '共有フォルダに頼みを書けませんでした：' + $script:reviveError, '回復') } | Out-Null
    }
    Refresh-All
})
$lv.ContextMenuStrip = $rowMenu

$btnFolder.Add_Click({
    $o = Get-Selected
    if ($o -and $o.cwd -and (Test-Path -LiteralPath $o.cwd)) { Start-Process explorer.exe $o.cwd }
})
$btnRemove.Add_Click({
    $o = Get-Selected
    if ($o) { Remove-Item-FromBoard $o (Get-Date); Refresh-All }
})
$btnClear.Add_Click({ Clear-Finished })
$btnClearSched.Add_Click({ Clear-Scheduled })
$btnConfirmAll.Add_Click({ Confirm-All })

$chkTop.Add_CheckedChanged({ $form.TopMost = $chkTop.Checked })
$chkNotify.Add_CheckedChanged({ Set-NotifyOn $chkNotify.Checked })
$miNotify.Add_CheckedChanged({ Set-NotifyOn $miNotify.Checked })

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1500
$timer.Add_Tick({
    try { Refresh-All }
    catch {
        # 黙って止まると原因が分からないので、前回と違うエラーだけ記録する
        $msg = '{0} {1} ({2})' -f (Get-Date).ToString('o'), $_.Exception.Message, $_.InvocationInfo.PositionMessage
        if ($_.Exception.Message -ne $script:lastError) {
            $script:lastError = $_.Exception.Message
            try { Add-Content -LiteralPath (Join-Path $base '.claude-taskboard\error.log') -Value $msg -Encoding UTF8 } catch { }
        }
    }
    try { Invoke-UpdateCheck } catch { Write-UpdateLog ('見るのに失敗: ' + $_.Exception.Message) }
    if (-not $script:quitting) {
        try { Invoke-DpiCheck } catch { Write-UpdateLog ('倍率を見るのに失敗: ' + $_.Exception.Message) }
    }
})

# ---------- 起動 ----------
Refresh-All
$timer.Start()
$startMsg = 'タスクトレイに常駐しました。アイコンをダブルクリックすると一覧が開きます。'
# 自分で新しい版に入れ替わって起動したときは、そう知らせる（入れ替える前に古い版が書いた印）
$reopen = $false
try {
    if (Test-Path -LiteralPath $script:updatedFile) {
        $u = @(([System.IO.File]::ReadAllText($script:updatedFile)) -split "`n" | ForEach-Object { $_.Trim() })
        Remove-Item -LiteralPath $script:updatedFile -Force
        # 倍率が変わって起動し直したときは知らせない（行き来のたびに出るとうるさいため）。
        # 起動し直しても倍率が合わなければ、何度も起動し直さないよう、この起動の間は倍率を見ない
        if ($u[0] -like 'dpi:*') {
            $startMsg = ''
            if ($u[0] -ne ('dpi:' + $script:startDpi)) {
                $script:dpiRestartOff = $true
                Write-UpdateLog ('起動し直しても倍率が合わない（' + $u[0] + '、起動の倍率 ' + $script:startDpi + '）。この起動の間は倍率を見ない')
            }
        }
        elseif ($u[0]) { $startMsg = '新しい版（' + $u[0] + '）に入れ替わりました。' }
        $reopen = $u -contains 'open'
    }
} catch { }
if ($startMsg) { Show-Balloon 4000 'Claude タスクボード' $startMsg ([System.Windows.Forms.ToolTipIcon]::Info) }
if ($reopen) { Open-Board }

$script:ctx = New-Object System.Windows.Forms.ApplicationContext
[System.Windows.Forms.Application]::Run($script:ctx)
$script:mutex.ReleaseMutex()
