# TeamsTransfer - structured job events, keep-awake, job folders, resume, delete and retention.
# Dot-sourced by TeamsTransfer.psm1. Every CLI and console run writes its folder under <Output.Root>\jobs\<yyyyMMdd-HHmm>-<mode>-<hex4>
# with events.jsonl, status.json and request.json, so CLI runs and console runs share one history and can be continued or removed from either side.

$script:TmtEventLog = $null
$script:TmtKeepAwake = $null
$script:TmtJobState = $null

#region Event log and keep awake ------------------------------------------------------------------

function Start-TmtKeepAwake {
    <#
    .SYNOPSIS
        Prevents Windows idle sleep while a long Teams Transfer run is active.
    #>
    [CmdletBinding()]
    param()
    if (-not ('TeamsTransfer.AwakeKeeper' -as [type])) { Initialize-TmtEngine }
    Stop-TmtKeepAwake
    $script:TmtKeepAwake = [TeamsTransfer.AwakeKeeper]::Begin()
    return $script:TmtKeepAwake
}

function Stop-TmtKeepAwake {
    <#
    .SYNOPSIS
        Releases the idle-sleep lock held by Start-TmtKeepAwake.
    #>
    [CmdletBinding()]
    param()
    if ($script:TmtKeepAwake) {
        try { $script:TmtKeepAwake.Dispose() } catch { }
        $script:TmtKeepAwake = $null
    }
}

function Open-TmtEventLog {
    <#
    .SYNOPSIS
        Opens events.jsonl in a job folder and writes status.json (state running).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$JobId,
        [string]$Mode,
        [string]$Task,
        [string]$Title,
        [string]$Lot,
        [string]$Store,
        [string]$Source,
        [string]$Destination,
        [string]$LogPath,
        [int]$HeartbeatMs = 5000
    )
    if (-not ('TeamsTransfer.AwakeKeeper' -as [type])) { Initialize-TmtEngine }
    Close-TmtEventLog
    $full = [IO.Path]::GetFullPath($Path)
    $folder = Split-Path $full -Parent
    [void][IO.Directory]::CreateDirectory($folder)
    $resumed = [IO.File]::Exists($full) -and ([IO.FileInfo]::new($full)).Length -gt 0
    $script:TmtEventLog = [TeamsTransfer.EventLog]::new($full, $null, $HeartbeatMs, 120)
    if (-not $JobId) { $JobId = Split-Path $folder -Leaf }
    $script:TmtJobState = @{
        Folder = $folder; Id = $JobId; Mode = $Mode; Task = $Task; Title = $Title; Lot = $Lot
        Store = $Store; Source = $Source; Destination = $Destination; Log = $LogPath
        Started = [DateTime]::UtcNow; Updated = [DateTime]::UtcNow; Resumed = $resumed
        Steps = @(); Current = $null; Counts = [ordered]@{}; Failure = $null; Report = ''; Finished = $false
    }
    Write-TmtJobStatus -JobFolder $folder -State 'running' -JobId $JobId -Mode $Mode -Task $Task -Title $Title -Lot $Lot -Store $Store -Source $Source -Destination $Destination -Log $LogPath -NewRun
    return $script:TmtEventLog
}

function Close-TmtEventLog {
    <#
    .SYNOPSIS
        Closes the active event log stream.
    #>
    [CmdletBinding()]
    param()
    if ($script:TmtEventLog) {
        try { $script:TmtEventLog.Dispose() } catch { }
        $script:TmtEventLog = $null
    }
}

function Write-TmtEvent {
    <#
    .SYNOPSIS
        Writes one structured JSON line to the active events.jsonl (no-op when no event log is open).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory, Position = 0)][string]$Kind, [Parameter(Position = 1)][System.Collections.IDictionary]$Data)
    if (-not $script:TmtEventLog) { return }
    $script:TmtEventLog.Write($Kind, $Data)
}

function Write-TmtJobPlan {
    <#
    .SYNOPSIS
        Records the planned step list into the active events.jsonl file.
    #>
    param([string]$Job, [hashtable[]]$Steps)
    if (-not $script:TmtEventLog) { return }
    $pairs = [Collections.Generic.List[Collections.Generic.KeyValuePair[string, string]]]::new()
    foreach ($s in $Steps) { $pairs.Add([Collections.Generic.KeyValuePair[string, string]]::new([string]$s.id, [string]$s.title)) }
    $script:TmtEventLog.Plan($Job, $pairs)
    if ($script:TmtJobState) { $script:TmtJobState.Steps = $Steps }
}

