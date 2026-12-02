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

# SIG # Begin signature block
# MIImKgYJKoZIhvcNAQcCoIImGzCCJhcCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCA1seYvr1AIjIGq
# lxJO2fnWZDuZDWhaQ5MaKlybWcuuR6CCDW8wggZyMIIEWqADAgECAghkM1HTxzif
# CDANBgkqhkiG9w0BAQsFADB8MQswCQYDVQQGEwJVUzEOMAwGA1UECAwFVGV4YXMx
# EDAOBgNVBAcMB0hvdXN0b24xGDAWBgNVBAoMD1NTTCBDb3Jwb3JhdGlvbjExMC8G
# A1UEAwwoU1NMLmNvbSBSb290IENlcnRpZmljYXRpb24gQXV0aG9yaXR5IFJTQTAe
# Fw0xNjA2MjQyMDQ0MzBaFw0zMTA2MjQyMDQ0MzBaMHgxCzAJBgNVBAYTAlVTMQ4w
# DAYDVQQIDAVUZXhhczEQMA4GA1UEBwwHSG91c3RvbjERMA8GA1UECgwIU1NMIENv
# cnAxNDAyBgNVBAMMK1NTTC5jb20gQ29kZSBTaWduaW5nIEludGVybWVkaWF0ZSBD
# QSBSU0EgUjEwggIiMA0GCSqGSIb3DQEBAQUAA4ICDwAwggIKAoICAQCfgxNzqrDG
# bSHL24t6h3TQcdyOl3Ka5LuINLTdgAPGL0WkdJq/Hg9Q6p5tePOf+lEmqT2d0bKU
# Vz77OYkbkStW72fL5gvjDjmMxjX0jD3dJekBrBdCfVgWQNz51ShEHZVkMGE6ZPKX
# 13NMfXsjAm3zdetVPW+qLcSvvnSsXf5qtvzqXHnpD0OctVIFD+8+sbGP0EmtpuNC
# GVQ/8y8Ooct8/hP5IznaJRy4PgBKOm8yMDdkHseudQfYVdIYyQ6KvKNc8HwKp4WB
# wg6vj5lc02AlvINaaRwlE81y9eucgJvcLGfE3ckJmNVz68Qho+Uyjj4vUpjGYDdk
# jLJvSlRyGMwnh/rNdaJjIUy1PWT9K6abVa8mTGC0uVz+q0O9rdATZlAfC9KJpv/X
# gAbxwxECMzNhF/dWH44vO2jnFfF3VkopngPawismYTJboFblSSmNNqf1x1KiVgMg
# Lzh4gL32Bq5BNMuURb2bx4kYHwu6/6muakCZE93vUN8BuvIE1tAx3zQ4XldbyDge
# VtSsSKbt//m4wTvtwiS+RGCnd83VPZhZtEPqqmB9zcLlL/Hr9dQg1Zc0bl0EawUR
# 0tOSjAknRO1PNTFGfnQZBWLsiePqI3CY5NEv1IoTGEaTZeVYc9NMPSd6Ij/D+KNV
# t/nmh4LsRR7Fbjp8sU65q2j3m2PVkUG8qQIDAQABo4H7MIH4MA8GA1UdEwEB/wQF
# MAMBAf8wHwYDVR0jBBgwFoAU3QQJB6L1en1SUxKSle44gCUNplkwMAYIKwYBBQUH
# AQEEJDAiMCAGCCsGAQUFBzABhhRodHRwOi8vb2NzcHMuc3NsLmNvbTARBgNVHSAE
# CjAIMAYGBFUdIAAwEwYDVR0lBAwwCgYIKwYBBQUHAwMwOwYDVR0fBDQwMjAwoC6g
# LIYqaHR0cDovL2NybHMuc3NsLmNvbS9zc2wuY29tLXJzYS1Sb290Q0EuY3JsMB0G
# A1UdDgQWBBRUwv4QlQCTzWr158DX2bJLuI8M4zAOBgNVHQ8BAf8EBAMCAYYwDQYJ
# KoZIhvcNAQELBQADggIBAPUPJodwr5miyvXWyfCNZj05gtOII9iCv49UhCe204MH
# 154niU2EjlTRIO5gQ9tXQjzHsJX2vszqoz2OTwbGK1mGf+tzG8rlQCbgPW/M9r1x
# xs19DiBAOdYF0q+UCL9/wlG3K7V7gyHwY9rlnOFpLnUdTsthHvWlM98CnRXZ7WmT
# V7pGRS6AvGW+5xI+3kf/kJwQrfZWsqTU+tb8LryXIbN2g9KR+gZQ0bGAKID+260P
# Z+34fdzZcFt6umi1s0pmF4/n8OdX3Wn+vF7h1YyfE7uVmhX7eSuF1W0+Z0duGwdc
# +1RFDxYRLhHDsLy1bhwzV5Qe/kI0Ro4xUE7bM1eV+jjk5hLbq1guRbfZIsr0WkdJ
# LCjoT4xCPGRo6eZDrBmRqccTgl/8cQo3t51Qezxd96JSgjXktefTCm9r/o35pNfV
# HUvnfWII+NnXrJlJ27WEQRQu9i5gl1NLmv7xiHp0up516eDap8nMLDt7TAp4z5T3
# NmC2gzyKVMtODWgqlBF1JhTqIDfM63kXdlV4cW3iSTgzN9vkbFnHI2LmvM4uVEv9
# XgMqyN0eS3FE0HU+MWJliymm7STheh2ENH+kF3y0rH0/NVjLw78a3Z9UVm1F5VPz
# iIorMaPKPlDRADTsJwjDZ8Zc6Gi/zy4WZbg8Zv87spWrmo2dzJTw7XhQf+xkR6Od
# MIIG9TCCBN2gAwIBAgIQBof4ljXihJpmCqqt2mhAWzANBgkqhkiG9w0BAQsFADB4
# MQswCQYDVQQGEwJVUzEOMAwGA1UECAwFVGV4YXMxEDAOBgNVBAcMB0hvdXN0b24x
# ETAPBgNVBAoMCFNTTCBDb3JwMTQwMgYDVQQDDCtTU0wuY29tIENvZGUgU2lnbmlu
# ZyBJbnRlcm1lZGlhdGUgQ0EgUlNBIFIxMB4XDTI2MTAxMzAyNDgwMloXDTI3MTAx
# MzAyNDgwMlowXDELMAkGA1UEBhMCRlIxGzAZBgNVBAcMEkNoYW50ZWxvdXAtRW4t
# QnJpZTEXMBUGA1UECgwOTmljb2xhcyBGYWJlcnQxFzAVBgNVBAMMDk5pY29sYXMg
# RmFiZXJ0MIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEAsg6CT0mFQ4jB
# V2plIS4uWFSoVqRHd82Y7XYZ4CUTe/7nPBRUlXXdKTZMMHzGgiG8dEXNE8K1Xe90
# Dgl/FnorzAFlrNWSwf6t27UAUw9xkqtRDVVpVgpixpWkAwjcQeLG+YMqBkGbFi35
# TGvS23lPFWvLp4DxARrv15MtZ/NjNTCAAGUlMP2hFVBknEmrnYjEGyeJ93sl20RS
# WXQQLNqlenBdkGCrQW4XjHtRjJAEqAC68hN6nWevopSQ8CLUV7A1RFfHFarDrzrL
# zr0/NjIdSyIfM9hShln31NDrktB6Ups2XIyrtPDNB7fjkW4jpLlOqQGfYKsU9ErE
# 4SnFsh0yOOjitegyh1RvZ9wH++3DF4CmJfTli5l/gEIm8xCCryxI+K5EogW3wu1y
# u8NT2hcvHjdh7OpRyPyFAuLZ8MfX7kPAJpnuCeOuktzY/20eVD8bDglj+4zgqzsn
# cR/t6T/7w1/HxpRyrVoKvEyRx+mphYh5jMdEa0BjxOL0vAJpdGZSfXGmPm/yPqRn
# 5STTkMtzkVQXPbcvgKM0luzFcQKPHk3qdHLEXa8gf93ktYDbLE5Wd2UHrXz3SZxN
# URHPdIXCr1qgrqQve7041kMpzrkDI5DnG2lvRG4108gp02bHG0muKyZlDdCOra7h
# Zonu2nO79sFallruzzNi0o994PoWksUCAwEAAaOCAZUwggGRMAwGA1UdEwEB/wQC
# MAAwHwYDVR0jBBgwFoAUVML+EJUAk81q9efA19myS7iPDOMwegYIKwYBBQUHAQEE
# bjBsMEgGCCsGAQUFBzAChjxodHRwOi8vY2VydC5zc2wuY29tL1NTTGNvbS1TdWJD
# QS1Db2RlU2lnbmluZy1SU0EtNDA5Ni1SMS5jZXIwIAYIKwYBBQUHMAGGFGh0dHA6
# Ly9vY3Nwcy5zc2wuY29tMFEGA1UdIARKMEgwCAYGZ4EMAQQBMDwGDCsGAQQBgqkw
# AQMDATAsMCoGCCsGAQUFBwIBFh5odHRwczovL3d3dy5zc2wuY29tL3JlcG9zaXRv
# cnkwEwYDVR0lBAwwCgYIKwYBBQUHAwMwTQYDVR0fBEYwRDBCoECgPoY8aHR0cDov
# L2NybHMuc3NsLmNvbS9TU0xjb20tU3ViQ0EtQ29kZVNpZ25pbmctUlNBLTQwOTYt
# UjEuY3JsMB0GA1UdDgQWBBRoUx3630l9wA1fUpkKkw2GUIxl/jAOBgNVHQ8BAf8E
# BAMCB4AwDQYJKoZIhvcNAQELBQADggIBAE3oj6cNuwlDToi1BwjgsA5djfRN4DIi
# BYDFZIRYaIRe/rEdnItz3aqQQdFuwXnJA/MQEmi2WAGek8GeZF+R41s8FbcDxBUE
# BoSt98TuBE+0xgxQWDiPhhXaX1Aw9V0GF4ZnlfCSw1eu2KiASaKn7Bo0PLbEAXff
# vftRXof/kyqtw8iID6I4Rhrf5DI3WVZQodakUUmWnbnziWvEZOWbNOfzwP+7BwEt
# 7jQANfbmEfb4p75rfy5dQVwniTDSvdo6xkrbe1Cr93GS7cJta18IG5CoIVUmdK+s
# W38B1sLuy8Mi0MstMXV3004yaRuzLdNaAM0f9WAFerxemiQC0kdmA44/lWV3lVkM
# WJSwkHBkkSg8Eh0hxcGzTH2xmtDhLJHNNLRwkI9u2Ur+HbLCt50oBgSV8BcCs/1i
# qi884iC/yuX+HIv9YgTUNZ8c4lLaq4VuliJpXLu2buHIsTkO0v0+5oCM91zjTVZm
# ULeH38N0Vr83psiJVuBSxQyt5nRVrpYz7FACq5gtXELkyViq/rGOlJKaRrgQ6WWq
# eoIXqKhVFAdP/jAEm2M8ezoVYsUgPyKY2OcuecV9coulAcxUIUydx6qYiOfsGj5u
# Dy7l4aYjvB771wkUMzUQwxzcDYXJtMMTaWRe6n9EemR67jc73u5CJyFg3PfA5WR1
# wZislcdCZuS6MYIYETCCGA0CAQEwgYwweDELMAkGA1UEBhMCVVMxDjAMBgNVBAgM
# BVRleGFzMRAwDgYDVQQHDAdIb3VzdG9uMREwDwYDVQQKDAhTU0wgQ29ycDE0MDIG
# A1UEAwwrU1NMLmNvbSBDb2RlIFNpZ25pbmcgSW50ZXJtZWRpYXRlIENBIFJTQSBS
# MQIQBof4ljXihJpmCqqt2mhAWzANBglghkgBZQMEAgEFAKCBhDAYBgorBgEEAYI3
# AgEMMQowCKACgAChAoAAMBkGCSqGSIb3DQEJAzEMBgorBgEEAYI3AgEEMBwGCisG
# AQQBgjcCAQsxDjAMBgorBgEEAYI3AgEVMC8GCSqGSIb3DQEJBDEiBCDWqqJzlxYu
# c3v4gLO/l04EdQGyUYbkzNxDiWgom75PbDANBgkqhkiG9w0BAQEFAASCAgBZV6Ps
# ck8hD6CvQgt+dOFDC3Hk89Ar5/SSfdGbpeuGRyWNtV4Uv89ixGZNMZ3UuXRjiC3+
# 9/VhazwfXcPz9xrOz6QvgDfkdjcHn5pFqACo7QCxfrmodMRZ3QFAncod+Id8Af7F
# QKdAEcGLqCieuKpRLWVLlWRVitsJQSvIAHKQH8JaQDpUxLRQMnwqAu6N0T9/WDgW
# bI/ThzZzOPif3jtPt1LxHky/a1lRmss6S8SvPTAQcD4C1y8F06Mi2QF4CqCzqQyu
# UbY382asGq/uWBANLyM6Qc0NGXxK58NexrO1e7HdY/O9PLuf036uXnrHP6N7hAx0
# ymzxZuvHpaGGe81M4yMbNSdJ1Gnw/GW1V4eaIGsqrcMg3/oa3Qw4+RM9rAkweSmm
# qpa9M4/GmCAH0V2Cz6MMt8vI+2BvE234BIesGbdD7ImzXDO5swspq5Oluqpd1yuf
# 7lu0yYqQ3s72bFHLWhicokRComOl9JEmsQ5e3AHe/DBUO3OOJqaSUlbP/BAx/XaE
# tozBfYmYUlLxe1RH78AzH/xpKdQq0UeVfioCBBc1BCHFOurw85/j9HXSPvgsN2eX
# Z4A32jTk7t8nPpd2chlggsC/F79zKGUSMrZF17+nP+hg+ggLXMptCtzBJw8hrbUz
# tiBubhObW3mpBD0wPj+9N3+SKof7jMMjrhmaIqGCFM4wghTKBgorBgEEAYI3AwMB
# MYIUujCCFLYGCSqGSIb3DQEHAqCCFKcwghSjAgEDMQ0wCwYJYIZIAWUDBAIBMIGJ
# BgsqhkiG9w0BCRABBKB6BHgwdgIBAQYMKwYBBAGCqTABAwYBMDEwDQYJYIZIAWUD
# BAIBBQAEII6gtQfKlv7OanHONe1XSJbMxWsbaLP7xfXoBajGPvK1Agh3rUfa+GaV
# qBgPMjAyNjEyMDIxMDI2MDFaMAMCAQECEEd+VCiXknROp7Sg0UAroVigghGnMIIE
# 8zCCAtugAwIBAgIQVEP4N71a7hgBhHK4XNqO4zANBgkqhkiG9w0BAQsFADByMQsw
# CQYDVQQGEwJVUzEOMAwGA1UECAwFVGV4YXMxEDAOBgNVBAcMB0hvdXN0b24xETAP
# BgNVBAoMCFNTTCBDb3JwMS4wLAYDVQQDDCVTU0wuY29tIFRpbWVzdGFtcGluZyBJ
# c3N1aW5nIFJTQSBDQSAyMB4XDTI2MDYxMjE3MjI0NloXDTM2MDYwOTE3MjI0NVow
# bjELMAkGA1UEBhMCVVMxDjAMBgNVBAgMBVRleGFzMRAwDgYDVQQHDAdIb3VzdG9u
# MREwDwYDVQQKDAhTU0wgQ29ycDEqMCgGA1UEAwwhU1NMLmNvbSBUaW1lc3RhbXBp
# bmcgVW5pdCAyMDI2IEUxMFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE6CWLuGYT
# LkiSOPMLNskOBthXsIhRSA46feOQwvSLcDaNh6vxUzBKEx1KdFBRFs7OHrnH/K0V
# A6MbDQIFpUg0PaOCAVIwggFOMB8GA1UdIwQYMBaAFHCaZcFDgKP86bFkiW7xMJwJ
# Icl8ME0GCCsGAQUFBwEBBEEwPzA9BggrBgEFBQcwAoYxaHR0cDovL2NlcnQuc3Ns
# LmNvbS9TU0wuY29tLXRpbWVTdGFtcGluZy1JLVIyLmNlcjBRBgNVHSAESjBIMDwG
# DCsGAQQBgqkwAQMGATAsMCoGCCsGAQUFBwIBFh5odHRwczovL3d3dy5zc2wuY29t
# L3JlcG9zaXRvcnkwCAYGZ4EMAQQCMBYGA1UdJQEB/wQMMAoGCCsGAQUFBwMIMEIG
# A1UdHwQ7MDkwN6A1oDOGMWh0dHA6Ly9jcmxzLnNzbC5jb20vU1NMLmNvbS10aW1l
# U3RhbXBpbmctSS1SMi5jcmwwHQYDVR0OBBYEFCesA1a6KGq6FzuDPUB/eagk7MM8
# MA4GA1UdDwEB/wQEAwIHgDANBgkqhkiG9w0BAQsFAAOCAgEAT3ZuzvwDnsIZTXBn
# +hjmuBXgzB12fbYxT9uYe6ZvhvpbZWKcyDQgacETkPw8k6yeqnYCYyFZ063lMPEq
# AhAD2nMG614Zh7PtHW9DWqfsgivxbPYBeN+t7UxgkYT3expbWMdPEqBtWVyHOvLc
# KvMxgJWfJjANwVkwVDfky/j7cf28+iimN8PKc7S/u8/LenRRnV2W2YfncRnkz9Cf
# s5nRDzaZguiHrrp2GxwgnNQSH4GBjHOl3PzLsnVbGoZKi4ZEjgXups4mGGOK7+GB
# 2HAlQn+OS944cHqlkH0gElt2WezoCNRpELph9qaxuBnjSEqXWWfgE6yGBwO0uxKN
# qpWVTHmAwr6SvBPofxubXIuEn9ivR4CLOuAxUSrJ41ZBg/qqG0oJjF6GkRKbxq7c
# yWSkEZYJhmKCg2Hg5fXHagOxiwbmn5JPZ1vhWCrbk3v/dTx2gvTK5+erC5H9/rTc
# ljUI776yd2rfhjfkpvyAsbtXs4D7nrnw8i9wor5+fdtRSJBVxqzLmykFftoL0Up2
# Q++tyKCUdribdcnrB4HKS3s+t3AjdcbA06DCL8GifQi9fL0yRBRNlA4o6BP+Sr75
# 5MaCNjURYZDvDyxJHBBT7cqjZIwsiR8s+6860noFbBBtdge2Iw7CPC/1Q31I27hV
# olS7B0yao3v8X2MtWy3msZlXTcEwggXdMIIDxaADAgECAgh7LJvTFoAymTANBgkq
# hkiG9w0BAQsFADB8MQswCQYDVQQGEwJVUzEOMAwGA1UECAwFVGV4YXMxEDAOBgNV
# BAcMB0hvdXN0b24xGDAWBgNVBAoMD1NTTCBDb3Jwb3JhdGlvbjExMC8GA1UEAwwo
# U1NMLmNvbSBSb290IENlcnRpZmljYXRpb24gQXV0aG9yaXR5IFJTQTAeFw0xNjAy
# MTIxNzM5MzlaFw00MTAyMTIxNzM5MzlaMHwxCzAJBgNVBAYTAlVTMQ4wDAYDVQQI
# DAVUZXhhczEQMA4GA1UEBwwHSG91c3RvbjEYMBYGA1UECgwPU1NMIENvcnBvcmF0
# aW9uMTEwLwYDVQQDDChTU0wuY29tIFJvb3QgQ2VydGlmaWNhdGlvbiBBdXRob3Jp
# dHkgUlNBMIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIICCgKCAgEA+Q/doyt9y9Aq
# /uxnhabnLhu6d+Hj9a+k7PpKXZHEV0drGHdrdvL9k+Q9D8IWngtmw1aUnheDhc5W
# 7/IW/QBi9SIJVOhlF05BueBPRpeqG8i4bmJeabFf2yoCfvxsyvNB2O3Q6Pw/YUjt
# sAMUHRAOSxngu07shmX/NvNeZwILnYZVYf16OO3+4hkAt2+hUGJ1dDyg+sglkrRu
# eiLH+B6h47LdkTGrKx0E/6VKBDfphaQzK/3i1lU0fBmkSmjHsqjTt8qhk4jrwZe8
# jPkd2SKEJHTHBD1qqSmTzOu4W+H+XyWqNFjIwSNUnRuYEcM4nH49hmylD0CGfAL0
# XAJPKMuucZ8POsgz/hElNer8usVgPdl8GNWyqdN1eANyIso6wx/vLOUuqfqeLLZR
# Rv2vA9bqYGjqhRY2a4XpHsCz3cQk3IAqgUFtlD7I4MmBQQCeXr9/xQiYohgsQkCz
# +W84J0tOgPQ9gUfgiHzqHM61dVxRLhwrfxpyKOcAtdF0xtfkn60Hk7ZTNTX8N+TD
# 9l0WviFz3pIK+KBjaryWkmo++LxlVZve9Q2JJgT8JRqmJWnLwm3KfOJZX5es6+8u
# yLzXG1k8K8zyGciTaydjGc/86Sb4ynGbf5P+NGeETpnr/LN4CTNwumamdu0bc+sa
# pQ3EIhMglFYKTixsTrH9z5wJuqIz7YcCAwEAAaNjMGEwHQYDVR0OBBYEFN0ECQei
# 9Xp9UlMSkpXuOIAlDaZZMA8GA1UdEwEB/wQFMAMBAf8wHwYDVR0jBBgwFoAU3QQJ
# B6L1en1SUxKSle44gCUNplkwDgYDVR0PAQH/BAQDAgGGMA0GCSqGSIb3DQEBCwUA
# A4ICAQAgGBGUKfsmnRweHnBh8ZVyk3EkrWiTWI4yrxuzcAP8JSt0hZA9eGr0uYul
# lzu1GJG7Hqf5QFuR+VWZrx4R0Fwdp2bjsZQHDDI5puobsHnYHZxwROOK3cT5lR+K
# OEM/AYWlR6c9RrK85SJo93uc2Cw+CiHILTOsv8WBmTF0wXVxxb6x8CNF9J1r/Blj
# naO8BMYYCyW7U4kPs4BQ3kXuRH+rlHhkmNP2KN2H2HBldPsOuRPrpw9hqTKWzN67
# 7WNMGLupQPegVG4giHF1GOp6tDRy4CMnd1y2kOqGJUCr7zMPy5+CvqIg+/a1LRrm
# woWxdA/7yGUCpFIBR91JIsG/2OtrrH7e7GMzFbcjCI/GD41BWt2OxbmP5UU/eNu6
# 0htAsf5xTT/ggaK6XrTsFeCT3QgffuFVmQsh3pOeCvvmo0m9NjD+53eyoHWXtS2B
# iBdlIPfakACfyVLMMso1fPU9D9gr1/UmbMkGNJYW6nBZGjJ5eQu2iH8PUkg9v2zY
# okQu0U63cljTiROV/kSr+NeLG26cvCygW9VqAK9fN+HV+hALmJyG5yaPzvDsbopX
# C4DjTrLAoGNhkLpVaDd0araS25+hhiK2ZScO7LafQmDkZ8K12kELxNOLYRu8+h+R
# K9dEB166KazZxenvU0ha64DxKFghzbAGVfsnP1OQcKkEHlcnuTCCBsswggSzoAMC
# AQICEFKdu8K4iYf1g4DgsOuiBjYwDQYJKoZIhvcNAQELBQAwfDELMAkGA1UEBhMC
# VVMxDjAMBgNVBAgMBVRleGFzMRAwDgYDVQQHDAdIb3VzdG9uMRgwFgYDVQQKDA9T
# U0wgQ29ycG9yYXRpb24xMTAvBgNVBAMMKFNTTC5jb20gUm9vdCBDZXJ0aWZpY2F0
# aW9uIEF1dGhvcml0eSBSU0EwHhcNMjYwNjEyMTY0MjE1WhcNNDEwMjEyMTczOTM5
# WjByMQswCQYDVQQGEwJVUzEOMAwGA1UECAwFVGV4YXMxEDAOBgNVBAcMB0hvdXN0
# b24xETAPBgNVBAoMCFNTTCBDb3JwMS4wLAYDVQQDDCVTU0wuY29tIFRpbWVzdGFt
# cGluZyBJc3N1aW5nIFJTQSBDQSAyMIICIjANBgkqhkiG9w0BAQEFAAOCAg8AMIIC
# CgKCAgEAny+r5nNNkLwxRps2B3laUGNU9y7vWiJ5013yf0iXz65bQdwa9bjj8l/S
# keXqHGqfSh2Foae+80E8mDEf93oIwjsy2CX2cXmKxqtF8HJGYB4f6yRhKED50wkb
# OysL02IXf+/EZna44jffhhVz4OU/k52xQ/PnIg/uFhc2Wk+Sc/CHqAr+lYVkPz7L
# y5RqB9f1RKGr9JC37W1LgVdHC50dNIdsa3QXPhltYZubR3npE4Bbfi0joUW5n5O0
# ayweN45R/YVLxA0YGlp1OHVfVnsqXq8bhnw1Lc4kjJ6XOgXlOlw/a8ze57TvbduZ
# l3ehewTmvO0Aky/nqOWDS9IPPxdxdG6vprBbSuHlxNANBAbHTiFgkfZmf0dZYlT/
# AnZIoFxAq0HILPolf4OgWgET76SiWSlm2XYRIXwVjpeqG0plvXwRIQBzSiEJj7Qe
# QFnCvHx4gQMINvN3+yG/1rxhEbajGve0tTP3lX4PPOHVAE0QJp4ZzPI1YYJkhVRr
# iVVxVRU4Fsg4BPwP6I+YLmHb1tZ4RLwOFNLh/gJYDgPlChCoxOogFxXgwPZZrDyE
# RYB0aeOexW0OKacN4RRu9cqF2KKu/Ab5AL7eYDLVGUPrEEyYbIMApVKqpebc0/jD
# QniC+3rkauRAjgVc8m1ip/CQgG1Dw4Z9ulVRAY9VR6Za26LsTbUCAwEAAaOCAVEw
# ggFNMBIGA1UdEwEB/wQIMAYBAf8CAQAwHwYDVR0jBBgwFoAU3QQJB6L1en1SUxKS
# le44gCUNplkwTQYIKwYBBQUHAQEEQTA/MD0GCCsGAQUFBzAChjFodHRwOi8vY2Vy
# dC5zc2wuY29tL1NTTGNvbS1Sb290Q0EtUlNBLTQwOTYtUjEuY2VyMD8GA1UdIAQ4
# MDYwNAYEVR0gADAsMCoGCCsGAQUFBwIBFh5odHRwczovL3d3dy5zc2wuY29tL3Jl
# cG9zaXRvcnkwEwYDVR0lBAwwCgYIKwYBBQUHAwgwQgYDVR0fBDswOTA3oDWgM4Yx
# aHR0cDovL2NybHMuc3NsLmNvbS9TU0xjb20tUm9vdENBLVJTQS00MDk2LVIxLmNy
# bDAdBgNVHQ4EFgQUcJplwUOAo/zpsWSJbvEwnAkhyXwwDgYDVR0PAQH/BAQDAgGG
# MA0GCSqGSIb3DQEBCwUAA4ICAQBlFFvNMemA6iBiBYo56IKQjWhWuQaYKuo4qpf0
# KJNERAt1gz+HsA2SL3xA/V+EA8SRPNP9SvX0is+5mDsppYvpKyYGqYP36YFW0mbF
# 1F0ZtXxumCUUO/ZV5mBNKDf5Q4PY7Qb0eWAepUc0rNJr/Mvn5ZiXfJPxDb2xmcg8
# aRD652/nr+Ork2UBP0E43iJdI4LF7Vs29R3SGRLYZOxM15DI4QebsKRl0KDlf4Om
# YGCKc7umTxibkZtN1C1KWgnf9jadU/JwnySaYEBgx6/v+FVC6SGONziY7TcvI9MV
# +qYxHUPlOm6AaQP2dS4bjWXnm86ldCbUkxtOACumSfT97077JNiVa7PZ1IBkd/2P
# E1AC8gs7U+/Yk1BN9XRPIi15k/uA1xF9oeee5KGjyiGKkqIT7W8QkgUT5zeCinFK
# kcKafZMcROSVYpXtmtQqGGR2g4uPYqJ0K1hms6gJXrHt/34p8M9PrV8oNWe0Zl1E
# rDMtXndUg3qhJL4pA3ZUlo7w5lM5ml+A7ijr/3Gk2v4QRoDeE2ShmTXdHgtqo8L/
# fT119mYcETycE2NYGRXsBl3N0rzDsHRr8P3TrprqhRrX04iS0P7eQ+lDxgS3yhGn
# 3OzWGhDt9Gf2x1qe0/qdhFAVOkXxzMZz4Uat6xsAfzX0+/m8GEKW5Ojw/HY+kLvV
# wzSPOzGCAlYwggJSAgEBMIGGMHIxCzAJBgNVBAYTAlVTMQ4wDAYDVQQIDAVUZXhh
# czEQMA4GA1UEBwwHSG91c3RvbjERMA8GA1UECgwIU1NMIENvcnAxLjAsBgNVBAMM
# JVNTTC5jb20gVGltZXN0YW1waW5nIElzc3VpbmcgUlNBIENBIDICEFRD+De9Wu4Y
# AYRyuFzajuMwCwYJYIZIAWUDBAIBoIIBYDAaBgkqhkiG9w0BCQMxDQYLKoZIhvcN
# AQkQAQQwHAYJKoZIhvcNAQkFMQ8XDTI2MTIwMjEwMjYwMVowKAYJKoZIhvcNAQk0
# MRswGTALBglghkgBZQMEAgGhCgYIKoZIzj0EAwIwLwYJKoZIhvcNAQkEMSIEIPkm
# Hx/M72Dt28cNvM6VKaZKpNbtw53bFdz6WovcOkzJMIHIBgsqhkiG9w0BCRACLzGB
# uDCBtTCBsjCBrwQgV0/qF6r6XnxqK5sIyZixc15FCzhzykTmokygkw5j87AwgYow
# dqR0MHIxCzAJBgNVBAYTAlVTMQ4wDAYDVQQIDAVUZXhhczEQMA4GA1UEBwwHSG91
# c3RvbjERMA8GA1UECgwIU1NMIENvcnAxLjAsBgNVBAMMJVNTTC5jb20gVGltZXN0
# YW1waW5nIElzc3VpbmcgUlNBIENBIDICEFRD+De9Wu4YAYRyuFzajuMwCgYIKoZI
# zj0EAwIERzBFAiB3ugBe+56ab1rHb7f8nmMxC/QgevTVXhbKsqZb4P6iuwIhAIj+
# 5vN8fH40WlExCCPSVRTqVKtNCryzkg7shynj0GyL
# SIG # End signature block
