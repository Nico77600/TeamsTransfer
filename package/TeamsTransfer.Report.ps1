# TeamsTransfer - HTML job report (with chronology timeline) and cross-job overview dashboard.
# Dot-sourced by TeamsTransfer.psm1. Renders templates\Report.template.html and templates\Overview.template.html offline (zero network).

function script:ConvertTo-TmtEmbeddedJson {
    param($Object)
    $json = $Object | ConvertTo-Json -Depth 8 -Compress
    # Prevent </script> breakout inside an inline JSON script tag.
    return $json.Replace('<', '\u003c').Replace('>', '\u003e').Replace('&', '\u0026')
}

function Write-TmtJobHtmlReport {
    <#
    .SYNOPSIS
        Writes a self-contained HTML report with SVG chronology timeline from a job's events.jsonl, status.json and/or run counters.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OutputPath,
        [Parameter(Mandatory)][string]$Mode,
        [string]$Title,
        [string]$StoreRoot,
        [string]$Lot,
        [string]$Version = (Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'TeamsTransfer.psd1')).ModuleVersion,
        [int]$ExitCode = 0,
        [string]$Summary,
        [string]$Next,
        [double]$DurationSeconds = 0,
        [System.Collections.IDictionary]$Counts,
        [string[]]$Notes = @(),
        [string]$EventsPath
    )
    $tplPath = Join-Path $script:ToolRoot 'templates\Report.template.html'
    if (-not (Test-Path -LiteralPath $tplPath -PathType Leaf)) { throw "Report template not found: $tplPath" }

    $tone = switch ($ExitCode) { 0 { 'ok' } 1 { 'fail' } default { 'warn' } }
    $statusLabel = switch ($ExitCode) { 0 { 'Complete' } 1 { 'Failed' } 2 { 'Stopped / resumable' } 3 { 'Needs attention' } default { "Exit $ExitCode" } }

    $countRows = [Collections.Generic.List[object]]::new()
    $kpis = [Collections.Generic.List[object]]::new()
    if ($Counts) {
        foreach ($k in $Counts.Keys) {
            $v = $Counts[$k]
            $formatted = if ($v -is [int] -or $v -is [long]) { Format-TmtNumber $v } else { [string]$v }
            $countRows.Add([ordered]@{ name = [string]$k; value = $formatted })
            if ($kpis.Count -lt 5) { $kpis.Add([ordered]@{ label = [string]$k; value = $formatted }) }
        }
    }

    $steps = [Collections.Generic.List[object]]::new()
    $timeline = [Collections.Generic.List[object]]::new()
    $notable = [Collections.Generic.List[object]]::new()
    $t0 = $null; $tEnd = $null
    if ($EventsPath -and (Test-Path -LiteralPath $EventsPath -PathType Leaf)) {
        $stepMap = [ordered]@{}
        $eventLines = [Collections.Generic.List[string]]::new()
        $fs = [IO.FileStream]::new($EventsPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        try {
            $sr = [IO.StreamReader]::new($fs, [Text.Encoding]::UTF8, $true)
            try { while (-not $sr.EndOfStream) { $eventLines.Add($sr.ReadLine()) } } finally { $sr.Dispose() }
        } finally { $fs.Dispose() }
        foreach ($line in $eventLines) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { $ev = $line | ConvertFrom-Json } catch { continue }
            $dt = [datetime]::MinValue
            if ($ev.t) { [void][datetime]::TryParse([string]$ev.t, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$dt) }
            if ($dt -ne [datetime]::MinValue) {
                if ($null -eq $t0) { $t0 = $dt }
                $tEnd = $dt
            }
            $sec = if ($null -ne $t0 -and $dt -ne [datetime]::MinValue) { [Math]::Max(0.0, ($dt - $t0).TotalSeconds) } else { 0.0 }
            $timeLocal = if ($dt -ne [datetime]::MinValue) { $dt.ToLocalTime().ToString('HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) } else { '' }
            switch ([string]$ev.e) {
                'plan' {
                    if ($ev.steps) {
                        foreach ($ps in $ev.steps) {
                            $sid = [string]$ps.id
                            if (-not $stepMap.Contains($sid)) { $stepMap[$sid] = [ordered]@{ id = $sid; title = [string]$ps.title; state = 'waiting'; start = $null; end = $null; msg = '' } }
                        }
                    }
                }
                'step' {
                    $sid = [string]$ev.id
                    if (-not $stepMap.Contains($sid)) { $stepMap[$sid] = [ordered]@{ id = $sid; title = $sid; state = 'running'; start = $sec; end = $sec; msg = '' } }
                    $row = $stepMap[$sid]
                    $row.state = [string]$ev.state
                    if ($null -eq $row.start) { $row.start = $sec }
                    $row.end = $sec
                    if ($ev.msg) { $row.msg = [string]$ev.msg }
                }
                'wait' {
                    $dur = [double]($ev.seconds)
                    $timeline.Add([ordered]@{ label = "Wait ($($ev.reason))"; kind = 'wait'; start = $sec; end = ($sec + [Math]::Max(1.0, $dur)) })
                    if ($notable.Count -lt 200) { $notable.Add([ordered]@{ time = $timeLocal; kind = 'Wait'; msg = "$($ev.reason): $([Math]::Round($dur, 1)) s" }) }
                }
                'slept' {
                    $dur = [double]($ev.seconds)
                    $timeline.Add([ordered]@{ label = 'PC sleep'; kind = 'slept'; start = [Math]::Max(0.0, $sec - $dur); end = $sec })
                    if ($notable.Count -lt 200) { $notable.Add([ordered]@{ time = $timeLocal; kind = 'PC sleep'; msg = "Computer slept for $(Format-TmtDuration $dur)" }) }
                }
                'warn' {
                    if ($notable.Count -lt 200) { $notable.Add([ordered]@{ time = $timeLocal; kind = 'Warning'; msg = [string]$ev.msg }) }
                }
                'error' {
                    $timeline.Add([ordered]@{ label = 'Error'; kind = 'error'; start = $sec; end = ($sec + 1.0) })
                    if ($notable.Count -lt 200) { $notable.Add([ordered]@{ time = $timeLocal; kind = 'Error'; msg = [string]$ev.msg }) }
                }
            }
        }
        foreach ($st in $stepMap.Values) {
            $dur = if ($null -ne $st.start -and $null -ne $st.end) { [Math]::Max(0.0, $st.end - $st.start) } else { 0.0 }
            $steps.Add([ordered]@{ id = $st.id; title = $st.title; state = $st.state; duration = $(if ($dur -gt 0) { Format-TmtDuration $dur } else { '' }); msg = $st.msg })
            if ($null -ne $st.start) {
                $timeline.Add([ordered]@{ label = $st.title; kind = 'step'; start = $st.start; end = [Math]::Max($st.start + 0.5, [double]$st.end) })
            }
        }
    }

    $totalSec = if ($DurationSeconds -gt 0) { $DurationSeconds } elseif ($null -ne $t0 -and $null -ne $tEnd) { [Math]::Max(1.0, ($tEnd - $t0).TotalSeconds) } else { 0.0 }
    $startedLocal = if ($null -ne $t0) { $t0.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) } else { (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) }
    $payload = [ordered]@{
        title         = if ($Title) { $Title } else { "Teams Transfer - $Mode" }
        mode          = $Mode
        version       = $Version
        lot           = $Lot
        store         = $StoreRoot
        startedLocal  = $startedLocal
        durationText  = if ($totalSec -gt 0) { Format-TmtDuration $totalSec } else { '' }
        totalSeconds  = $totalSec
        exitCode      = $ExitCode
        statusLabel   = $statusLabel
        statusTone    = $tone
        summary       = if ($Summary) { $Summary } else { Get-TmtExitMeaning $ExitCode }
        next          = $Next
        kpis          = $kpis.ToArray()
        counts        = $countRows.ToArray()
        steps         = $steps.ToArray()
        timeline      = $timeline.ToArray()
        notableEvents = $notable.ToArray()
        notes         = @($Notes | Where-Object { $_ })
    }
    $tpl = [IO.File]::ReadAllText($tplPath, [Text.UTF8Encoding]::new($false))
    $html = $tpl.Replace('__REPORT_JSON__', (ConvertTo-TmtEmbeddedJson $payload))
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($OutputPath)))
    [IO.File]::WriteAllText($OutputPath, $html, [Text.UTF8Encoding]::new($false))
    return $OutputPath
}

