# Claude のアプリを、画面のロック中も画面を描き直す設定で起動する（試しの段階。2026-11-12）
# ロック中は、Windows がアプリの窓を「隠れている」と扱い、アプリが画面の中身を描き直さなくなる。
# そのため回復（revive-send.ps1）が、開いたセッションの画面に切り替わったことを読めなかった。
# 次の Chromium の設定で、隠れていても止めないようにする：
#   CalculateNativeWinOcclusion を切る … 窓が隠れているかを Windows で調べない（ロック中も「見えている」扱い）
#   disable-backgrounding-occluded-windows … 隠れた窓の処理の優先度を下げない
#   disable-renderer-backgrounding … 裏の画面の処理の優先度を下げない
#   disable-background-timer-throttling … 裏の画面のタイマーを間引かない
# アプリが動いているときに起動しても、設定は効かない（動いているアプリに渡されて終わる）。先にアプリを完全に終了する。

$flags = @(
    '--disable-features=CalculateNativeWinOcclusion',
    '--disable-backgrounding-occluded-windows',
    '--disable-renderer-backgrounding',
    '--disable-background-timer-throttling'
)

# 自分の画面（セッション）で動いているアプリの本体を探す。別名（claude-desktop.exe）で起動すると、
# 起動の文は別名の場所になるので、実際のファイルの場所（ExecutablePath）で見分ける。Claude Code（claude-code の下の claude.exe）は数えない
$sid = (Get-Process -Id $PID).SessionId
$running = @(Get-CimInstance Win32_Process -Filter "Name='claude.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.SessionId -eq $sid -and $_.CommandLine -notmatch '--type=' -and [string]$_.ExecutablePath -match '\\WindowsApps\\Claude_' })
if ($running.Count -gt 0) {
    Write-Host 'Claude のアプリが動いています。トレイのアイコンを右クリックして終了してから、もう一度動かしてください。'
    exit 1
}
# アプリの記録の文（警告など）は、この窓ではなくファイルに書かせる（2026-11-12、窓に流れて紛らわしかった）
$logDir = Join-Path $env:LOCALAPPDATA 'ClaudeTaskBoard-logs'
New-Item -ItemType Directory -Force $logDir | Out-Null
try {
    Start-Process 'claude-desktop.exe' -ArgumentList $flags `
        -RedirectStandardOutput (Join-Path $logDir 'claude-app-out.log') `
        -RedirectStandardError (Join-Path $logDir 'claude-app-err.log')
} catch {
    Start-Process 'claude-desktop.exe' -ArgumentList $flags
}
Write-Host 'Claude のアプリを起動しました。この窓は閉じてかまいません。'
