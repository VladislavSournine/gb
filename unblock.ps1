<#
.SYNOPSIS
    Opens blocked sites and programs for a while:  gb unblock 45 | gb unblock | gb unblock -Cancel
.DESCRIPTION
    Sites: the adapters get their previous DNS back. Programs: the AppLocker policy is saved and emptied.
    The SYSTEM task "GameBlockReblock" blocks everything again at the end time (or at the next start of Windows
    after it). It runs local copies of the scripts, so it needs no internet, and it is registered before anything
    is opened. A game that is already running when the pause ends keeps running until it is closed.

.PARAMETER Minutes
    How long, a whole number of minutes. Default: until midnight. Running it again replaces the end time.

.PARAMETER Cancel
    Block again now.

.PARAMETER ReblockAt
    Used by the scheduled task itself: block again if this time (ISO 8601, UTC) has come.

.PARAMETER RepoBase
    Where the scripts are downloaded from; another branch for a pilot on one PC.
#>
[CmdletBinding()]
param(
    [string] $Minutes = '',
    [switch] $Cancel,
    [string] $ReblockAt = '',
    [string] $RepoBase = 'https://raw.githubusercontent.com/VladislavSournine/gb/main'
)

$LocalDir    = "$env:ProgramFiles\GameBlock"   # only administrators can write here
$ReblockTask = 'GameBlockReblock'
$SitesKey    = 'HKLM:\SOFTWARE\GameBlock'      # $StateKey in block-games.ps1
$AppsKey     = 'HKLM:\SOFTWARE\GameBlockApps'  # $PauseKey in block-apps.ps1

function Get-UnblockEnd {
    <# Local end time without fractions of a second; empty $Minutes = the coming midnight. #>
    param([string] $Minutes, [DateTime] $Now)
    if ($Minutes -eq '') { return $Now.Date.AddDays(1) }
    if ($Minutes -notmatch '^\d{1,6}\z' -or [int]$Minutes -lt 1) { throw "'$Minutes' is not a whole number of minutes (1 or more). Nothing changed." }
    $end = $Now.ToUniversalTime().AddMinutes([int]$Minutes).ToLocalTime()   # through UTC: right across a clock change
    return $end.AddTicks(-($end.Ticks % [TimeSpan]::TicksPerSecond))
}

function Get-ReblockArguments {
    param([string] $Path, [DateTime] $End)
    return "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Path`" -ReblockAt $($End.ToUniversalTime().ToString('o'))"
}

function Save-LocalScripts {
    <# All downloads first, then the writes: a failed download changes nothing. #>
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'
    $needs = [ordered]@{ 'unblock.ps1' = 'function Invoke-Reblock'; 'block-games.ps1' = 'function Suspend-GameBlock'; 'block-apps.ps1' = 'function Suspend-AppBlock' }
    $texts = @{}
    foreach ($name in $needs.Keys) {
        $texts[$name] = [string](Invoke-RestMethod -UseBasicParsing -TimeoutSec 60 -Uri "$RepoBase/$name" -ErrorAction Stop)
        if (-not $texts[$name].Contains($needs[$name])) { throw "$RepoBase/$name looks broken, nothing changed." }
    }
    New-Item -ItemType Directory -Path $LocalDir -Force | Out-Null
    foreach ($name in $needs.Keys) { [IO.File]::WriteAllText("$LocalDir\$name", $texts[$name], [Text.UTF8Encoding]::new($true)) }   # BOM: 5.1 reads non-ASCII right
}

function Register-ReblockTask {
    param([DateTime] $End)
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument (Get-ReblockArguments "$LocalDir\unblock.ps1" $End)
    $boot = New-ScheduledTaskTrigger -AtStartup
    # repeats until it succeeds and removes itself
    $once = New-ScheduledTaskTrigger -Once -At $End -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $ReblockTask -Action $action -Trigger @($boot, $once) -Settings $settings `
        -Principal $principal -Description 'Ends gb unblock: blocks sites and programs again' -Force -ErrorAction Stop | Out-Null
}

function Unregister-ReblockTask {
    if (Get-ScheduledTask -TaskName $ReblockTask -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $ReblockTask -Confirm:$false }
}

function Test-SitesPaused {
    if (-not (Test-Path $SitesKey)) { return $false }
    return [bool](Get-ItemProperty -Path $SitesKey -ErrorAction Stop).UnblockUntil
}
function Test-AppsPaused { return (Test-Path $AppsKey) }

function Suspend-Sites { param([DateTime] $End) & "$LocalDir\block-games.ps1" -PauseUntil $End.ToUniversalTime().ToString('o') }
function Suspend-Apps { & "$LocalDir\block-apps.ps1" -Pause }
function Resume-Apps { & "$LocalDir\block-apps.ps1" -Resume }
function Resume-Sites {
    <# Ends the pause; the watchdog pass switches the DNS back now, or the watchdog task does within 5 minutes. #>
    if (-not (Test-SitesPaused)) { return }
    Set-ItemProperty -Path $SitesKey -Name UnblockUntil -Value '' -ErrorAction Stop
    & "$LocalDir\block-games.ps1" -Watchdog
    if ((Get-ItemProperty -Path $SitesKey).Emergency -eq '1') { Write-Warning 'Sites are not blocked yet (AdGuard or the network is not ready); the watchdog retries every 5 minutes.' }
}

function Start-Unblock {
    param([DateTime] $End)
    Save-LocalScripts
    Register-ReblockTask $End   # before anything is opened: without it nothing would block again
    $errors = @()
    try { Suspend-Sites $End } catch { $errors += "sites: $($_.Exception.Message)" }
    try { Suspend-Apps } catch { $errors += "programs: $($_.Exception.Message)" }

    if ((Test-SitesPaused) -or (Test-AppsPaused)) {
        Write-Host "Unblocked until $($End.ToString('dd.MM HH:mm')). Block again earlier: gb unblock -Cancel" -ForegroundColor Green
    } else {
        Unregister-ReblockTask
        if (-not $errors) { Write-Host 'Nothing is blocked on this PC.' }
    }
    if ($errors) { throw "Not unblocked - $($errors -join '; ')" }
}

function Invoke-Reblock {
    <# The task is removed only when both parts succeeded; otherwise it runs again in 5 minutes. #>
    $errors = @()
    try { Resume-Apps } catch { $errors += "programs: $($_.Exception.Message)" }
    try { Resume-Sites } catch { $errors += "sites: $($_.Exception.Message)" }
    if ($errors) { throw "Not blocked again - $($errors -join '; ')" }
    Unregister-ReblockTask
}

# Run unless dot-sourced (tests dot-source the file to load the functions only).
if ($MyInvocation.InvocationName -ne '.') {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw 'Run PowerShell as Administrator.' }

    if ($ReblockAt) {
        $at = [DateTime]::Parse($ReblockAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        if ([DateTime]::UtcNow -ge $at.ToUniversalTime()) { Invoke-Reblock }
    } elseif ($Cancel) {
        if (-not (Test-SitesPaused) -and -not (Test-AppsPaused)) { Unregister-ReblockTask; Write-Host 'Nothing is unblocked on this PC.' }
        else { Invoke-Reblock; Write-Host 'The pause is over, the block is back.' -ForegroundColor Green }
    } else {
        Start-Unblock (Get-UnblockEnd $Minutes (Get-Date))
    }
}
