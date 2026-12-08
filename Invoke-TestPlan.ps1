#Requires -Version 5.1
# Invoke-TestPlan.ps1 - version 1.0.0
<#
.SYNOPSIS
    Runs every test of test-plan.txt that changes NOTHING on a server, in
    order, and writes one sanitized result file to send back.

.DESCRIPTION
    Automatic (no reboot, no install, no file written on a server):
      A1  versions of the scripts match each other and test-plan.txt
      A2  the local settings file loads, with the keys the runs need
      A3  the unit and full-run tests (tests\Invoke-Tests.ps1)
      A4  FailoverClusters module (needed only when a CSV has SQL_AG waves)
      B1  SQL port of every SQL_AG node (from the pre-flight of C)
      B3  no Windows client OS in a waves CSV (from the report of C)
      B4  mail relay test - only with -RelayTest (sends 2 test mails)
      C1+ one DRY RUN per CSV, with -Debug (debug mail) unless -NoMail:
          exit code, pre-flight blockers, "!!" lines, leak check, debug
          mail result, end-of-run error list (2.15.1 leak test)
      C3  report columns Access / SccmBefore / AppBefore, grouped
      D1  Update-ExpectedBuilds -NoWrite - only with -SiteServer
      D3  -InstallOnly DRY RUN per CSV
      G1  KDS root key, G3 last result of the Staged-Reboot scheduled tasks
    By hand (listed at the end): B2, C4, D2, D4, D5, E1, E4, F1-F4, G2, G4 -
    they reboot, install, write a file or need a password.

    The console and the result file show NO real server name, domain or IP:
    the dry runs are read from their sanitized debug bundles (aliases like
    SRV-01), and every other text is masked with the names from the CSVs and
    the settings file. The full console output of each run stays in the
    LOCAL_ONLY_real_names folder of this test run.

.PARAMETER CsvPath
    One or more waves CSVs to dry-run. Default: msite_waves.csv and
    mdev_waves.csv next to this script (those that exist).

.PARAMETER SiteServer
    SCCM site server for D1 (Update-ExpectedBuilds.ps1 -NoWrite). Without it
    D1 is skipped.

.PARAMETER OutputDir
    Where the folder of this test run goes. Default: next to this script.

.PARAMETER SkipUnitTests
    Skip A3 (saves 1-2 min, e.g. on a second run the same day).

.PARAMETER NoMail
    Dry runs without -Debug: no debug mail.

.PARAMETER RelayTest
    B4: send two test mails (without and with an attachment) through the
    relay in the settings file.

.EXAMPLE
    .\Invoke-TestPlan.ps1
    .\Invoke-TestPlan.ps1 -CsvPath C:\Scripts\stage-reboot\msite_waves.csv
    .\Invoke-TestPlan.ps1 -CsvPath .\msite_waves.csv, .\mdev_waves.csv -SiteServer <sccm server> -RelayTest

.NOTES
    Exit code: 0 = all automatic tests passed, 3 = warnings only (read them),
    1 = at least one test FAILED.
    Windows PowerShell 5.1. Keep this file pure ASCII.
#>
[CmdletBinding()]
param(
    [string[]]$CsvPath,
    [string]$SiteServer,
    [string]$OutputDir = $PSScriptRoot,
    [switch]$SkipUnitTests,
    [switch]$NoMail,
    [switch]$RelayTest
)

$ErrorActionPreference = 'Continue'
$PlanVersion  = '1.0.0'
$Here         = $PSScriptRoot
$MainScript   = Join-Path $Here 'Staged-Reboot.ps1'
$BuildsScript = Join-Path $Here 'Update-ExpectedBuilds.ps1'
$SettingsPath = Join-Path $Here 'Staged-Reboot.settings.psd1'
$Stamp        = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$RunRoot      = Join-Path $OutputDir "TestPlan_$Stamp"
$LocalDir     = Join-Path $RunRoot 'LOCAL_ONLY_real_names'
$ResultPath   = Join-Path $RunRoot 'testplan_results.txt'
$LeakProbe    = 'zz-testplan-leak-probe'
$null = New-Item -ItemType Directory -Path $RunRoot, $LocalDir -Force

