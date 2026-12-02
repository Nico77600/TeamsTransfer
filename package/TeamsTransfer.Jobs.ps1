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
