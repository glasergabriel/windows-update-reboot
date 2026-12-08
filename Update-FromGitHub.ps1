#Requires -Version 5.1
# Update-FromGitHub.ps1 - version 1.0.1
<#
.SYNOPSIS
    Downloads every file of the Staged-Reboot repository from GitHub into
    this folder (default C:\Scripts\stage-reboot), keeping your own files.

.DESCRIPTION
    1. Downloads the repository as one zip (HTTPS, TLS 1.2, system proxy).
    2. Unpacks it into a temporary folder and removes the "downloaded from
       the internet" mark (Unblock-File), so the scripts run.
    3. Copies the files here:
         * scripts, tests and text files: replaced. The old copy of every
           file that changes goes to _backup\<time>\ first.
         * example files (*.example.csv, *.example.psd1): copied only when
           missing - your edited copy is never overwritten.
         * never touched (not in the repository): your waves CSVs,
           expected_builds.csv, Staged-Reboot.settings.psd1, *.cred, the run
           folders and logs.
    4. Shows the versions before and after, and which files changed.
    Nothing is deleted. Run Invoke-TestPlan.ps1 afterwards (test-plan.txt A).

.PARAMETER TargetDir
    Where the files go. Default: the folder of this script.

.PARAMETER Branch
    Branch, tag or commit to download. Default: main.

.PARAMETER Repository
    owner/name on GitHub. Default: glasergabriel/windows-update-reboot.

.EXAMPLE
    C:\Scripts\stage-reboot\Update-FromGitHub.ps1 -WhatIf
    C:\Scripts\stage-reboot\Update-FromGitHub.ps1

.NOTES
    First time on a host (the script is not there yet), in PowerShell 5.1:
      [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
      New-Item -ItemType Directory C:\Scripts\stage-reboot -Force | Out-Null
      Invoke-WebRequest https://raw.githubusercontent.com/glasergabriel/windows-update-reboot/main/Update-FromGitHub.ps1 -OutFile C:\Scripts\stage-reboot\Update-FromGitHub.ps1 -UseBasicParsing
      Unblock-File C:\Scripts\stage-reboot\Update-FromGitHub.ps1
      C:\Scripts\stage-reboot\Update-FromGitHub.ps1
    Exit code: 0 = done (or nothing to change), 1 = download or copy failed.
    Windows PowerShell 5.1. Keep this file pure ASCII.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$TargetDir = $PSScriptRoot,
    [string]$Branch = 'main',
    [string]$Repository = 'glasergabriel/windows-update-reboot'
)

$ErrorActionPreference = 'Stop'
# -WhatIf: handled here (preview list), not passed down - else Get-FileHash and
# the temporary download folder would be 'what-if' too
$Preview = [bool]$WhatIfPreference
$WhatIfPreference = $false
$ProgressPreference    = 'SilentlyContinue'   # Invoke-WebRequest is very slow with the progress bar in 5.1
$Stamp = Get-Date -Format 'yyyy-MM-dd_HHmmss'
$Url   = "https://github.com/$Repository/archive/$Branch.zip"
$Temp  = Join-Path ([System.IO.Path]::GetTempPath()) "staged-reboot-update-$Stamp"

function Get-Versions {
    param([string]$Dir)
    $V = [ordered]@{}
    foreach ($F in Get-ChildItem -LiteralPath $Dir -Filter '*.ps1' -File -ErrorAction SilentlyContinue) {
        $Head = Get-Content -LiteralPath $F.FullName -TotalCount 3 -ErrorAction SilentlyContinue
        $M = [regex]::Match(($Head -join "`n"), '- version (\S+)')
        if ($M.Success) { $V[$F.Name] = $M.Groups[1].Value }
    }
    return $V
}