# ------------------------------------------------------------------------------
# Masking: every real name we know of is replaced before anything is shown
# ------------------------------------------------------------------------------
$MaskNames = New-Object System.Collections.Generic.List[string]
function Add-MaskName {
    param([string]$Name)
    $N = "$Name".Trim().Trim('.')
    if ($N.Length -lt 4) { return }   # too short to be a real name; masking it would garble text
    $MaskNames.Add($N)
    $Short = ($N -split '[.\\,]')[0]
    if ($Short.Length -ge 4 -and $Short -ne $N) { $MaskNames.Add($Short) }
}
function Protect-Text {
    param([string]$Text)
    if (-not $Text) { return $Text }
    foreach ($N in @($MaskNames | Sort-Object -Property Length -Descending -Unique)) {
        $Text = [regex]::Replace($Text, [regex]::Escape($N), '<name>', 'IgnoreCase')
    }
    return [regex]::Replace($Text, '\b(?:\d{1,3}\.){3}\d{1,3}\b', '<ip>')
}
Add-MaskName $env:USERDOMAIN; Add-MaskName $env:USERNAME; Add-MaskName $env:COMPUTERNAME; Add-MaskName $env:USERDNSDOMAIN
if ($SiteServer) { Add-MaskName $SiteServer }

# ------------------------------------------------------------------------------
# Results
# ------------------------------------------------------------------------------
$Results = New-Object System.Collections.Generic.List[object]
function Add-Result {
    param([string]$Id, [ValidateSet('PASS', 'WARN', 'FAIL', 'SKIP', 'INFO')][string]$Status, [string]$Text, [string[]]$Details = @())
    $Text    = Protect-Text $Text
    $Details = @($Details | Where-Object { "$_" -ne '' } | ForEach-Object { Protect-Text "$_" })
    $Results.Add([pscustomobject]@{ Id = $Id; Status = $Status; Text = $Text; Details = $Details })
    $Color = @{ PASS = 'Green'; WARN = 'Yellow'; FAIL = 'Red'; SKIP = 'Gray'; INFO = 'Cyan' }[$Status]
    Write-Host ("  {0,-4} {1,-5} {2}" -f $Id, $Status, $Text) -ForegroundColor $Color
    foreach ($D in $Details) { Write-Host "             $D" -ForegroundColor Gray }
}
function Write-Part { param([string]$Title) Write-Host ""; Write-Host "=== $Title" -ForegroundColor White }