function Write-TmtJobStep {
    <#
    .SYNOPSIS
        Records a step transition into events.jsonl and refreshes status.json periodically.
    #>
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$State, [long]$Done = -1, [long]$Total = -1, [long]$Bytes = -1, [string]$Message, [int]$Index = 0, [int]$Of = 0, [string]$Title)
    if ($script:TmtEventLog) { $script:TmtEventLog.Step($Id, $State, $Done, $Total, $Bytes, -1, $Message) }
    if ($script:TmtJobState) {
        $st = [ordered]@{ id = $Id; state = $State }
        if ($Title) { $st.title = $Title }
        if ($Index -gt 0) { $st.index = $Index }
        if ($Of -gt 0) { $st.of = $Of }
        if ($Done -ge 0) { $st.done = $Done }
        if ($Total -ge 0) { $st.total = $Total }
        if ($Bytes -ge 0) { $st.bytes = $Bytes }
        if ($Message) { $st.msg = $Message }
        $script:TmtJobState.Current = $st
        if (([DateTime]::UtcNow - $script:TmtJobState.Updated).TotalSeconds -ge 15) {
            $script:TmtJobState.Updated = [DateTime]::UtcNow
            Write-TmtJobStatus -JobFolder $script:TmtJobState.Folder -State 'running' -Step $st
        }
    }
}

function Write-TmtJobResult {
    <#
    .SYNOPSIS
        Records the final job outcome into events.jsonl and status.json.
    #>
    param([int]$ExitCode, [System.Collections.IDictionary]$Counts, [string]$Next, [string]$Reason, [string]$Report, [string]$ErrorCode, [string]$ErrorMessage)
    $complete = ($ExitCode -eq 0)
    $state = switch ($ExitCode) {
        0 { 'complete' }
        2 { if ($Reason -eq 'stopped') { 'stopped' } else { 'resumable' } }
        3 { 'needs-decision' }
        default { 'error' }
    }
    if ($script:TmtEventLog) {
        if ($ErrorMessage) { $script:TmtEventLog.Error($(if ($ErrorCode) { $ErrorCode } else { 'error' }), $ErrorMessage, $null) }
        $script:TmtEventLog.Result($ExitCode, $complete, $Counts, $Next, $Reason)
    }
    if ($script:TmtJobState) {
        $script:TmtJobState.Finished = $true
        $failure = if ($ErrorMessage) { @{ code = $(if ($ErrorCode) { $ErrorCode } else { 'error' }); message = $ErrorMessage } } else { $null }
        Write-TmtJobStatus -JobFolder $script:TmtJobState.Folder -State $state -ExitCode $ExitCode -Counts $Counts -Next $Next -Reason $Reason -Report $Report -Failure $failure -Step $script:TmtJobState.Current
    }
}
#endregion

#region Job folders, status, description, listing -------------------------------------------------

function script:Get-TmtJobField {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name) -and $null -ne $Object[$Name]) { return $Object[$Name] } else { return $Default } }
    $p = $Object.PSObject.Properties[$Name]
    if ($p -and $null -ne $p.Value) { return $p.Value }
    return $Default
}

function script:Format-TmtJobTime {
    param($Value)
    if ($null -eq $Value) { return '' }
    $d = if ($Value -is [datetime]) { $Value } else {
        try { [datetime]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal) } catch { return '' }
    }
    return $d.ToLocalTime().ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
}

function Get-TmtJobsRoot {
    <#
    .SYNOPSIS
        Returns the jobs folder under Output.Root (<Output.Root>\jobs).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$OutRoot)
    return (Join-Path ([IO.Path]::GetFullPath($OutRoot)) 'jobs')
}

