# ClaudeTaskBoard フォルダの .ps1 と README.txt を UTF-8（BOM付き）・改行 CRLF にそろえる。
# Windows PowerShell 5.1 は BOM が無いと日本語を読み違えるため。編集のあと、記録の前に実行する。
#   pwsh -NoProfile -File scripts/normalize-encoding.ps1

$root = Split-Path -Parent $PSScriptRoot
$targets = @(Get-ChildItem -LiteralPath (Join-Path $root 'ClaudeTaskBoard') -File | Where-Object { $_.Extension -eq '.ps1' -or $_.Name -eq 'README.txt' })
$tests = Join-Path $root 'tests'
if (Test-Path -LiteralPath $tests) { $targets += @(Get-ChildItem -LiteralPath $tests -File -Filter '*.ps1') }
$utf8bom = New-Object System.Text.UTF8Encoding($true)
foreach ($f in $targets) {
    $t = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
    $t = ($t -replace "`r`n", "`n") -replace "`n", "`r`n"
    [System.IO.File]::WriteAllText($f.FullName, $t, $utf8bom)
    "OK {0}" -f $f.Name
}
