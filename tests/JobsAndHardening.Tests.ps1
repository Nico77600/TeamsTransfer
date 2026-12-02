# Tests of TeamsTransfer 1.1.0 additions: CSV formula neutralisation, date-only inclusive bounds, LotFile delimiter/validation,
# strict configuration keys, structured job lifecycle, HTML report & overview, lot Pause/Resume/Close, OneDrive reparse tags, JWT role decoding.
# Run: Invoke-Pester .\tests\JobsAndHardening.Tests.ps1

BeforeAll {
    . (Join-Path $PSScriptRoot 'TestHelpers.ps1')
    $script:Repo = Split-Path -Parent $PSScriptRoot
    $script:Package = $script:PackageRoot
    $script:Entry = Join-Path $script:Package 'Invoke-TeamsTransfer.ps1'
    $script:Pwsh = (Get-Process -Id $PID).Path
}

Describe 'CSV formula neutralisation' {
    It 'prefixes spreadsheet formula characters in MapCsv.Quote while preserving negative numbers' {
        [TeamsTransfer.MapCsv]::Quote('=CMD|a') | Should -Be "'=CMD|a"
        [TeamsTransfer.MapCsv]::Quote('+1+1') | Should -Be "'+1+1"
        [TeamsTransfer.MapCsv]::Quote('@SUM(A1)') | Should -Be "'@SUM(A1)"
        [TeamsTransfer.MapCsv]::Quote('-formula') | Should -Be "'-formula"
        [TeamsTransfer.MapCsv]::Quote('-42') | Should -Be '-42'
        [TeamsTransfer.MapCsv]::Quote('-3.14') | Should -Be '-3.14'
        [TeamsTransfer.MapCsv]::Quote("=A1,B1") | Should -Be """'=A1,B1"""
    }

    It 'prefixes spreadsheet formula characters in Format-TmtCsvCell while preserving negative numbers' {
        Format-TmtCsvCell '=1+1' | Should -Be """'=1+1"""
        Format-TmtCsvCell '+test' | Should -Be """'+test"""
        Format-TmtCsvCell '@user' | Should -Be """'@user"""
        Format-TmtCsvCell '-bad' | Should -Be """'-bad"""
        Format-TmtCsvCell '-12.5' | Should -Be '"-12.5"'
        Format-TmtCsvCell 'plain' | Should -Be '"plain"'
    }
}

Describe 'Date-only inclusive end bounds (Resolve-TmtWindow)' {
    It 'treats date-only end of -Window from..to as end of UTC day (23:59:59)' {
        $w = Resolve-TmtWindow -Window '2025-06-01..2025-06-30'
        $w.From.ToString('yyyy-MM-ddTHH:mm:ssZ') | Should -Be '2025-06-01T00:00:00Z'
        $w.To.ToString('yyyy-MM-dd HH:mm:ss') | Should -Be '2025-06-30 23:59:59'
    }

    It 'keeps explicit time-of-day bounds exact' {
        $w = Resolve-TmtWindow -Window '2025-06-01T08:00:00Z..2025-06-30T12:30:00Z'
        $w.From.ToString('yyyy-MM-ddTHH:mm:ssZ') | Should -Be '2025-06-01T08:00:00Z'
        $w.To.ToString('yyyy-MM-ddTHH:mm:ssZ') | Should -Be '2025-06-30T12:30:00Z'
    }
}

Describe 'Read-TmtLotFile hardening' {
    It 'auto-detects semicolon-delimited CSV with UTF-8 BOM' {
        $f = Join-Path $TestDrive 'lot-semi.csv'
        [IO.File]::WriteAllText($f, "Type;Identity;Priority`r`nUser;alice@contoso.com;10`r`nTeam;Engineering;20`r`n", [Text.UTF8Encoding]::new($true))
        $rows = @(& (Get-Module TeamsTransfer) { param($p) Read-TmtLotFile -Path $p } $f)
        $rows.Count | Should -Be 2
        $rows[0].Type | Should -Be 'User'
        $rows[0].Identity | Should -Be 'alice@contoso.com'
        $rows[0].Priority | Should -Be 10
        $rows[1].Type | Should -Be 'Team'
        $rows[1].Identity | Should -Be 'Engineering'
    }

    It 'rejects unknown columns' {
        $f = Join-Path $TestDrive 'lot-unknown.csv'
        Set-Content -LiteralPath $f -Value "Type,Identity,ExtraCol`nUser,alice@contoso.com,foo" -Encoding utf8
        { & (Get-Module TeamsTransfer) { param($p) Read-TmtLotFile -Path $p } $f } | Should -Throw '*unknown column*ExtraCol*'
    }

    It 'reports all row validation errors together' {
        $f = Join-Path $TestDrive 'lot-multierr.csv'
        Set-Content -LiteralPath $f -Value "Type,Identity,Priority`nBogus,alice@contoso.com,1`nUser,bob@contoso.com,notanint" -Encoding utf8
        { & (Get-Module TeamsTransfer) { param($p) Read-TmtLotFile -Path $p } $f } | Should -Throw '*line 2*line 3*'
    }
}

