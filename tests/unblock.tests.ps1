# Dependency-free tests for unblock.ps1:  pwsh ./tests/unblock.tests.ps1
# Only logic; scheduled tasks, registry and the two block scripts are replaced by stubs.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../unblock.ps1"

$script:failed = 0
function Assert-Equal($Name, $Expected, $Actual) {
    $e = ($Expected | Out-String).Trim(); $a = ($Actual | Out-String).Trim()
    if ($e -ceq $a) { Write-Host "PASS  $Name" -ForegroundColor Green }
    else { Write-Host "FAIL  $Name`n  expected: $e`n  actual:   $a" -ForegroundColor Red; $script:failed++ }
}

# --- end time
$now = [DateTime]::new(2026, 12, 22, 10, 0, 30, 500, [DateTimeKind]::Local)
function End($m) { (Get-UnblockEnd $m $now).ToString('yyyy-MM-dd HH:mm:ss.fff') }
Assert-Equal 'end: 45 minutes, whole seconds' '2026-12-22 10:45:30.000' (End '45')
Assert-Equal 'end: default is midnight'       '2026-12-23 00:00:00.000' (End '')
Assert-Equal 'end: may cross midnight'        '2026-12-23 01:00:30.000' (End '900')
foreach ($bad in '0', '-5', '1.5', '1,5', 'abc', '45m', '99999999999') {
    $r = 'accepted'; try { [void](Get-UnblockEnd $bad $now) } catch { $r = 'rejected' }
    Assert-Equal "end: '$bad' rejected" 'rejected' $r
}

# --- task command
$cmd = Get-ReblockArguments 'C:\Program Files\GameBlock\unblock.ps1' ([DateTime]::new(2026, 12, 22, 8, 45, 0, [DateTimeKind]::Utc))
Assert-Equal 'task: quoted local file' $true ($cmd.Contains('-File "C:\Program Files\GameBlock\unblock.ps1"'))
Assert-Equal 'task: end time in UTC'   $true ($cmd.EndsWith('-ReblockAt 2026-12-22T08:45:00.0000000Z'))

# --- flow
$log = [System.Collections.Generic.List[string]]::new()
$fake = @{ Sites = $true; Apps = $true; Fail = '' }
$pausedSites = $false; $pausedApps = $false
function Step($n) { $log.Add($n); if ($fake.Fail -eq $n) { throw "$n failed" } }
function Save-LocalScripts { Step 'download' }
function Register-ReblockTask { param($End) Step 'task' }
function Unregister-ReblockTask { $log.Add('untask') }
function Suspend-Sites { param($End) Step 'sites'; $script:pausedSites = $fake.Sites }
function Suspend-Apps { Step 'apps'; $script:pausedApps = $fake.Apps }
function Resume-Sites { Step 'resites'; $script:pausedSites = $false }
function Resume-Apps { Step 'reapps'; $script:pausedApps = $false }
function Test-SitesPaused { $script:pausedSites }
function Test-AppsPaused { $script:pausedApps }
function Run([scriptblock] $Body) {
    $log.Clear(); $r = ''; try { & $Body 6>$null 3>$null } catch { $r = ' !' }
    return ($log -join ',') + $r
}
$end = (Get-Date).AddHours(1)
Assert-Equal 'unblock: task exists before anything opens' 'download,task,sites,apps' (Run { Start-Unblock $end })
Assert-Equal 'reblock: programs and sites, then task removed' 'reapps,resites,untask' (Run { Invoke-Reblock })
$fake.Sites = $false; $fake.Apps = $false
Assert-Equal 'unblock: nothing blocked -> no task left' 'download,task,sites,apps,untask' (Run { Start-Unblock $end })
$fake.Sites = $true; $fake.Apps = $true
$fake.Fail = 'download'; Assert-Equal 'unblock: download failed -> nothing changed' 'download !' (Run { Start-Unblock $end })
$fake.Fail = 'task';     Assert-Equal 'unblock: no task -> nothing opened' 'download,task !' (Run { Start-Unblock $end })
$fake.Fail = 'sites';    Assert-Equal 'unblock: sites failed -> programs still, error shown' 'download,task,sites,apps !' (Run { Start-Unblock $end })
$fake.Fail = 'reapps';   Assert-Equal 'reblock: programs failed -> sites blocked, task stays' 'reapps,resites !' (Run { Invoke-Reblock })
$fake.Fail = 'resites';  Assert-Equal 'reblock: sites failed -> task stays' 'reapps,resites !' (Run { Invoke-Reblock })

if ($script:failed) { Write-Host "$script:failed test(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All tests passed' -ForegroundColor Green