function Write-TmtJobStatus {
    <#
    .SYNOPSIS
        Atomically writes or updates status.json inside a job folder.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$JobFolder,
        [Parameter(Mandatory)][string]$State,
        [string]$JobId,
        [string]$Mode,
        [string]$Task,
        [string]$Title,
        [string]$Lot,
        [string]$Store,
        [string]$Source,
        [string]$Destination,
        [string]$Log,
        [string]$Report,
        [string]$Reason,
        [string]$Next,
        [Nullable[int]]$ExitCode,
        [System.Collections.IDictionary]$Counts,
        $Step,
        $Failure,
        [switch]$NewRun
    )
    [void][IO.Directory]::CreateDirectory($JobFolder)
    $path = Join-Path $JobFolder 'status.json'
    $cur = [ordered]@{}
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        try {
            $existing = Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
            if ($existing) { foreach ($k in $existing.Keys) { $cur[$k] = $existing[$k] } }
        } catch { }
    }
    $nowIso = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture)
    $cur['v'] = 1
    $cur['id'] = if ($JobId) { $JobId } elseif ($cur.Contains('id') -and $cur['id']) { $cur['id'] } else { Split-Path $JobFolder -Leaf }
    $cur['name'] = Split-Path $JobFolder -Leaf
    if ($Mode) { $cur['mode'] = $Mode }
    if ($Task) { $cur['task'] = $Task }
    if ($Title) { $cur['title'] = $Title }
    if ($Lot) { $cur['lot'] = $Lot }
    if ($Store) { $cur['store'] = $Store }
    if ($Source) { $cur['source'] = $Source }
    if ($Destination) { $cur['destination'] = $Destination }
    if ($Log) { $cur['log'] = $Log }
    if ($Report) { $cur['report'] = $Report }
    $cur['state'] = $State
    if (-not $cur.Contains('started') -or -not $cur['started']) { $cur['started'] = $nowIso }
    $cur['updated'] = $nowIso
    if ($NewRun -or $State -eq 'running') {
        $cur['pid'] = $PID
        try {
            $proc = Get-Process -Id $PID -ErrorAction Stop
            $cur['runStarted'] = $proc.StartTime.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture)
        } catch { $cur['runStarted'] = $nowIso }
    }
    if ($PSBoundParameters.ContainsKey('ExitCode') -and $null -ne $ExitCode) { $cur['exitCode'] = [int]$ExitCode }
    if ($PSBoundParameters.ContainsKey('Reason')) { $cur['reason'] = [string]$Reason }
    if ($PSBoundParameters.ContainsKey('Next')) { $cur['next'] = [string]$Next }
    if ($Counts) { $cur['counts'] = $Counts }
    if ($Step) { $cur['step'] = $Step }
    if ($PSBoundParameters.ContainsKey('Failure')) {
        if ($null -ne $Failure) { $cur['failure'] = $Failure } else { $cur.Remove('failure') }
    }
    $tmp = "$path.tmp.$PID"
    $json = $cur | ConvertTo-Json -Depth 8
    [IO.File]::WriteAllText($tmp, $json, [Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function script:Test-TmtJobProcessAlive {
    param($StatusObj)
    $jobPid = Get-TmtJobField $StatusObj 'pid' $null
    if ($null -eq $jobPid -or [int]$jobPid -le 0) { return $false }
    try {
        $p = Get-Process -Id ([int]$jobPid) -ErrorAction Stop
        $recorded = [string](Get-TmtJobField $StatusObj 'runStarted' '')
        if ($recorded) {
            $recTime = [datetime]::Parse($recorded, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
            $diff = [Math]::Abs(($p.StartTime.ToUniversalTime() - $recTime).TotalSeconds)
            if ($diff -gt 10) { return $false }
        }
        return $true
    } catch { return $false }
}

function Get-TmtJob {
    <#
    .SYNOPSIS
        Lists jobs found under <OutRoot>\jobs, newest first, detecting whether a running job is still alive or was interrupted.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$OutRoot, [int]$Limit = 400)
    $jobsRoot = Get-TmtJobsRoot -OutRoot $OutRoot
    if (-not (Test-Path -LiteralPath $jobsRoot -PathType Container)) { return @() }
    $items = [Collections.Generic.List[object]]::new()
    foreach ($dir in (Get-ChildItem -LiteralPath $jobsRoot -Directory -ErrorAction SilentlyContinue)) {
        if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
        $statusFile = Join-Path $dir.FullName 'status.json'
        if (-not (Test-Path -LiteralPath $statusFile -PathType Leaf)) { continue }
        try { $st = Get-Content -LiteralPath $statusFile -Raw -Encoding utf8 | ConvertFrom-Json } catch { continue }
        $state = [string](Get-TmtJobField $st 'state' '')
        $alive = ($state -eq 'running') -and (Test-TmtJobProcessAlive $st)
        $effective = if ($alive) { 'running' } elseif ($state -eq 'running') { 'resumable' } elseif ($state -eq 'stopped') { 'resumable' } else { $state }
        $updatedRaw = [string](Get-TmtJobField $st 'updated' '')
        $updatedDt = [datetime]::MinValue
        if ($updatedRaw) { [void][datetime]::TryParse($updatedRaw, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$updatedDt) }
        if ($updatedDt -eq [datetime]::MinValue) { $updatedDt = $dir.LastWriteTimeUtc }
        $items.Add([pscustomobject]@{
            Id             = [string](Get-TmtJobField $st 'id' $dir.Name)
            Name           = $dir.Name
            Folder         = $dir.FullName
            Mode           = [string](Get-TmtJobField $st 'mode' '')
            Task           = [string](Get-TmtJobField $st 'task' '')
            Title          = [string](Get-TmtJobField $st 'title' $dir.Name)
            Lot            = [string](Get-TmtJobField $st 'lot' '')
            Store          = [string](Get-TmtJobField $st 'store' '')
            Source         = [string](Get-TmtJobField $st 'source' '')
            Destination    = [string](Get-TmtJobField $st 'destination' '')
            State          = $state
            EffectiveState = $effective
            Alive          = $alive
            Interrupted    = ($state -eq 'running' -and -not $alive)
            ExitCode       = Get-TmtJobField $st 'exitCode' $null
            Reason         = [string](Get-TmtJobField $st 'reason' '')
            Next           = [string](Get-TmtJobField $st 'next' '')
            Started        = [string](Get-TmtJobField $st 'started' '')
            Updated        = $updatedRaw
            UpdatedUtc     = $updatedDt
            Counts         = Get-TmtJobField $st 'counts' $null
            Step           = Get-TmtJobField $st 'step' $null
            Failure        = Get-TmtJobField $st 'failure' $null
            Report         = [string](Get-TmtJobField $st 'report' '')
            Log            = [string](Get-TmtJobField $st 'log' '')
            HasRequest     = (Test-Path -LiteralPath (Join-Path $dir.FullName 'request.json') -PathType Leaf)
            HasReportHtml  = (Test-Path -LiteralPath (Join-Path $dir.FullName 'report.html') -PathType Leaf)
        })
    }
    return @($items | Sort-Object UpdatedUtc -Descending | Select-Object -First $Limit)
}

function Get-TmtJobDescription {
    <#
    .SYNOPSIS
        Returns Kind, Why and Progress in plain English for a job returned by Get-TmtJob.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Job)
    $state = [string](Get-TmtJobField $Job 'State' '')
    $effective = [string](Get-TmtJobField $Job 'EffectiveState' $state)
    $reason = [string](Get-TmtJobField $Job 'Reason' '')
    $when = Format-TmtJobTime (Get-TmtJobField $Job 'Updated')
    $at = if ($when) { " on $when" } else { '' }
    $kind = 'other'
    $why = ''
    if ([bool](Get-TmtJobField $Job 'Alive' $false)) {
        $kind = 'running'; $why = 'Running now, in another window or process.'
    } elseif ($state -eq 'running') {
        $kind = 'interrupted'; $why = "Interrupted${at}: the PC was shut down or restarted, or the tool was closed, while it was running. What was saved in the store is kept."
    } elseif ($state -eq 'stopped' -or ($effective -eq 'resumable' -and $reason -eq 'stopped')) {
        $kind = 'stopped'; $why = "Stopped by you$at (Stop and keep progress). Nothing is lost."
    } elseif ($effective -eq 'resumable') {
        $kind = 'partial'; $why = "Not finished${at}: what is left is done when you continue. Nothing is lost."
    } elseif ($effective -eq 'error') {
        $kind = 'error'
        $failure = Get-TmtJobField $Job 'Failure'
        $msg = [string](Get-TmtJobField $failure 'message' '')
        $why = if ($msg) { "Stopped by an error${at}: $msg" } else { "Stopped by an error$at. What was saved is kept." }
    } elseif ($effective -eq 'needs-decision') {
        $kind = 'decision'
        $why = "Needs attention${at}: blockers, rejected messages or verification mismatches were reported."
    } elseif ($effective -eq 'complete') {
        $kind = 'complete'; $why = "Finished$at."
    } else {
        $why = "State: $effective$at."
    }

    $progress = ''
    $step = Get-TmtJobField $Job 'Step'
    $counts = Get-TmtJobField $Job 'Counts'
    if ($step) {
        $stTitle = [string](Get-TmtJobField $step 'title' (Get-TmtJobField $step 'id' ''))
        $idx = [int](Get-TmtJobField $step 'index' 0); $of = [int](Get-TmtJobField $step 'of' 0)
        if ($stTitle) { $progress = if ($idx -gt 0 -and $of -gt 0) { "Step $idx of $of, $stTitle" } else { "Step: $stTitle" } }
        $done = Get-TmtJobField $step 'done'; $total = Get-TmtJobField $step 'total'
        if ($null -ne $done -and $null -ne $total -and [long]$total -gt 0) { $progress += ", $(Format-TmtNumber $done) of $(Format-TmtNumber $total) done" }
        elseif ($null -ne $done -and [long]$done -gt 0) { $progress += ", $(Format-TmtNumber $done) done" }
    }
    if (-not $progress -and $counts) {
        $parts = [Collections.Generic.List[string]]::new()
        $props = if ($counts -is [System.Collections.IDictionary]) { @($counts.Keys) } else { @($counts.PSObject.Properties | ForEach-Object Name) }
        foreach ($k in ($props | Select-Object -First 4)) {
            $v = Get-TmtJobField $counts $k
            if ($null -ne $v -and "$v" -ne '') {
                $valText = if ($v -is [int] -or $v -is [long]) { Format-TmtNumber $v } else { [string]$v }
                $parts.Add("$k $valText")
            }
        }
        $progress = $parts -join ', '
    }
    return [pscustomobject]@{ Kind = $kind; Why = $why; Progress = $progress }
}

function Get-TmtJobListing {
    <#
    .SYNOPSIS
        Returns unfinished jobs first (all of them) and finished jobs (up to -FinishedLimit), enriched with Kind, Why and Progress.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$OutRoot, [int]$FinishedLimit = 50)
    $all = @(Get-TmtJob -OutRoot $OutRoot -Limit 400)
    $unfinished = [Collections.Generic.List[object]]::new()
    $finished = [Collections.Generic.List[object]]::new()
    foreach ($j in $all) {
        $d = Get-TmtJobDescription -Job $j
        $row = $j | Select-Object *, @{ n = 'Why'; e = { $d.Why } }, @{ n = 'Progress'; e = { $d.Progress } }, @{ n = 'Kind'; e = { $d.Kind } }
        if ($j.EffectiveState -eq 'complete') { $finished.Add($row) } else { $unfinished.Add($row) }
    }
    return [pscustomobject]@{
        Unfinished    = $unfinished.ToArray()
        Finished      = @($finished | Select-Object -First $FinishedLimit)
        FinishedTotal = $finished.Count
    }
}

