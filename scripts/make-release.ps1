# 出してよい版の印（ClaudeTaskBoard\release.json）を作る。
# 各 PC の常駐アプリは、この印の版の名前が変わり、Dropbox の ClaudeTaskBoard のファイルが全部この印の SHA256 と
# 同じになったときに、自分で新しい版に入れ替わる（TaskBoardCore.ps1 の「新しい版への入れ替え」）。
# 試験が通ってから、文字コードをそろえたあとに動かす：
#   pwsh -NoProfile -File scripts/normalize-encoding.ps1
#   pwsh -NoProfile -File scripts/make-release.ps1
# 印を作ったあとにファイルを直すと、印と合わなくなり、どの PC も入れ替わらない（直したら作り直す）。

$ErrorActionPreference = 'Stop'
$app = Join-Path (Split-Path -Parent $PSScriptRoot) 'ClaudeTaskBoard'
$relName = 'release.json'

$all = @(Get-ChildItem -LiteralPath $app -File | Where-Object { $_.Name -ne $relName -and $_.Name -notlike '*.new' } | Sort-Object Name)

# 文法の確かめは、常駐アプリが動く Windows PowerShell 5.1 の解析器で行う（pwsh 7 でしか通らない書き方を配らないため）
$ps1 = @($all | Where-Object { $_.Extension -eq '.ps1' } | ForEach-Object { "'" + $_.FullName.Replace("'", "''") + "'" })
if ($ps1.Count -gt 0) {
    $chk = '$bad = 0; foreach ($p in @(' + ($ps1 -join ',') + ')) { $e = $null; [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$null, [ref]$e); if ($e -and $e.Count -gt 0) { $bad++; [Console]::Out.WriteLine([System.IO.Path]::GetFileName($p) + '' '' + $e[0].Extent.StartLineNumber + '': '' + $e[0].Message) } }; exit $bad'
    $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($chk))
    $ps51 = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $out = & $ps51 -NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc
    if ($LASTEXITCODE -ne 0) { throw ("Windows PowerShell 5.1 で文法の誤りがあります（印は作りません）:`n" + ($out -join "`n")) }
}

$files = [ordered]@{}
foreach ($f in $all) {
    if ($f.Name -notmatch '\A[A-Za-z0-9._-]+\z') { throw "決まった形でない名前のファイルがあります: $($f.Name)" }
    # Get-FileHash は動かす PowerShell によって見つからないことがあるので、.NET で求める（常駐アプリと同じ）
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $files[$f.Name] = ([System.BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($f.FullName))) -replace '-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

$rel = [ordered]@{ version = (Get-Date -Format 'yyyyMMdd-HHmmss'); files = $files }
$json = ($rel | ConvertTo-Json -Depth 5) -replace "`r`n", "`n"
[System.IO.File]::WriteAllText((Join-Path $app $relName), $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
Write-Host ("版 {0}（{1} ファイル）の印を作りました: {2}" -f $rel.version, $files.Count, (Join-Path $app $relName))
