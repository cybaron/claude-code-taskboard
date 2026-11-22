# Claude タスクボード インストーラ
# 1) Claude Code の設定（%USERPROFILE%\.claude\settings.json）にフックを追加
# 2) Windows 起動時に自動で常駐するよう登録
# 3) 今すぐ常駐アプリを起動
# -ShowDest を付けると、インストール先を表示するだけで何もしない（確かめ用）

param([switch]$ShowDest)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot

# ---- 0) インストール先を決める ----
# 1. もう入っていれば、その場所に上書きする（スタートアップの登録の場所 → D:\bin → C:\bin → 前の版の %LOCALAPPDATA% の順に探す）
# 2. 初めてなら D:\bin\ClaudeTaskBoard。D ドライブ（固定のディスク）が無い PC は C:\bin\ClaudeTaskBoard
#    （自作アプリは bin に入れる決まり。リモートPC は C:\bin。2026-11-08 に %LOCALAPPDATA% から改めた）
function Get-InstallDest {
    $cands = @()
    try {
        $lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'Claude タスクボード.lnk'
        if (Test-Path -LiteralPath $lnk) {
            $wd = (New-Object -ComObject WScript.Shell).CreateShortcut($lnk).WorkingDirectory
            if ($wd) { $cands += $wd }
        }
    } catch { }
    $cands += 'D:\bin\ClaudeTaskBoard', 'C:\bin\ClaudeTaskBoard', (Join-Path $env:LOCALAPPDATA 'ClaudeTaskBoard')
    # Join-Path は無いドライブ（D の無い PC の D:\bin、外した USB など）で例外を出すので使わない
    foreach ($c in $cands) {
        if ($c -and [System.IO.File]::Exists([System.IO.Path]::Combine($c, 'TaskBoard.ps1'))) { return $c.TrimEnd('\') }
    }
    $d = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='D:'" -ErrorAction SilentlyContinue
    if ($d -and $d.DriveType -eq 3) { return 'D:\bin\ClaudeTaskBoard' }
    return 'C:\bin\ClaudeTaskBoard'
}
$dest = Get-InstallDest
if ($ShowDest) { Write-Host "インストール先: $dest"; exit 0 }

Get-ChildItem -LiteralPath $here -File | Unblock-File -ErrorAction SilentlyContinue

# zip を展開した場所（ダウンロードや一時フォルダ）はインストール後に消してかまわない
New-Item -ItemType Directory -Path $dest -Force | Out-Null

# 動いている古い常駐アプリを止める（残っていると二重起動防止で新しい版が起動しない）
foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*TaskBoard.ps1*' })) {
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
}

$srcDir = (Resolve-Path $here).Path.TrimEnd('\')
if ($srcDir -ne (Resolve-Path $dest).Path.TrimEnd('\')) {
    Get-ChildItem -LiteralPath $here -File | Copy-Item -Destination $dest -Force
    # 入れた元を覚える。常駐アプリが、ここに新しい版（release.json）が出たら自分で入れ替わる。
    # 一時フォルダ（zip を開いた場所など）から入れたときは覚えない（前の元を消さない。あとで消えて止まらないように）
    $tmpDir = if ($env:TEMP) { (Resolve-Path -LiteralPath $env:TEMP -ErrorAction SilentlyContinue).Path } else { '' }
    if ((Test-Path -LiteralPath (Join-Path $srcDir 'release.json')) -and -not ($tmpDir -and $srcDir.StartsWith($tmpDir.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase))) {
        [System.IO.File]::WriteAllText((Join-Path $dest 'source.txt'), $srcDir, (New-Object System.Text.UTF8Encoding($false)))
    }
}
$here = $dest
Write-Host "インストール先: $dest"

# ---- 1) フックの登録 ----
$hook = (Join-Path $here 'taskboard-hook.ps1') -replace '\\', '/'
$cmd = "powershell -NoProfile -ExecutionPolicy Bypass -File `"$hook`""

$claudeDir = Join-Path $env:USERPROFILE '.claude'
$settings = Join-Path $claudeDir 'settings.json'
New-Item -ItemType Directory -Path $claudeDir -Force | Out-Null

$cfg = [pscustomobject]@{}
if (Test-Path -LiteralPath $settings) {
    $backup = $settings + '.bak-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
    Copy-Item -LiteralPath $settings -Destination $backup
    Write-Host "既存の設定をバックアップしました: $backup"
    $raw = [System.IO.File]::ReadAllText($settings, [System.Text.Encoding]::UTF8)
    if ($raw.Trim()) { $cfg = $raw | ConvertFrom-Json }
}
if (-not $cfg.PSObject.Properties['hooks']) {
    $cfg | Add-Member -NotePropertyName hooks -NotePropertyValue ([pscustomobject]@{})
}

foreach ($ev in @('SessionStart', 'UserPromptSubmit', 'Notification', 'Stop', 'SessionEnd')) {
    $existing = @()
    if ($cfg.hooks.PSObject.Properties[$ev]) { $existing = @($cfg.hooks.$ev) }
    # 以前に入れたタスクボードのフックは除いてから入れ直す（何度実行しても重複しない）
    $kept = @($existing | Where-Object { -not (@($_.hooks) | Where-Object { [string]$_.command -like '*taskboard-hook.ps1*' }) })
    $entry = [pscustomobject]@{ hooks = @([pscustomobject]@{ type = 'command'; command = $cmd; timeout = 15 }) }
    $new = @($kept) + @($entry)
    if ($cfg.hooks.PSObject.Properties[$ev]) { $cfg.hooks.$ev = $new }
    else { $cfg.hooks | Add-Member -NotePropertyName $ev -NotePropertyValue $new }
}

$json = $cfg | ConvertTo-Json -Depth 32
[System.IO.File]::WriteAllText($settings, $json, (New-Object System.Text.UTF8Encoding($false)))
Write-Host "Claude Code の設定にフックを追加しました: $settings"

# ---- 2) スタートアップ登録 ----
$vbs = Join-Path $here 'start-taskboard.vbs'
$startup = [Environment]::GetFolderPath('Startup')
$lnk = Join-Path $startup 'Claude タスクボード.lnk'
$sh = New-Object -ComObject WScript.Shell
$sc = $sh.CreateShortcut($lnk)
$sc.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'
$sc.Arguments = "`"$vbs`""
$sc.WorkingDirectory = $here
$sc.Description = 'Claude タスクボード（タスクトレイ常駐）'
$sc.Save()
Write-Host 'Windows 起動時に自動で常駐するよう登録しました。'

# ---- 3) 起動 ----
Start-Process -FilePath (Join-Path $env:WINDIR 'System32\wscript.exe') -ArgumentList "`"$vbs`""
Write-Host ''
Write-Host 'インストール完了。タスクトレイにアイコンが出ます。'
Write-Host '※ いま開いている Claude Code は、一度閉じて開き直すと記録が始まります。'