function Find-TmtJob {
    <#
    .SYNOPSIS
        Finds a job under <OutRoot>\jobs by folder name or job id (case-insensitive).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$OutRoot, [Parameter(Mandatory)][string]$Name)
    $needle = $Name.Trim()
    foreach ($j in (Get-TmtJob -OutRoot $OutRoot -Limit 1000)) {
        if ($j.Name -ieq $needle -or $j.Id -ieq $needle) { return $j }
    }
    return $null
}

function Get-TmtJobResumeText {
    <#
    .SYNOPSIS
        Plain-language summary of what continuing a job skips, checks again and restarts at.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Job)
    $mode = [string](Get-TmtJobField $Job 'Mode' '')
    $lot = [string](Get-TmtJobField $Job 'Lot' '')
    $step = Get-TmtJobField $Job 'Step'
    $stepTitle = if ($step) { [string](Get-TmtJobField $step 'title' (Get-TmtJobField $step 'id' '')) } else { '' }
    switch ($mode) {
        'Inventory' {
            $done = 'Users, teams, channels and chats already recorded in the store are kept.'
            $again = 'Pending inventory units and pages not yet checkpointed are read from the source tenant.'
            $restart = if ($stepTitle) { $stepTitle } else { 'Resume the interrupted inventory pass.' }
        }
        'Export' {
            $done = 'Messages and files already saved in the store are not downloaded again (checkpointed per page and per file SHA-256).'
            $again = 'Conversations not finished yet and newly modified messages are checked against the source tenant.'
            $restart = if ($stepTitle) { $stepTitle } else { 'Continue exporting remaining conversations and files.' }
        }
        'Files' {
            $done = 'Files already downloaded and deduplicated in the content store are skipped.'
            $again = 'Pending file references in the store are downloaded.'
            $restart = 'Download remaining files.'
        }
        'Import' {
            $done = 'Messages already recorded as Imported or 409 Conflict in the import journal are never sent twice.'
            $again = 'Target conversations still in migration mode and remaining pending journal rows are verified and imported.'
            $restart = if ($lot) { "Continue importing lot $lot from the journal." } else { 'Continue the import from the journal.' }
        }
        'Ghosts' {
            $done = 'Ghost accounts already created and recorded in the catalog are skipped.'
            $again = 'Remaining deleted authors are checked against the target tenant before creation.'
            $restart = 'Create remaining ghost accounts.'
        }
        'CopyFiles' {
            $done = 'Files already copied to the target OneDrive or channel folder are skipped.'
            $again = 'Pending file uploads are resumed or uploaded.'
            $restart = 'Copy remaining files.'
        }
        'Verify' {
            $done = 'Previous verification reports stay in their report folder.'
            $again = 'The lot conversations on the target tenant are compared with the store and import journal.'
            $restart = if ($lot) { "Verify lot $lot again." } else { 'Run verification again.' }
        }
        default {
            $done = 'Any data already written to the local store is preserved.'
            $again = 'The parameters recorded for this job are verified before running.'
            $restart = if ($stepTitle) { $stepTitle } else { "Run $mode again." }
        }
    }
    return [pscustomobject]@{
        AlreadyDone  = $done
        CheckedAgain = $again
        RestartsAt   = $restart
        Notes        = @(if ($Job.Store) { "Store: $($Job.Store)" })
    }
}

