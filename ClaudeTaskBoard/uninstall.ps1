# Claude タスクボード アンインストーラ
$ErrorActionPreference = 'Stop'

# フックを取り除く
$settings = Join-Path $env:USERPROFILE '.claude\settings.json'
if (Test-Path -LiteralPath $settings) {
    Copy-Item -LiteralPath $settings -Destination ($settings + '.bak-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    $cfg = [System.IO.File]::ReadAllText($settings, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($cfg.PSObject.Properties['hooks']) {
        foreach ($p in @($cfg.hooks.PSObject.Properties)) {
            $kept = @(@($p.Value) | Where-Object { -not (@($_.hooks) | Where-Object { [string]$_.command -like '*taskboard-hook.ps1*' }) })
            if ($kept.Count -eq 0) { $cfg.hooks.PSObject.Properties.Remove($p.Name) }
            else { $cfg.hooks.($p.Name) = $kept }
        }
    }
    [System.IO.File]::WriteAllText($settings, ($cfg | ConvertTo-Json -Depth 32), (New-Object System.Text.UTF8Encoding($false)))
    Write-Host 'Claude Code の設定からフックを取り除きました。'
}

# スタートアップ登録を外す
$lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'Claude タスクボード.lnk'
if (Test-Path -LiteralPath $lnk) { Remove-Item -LiteralPath $lnk -Force; Write-Host 'スタートアップ登録を外しました。' }

Write-Host '常駐中のアプリは、タスクトレイのアイコンを右クリック →「終了」で閉じてください。'