Describe 'Strict configuration validation' {
    It 'rejects unknown sections and unknown keys' {
        $prevLocal = $env:TEAMSTRANSFER_LOCAL_CONFIG
        try {
            $env:TEAMSTRANSFER_LOCAL_CONFIG = Join-Path $TestDrive 'nonexistent-local.psd1'
            $badSec = Join-Path $TestDrive 'bad-section.psd1'
            Set-Content -LiteralPath $badSec -Value "@{ UnknownSection = @{ Foo = 1 } }" -Encoding utf8
            { Import-TmtConfiguration -Path $badSec } | Should -Throw '*unknown section*UnknownSection*'

            $badKey = Join-Path $TestDrive 'bad-key.psd1'
            Set-Content -LiteralPath $badKey -Value "@{ Graph = @{ NonExistentOption = 42 } }" -Encoding utf8
            { Import-TmtConfiguration -Path $badKey } | Should -Throw '*unknown key*Graph.NonExistentOption*'
        } finally {
            $env:TEAMSTRANSFER_LOCAL_CONFIG = $prevLocal
        }
    }

    It 'loads 1.1.0 defaults including Graph limits, CertificatePath and Jobs.RetentionDays' {
        $prevLocal = $env:TEAMSTRANSFER_LOCAL_CONFIG
        try {
            $env:TEAMSTRANSFER_LOCAL_CONFIG = Join-Path $TestDrive 'nonexistent-local.psd1'
            $cfg = Import-TmtConfiguration
            $cfg.Graph.MaxRetryAfterSeconds | Should -Be 600
            $cfg.Graph.ReadInactivitySeconds | Should -Be 120
            $cfg.Jobs.RetentionDays | Should -Be 90
            $cfg.Source.ContainsKey('CertificatePath') | Should -BeTrue
            $cfg.Target.ContainsKey('CertificatePath') | Should -BeTrue
        } finally {
            $env:TEAMSTRANSFER_LOCAL_CONFIG = $prevLocal
        }
    }
}