function Read-TmtJobRequest {
    <#
    .SYNOPSIS
        Reads request.json from a job folder, or $null when absent.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$JobFolder)
    $path = Join-Path $JobFolder 'request.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    try { return (Get-Content -LiteralPath $path -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable) } catch { return $null }
}

function New-TmtCliJob {
    <#
    .SYNOPSIS
        Creates or reuses a job folder under <OutRoot>\jobs for a CLI run and writes request.json.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$OutRoot,
        [Parameter(Mandatory)][string]$Mode,
        [Parameter(Mandatory)][string]$CommandLine,
        [Parameter(Mandatory)][System.Collections.IDictionary]$BoundParameters,
        [string]$WorkingDirectory = (Get-Location).Path,
        [string]$JobId,
        [string]$Lot,
        [string]$Store
    )
    $jobsRoot = Get-TmtJobsRoot -OutRoot $OutRoot
    [void][IO.Directory]::CreateDirectory($jobsRoot)

    # Compute a deterministic key over mode + parameters so re-running an unfinished CLI command reuses its job folder.
    $cleanParams = [ordered]@{}
    $needsSecret = $false
    foreach ($k in ($BoundParameters.Keys | Sort-Object)) {
        if ($k -in 'PassThru', 'Verbose', 'Debug', 'WhatIf', 'Confirm', 'ErrorAction', 'WarningAction', 'InformationAction', 'ProgressAction', 'ErrorVariable', 'WarningVariable', 'InformationVariable', 'OutVariable', 'OutBuffer', 'PipelineVariable', 'EventsFile', 'JobId', 'ResumeJob', 'RemoveJob') { continue }
        $v = $BoundParameters[$k]
        if ($v -is [SecureString]) { $needsSecret = $true; continue }
        if ($v -is [switch]) { if ($v.IsPresent) { $cleanParams[$k] = $true }; continue }
        $cleanParams[$k] = $v
    }
    $keyInput = ($Mode.ToLowerInvariant() + '|' + $WorkingDirectory.ToLowerInvariant() + '|' + ($cleanParams | ConvertTo-Json -Depth 6 -Compress))
    $sha = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($keyInput))
    $keyHex = [BitConverter]::ToString($sha).Replace('-', '').ToLowerInvariant()

    $folder = $null
    if ($JobId) {
        $existing = Find-TmtJob -OutRoot $OutRoot -Name $JobId
        if ($existing) { $folder = $existing.Folder }
        else { $folder = Join-Path $jobsRoot $JobId }
    } else {
        # Reuse an unfinished job folder with the exact same request key.
        foreach ($j in (Get-TmtJob -OutRoot $OutRoot -Limit 200)) {
            if ($j.EffectiveState -in 'complete', 'running') { continue }
            $req = Read-TmtJobRequest -JobFolder $j.Folder
            if ($req -and [string]$req['requestKey'] -eq $keyHex) { $folder = $j.Folder; break }
        }
    }
    if (-not $folder) {
        $stamp = [DateTime]::UtcNow.ToLocalTime().ToString('yyyyMMdd-HHmm', [Globalization.CultureInfo]::InvariantCulture)
        $suffix = [guid]::NewGuid().ToString('N').Substring(0, 4)
        $name = '{0}-{1}-{2}' -f $stamp, $Mode.ToLowerInvariant(), $suffix
        $folder = Join-Path $jobsRoot $name
    }
    [void][IO.Directory]::CreateDirectory($folder)
    $reqObj = [ordered]@{
        v                = 1
        requestKey       = $keyHex
        mode             = $Mode
        commandLine      = $CommandLine
        workingDirectory = $WorkingDirectory
        parameters       = $cleanParams
        needsSecret      = $needsSecret
        lot              = $Lot
        store            = $Store
        recordedUtc      = [DateTime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture)
    }
    $reqPath = Join-Path $folder 'request.json'
    $tmp = "$reqPath.tmp.$PID"
    [IO.File]::WriteAllText($tmp, ($reqObj | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $tmp -Destination $reqPath -Force
    return [pscustomobject]@{
        Id         = (Split-Path $folder -Leaf)
        Name       = (Split-Path $folder -Leaf)
        Folder     = $folder
        EventsFile = (Join-Path $folder 'events.jsonl')
        StatusFile = (Join-Path $folder 'status.json')
    }
}

function Get-TmtJobRemovalPlan {
    <#
    .SYNOPSIS
        Inspects a job folder before deletion: refuses live running jobs or reparse links, guarantees stores and tenant data are untouched.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$OutRoot, [Parameter(Mandatory)][string]$Name)
    $job = Find-TmtJob -OutRoot $OutRoot -Name $Name
    $jobsRootPath = Get-TmtJobsRoot -OutRoot $OutRoot
    if (-not $job) { throw "Job '$Name' not found under $jobsRootPath." }
    $refuse = @()
    if ($job.Alive) { $refuse += 'This job is still running in another process. Stop it first before deleting its folder.' }
    $item = Get-Item -LiteralPath $job.Folder -Force
    if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { $refuse += 'The job folder is a reparse point and will not be deleted.' }
    $files = @(Get-ChildItem -LiteralPath $job.Folder -Recurse -File -Force -ErrorAction SilentlyContinue)
    $bytes = [long](($files | Measure-Object Length -Sum).Sum)
    return [pscustomobject]@{
        Job        = $job
        CanDelete  = ($refuse.Count -eq 0)
        RefuseWhy  = ($refuse -join ' ')
        Folder     = $job.Folder
        FileCount  = $files.Count
        Bytes      = $bytes
        Assurance  = 'Only the job tracking folder (status, events and job report) is deleted. Your local store, logs and tenant data are never touched.'
    }
}

