# Claude タスクボード用フック
# Claude Code から呼ばれ、セッションの状態を状態フォルダに JSON で書き出す。
# 何も出力しない（UserPromptSubmit の出力は会話に混ざるため）。

$ErrorActionPreference = 'SilentlyContinue'

function Get-LastAssistantText([string]$path) {
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $fs = [System.IO.File]::Open($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $take = [int][Math]::Min($fs.Length, 524288)
            [void]$fs.Seek(-$take, [System.IO.SeekOrigin]::End)
            $buf = New-Object byte[] $take
            $n = $fs.Read($buf, 0, $take)
        } finally { $fs.Close() }
        $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $n)
        $lines = $text -split "`n"
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            $l = $lines[$i].Trim()
            if (-not $l) { continue }
            try { $o = $l | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            if ($o.type -eq 'assistant' -and $o.message -and $o.message.content) {
                $parts = @($o.message.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text })
                if ($parts.Count -gt 0) { return ($parts -join "`n") }
            }
        }
    } catch { }
    return ''
}

try {
    $reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), [System.Text.Encoding]::UTF8)
    $raw = $reader.ReadToEnd()
    if (-not $raw) { exit 0 }
    $in = $raw | ConvertFrom-Json -ErrorAction Stop

    $sid = [string]$in.session_id
    if (-not $sid) { exit 0 }

    $base = if ($env:USERPROFILE) { $env:USERPROFILE } else { $HOME }
    $stateDir = Join-Path $base '.claude-taskboard/state'
    if (-not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
    $file = Join-Path $stateDir ($sid + '.json')
    $now = (Get-Date).ToString('o')

    $h = [ordered]@{
        session_id = $sid; kind = 'code'; cwd = ''; project = ''; status = 'idle'
        prompt = ''; result = ''; message = ''; started = $now; updated = $now
        finished = ''; notified = ''; transcript = ''; background = ''; host = ''; app = ''; t3thread = ''; orca = ''
    }
    if (Test-Path -LiteralPath $file) {
        try {
            $old = [System.IO.File]::ReadAllText($file, [System.Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
            foreach ($p in $old.PSObject.Properties) { $h[$p.Name] = $p.Value }
        } catch { }
    }

    if ($in.cwd) {
        $h.cwd = [string]$in.cwd
        $h.project = @(([string]$in.cwd) -split '[\\/]' | Where-Object { $_ })[-1]
    }
    if ($in.transcript_path) { $h.transcript = [string]$in.transcript_path }
    # Windows アプリのセッションの ID（local_…）。回復のときに、アプリでこのセッションを開くのに使う
    $hostId = [string]$env:CLAUDE_CODE_HOST_SESSION_ID
    if ($hostId -match '^local_[0-9a-fA-F-]{36}$') { $h.host = $hostId }
    # どのアプリで動いている会話か（claude-desktop・orca・t3-code など。2026-12-20）。一覧の「アプリ」の列に出す
    $entry = [string]$env:CLAUDE_CODE_ENTRYPOINT
    if ($entry -cmatch '\A[A-Za-z0-9._-]{1,40}\z') { $h.app = $entry }
    # T3 Code のスレッドの ID（クリックで会話を開くリンクに使う）と、Orca の会話の番号（2026-12-20）
    $t3 = [string]$env:T3CODE_THREAD_ID
    if ($t3 -cmatch '\A[A-Za-z0-9-]{1,64}\z') { $h.t3thread = $t3 }
    $orcaId = [string]$env:ORCA_AGENT_SESSION_ID
    if ($orcaId -cmatch '\A[A-Za-z0-9-]{1,64}\z') { $h.orca = $orcaId }

    switch ([string]$in.hook_event_name) {
        'SessionStart' {
            if ($h.status -notin 'running', 'background') { $h.status = 'idle' }
        }
        'UserPromptSubmit' {
            $h.status = 'running'; $h.started = $now
            # サブエージェントや別のセッションからの連絡は人の指示ではないので、前の指示を残す（動いていることは記録する）
            # アプリのお知らせ（<system-reminder>）が先頭に付いて届くことがあるので、外してから見る
            $pr = [regex]::Replace([string]$in.prompt, '\A(\s*<system-reminder\b[^>]*>.*?</system-reminder>)+\s*', '', 'Singleline')
            # お知らせだけのときは前の指示を残す。もともと空の指示（画像だけなど）は、前の指示が出続けないよう空で記録する
            # チャンネルで呼ばれたとき（<wake …>）は、人の発言（from="human" の <message>）が入っているときだけ指示として残す
            $isNotice = $pr -match '^\s*(<(agent-message|cross-session-message|task-notification|side-sessions-event|ci-monitor-event)\b|\[Cross-session [^\]]*notice\])' -or
                ($pr -match '^\s*<wake\b' -and $pr -notmatch '<message\b[^>]*\bfrom="human"')
            if (($pr.Trim() -or -not ([string]$in.prompt).Trim()) -and -not $isNotice) { $h.prompt = $pr }
            $h.finished = ''; $h.result = ''; $h.message = ''; $h.notified = ''; $h.background = ''
        }
        'Notification' {
            $msg = [string]$in.message
            $nt = [string]$in.notification_type
            # 「入力待ちです」系の通知は無視（完了の表示を上書きしない）
            if ($nt -eq 'idle_prompt' -or $msg -match 'waiting for your input') { exit 0 }
            $h.status = 'permission'; $h.message = $msg; $h.notified = $now
        }
        'Stop' {
            # 返事を終えても、サブエージェントなどが裏で動いていれば、まだ完了にしない。
            # 動いている作業は background_tasks に入る（2026-11-05 に実機で確かめた）。
            # monitor は見張っているだけで、いつまでも続くことがあるので数えない
            $bg = @($in.background_tasks | Where-Object { $_ -and [string]$_.type -ne 'monitor' })
            if ($bg.Count -gt 0) {
                $h.status = 'background'; $h.finished = ''
                $names = @($bg | Select-Object -First 5 | ForEach-Object {
                        $d = ([string]$_.description -replace '\s+', ' ').Trim()
                        if (-not $d) { $d = [string]$_.type }
                        if ($d.Length -gt 200) { $d = $d.Substring(0, 200) + ' …' }
                        $d
                    })
                if ($bg.Count -gt 5) { $names += ('ほか {0} 件' -f ($bg.Count - 5)) }
                $h.background = $names -join "`n"
            } else {
                $h.status = 'done'; $h.finished = $now; $h.background = ''
            }
            $r = ''
            if ($in.last_assistant_message) { $r = [string]$in.last_assistant_message }
            if (-not $r) { $r = Get-LastAssistantText $h.transcript }
            if ($r.Length -gt 4000) { $r = $r.Substring(0, 4000) + ' …' }
            $h.result = $r
        }
        'SessionEnd' {
            $h.status = 'ended'; $h.background = ''
            if (-not $h.finished) { $h.finished = $now }
        }
        default { exit 0 }
    }
    $h.updated = $now

    $json = ([pscustomobject]$h) | ConvertTo-Json -Depth 5
    $tmp = $file + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $file -Force
} catch { }
exit 0