function Write-TmtJobOverview {
    <#
    .SYNOPSIS
        Builds <OutRoot>\jobs\overview.html listing every recorded job (unfinished / needs attention first, then finished).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$OutRoot)
    $tplPath = Join-Path $script:ToolRoot 'templates\Overview.template.html'
    if (-not (Test-Path -LiteralPath $tplPath -PathType Leaf)) { throw "Overview template not found: $tplPath" }
    $jobsRoot = Get-TmtJobsRoot -OutRoot $OutRoot
    [void][IO.Directory]::CreateDirectory($jobsRoot)
    $listing = Get-TmtJobListing -OutRoot $OutRoot -FinishedLimit 200
    $rows = [Collections.Generic.List[object]]::new()
    foreach ($j in (@($listing.Unfinished) + @($listing.Finished))) {
        $isComplete = ($j.EffectiveState -eq 'complete')
        $tone = switch ($j.Kind) {
            'complete'    { 'ok' }
            'error'       { 'fail' }
            'running'     { 'brand' }
            default       { 'warn' }
        }
        $label = switch ($j.Kind) {
            'running'     { 'Running' }
            'interrupted' { 'Interrupted' }
            'stopped'     { 'Stopped' }
            'partial'     { 'Resumable' }
            'error'       { 'Failed' }
            'decision'    { 'Needs attention' }
            'complete'    { 'Complete' }
            default       { $j.EffectiveState }
        }
        $link = ''; $linkLabel = ''
        if ($j.HasReportHtml) { $link = "$($j.Name)/report.html"; $linkLabel = 'Report' }
        elseif ($j.Report -and (Test-Path -LiteralPath $j.Report)) { $link = [Uri]::new($j.Report).AbsoluteUri; $linkLabel = 'Folder' }
        elseif (Test-Path -LiteralPath (Join-Path $j.Folder 'status.json')) { $link = "$($j.Name)/status.json"; $linkLabel = 'Status' }
        $rows.Add([ordered]@{
            name         = $j.Name
            title        = $j.Title
            mode         = $j.Mode
            lot          = $j.Lot
            state        = $j.EffectiveState
            label        = $label
            tone         = $tone
            isComplete   = $isComplete
            why          = $j.Why
            progress     = $j.Progress
            updatedLocal = if ($j.UpdatedUtc) { $j.UpdatedUtc.ToLocalTime().ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) } else { '' }
            link         = $link
            linkLabel    = $linkLabel
        })
    }
    $payload = [ordered]@{
        generatedLocal = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
        outRoot        = [IO.Path]::GetFullPath($OutRoot)
        jobs           = $rows.ToArray()
    }
    $tpl = [IO.File]::ReadAllText($tplPath, [Text.UTF8Encoding]::new($false))
    $html = $tpl.Replace('__OVERVIEW_JSON__', (ConvertTo-TmtEmbeddedJson $payload))
    $outPath = Join-Path $jobsRoot 'overview.html'
    $tmp = "$outPath.tmp.$PID"
    [IO.File]::WriteAllText($tmp, $html, [Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $outPath -Force
    return $outPath
}