function Remove-TmtJob {
    <#
    .SYNOPSIS
        Deletes one job folder under <OutRoot>\jobs safely (never touches the store or tenant data).
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    param([Parameter(Mandatory)][string]$OutRoot, [Parameter(Mandatory)][string]$Name)
    $plan = Get-TmtJobRemovalPlan -OutRoot $OutRoot -Name $Name
    if (-not $plan.CanDelete) { throw $plan.RefuseWhy }
    if (-not $PSCmdlet.ShouldProcess($plan.Folder, "Delete job folder '$($plan.Job.Name)' ($($plan.FileCount) file(s))")) { return $false }
    # Remove status.json last so an interrupted deletion still leaves a recognizable folder until the end.
    foreach ($child in (Get-ChildItem -LiteralPath $plan.Folder -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'status.json' })) {
        if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Refusing to follow reparse point inside job folder: $($child.FullName)" }
        Remove-Item -LiteralPath $child.FullName -Recurse -Force
    }
    $st = Join-Path $plan.Folder 'status.json'
    if (Test-Path -LiteralPath $st) { Remove-Item -LiteralPath $st -Force }
    Remove-Item -LiteralPath $plan.Folder -Force
    if (Get-Command Write-TmtJobOverview -ErrorAction SilentlyContinue) {
        try { [void](Write-TmtJobOverview -OutRoot $OutRoot) } catch { }
    }
    return $true
}