# Runs a script in a fresh Windows PowerShell; returns exit code + console text.
# The console text can hold real names: it is saved in LOCAL_ONLY, never shown.
function Invoke-Child {
    param([string]$Command, [string]$SaveAs)
    $Out  = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$Command; exit `$LASTEXITCODE" 2>&1 | Out-String
    $Code = $LASTEXITCODE
    if ($SaveAs) { [System.IO.File]::WriteAllText((Join-Path $LocalDir $SaveAs), $Out) }
    return [pscustomobject]@{ Code = $Code; Text = $Out }
}
function Get-Quoted { param([string]$Path) "'" + ($Path -replace "'", "''") + "'" }

# A dry run of Staged-Reboot.ps1 in its own output folder; returns the folder
# of the run with its sanitized bundle files.
function Invoke-DryRun {
    param([string]$Csv, [string]$Tag, [string]$Extra = '', [switch]$LeakTest)
    $Out = Join-Path $RunRoot $Tag
    $null = New-Item -ItemType Directory -Path $Out -Force
    $Pre = if ($LeakTest) { "Write-Error '$LeakProbe typed before the run' -ErrorAction SilentlyContinue; " } else { '' }
    $R = Invoke-Child "$Pre& $(Get-Quoted $MainScript) -CsvPath $(Get-Quoted $Csv) -OutputDir $(Get-Quoted $Out) $Extra" "console_$Tag.txt"
    $Dir = Get-ChildItem -LiteralPath $Out -Directory -Filter 'StagedReboot_*' -ErrorAction SilentlyContinue | Select-Object -First 1
    $B = if ($Dir) { Join-Path $Dir.FullName 'debug_bundle' } else { '' }
    $Log = if ($B -and (Test-Path -LiteralPath (Join-Path $B 'run.log'))) { [System.IO.File]::ReadAllText((Join-Path $B 'run.log')) } else { '' }
    $Rows = if ($B -and (Test-Path -LiteralPath (Join-Path $B 'summary_report.csv'))) { @(Import-Csv -LiteralPath (Join-Path $B 'summary_report.csv')) } else { @() }
    $San = if ($B -and (Test-Path -LiteralPath (Join-Path $B 'sanitizer_check.txt'))) { [System.IO.File]::ReadAllText((Join-Path $B 'sanitizer_check.txt')) } else { '' }
    $MailFile = if ($Dir) { Join-Path $Dir.FullName 'LOCAL_ONLY_real_names\debug_mail_result.txt' } else { '' }
    $Mail = if ($MailFile -and (Test-Path -LiteralPath $MailFile)) { @(Get-Content -LiteralPath $MailFile | Where-Object { $_ -match '^\d{4}-' } | Select-Object -Last 1) } else { @() }
    return [pscustomobject]@{ Code = $R.Code; Console = $R.Text; Dir = $Dir; Log = $Log; Rows = $Rows; Sanitizer = $San; Mail = "$($Mail -join '')" }
}
function Get-LogValue {
    param([string]$Log, [string]$Label)
    $M = [regex]::Match($Log, [regex]::Escape($Label) + '\s*:\s*(\d+)')
    if ($M.Success) { return [int]$M.Groups[1].Value } else { return $null }
}
function Get-Attention { param([string]$Log) @([regex]::Matches($Log, '(?m)\s!! (.+?)\s*$') | ForEach-Object { $_.Groups[1].Value }) }

# ------------------------------------------------------------------------------
# Input: the CSVs
# ------------------------------------------------------------------------------
if (-not $CsvPath) { $CsvPath = @('msite_waves.csv', 'mdev_waves.csv' | ForEach-Object { Join-Path $Here $_ } | Where-Object { Test-Path -LiteralPath $_ }) }
$Csvs = New-Object System.Collections.Generic.List[object]
foreach ($P in @($CsvPath)) {
    $Full = if ([System.IO.Path]::IsPathRooted($P)) { $P } else { Join-Path (Get-Location).Path $P }
    if (-not (Test-Path -LiteralPath $Full)) { Write-Host "CSV not found: $Full" -ForegroundColor Red; exit 1 }
    $Rows = @(Import-Csv -LiteralPath $Full)
    foreach ($R in $Rows) { Add-MaskName $R.servername; if ($R.PSObject.Properties['sqlinstance']) { Add-MaskName $R.sqlinstance } }
    $Csvs.Add([pscustomobject]@{ Path = $Full; Name = [System.IO.Path]::GetFileName($Full); Tag = ([System.IO.Path]::GetFileNameWithoutExtension($Full) -replace '[^A-Za-z0-9_.-]', '_'); Rows = $Rows })
}
if ($Csvs.Count -eq 0) { Write-Host "No waves CSV: give -CsvPath (e.g. -CsvPath C:\Scripts\stage-reboot\msite_waves.csv)." -ForegroundColor Red; exit 1 }
$HasSqlAg = @($Csvs | ForEach-Object { $_.Rows } | Where-Object { $_.wave -like '*SQL_AG*' }).Count -gt 0

Write-Host "TEST PLAN RUN $Stamp - Invoke-TestPlan $PlanVersion" -ForegroundColor White
Write-Host "CSV(s): $(($Csvs | ForEach-Object { "$($_.Name) ($($_.Rows.Count) rows)" }) -join ', ')"
Write-Host "Results (sanitized, safe to send): $ResultPath"

# ------------------------------------------------------------------------------
# A. ADMIN HOST
# ------------------------------------------------------------------------------
Write-Part 'A. ADMIN HOST'
$Missing = @('Staged-Reboot.ps1', 'Update-ExpectedBuilds.ps1', 'Install-StagedRebootTask.ps1', 'readme.txt', 'todo.txt', 'test-plan.txt',
             'Staged-Reboot.settings.example.psd1', 'tests\Invoke-Tests.ps1', 'tests\Run.Tests.ps1', 'tests\Unit.Tests.ps1', 'tests\Stubs.ps1', 'tests\TestKit.ps1' |
             Where-Object { -not (Test-Path -LiteralPath (Join-Path $Here $_)) })
$Src  = if (Test-Path -LiteralPath $MainScript) { [System.IO.File]::ReadAllText($MainScript) } else { '' }
$VHead = [regex]::Match($Src, '^# Staged-Reboot\.ps1 - version (\S+)').Groups[1].Value
$VVar  = [regex]::Match($Src, "(?m)^\`$ScriptVersion = '([^']+)'").Groups[1].Value
$VUeb  = if (Test-Path -LiteralPath $BuildsScript) { [regex]::Match([System.IO.File]::ReadAllText($BuildsScript), 'Update-ExpectedBuilds\.ps1 - version (\S+)').Groups[1].Value } else { '' }
$Plan  = if (Test-Path -LiteralPath (Join-Path $Here 'test-plan.txt')) { [System.IO.File]::ReadAllText((Join-Path $Here 'test-plan.txt')) } else { '' }
$PM    = [regex]::Match($Plan, 'Staged-Reboot (\S+) / Update-ExpectedBuilds (\S+)')
$VText = "Staged-Reboot $VVar, Update-ExpectedBuilds $VUeb"
if ($Missing.Count -gt 0) { Add-Result 'A1' 'FAIL' "Files missing in $Here" $Missing }
elseif ($VHead -ne $VVar) { Add-Result 'A1' 'FAIL' "Staged-Reboot.ps1 header says $VHead but `$ScriptVersion is $VVar - copy the file again" }
elseif ($PM.Success -and ($PM.Groups[1].Value -ne $VVar -or $PM.Groups[2].Value -ne $VUeb)) {
    Add-Result 'A1' 'FAIL' "$VText, but test-plan.txt is for $($PM.Groups[1].Value) / $($PM.Groups[2].Value) - files from different versions, copy all again"
} else { Add-Result 'A1' 'PASS' $VText }

$Settings = $null
try {
    $Settings = Import-PowerShellDataFile -LiteralPath $SettingsPath -ErrorAction Stop
    foreach ($K in 'MailSmtpServer', 'MailFrom', 'MailTo') { if ($Settings[$K]) { foreach ($V in @($Settings[$K])) { Add-MaskName $V; Add-MaskName (($V -split '@')[-1]) } } }
    if ($Settings.DomainSuffix) { Add-MaskName $Settings.DomainSuffix }
    $NoMailKeys = @('MailSmtpServer', 'MailFrom', 'MailTo' | Where-Object { -not $Settings[$_] })
    $Keys = "keys: $((@($Settings.Keys) | Sort-Object) -join ', ')"
    if (-not $Settings.DomainSuffix) { Add-Result 'A2' 'WARN' "Settings file loads, but no DomainSuffix ($Keys)" }
    elseif ($NoMailKeys.Count -and -not $NoMail) { Add-Result 'A2' 'WARN' "Settings file loads; no debug mail without $($NoMailKeys -join ', ') ($Keys)" }
    else { Add-Result 'A2' 'PASS' "Settings file loads ($Keys)" }
} catch {
    Add-Result 'A2' 'FAIL' "Settings file $([System.IO.Path]::GetFileName($SettingsPath)) does not load: $($_.Exception.Message)"
}

if ($SkipUnitTests) { Add-Result 'A3' 'SKIP' '-SkipUnitTests' }
else {
    Write-Host "  A3   ...   tests\Invoke-Tests.ps1 (1-2 min)" -ForegroundColor Gray
    $T = Invoke-Child "& $(Get-Quoted (Join-Path $Here 'tests\Invoke-Tests.ps1'))" 'console_A3_tests.txt'
    $M = [regex]::Match($T.Text, '(\d+) passed, (\d+) failed in (\S+)')
    $Fails = @([regex]::Matches($T.Text, '(?m)^\s*FAIL\s+(.+?)\s*$') | ForEach-Object { $_.Groups[1].Value })
    if (-not $M.Success) { Add-Result 'A3' 'FAIL' "Tests did not finish (exit $($T.Code)) - see LOCAL_ONLY_real_names\console_A3_tests.txt" }
    elseif ([int]$M.Groups[2].Value -gt 0 -or $T.Code -ne 0) { Add-Result 'A3' 'FAIL' "$($M.Groups[1].Value) passed, $($M.Groups[2].Value) failed" $Fails }
    else { Add-Result 'A3' 'PASS' "$($M.Groups[1].Value) passed, 0 failed in $($M.Groups[3].Value)" }
}

$Fc = @(Get-Module -ListAvailable -Name FailoverClusters).Count -gt 0
if ($Fc) { Add-Result 'A4' 'PASS' 'FailoverClusters module installed' }
elseif ($HasSqlAg) { Add-Result 'A4' 'FAIL' 'FailoverClusters module missing, but a CSV has SQL_AG waves (RSAT-Clustering-PowerShell)' }
else { Add-Result 'A4' 'INFO' 'FailoverClusters module missing - only needed for SQL_AG waves (none in these CSVs)' }

# ------------------------------------------------------------------------------
# B4. Mail relay (opt-in: it sends mail)
# ------------------------------------------------------------------------------
Write-Part 'B. KNOWN PROBLEMS (B1 and B3 come from the dry runs below)'
if (-not $RelayTest) { Add-Result 'B4' 'SKIP' 'Relay test not asked for (-RelayTest sends 2 test mails)' }
elseif (-not $Settings -or -not $Settings.MailSmtpServer -or -not $Settings.MailFrom -or -not $Settings.MailTo) { Add-Result 'B4' 'FAIL' 'MailSmtpServer, MailFrom or MailTo missing in the settings file' }
else {
    $Att = Join-Path $env:TEMP 'relaytest.log'
    'relay test' | Set-Content -LiteralPath $Att -Encoding Ascii
    $Mail = @{ SmtpServer = $Settings.MailSmtpServer; From = $Settings.MailFrom; To = @($Settings.MailTo); ErrorAction = 'Stop' }
    if ($Settings.MailPort) { $Mail.Port = [int]$Settings.MailPort }
    if ($Settings.MailUseSsl) { $Mail.UseSsl = $true }
    $Errs = @()
    foreach ($T in @(@{ N = 1; B = 'no attachment' }, @{ N = 2; B = 'one .log file'; A = $Att })) {
        try {
            $One = $Mail.Clone(); $One.Subject = "Staged-Reboot relay test $($T.N) $Stamp"; $One.Body = $T.B
            if ($T.A) { $One.Attachments = $T.A }
            Send-MailMessage @One
        } catch {
            $E = $_.Exception; while ($E.InnerException) { $E = $E.InnerException }
            $Errs += "test $($T.N): $($E.Message)"
        }
    }
    Remove-Item -LiteralPath $Att -ErrorAction SilentlyContinue
    if ($Errs.Count) { Add-Result 'B4' 'FAIL' 'The relay refused (test-plan.txt B4 says what each error means)' $Errs }
    else { Add-Result 'B4' 'PASS' "Relay took both test mails - check that 'relay test 1' AND 'relay test 2' arrive (spam too)" }
}

# ------------------------------------------------------------------------------
# C. DRY RUNS
# ------------------------------------------------------------------------------
Write-Part 'C. DRY RUNS (pre-flight, change nothing)'
$First = $true
foreach ($C in $Csvs) {
    $Id = "C:$($C.Tag)"
    Write-Host "  ...  dry run of $($C.Name) ($($C.Rows.Count) rows)$(if (-not $NoMail) { ' with -Debug mail' })" -ForegroundColor Gray
    $D = Invoke-DryRun -Csv $C.Path -Tag "C_$($C.Tag)" -Extra $(if ($NoMail) { '' } else { '-Debug' }) -LeakTest:$First
    $First = $false
    if (-not $D.Dir -or -not $D.Log) {
        Add-Result 'C' 'FAIL' "$($C.Name): the dry run stopped before it wrote a log (exit $($D.Code)) - see LOCAL_ONLY_real_names\console_C_$($C.Tag).txt"
        continue
    }
    $Att = Get-Attention $D.Log
    $Blockers = Get-LogValue $D.Log 'Pre-flight blockers'
    $Unknown  = Get-LogValue $D.Log 'Skipped (reboot state unknown)'
    $Access   = [regex]::Match($D.Log, 'Access from this host: [^\r\n]+').Value
    $Status   = if ($D.Code -eq 0) { 'PASS' } elseif ($D.Code -eq 3) { 'WARN' } else { 'FAIL' }
    Add-Result 'C' $Status "$($C.Name): exit $($D.Code), $($D.Rows.Count) server(s), pre-flight blockers $Blockers, reboot state unknown $Unknown. $Access" ($Att | ForEach-Object { "!! $_" })

    # Leak check of the bundle, and the 2.15.1 test (an error typed before the run)
    if ($D.Sanitizer -match 'RESULT: CLEAN') { Add-Result 'C' 'PASS' "$($C.Name): leak check CLEAN" }
    else { Add-Result 'C' 'FAIL' "$($C.Name): leak check NOT clean - do not send this bundle" @(($D.Sanitizer -split "`r?`n") | Where-Object { $_ -match '\S' } | Select-Object -Skip 2) }
    $EL = [regex]::Match($D.Log, 'PowerShell error list: [^\r\n]+').Value
    if ($D.Log -match [regex]::Escape($LeakProbe)) { Add-Result 'C' 'FAIL' "$($C.Name): an error from BEFORE the run is in the debug log (2.15.1 fix missing?)" }
    elseif ($EL) { Add-Result 'C' 'PASS' "$($C.Name): $EL" }

    # Debug mail
    if ($NoMail) { }
    elseif ($D.Mail -match 'debug files mailed') { Add-Result 'C' 'PASS' "$($C.Name): debug mail handed to the relay - check that it arrives" }
    elseif ($D.Mail) { Add-Result 'C' 'FAIL' "$($C.Name): $(($D.Mail -replace '^\S+ \S+ ', '').Trim())" @('Details: <run folder>\LOCAL_ONLY_real_names\debug_mail_result.txt; test-plan.txt B4') }
    else { Add-Result 'C' 'WARN' "$($C.Name): no debug_mail_result.txt (Staged-Reboot older than 2.15.2, or the run stopped early)" }

    # B1: SQL port of the SQL_AG nodes, from the pre-flight
    $SqlRows = @($D.Rows | Where-Object { $_.Wave -like '*SQL_AG*' })
    if ($SqlRows.Count) {
        $Blocked = @($SqlRows | Where-Object { $_.Access -match 'SQL \d+ BLOCKED' })
        $Named   = @($SqlRows | Where-Object { $_.Access -match 'SQL named instance' })
        $Text = "$($C.Name): SQL port open on $($SqlRows.Count - $Blocked.Count - $Named.Count) of $($SqlRows.Count) SQL_AG node(s)$(if ($Named.Count) { ", $($Named.Count) named instance(s) not probed" })"
        if ($Blocked.Count) { Add-Result 'B1' 'FAIL' $Text ($Blocked | ForEach-Object { "$($_.Server): $([regex]::Match($_.Access, 'SQL \d+ BLOCKED').Value)" }) }
        else { Add-Result 'B1' 'PASS' $Text }
    }

    # B3: no client OS in a server CSV
    $Clients = @($D.Rows | Where-Object { $_.OsName -match 'Windows 1[01]\b' -and $_.OsName -notmatch 'Server' })
    if ($Clients.Count) { Add-Result 'B3' 'FAIL' "$($C.Name): $($Clients.Count) Windows client(s) in the CSV (NO BASELINE) - todo.txt section 2" ($Clients | ForEach-Object { "$($_.Server): $($_.OsName)" }) }
    else { Add-Result 'B3' 'PASS' "$($C.Name): no Windows client OS" }

    # C3: the report columns, grouped (aliases only)
    foreach ($Col in 'Access', 'SccmBefore', 'AppBefore', 'BuildCheck') {
        $Groups = @($D.Rows | Group-Object -Property { if ("$($_.$Col)") { "$($_.$Col)" } else { '(empty)' } } | Sort-Object -Property Count -Descending)
        $Lines = @($Groups | ForEach-Object { "$($_.Count) x $($_.Name)$(if ($_.Count -le 3) { ' [' + (($_.Group | ForEach-Object { $_.Server }) -join ', ') + ']' })" })
        Add-Result 'C3' 'INFO' "$($C.Name): $Col" $Lines
    }
}
Add-Result 'C4' 'SKIP' 'Run lock - by hand during a LIVE run (test-plan.txt C4)'

# ------------------------------------------------------------------------------
# D. UPDATE FILES + -InstallOnly (dry)
# ------------------------------------------------------------------------------
Write-Part 'D. UPDATE FILES + -InstallOnly (dry)'
if (-not $SiteServer) { Add-Result 'D1' 'SKIP' 'No -SiteServer given' }
else {
    Write-Host "  D1   ...   Update-ExpectedBuilds -NoWrite" -ForegroundColor Gray
    $U = Invoke-Child "& $(Get-Quoted $BuildsScript) -SiteServer $(Get-Quoted $SiteServer) -NoWrite" 'console_D1_builds.txt'
    $Ok    = @([regex]::Matches($U.Text, '(?m)^\s*(Windows Server \d{4}: KB\d+ - \d+ file\(s\) for -InstallOnly.*?)\s*$') | ForEach-Object { $_.Groups[1].Value })
    $NoF   = @([regex]::Matches($U.Text, '(?m)^\s*(Windows Server \d{4}: .*?(no update files found|left OUT|none DEPLOYED|no cumulative update).*?)\s*$') | ForEach-Object { $_.Groups[1].Value })
    $Fatal = [regex]::Match($U.Text, '(?m)^(ERROR: .+|No build confirmed.+)$').Value
    if ($Fatal) { Add-Result 'D1' 'FAIL' $Fatal }
    elseif ($NoF.Count) { Add-Result 'D1' 'WARN' "$($Ok.Count) version(s) with update files, $($NoF.Count) without" ($Ok + $NoF) }
    elseif ($Ok.Count) { Add-Result 'D1' 'PASS' "$($Ok.Count) version(s) with update files" $Ok }
    else { Add-Result 'D1' 'FAIL' "No version line in the output (exit $($U.Code)) - see LOCAL_ONLY_real_names\console_D1_builds.txt" }
}
Add-Result 'D2' 'SKIP' 'Writes expected_builds.csv - by hand (test-plan.txt D2)'
foreach ($C in $Csvs) {
    Write-Host "  ...  -InstallOnly dry run of $($C.Name)" -ForegroundColor Gray
    $D = Invoke-DryRun -Csv $C.Path -Tag "D3_$($C.Tag)" -Extra '-InstallOnly'
    if ($D.Code -eq 1 -and $D.Console -match 'Update-ExpectedBuilds') { Add-Result 'D3' 'SKIP' "$($C.Name): no expected builds file with update files yet (D1/D2 first)"; continue }
    if (-not $D.Log) { Add-Result 'D3' 'FAIL' "$($C.Name): the -InstallOnly dry run stopped (exit $($D.Code)) - see LOCAL_ONLY_real_names\console_D3_$($C.Tag).txt"; continue }
    $Would = @($D.Rows | Where-Object { $_.Action -eq 'DryRun (would install)' })
    $Lines = @($D.Rows | Group-Object -Property Action | Sort-Object -Property Count -Descending | ForEach-Object { "$($_.Count) x $($_.Name)$(if ($_.Count -le 3) { ' [' + (($_.Group | ForEach-Object { $_.Server }) -join ', ') + ']' })" })
    Add-Result 'D3' $(if ($D.Code -in 0, 3) { 'PASS' } else { 'FAIL' }) "$($C.Name): exit $($D.Code), $($Would.Count) server(s) would get the update" $Lines
}

# ------------------------------------------------------------------------------
# G. gMSA + task (read only)
# ------------------------------------------------------------------------------
Write-Part 'G. gMSA + SCHEDULED TASK (read only)'
try {
    $Kds = @(Get-KdsRootKey -ErrorAction Stop)
    $Ready = @($Kds | Where-Object { $_.EffectiveTime -lt (Get-Date).AddHours(-10) })
    if ($Ready.Count) { Add-Result 'G1' 'PASS' "$($Kds.Count) KDS root key(s), $($Ready.Count) usable" } else { Add-Result 'G1' 'WARN' "$($Kds.Count) KDS root key(s), none effective for 10 h yet" }
} catch { Add-Result 'G1' 'INFO' "KDS root key not readable from here ($($_.Exception.Message)) - test-plan.txt G1 by hand" }
$Tasks = @(Get-ScheduledTask -TaskName 'Staged-Reboot*' -ErrorAction SilentlyContinue)
if (-not $Tasks.Count) { Add-Result 'G3' 'INFO' 'No Staged-Reboot scheduled task yet (G2)' }
foreach ($Tk in $Tasks) {
    $Info = Get-ScheduledTaskInfo -InputObject $Tk -ErrorAction SilentlyContinue
    $Res  = if ($Info) { $Info.LastTaskResult } else { 'unknown' }
    $When = if ($Info -and $Info.LastRunTime -and $Info.LastRunTime.Year -gt 2000) { $Info.LastRunTime.ToString('yyyy-MM-dd HH:mm') } else { 'never ran' }
    $St   = if ($When -eq 'never ran') { 'INFO' } elseif ($Res -in 0, 3) { 'PASS' } else { 'FAIL' }
    Add-Result 'G3' $St "Task '$($Tk.TaskName)': last run $When, result $Res (0 = SUCCESS, 3 = ATTENTION)"
}

# ------------------------------------------------------------------------------
# By hand + summary
# ------------------------------------------------------------------------------
Write-Part 'BY HAND (reboot, install, write a file or need a password - see test-plan.txt)'
foreach ($M in @('B2  SQL account test with net use (password)', 'D4  first live install on ONE server', 'D5  reboot it with the normal run',
                 'E1  service names and URL by hand', 'E4  first live F5 wave', 'F1  two non-critical servers live', 'F3  SQL_AG wave live',
                 'F4  the full monthly run', 'G2  create the gMSA + task', 'G4  LIVE task')) {
    Write-Host "  $M" -ForegroundColor Gray
}

$Count = @{}; foreach ($S in 'PASS', 'WARN', 'FAIL', 'SKIP', 'INFO') { $Count[$S] = @($Results | Where-Object { $_.Status -eq $S }).Count }
$Exit = if ($Count.FAIL) { 1 } elseif ($Count.WARN) { 3 } else { 0 }
$Summary = "PASS $($Count.PASS), WARN $($Count.WARN), FAIL $($Count.FAIL), SKIP $($Count.SKIP), INFO $($Count.INFO) - exit $Exit"

$Lines = New-Object System.Collections.Generic.List[string]
$Lines.Add("TEST PLAN RUN $Stamp - Invoke-TestPlan $PlanVersion - $VText")
$Lines.Add("CSV(s): $(($Csvs | ForEach-Object { "$($_.Name) ($($_.Rows.Count) rows)" }) -join ', ')")
$Lines.Add("Options: SiteServer $([bool]$SiteServer), SkipUnitTests $([bool]$SkipUnitTests), NoMail $([bool]$NoMail), RelayTest $([bool]$RelayTest)")
$Lines.Add($Summary)
$Lines.Add('')
foreach ($R in $Results) {
    $Lines.Add(("{0,-4} {1,-5} {2}" -f $R.Id, $R.Status, $R.Text))
    foreach ($D in $R.Details) { $Lines.Add("           $D") }
}
[System.IO.File]::WriteAllText($ResultPath, (Protect-Text ($Lines -join "`r`n")) + "`r`n", [System.Text.Encoding]::ASCII)

Write-Host ""
Write-Host "RESULT: $Summary" -ForegroundColor $(if ($Exit -eq 0) { 'Green' } elseif ($Exit -eq 3) { 'Yellow' } else { 'Red' })
Write-Host "Send back (sanitized): $ResultPath" -ForegroundColor Green
Write-Host "Keep on this host (real names): $LocalDir" -ForegroundColor Gray
exit $Exit