Describe 'Structured jobs, events, reports and retention' {
    BeforeAll {
        $script:OutRoot = Join-Path $TestDrive 'jobs-out'
        [void][IO.Directory]::CreateDirectory($script:OutRoot)
    }

    It 'creates a job folder, records events, builds report.html with SVG timeline and overview.html' {
        $job = New-TmtCliJob -OutRoot $script:OutRoot -Mode 'Export' -CommandLine '.\Invoke-TeamsTransfer.ps1 -Mode Export' -BoundParameters @{ Mode = 'Export'; StoreRoot = 'D:\store' } -Lot 'wave1' -Store 'D:\store'
        Test-Path -LiteralPath (Join-Path $job.Folder 'request.json') | Should -BeTrue
        $ev = Open-TmtEventLog -Path $job.EventsFile -JobId $job.Id -Mode 'Export' -Task 'Export' -Title 'Export - wave1' -Lot 'wave1' -Store 'D:\store'
        $ev | Should -Not -BeNullOrEmpty
        Write-TmtJobPlan -Steps @(@{ id = 'init'; title = 'Initialise' }, @{ id = 'export'; title = 'Export messages' })
        Write-TmtJobStep -Id 'init' -Title 'Initialise' -State 'running' -Message 'Opening store'
        Write-TmtJobStep -Id 'init' -Title 'Initialise' -State 'done' -Message 'Ready'
        Write-TmtJobStep -Id 'export' -Title 'Export messages' -State 'running' -Message '10 messages'
        Write-TmtJobStep -Id 'export' -Title 'Export messages' -State 'done' -Message 'Done'
        Write-TmtJobResult -ExitCode 0 -Counts @{ messages = 42; conversations = 3 } -Next 'Archive' -Report $job.Folder
        Close-TmtEventLog

        Test-Path -LiteralPath $job.EventsFile | Should -BeTrue
        Test-Path -LiteralPath $job.StatusFile | Should -BeTrue
        $tail = [TeamsTransfer.EventTail]::Read($job.EventsFile, 0)
        $lines = @($tail.Lines)
        $lines.Count | Should -BeGreaterThan 3

        $rep = Write-TmtJobHtmlReport -OutputPath (Join-Path $job.Folder 'report.html') -Mode 'Export' -Title 'Teams Transfer - Export' -StoreRoot 'D:\store' -Lot 'wave1' -ExitCode 0 -Summary 'Complete' -DurationSeconds 12.5 -Counts @{ messages = 42 } -EventsPath $job.EventsFile
        Test-Path -LiteralPath $rep | Should -BeTrue
        $html = Get-Content -LiteralPath $rep -Raw -Encoding utf8
        $html | Should -Match 'http://www\.w3\.org/2000/svg'
        $html | Should -Match '"timeline":\['
        $html | Should -Match 'Teams Transfer - Export'
        $html | Should -Match '42'

        $ov = Write-TmtJobOverview -OutRoot $script:OutRoot
        Test-Path -LiteralPath $ov | Should -BeTrue
        (Get-Content -LiteralPath $ov -Raw -Encoding utf8) | Should -Match ([regex]::Escape($job.Id))
    }

    It 'lists, finds, removes jobs and enforces retention without deleting unfinished jobs' {
        $oldJob = New-TmtCliJob -OutRoot $script:OutRoot -Mode 'Assess' -CommandLine '.\Invoke-TeamsTransfer.ps1 -Mode Assess' -BoundParameters @{ Mode = 'Assess' }
        [void](Open-TmtEventLog -Path $oldJob.EventsFile -JobId $oldJob.Id -Mode 'Assess' -Task 'Assess' -Title 'Old assess')
        Write-TmtJobResult -ExitCode 0 -Counts @{ users = 5 }
        Close-TmtEventLog
        $oldIso = [DateTime]::UtcNow.AddDays(-120).ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [Globalization.CultureInfo]::InvariantCulture)
        $st = Get-Content -LiteralPath $oldJob.StatusFile -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
        $st['updated'] = $oldIso
        [IO.File]::WriteAllText($oldJob.StatusFile, ($st | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))

        $stoppedJob = New-TmtCliJob -OutRoot $script:OutRoot -Mode 'Export' -CommandLine '.\Invoke-TeamsTransfer.ps1 -Mode Export' -BoundParameters @{ Mode = 'Export' }
        [void](Open-TmtEventLog -Path $stoppedJob.EventsFile -JobId $stoppedJob.Id -Mode 'Export' -Task 'Export' -Title 'Stopped export')
        Write-TmtJobResult -ExitCode 2 -Counts @{ messages = 5 } -Reason 'stopped'
        Close-TmtEventLog
        $st2 = Get-Content -LiteralPath $stoppedJob.StatusFile -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
        $st2['updated'] = $oldIso
        [IO.File]::WriteAllText($stoppedJob.StatusFile, ($st2 | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))

        $pruned = Invoke-TmtJobRetention -OutRoot $script:OutRoot -RetentionDays 90
        $pruned | Should -BeGreaterOrEqual 1
        Test-Path -LiteralPath $oldJob.Folder | Should -BeFalse
        Test-Path -LiteralPath $stoppedJob.Folder | Should -BeTrue

        $found = Find-TmtJob -OutRoot $script:OutRoot -Name $stoppedJob.Id
        $found | Should -Not -BeNullOrEmpty
        $resume = Get-TmtJobResumeText -Job $found
        $resume.AlreadyDone | Should -Match 'checkpointed'

        $removed = Remove-TmtJob -OutRoot $script:OutRoot -Name $stoppedJob.Id -Confirm:$false
        $removed | Should -BeTrue
        Test-Path -LiteralPath $stoppedJob.Folder | Should -BeFalse
    }
}