function Invoke-TmtJobRetention {
    <#
    .SYNOPSIS
        Removes finished job folders (complete or error) and old report folders older than RetentionDays (0 keeps everything).
        Never removes running, resumable, stopped or needs-decision jobs.
    .PARAMETER OutRoot
        Output root folder holding jobs\ and reports\.
    .PARAMETER RetentionDays
        Number of days to keep finished job folders and reports (0 keeps everything).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$OutRoot, [int]$RetentionDays = 90)
    if ($RetentionDays -le 0) { return 0 }
    $cutoff = [DateTime]::UtcNow.AddDays(-$RetentionDays)
    $removed = 0
    foreach ($j in (Get-TmtJob -OutRoot $OutRoot -Limit 2000)) {
        if ($j.EffectiveState -notin 'complete', 'error') { continue }
        if ($j.Alive) { continue }
        if ($j.UpdatedUtc -ge $cutoff) { continue }
        try {
            $item = Get-Item -LiteralPath $j.Folder -Force
            if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            Remove-Item -LiteralPath $j.Folder -Recurse -Force
            $removed++
        } catch { Write-Verbose "Retention skipped $($j.Folder): $($_.Exception.Message)" }
    }
    $reportsRoot = Join-Path ([IO.Path]::GetFullPath($OutRoot)) 'reports'
    if (Test-Path -LiteralPath $reportsRoot -PathType Container) {
        foreach ($dir in (Get-ChildItem -LiteralPath $reportsRoot -Directory -ErrorAction SilentlyContinue)) {
            if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($dir.Name -notmatch '^\d{4}-\d{2}-\d{2}_\d{6}_') { continue }
            if ($dir.LastWriteTimeUtc -ge $cutoff) { continue }
            try { Remove-Item -LiteralPath $dir.FullName -Recurse -Force; $removed++ } catch { Write-Verbose "Report retention skipped $($dir.FullName): $($_.Exception.Message)" }
        }
    }
    return $removed
}
#endregion