try {
    if (-not (Test-Path -LiteralPath $TargetDir)) {
        if (-not $Preview) { $null = New-Item -ItemType Directory -Path $TargetDir -Force }
    }
    $Before = if (Test-Path -LiteralPath $TargetDir) { Get-Versions $TargetDir } else { @{} }

    # 1. Download (TLS 1.2 is not on by default in Windows PowerShell 5.1)
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    # The temporary download folder is made even with -WhatIf (only the target is protected)
    $null = New-Item -ItemType Directory -Path $Temp -Force
    $Zip = Join-Path $Temp 'repo.zip'
    $Web = @{ UseBasicParsing = $true }
    $Proxy = [System.Net.WebRequest]::GetSystemWebProxy()
    $ProxyUri = $Proxy.GetProxy([Uri]$Url)
    if ($ProxyUri -and $ProxyUri.AbsoluteUri -ne ([Uri]$Url).AbsoluteUri) { $Web.Proxy = $ProxyUri; $Web.ProxyUseDefaultCredentials = $true }
    # The zip of a branch name is cached by GitHub for some minutes after a
    # push: ask for the newest commit first and download exactly that one.
    try {
        $Commit = Invoke-RestMethod @Web -Uri "https://api.github.com/repos/$Repository/commits/$Branch" -Headers @{ 'User-Agent' = 'Update-FromGitHub' }
        $Url = "https://github.com/$Repository/archive/$($Commit.sha).zip"
        Write-Host "Newest commit on ${Branch}: $($Commit.sha.Substring(0, 7)) ($($Commit.commit.committer.date)) - $(($Commit.commit.message -split "`n")[0])"
    } catch {
        Write-Host "Could not read the newest commit ($($_.Exception.Message)) - downloading '$Branch' as it is (may be a few minutes old)." -ForegroundColor Yellow
    }
    Write-Host "Downloading $Url ..."
    try { Invoke-WebRequest @Web -Uri $Url -OutFile $Zip }
    catch { throw "Download failed: $($_.Exception.Message). Can this host open https://github.com in a browser? A proxy that needs a login is used with your Windows account." }
    Write-Host ("  {0:N0} KB" -f ((Get-Item -LiteralPath $Zip).Length / 1KB))

    # 2. Unpack, remove the internet mark
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $Unpacked = Join-Path $Temp 'x'
    [System.IO.Compression.ZipFile]::ExtractToDirectory($Zip, $Unpacked)
    $Root = @(Get-ChildItem -LiteralPath $Unpacked -Directory)[0].FullName   # GitHub puts everything in "<repo>-<branch>\"
    Get-ChildItem -LiteralPath $Root -Recurse -File | Unblock-File

    # 3. Copy
    $Backup  = Join-Path $TargetDir "_backup\$Stamp"
    $Changed = New-Object System.Collections.Generic.List[string]
    $Added   = New-Object System.Collections.Generic.List[string]
    $Kept    = New-Object System.Collections.Generic.List[string]
    foreach ($F in Get-ChildItem -LiteralPath $Root -Recurse -File) {
        $Rel = $F.FullName.Substring($Root.Length).TrimStart('\')
        if ($Rel -like '.git*') { continue }                          # .gitignore, .gitattributes
        $Dest = Join-Path $TargetDir $Rel
        $Exists = Test-Path -LiteralPath $Dest
        if ($Exists -and $Rel -like '*.example.*') { $Kept.Add($Rel); continue }   # your edited example file stays
        if ($Exists -and (Get-FileHash -LiteralPath $Dest).Hash -eq (Get-FileHash -LiteralPath $F.FullName).Hash) { continue }
        if ($Preview) { if ($Exists) { $Changed.Add($Rel) } else { $Added.Add($Rel) }; continue }
        $DestDir = Split-Path -Path $Dest -Parent
        if (-not (Test-Path -LiteralPath $DestDir)) { $null = New-Item -ItemType Directory -Path $DestDir -Force }
        if ($Exists) {
            $B = Join-Path $Backup $Rel
            $null = New-Item -ItemType Directory -Path (Split-Path -Path $B -Parent) -Force
            Copy-Item -LiteralPath $Dest -Destination $B -Force
            $Changed.Add($Rel)
        } else { $Added.Add($Rel) }
        Copy-Item -LiteralPath $F.FullName -Destination $Dest -Force
    }

    # 4. Report
    $After = if ($Preview) { Get-Versions $Root } else { Get-Versions $TargetDir }
    Write-Host ""
    Write-Host "Versions$(if ($Preview) { ' (after the update)' }):"
    foreach ($K in $After.Keys) {
        $Old = $Before[$K]
        $Note = if (-not $Old) { '(new)' } elseif ($Old -ne $After[$K]) { "(was $Old)" } else { '(same)' }
        Write-Host ("  {0,-30} {1,-8} {2}" -f $K, $After[$K], $Note) -ForegroundColor $(if ($Note -eq '(same)') { 'Gray' } else { 'Green' })
    }
    Write-Host ""
    if ($Preview) { Write-Host "-WhatIf: nothing was changed. It would:" -ForegroundColor Yellow }
    Write-Host "Replaced: $($Changed.Count)$(if ($Changed.Count) { ' - ' + ($Changed -join ', ') })"
    Write-Host "Added:    $($Added.Count)$(if ($Added.Count) { ' - ' + ($Added -join ', ') })"
    if ($Changed.Count -and -not $Preview) { Write-Host "Old copies: $Backup" -ForegroundColor Gray }
    if ($Kept.Count) { Write-Host "Kept your: $($Kept -join ', ') (new example in the repository not copied)" -ForegroundColor Gray }
    if (-not $Preview -and -not (Test-Path -LiteralPath (Join-Path $TargetDir 'Staged-Reboot.settings.psd1'))) {
        Write-Host "No Staged-Reboot.settings.psd1 yet: copy Staged-Reboot.settings.example.psd1 to it and fill it in (test-plan.txt A2)." -ForegroundColor Yellow
    }
    Write-Host "Next: $(Join-Path $TargetDir 'Invoke-TestPlan.ps1')" -ForegroundColor Green
    $Code = 0
} catch {
    Write-Host "FAILED: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Nothing more was changed. Files already copied are listed in the backup folder (if any)." -ForegroundColor Red
    $Code = 1
} finally {
    if (Test-Path -LiteralPath $Temp) { Remove-Item -LiteralPath $Temp -Recurse -Force -ErrorAction SilentlyContinue }
}
exit $Code