Describe 'Lot lifecycle Pause, Resume and Close via CLI' {
    BeforeAll {
        $script:PreviousLocalConfig = $env:TEAMSTRANSFER_LOCAL_CONFIG
        $env:TEAMSTRANSFER_LOCAL_CONFIG = Get-IsolatedLocalConfig -Directory (Join-Path $TestDrive 'isolated')
    }
    AfterAll { $env:TEAMSTRANSFER_LOCAL_CONFIG = $script:PreviousLocalConfig }
    It 'transitions a lot through Paused -> PreviousState and Verified -> Closed' {
        $storeRoot = Join-Path $TestDrive 'lot-store'
        $store = Open-TmtStore -Root $storeRoot -Partitions 4
        try {
            $id = $store.CreateLot('wave-ctrl', [TeamsTransfer.LotMember[]]@([TeamsTransfer.LotMember]::new([TeamsTransfer.LotMemberType]::User, 'u1', 100)))
            [void]$store.TransitionLot($id, [TeamsTransfer.LotState]::Exporting, 'start')
            [void]$store.TransitionLot($id, [TeamsTransfer.LotState]::Exported, 'done')
            [void]$store.TransitionLot($id, [TeamsTransfer.LotState]::ImportPlanned, 'planned')
        } finally { $store.Dispose() }

        & $script:Pwsh -NoLogo -NoProfile -File $script:Entry -Mode Status -StoreRoot $storeRoot -Lot 'wave-ctrl' -PauseLot -Reason 'maintenance' -DevelopmentMode 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 0
        $s = Open-TmtStore -Root $storeRoot -ReadOnly
        try { [string]$s.GetLot('wave-ctrl').State | Should -Be 'Paused' } finally { $s.Dispose() }

        & $script:Pwsh -NoLogo -NoProfile -File $script:Entry -Mode Status -StoreRoot $storeRoot -Lot 'wave-ctrl' -ResumeLot -Reason 'back online' -DevelopmentMode 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 0
        $s = Open-TmtStore -Root $storeRoot -ReadOnly
        try { [string]$s.GetLot('wave-ctrl').State | Should -Be 'ImportPlanned' } finally { $s.Dispose() }

        $store = Open-TmtStore -Root $storeRoot -Partitions 4
        try {
            $info = $store.GetLot('wave-ctrl')
            [void]$store.TransitionLot($info.Id, [TeamsTransfer.LotState]::Importing, 'imp')
            [void]$store.TransitionLot($info.Id, [TeamsTransfer.LotState]::Completing, 'comp')
            [void]$store.TransitionLot($info.Id, [TeamsTransfer.LotState]::Verified, 'ok')
        } finally { $store.Dispose() }

        & $script:Pwsh -NoLogo -NoProfile -File $script:Entry -Mode Status -StoreRoot $storeRoot -Lot 'wave-ctrl' -CloseLot -Force -Reason 'sign-off' -DevelopmentMode 2>&1 | Out-Null
        $LASTEXITCODE | Should -Be 0
        $s = Open-TmtStore -Root $storeRoot -ReadOnly
        try { [string]$s.GetLot('wave-ctrl').State | Should -Be 'Closed' } finally { $s.Dispose() }
    }
}

Describe 'Auth helpers and OneDrive reparse-tag policy' {
    It 'decodes application roles from a JWT payload' {
        $hdr = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"alg":"RS256"}')).TrimEnd('=').Replace('+','-').Replace('/','_')
        $pay = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"roles":["User.Read.All","Chat.Read.All"]}')).TrimEnd('=').Replace('+','-').Replace('/','_')
        $roles = [TeamsTransfer.CertificateTokenProvider]::DecodeJwtRoles("$hdr.$pay.sig")
        $roles | Should -Contain 'User.Read.All'
        $roles | Should -Contain 'Chat.Read.All'
    }

    It 'rejects malformed certificate thumbprints' {
        { [TeamsTransfer.CertificateTokenProvider]::FromThumbprint('tenant', 'client', 'NOT-A-VALID-THUMBPRINT', [TeamsTransfer.GraphCloud]::Global) } | Should -Throw '*40 hex*'
    }

    It 'allows benign Windows reparse tags (OneDrive, WOF, Dedup) and refuses symlinks and junctions' {
        $verifier = Get-Content -LiteralPath (Join-Path $script:Package 'src\Test-PackageIntegrity.ps1') -Raw
        $verifier | Should -Match '0x9000001A'
        $verifier | Should -Match '0x80000017'
        $verifier | Should -Match '0x80000013'
        $verifier | Should -Match 'Test-ReparseTagAllowed'
        $verifier | Should -Match 'OneDrive'
    }
}