# SIG # Begin signature block
# MIImKQYJKoZIhvcNAQcCoIImGjCCJhYCAQExDzANBglghkgBZQMEAgEFADB5Bgor
# BgEEAYI3AgEEoGswaTA0BgorBgEEAYI3AgEeMCYCAwEAAAQQH8w7YFlLCE63JNLG
# KX7zUQIBAAIBAAIBAAIBAAIBADAxMA0GCWCGSAFlAwQCAQUABCCYoZ7Diq2Hpfr6
# Qm3kLxse0bYF1cyisK67U+ZWvwnxAqCCDW8wggZyMIIEWqADAgECAghkM1HTxzif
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
# wZislcdCZuS6MYIYEDCCGAwCAQEwgYwweDELMAkGA1UEBhMCVVMxDjAMBgNVBAgM
# BVRleGFzMRAwDgYDVQQHDAdIb3VzdG9uMREwDwYDVQQKDAhTU0wgQ29ycDE0MDIG
# A1UEAwwrU1NMLmNvbSBDb2RlIFNpZ25pbmcgSW50ZXJtZWRpYXRlIENBIFJTQSBS
# MQIQBof4ljXihJpmCqqt2mhAWzANBglghkgBZQMEAgEFAKCBhDAYBgorBgEEAYI3
# AgEMMQowCKACgAChAoAAMBkGCSqGSIb3DQEJAzEMBgorBgEEAYI3AgEEMBwGCisG
# AQQBgjcCAQsxDjAMBgorBgEEAYI3AgEVMC8GCSqGSIb3DQEJBDEiBCCCTviw+WUb
# +4E8ySPyPDBxelG3H+wc9zP3g0Rp7uKM9zANBgkqhkiG9w0BAQEFAASCAgCHNIqF
# nCReXwoWjMNQYrxKQTIblTbJ02wfzF5czL/CoeOWdJG1lfUiN2m+9vSxl2h0ucOP
# j8/+oB4rdo6PylSHLFOkmAzXwEHfmsk1VFk3f+eunWfPVfVIbaeGzzj99Lo/IdgG
# mQZyWKZZ9pYJdo6PyTffsJqD97wFK2LGGFNPrLM/WEGCrVirhPnex3PGZnNe358/
# 6p1fW1/ypIJJs4FGsboYO04gnTgp4Q91hBxosVz3/Ix8070J57fPPTzFmNjjGHMM
# XncXm6e3Qrs1VXi9908X8XUrrNuI7FYtZFLJi75My2cSdXe/qr7pWrisTvqNF112
# piR+LBuZYnM1SwmrI2qeC2NaoS1THHyWGT0n83VkoGVJnuqpiCxndhqSsb0CaQbO
# 8NUhZiLvVNrcmmv6LooudkcYIGGnIbj9qpXWyxlK/MxkNn+kzxKEkp4Jg15NqkeX
# zXY/XfdKnz+0wk0/90lgfe6Aga7FxKK9csAVlLn+2QlXK3q8p+hJjm5iGJHQ2Adm
# hivZWHIj1ekgWD7nXA8E1uJhB1dkIhYRkDxnJW26oKKzQXQneT+dwTQho/m7szcB
# 2VQiMrqELgsfP0lu5o64LzFQAwsAzzai5+b31Jg0lAINnMCdzkobveJwLt1jMvPD
# rx7LgPVD5CXEPU0QTDYdPCN0YIheGW9XJCBCjqGCFM0wghTJBgorBgEEAYI3AwMB
# MYIUuTCCFLUGCSqGSIb3DQEHAqCCFKYwghSiAgEDMQ0wCwYJYIZIAWUDBAIBMIGJ
# BgsqhkiG9w0BCRABBKB6BHgwdgIBAQYMKwYBBAGCqTABAwYBMDEwDQYJYIZIAWUD
# BAIBBQAEIEDHECcJVxKBB2VFF/sUHTn1b4OgIwNyIs0Ev1X6C8SZAghQuekPNDdP
# 3BgPMjAyNjEyMDIxMDI1NTNaMAMCAQECEFMhvDp1rSDGDRhwl9EE8SygghGnMIIE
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
# wzSPOzGCAlUwggJRAgEBMIGGMHIxCzAJBgNVBAYTAlVTMQ4wDAYDVQQIDAVUZXhh
# czEQMA4GA1UEBwwHSG91c3RvbjERMA8GA1UECgwIU1NMIENvcnAxLjAsBgNVBAMM
# JVNTTC5jb20gVGltZXN0YW1waW5nIElzc3VpbmcgUlNBIENBIDICEFRD+De9Wu4Y
# AYRyuFzajuMwCwYJYIZIAWUDBAIBoIIBYDAaBgkqhkiG9w0BCQMxDQYLKoZIhvcN
# AQkQAQQwHAYJKoZIhvcNAQkFMQ8XDTI2MTIwMjEwMjU1M1owKAYJKoZIhvcNAQk0
# MRswGTALBglghkgBZQMEAgGhCgYIKoZIzj0EAwIwLwYJKoZIhvcNAQkEMSIEIA0r
# XhtT5pvvHaIuH0521niGYs+Goab3fPy/m/8VFdlaMIHIBgsqhkiG9w0BCRACLzGB
# uDCBtTCBsjCBrwQgV0/qF6r6XnxqK5sIyZixc15FCzhzykTmokygkw5j87AwgYow
# dqR0MHIxCzAJBgNVBAYTAlVTMQ4wDAYDVQQIDAVUZXhhczEQMA4GA1UEBwwHSG91
# c3RvbjERMA8GA1UECgwIU1NMIENvcnAxLjAsBgNVBAMMJVNTTC5jb20gVGltZXN0
# YW1waW5nIElzc3VpbmcgUlNBIENBIDICEFRD+De9Wu4YAYRyuFzajuMwCgYIKoZI
# zj0EAwIERjBEAiAoHiuEZ+iwo6FxgZg0to5cotMezVqI+lMw9x0el0SKKAIgP47g
# sgctFgCGTEe+HlvFPMObN5NxO6a21LSPgcm2EF8=
# SIG # End signature block
