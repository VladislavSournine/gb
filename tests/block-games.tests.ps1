# Dependency-free tests: pwsh ./tests/block-games.tests.ps1   (exit code 0 = all passed)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../block-games.ps1"   # dot-source: loads functions, does not run

$script:failed = 0
function Assert-Equal($Name, $Expected, $Actual) {
    $e = ($Expected | Out-String).Trim(); $a = ($Actual | Out-String).Trim()
    if ($e -ceq $a) { Write-Host "PASS  $Name" -ForegroundColor Green }
    else { Write-Host "FAIL  $Name`n  expected: $e`n  actual:   $a" -ForegroundColor Red; $script:failed++ }
}

# --- ConvertTo-CleanDomain ---
Assert-Equal 'plain domain'        'friv.com'          (ConvertTo-CleanDomain 'friv.com')
Assert-Equal 'trims + lowercases'  'friv.com'          (ConvertTo-CleanDomain '  FRIV.com  ')
Assert-Equal 'strips url parts'    'games.example.org' (ConvertTo-CleanDomain 'https://games.example.org:8080/play?x=1')
Assert-Equal 'strips hosts prefix' 'friv.com'          (ConvertTo-CleanDomain '0.0.0.0 friv.com')
Assert-Equal 'strips comment'      'friv.com'          (ConvertTo-CleanDomain 'friv.com  # flash games')
Assert-Equal 'trailing dot'        'friv.com'          (ConvertTo-CleanDomain 'friv.com.')
Assert-Equal 'comment line'        $null               (ConvertTo-CleanDomain '# header')
Assert-Equal 'empty line'          $null               (ConvertTo-CleanDomain '')
Assert-Equal 'raw IP skipped'      $null               (ConvertTo-CleanDomain '192.168.1.10')
Assert-Equal 'garbage skipped'     $null               (ConvertTo-CleanDomain 'not a domain')
Assert-Equal 'no tld skipped'      $null               (ConvertTo-CleanDomain 'localhost')

# --- Remove-BlockSection (hosts text built by hand: markers around one entry) ---
$original = @('# Copyright (c) Microsoft', '127.0.0.1 localhost', '10.0.0.5 nas.local')
$withBlock = $original + @($MarkerBegin, '0.0.0.0 a.com', $MarkerEnd)
Assert-Equal 'remove restores original' $original (Remove-BlockSection $withBlock)
Assert-Equal 'remove on clean hosts'    $original (Remove-BlockSection $original)

# --- scheduled task command ---
$taskCmd = Get-TaskCommand 'https://example.org/s.ps1' 'C:\Program Files\AdGuardHome\gb-watchdog.ps1'
Assert-Equal 'task cmd passes -FromTask (both paths)' $true (([regex]::Matches($taskCmd, '-FromTask')).Count -ge 2)
Assert-Equal 'task cmd falls back to local copy' $true ($taskCmd.Contains("'C:\Program Files\AdGuardHome\gb-watchdog.ps1'"))
Assert-Equal 'task cmd has no double quotes'  $false ($taskCmd.Contains('"'))
Assert-Equal 'task cmd parses'                $true ([bool][scriptblock]::Create($taskCmd))
Assert-Equal 'task cmd enables TLS 1.2 first'  $true ($taskCmd.StartsWith('[Net.ServicePointManager]::SecurityProtocol = ''Tls12''; '))

# --- custom-block.txt in repo ---
$customRules = ConvertTo-AdGuardRules -Lines (Get-Content "$PSScriptRoot/../custom-block.txt") -Allow @() -Zones @()
Assert-Equal 'custom: commented ignored'   $false ($customRules -contains '||discord.com^')
Assert-Equal 'custom: all lines valid'     0 (@(Get-Content "$PSScriptRoot/../custom-block.txt" |
    Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('#') -and -not (ConvertTo-CleanDomain $_) -and
        -not ((ConvertTo-AdGuardRules -Lines @($_) -Allow @() -Zones @()) -contains $_.Trim().ToLowerInvariant()) }).Count)

# --- allow list: the domain and all its subdomains stay open, look-alikes are still blocked
Assert-Equal 'allow: domain + subdomains skipped' @('||notyoutube.com^','@@||youtube.com^','||gb-health.invalid^') `
    (ConvertTo-AdGuardRules -Lines @('youtube.com','m.youtube.com','notyoutube.com') -Allow @('youtube.com') -Zones @())

# --- zones (block-tld.txt): cleaned, sorted, protected zones never blocked
Assert-Equal 'zones: cleaned + sorted + dedup' @('.ru', '.to', '.tv') `
    (ConvertTo-TldNamespaces @('tv', '.TO', ' ru # comment', 'tv', '# c', ''))
Assert-Equal 'zones: punycode kept'      @('.xn--p1ai') (ConvertTo-TldNamespaces @('xn--p1ai'))
Assert-Equal 'zones: junk skipped'       0 (ConvertTo-TldNamespaces @('a', 'friv.com', 'not a zone', '*.tv')).Length
Assert-Equal 'zones: protected skipped'  @('.tv') (ConvertTo-TldNamespaces @('com', 'UA', '.net', 'org', 'tv') 3>$null)
Assert-Equal 'zones: repo lines valid'   0 (@(Get-Content "$PSScriptRoot/../block-tld.txt" |
    Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('#') -and (ConvertTo-TldNamespaces @($_)).Length -ne 1 }).Count)

# --- ConvertTo-AdGuardRules ---
Assert-Equal 'rules: contract example' @('||friv.com^','||ru^','@@||youtube.com^','||gb-health.invalid^') `
  (ConvertTo-AdGuardRules -Lines @('friv.com','FRIV.com','m.youtube.com') -Allow @('youtube.com') -Zones @('.ru'))
Assert-Equal 'rules: urls cleaned, no www added' @('||friv.com^','||gb-health.invalid^') (ConvertTo-AdGuardRules -Lines @('https://FRIV.com/x','# c','1.2.3.4') -Allow @() -Zones @())
Assert-Equal 'rules: /regex/ kept after blocks' @('||friv.com^','/geometry-?dash/','||ru^','||gb-health.invalid^') `
  (ConvertTo-AdGuardRules -Lines @('friv.com',' /Geometry-?dash/ ','/geometry-?dash/','/(/','//') -Allow @() -Zones @('.ru') 3>$null)
Assert-Equal 'rules: same input same text' (ConvertTo-AdGuardRules -Lines @('b.com','a.com') -Allow @() -Zones @()) (ConvertTo-AdGuardRules -Lines @('a.com','b.com') -Allow @() -Zones @())
Assert-Equal 'rules: custom-block all valid' $true ((ConvertTo-AdGuardRules -Lines (Get-Content "$PSScriptRoot/../custom-block.txt") -Allow @() -Zones @()) -contains '||tiktok.com^')
$tmp = Join-Path ([IO.Path]::GetTempPath()) "gb-test-$PID"; New-Item -ItemType Directory $tmp -Force | Out-Null
try {
    # --- Test-FileSha256 ---
    [IO.File]::WriteAllText("$tmp/abc.bin", 'abc')
    $abcSha = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
    Assert-Equal 'sha256: matches'                 $true  (Test-FileSha256 -Path "$tmp/abc.bin" -Expected $abcSha)
    Assert-Equal 'sha256: upper-case expected'     $true  (Test-FileSha256 -Path "$tmp/abc.bin" -Expected $abcSha.ToUpper())
    Assert-Equal 'sha256: wrong value'             $false (Test-FileSha256 -Path "$tmp/abc.bin" -Expected ('0' * 64))
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# --- Get-WatchdogAction ---
Assert-Equal 'watchdog: healthy -> None'            'None'            (Get-WatchdogAction -Health $true -ViaAdGuard $true -Direct $true -UpstreamFails 0 -Emergency $false)
Assert-Equal 'watchdog: healthy, direct down -> None' 'None'          (Get-WatchdogAction -Health $true -ViaAdGuard $true -Direct $false -UpstreamFails 0 -Emergency $false)
Assert-Equal 'watchdog: healthy + emergency -> Restore' 'Restore'     (Get-WatchdogAction -Health $true -ViaAdGuard $true -Direct $true -UpstreamFails 0 -Emergency $true)
Assert-Equal 'watchdog: upstream fails 0 -> RefreshUpstream' 'RefreshUpstream' (Get-WatchdogAction -Health $true -ViaAdGuard $false -Direct $true -UpstreamFails 0 -Emergency $false)
Assert-Equal 'watchdog: upstream fails 1 -> RefreshUpstream' 'RefreshUpstream' (Get-WatchdogAction -Health $true -ViaAdGuard $false -Direct $true -UpstreamFails 1 -Emergency $false)
Assert-Equal 'watchdog: upstream fails 2 -> Emergency'       'Emergency'       (Get-WatchdogAction -Health $true -ViaAdGuard $false -Direct $true -UpstreamFails 2 -Emergency $false)
Assert-Equal 'watchdog: upstream fails 5 -> Emergency'       'Emergency'       (Get-WatchdogAction -Health $true -ViaAdGuard $false -Direct $true -UpstreamFails 5 -Emergency $false)
Assert-Equal 'watchdog: health down -> Restart'              'Restart'         (Get-WatchdogAction -Health $false -ViaAdGuard $false -Direct $true -UpstreamFails 0 -Emergency $false)
Assert-Equal 'watchdog: health down, direct down -> Restart' 'Restart'         (Get-WatchdogAction -Health $false -ViaAdGuard $false -Direct $false -UpstreamFails 0 -Emergency $false)
Assert-Equal 'watchdog: network down -> None' 'None' (Get-WatchdogAction -Health $true -ViaAdGuard $false -Direct $false -UpstreamFails 5 -Emergency $false)
Assert-Equal 'watchdog: network down in emergency -> None' 'None' (Get-WatchdogAction -Health $true -ViaAdGuard $false -Direct $false -UpstreamFails 0 -Emergency $true)

# --- ConvertFrom-DhcpNameServer ---
Assert-Equal 'dhcp: contract example'   @('10.0.0.1', '10.0.0.2') (ConvertFrom-DhcpNameServer -Values @('10.0.0.1 10.0.0.2', '10.0.0.1'))
Assert-Equal 'dhcp: loopback/junk dropped' @('10.0.0.1') (ConvertFrom-DhcpNameServer -Values @('::1', '127.0.0.1', 'junk', '10.0.0.1'))
Assert-Equal 'dhcp: comma separated'    @('8.8.8.8', '1.1.1.1') (ConvertFrom-DhcpNameServer -Values @('8.8.8.8,1.1.1.1'))
Assert-Equal 'dhcp: null -> empty'      0 (ConvertFrom-DhcpNameServer -Values $null).Count

# --- Test-KillablePortOwner ---
$user = 'S-1-5-21-1-2-3-1001'
Assert-Equal 'port owner: service pid not killable'  $false (Test-KillablePortOwner -ProcessId 500 -ServicePid 500 -OwnerSid $user)
Assert-Equal 'port owner: SYSTEM not killable'       $false (Test-KillablePortOwner -ProcessId 600 -ServicePid 500 -OwnerSid 'S-1-5-18')
Assert-Equal 'port owner: LocalService not killable' $false (Test-KillablePortOwner -ProcessId 600 -ServicePid 500 -OwnerSid 'S-1-5-19')
Assert-Equal 'port owner: NetworkService not killable' $false (Test-KillablePortOwner -ProcessId 600 -ServicePid 500 -OwnerSid 'S-1-5-20')
Assert-Equal 'port owner: unknown owner not killable' $false (Test-KillablePortOwner -ProcessId 600 -ServicePid 500 -OwnerSid '')
Assert-Equal 'port owner: user process killable'     $true  (Test-KillablePortOwner -ProcessId 600 -ServicePid 500 -OwnerSid $user)
Assert-Equal 'port owner: user process while service down' $true (Test-KillablePortOwner -ProcessId 600 -ServicePid 0 -OwnerSid $user)
Assert-Equal 'port owner: renamed student exe still killable' $true (Test-KillablePortOwner -ProcessId 700 -ServicePid 500 -OwnerSid $user)

# --- ConvertTo-SavedDns / ConvertFrom-SavedDns ---
Assert-Equal 'saved dns round-trip: empty -> dhcp'   'dhcp' (ConvertTo-SavedDns -Servers @())
Assert-Equal 'saved dns round-trip: dhcp -> empty'   0 (ConvertFrom-SavedDns -Value 'dhcp').Count
Assert-Equal 'saved dns round-trip: servers -> text' '1.1.1.1,8.8.8.8' (ConvertTo-SavedDns -Servers @('1.1.1.1', '8.8.8.8'))
Assert-Equal 'saved dns round-trip: text -> servers' @('1.1.1.1', '8.8.8.8') (ConvertFrom-SavedDns -Value '1.1.1.1,8.8.8.8')
Assert-Equal 'saved dns round-trip: servers both ways' @('1.1.1.1', '8.8.8.8') (ConvertFrom-SavedDns -Value (ConvertTo-SavedDns -Servers @('1.1.1.1', '8.8.8.8')))

# --- New-AdGuardYaml / AdGuard constants ---
$rp = 'C:\Program Files\AdGuardHome\gb-rules.txt'
$yaml = New-AdGuardYaml -Upstream @('10.0.0.1', '10.0.0.2') -User 'gb' -PasswordHash '$2y$10$abc' -RulesPath $rp
$qrp = [regex]::Escape("'$rp'")
Assert-Equal 'agh yaml: schema_version 35'       $true ($yaml -match '(?m)^schema_version: 35\s*$')
Assert-Equal 'agh yaml: dns port 53'             $true ($yaml -match '(?m)^\s*port: 53\s*$')
Assert-Equal 'agh yaml: http address'            $true ($yaml -match "(?m)^\s*address: '?127\.0\.0\.1:3000'?\s*$")
Assert-Equal 'agh yaml: protection_enabled'      $true ($yaml -match '(?m)^\s*protection_enabled: true\s*$')
Assert-Equal 'agh yaml: filtering_enabled'       $true ($yaml -match '(?m)^\s*filtering_enabled: true\s*$')
Assert-Equal 'agh yaml: filters_update_interval 1' $true ($yaml -match '(?m)^\s*filters_update_interval: 1\s*$')
Assert-Equal 'agh yaml: bind_hosts has 127.0.0.1' $true ($yaml -match '(?ms)bind_hosts:.*?^\s*-\s*''?127\.0\.0\.1''?\s*$')
Assert-Equal 'agh yaml: bind_hosts has ::1'      $true ($yaml -match '(?ms)bind_hosts:.*?^\s*-\s*''?::1''?\s*$')
Assert-Equal 'agh yaml: upstream 10.0.0.1'       $true ($yaml -match '(?m)^\s*-\s*''?10\.0\.0\.1''?\s*$')
Assert-Equal 'agh yaml: upstream 10.0.0.2'       $true ($yaml -match '(?m)^\s*-\s*''?10\.0\.0\.2''?\s*$')
Assert-Equal 'agh yaml: filter url is quoted rules path' $true ($yaml -match "(?m)^\s*url:\s*$qrp\s*$")
Assert-Equal 'agh yaml: safe_fs_patterns has quoted rules path' $true ($yaml -match "(?ms)safe_fs_patterns:.*?^\s*-\s*$qrp\s*$")
Assert-Equal 'agh yaml: user name'               $true ($yaml -match '(?m)^\s*-\s*name:\s*''?gb''?\s*$')
Assert-Equal 'agh yaml: password hash'           $true ($yaml.Contains('$2y$10$abc'))
$yaml2 = New-AdGuardYaml -Upstream @('10.0.0.1', '10.0.0.2') -User 'gb' -PasswordHash '$2y$10$abc' -RulesPath $rp
Assert-Equal 'agh yaml: deterministic'           $yaml $yaml2
$yaml5354 = New-AdGuardYaml -Upstream @('10.0.0.1') -User 'gb' -PasswordHash '$2y$10$abc' -RulesPath $rp -DnsPort 5354
Assert-Equal 'agh yaml: custom DnsPort'          $true ($yaml5354 -match '(?m)^\s*port: 5354\s*$')
Assert-Equal 'agh const: version'                'v1.0.0' $AdGuardVersion
Assert-Equal 'agh const: sha256'                 '538f3863db11a054087e8b31eb7417a2c4b09a4cb689e29d59a49105dad45521' $AdGuardSha256
Assert-Equal 'agh const: password hash is bcrypt cost 10' $true ($AdGuardPasswordHash -match '^\$2[aby]\$10\$.{53}$')


# --- Test-NeedsAdGuardInstall ---
Assert-Equal 'install: pinned already installed -> no download' $false (Test-NeedsAdGuardInstall -InstalledVersion 'v1.0.0' -WantedVersion 'v1.0.0')
Assert-Equal 'install: different version -> download'           $true  (Test-NeedsAdGuardInstall -InstalledVersion 'v0.9.0' -WantedVersion 'v1.0.0')
Assert-Equal 'install: null installed -> download'              $true  (Test-NeedsAdGuardInstall -InstalledVersion $null -WantedVersion 'v1.0.0')
Assert-Equal 'install: empty installed -> download'             $true  (Test-NeedsAdGuardInstall -InstalledVersion '' -WantedVersion 'v1.0.0')

# --- Test-AdGuardVersionFormat ---
Assert-Equal 'version: v1.0.0'         $true  (Test-AdGuardVersionFormat 'v1.0.0')
Assert-Equal 'version: v1.10.2'        $true  (Test-AdGuardVersionFormat 'v1.10.2')
Assert-Equal 'version: v1.0 rejected'  $false (Test-AdGuardVersionFormat 'v1.0')
Assert-Equal 'version: no v rejected'  $false (Test-AdGuardVersionFormat '1.0.0')
Assert-Equal 'version: path rejected'  $false (Test-AdGuardVersionFormat 'v1.0.0/../x')
Assert-Equal 'version: trailing space' $false (Test-AdGuardVersionFormat 'v1.0.0 ')
Assert-Equal 'version: trailing newline' $false (Test-AdGuardVersionFormat "v1.0.0`n")
Assert-Equal 'version: empty rejected' $false (Test-AdGuardVersionFormat '')

# --- Test-PointsToLoopback ---
Assert-Equal 'loopback: 127.0.0.1'      $true  (Test-PointsToLoopback '127.0.0.1')
Assert-Equal 'loopback: v6 in list'     $true  (Test-PointsToLoopback '::1,fe80::1')
Assert-Equal 'loopback: space separated' $true (Test-PointsToLoopback '10.0.0.1 127.0.0.1')
Assert-Equal 'loopback: other servers'  $false (Test-PointsToLoopback '10.0.0.1,8.8.8.8')
Assert-Equal 'loopback: 127.0.0.10 is not ours' $false (Test-PointsToLoopback '127.0.0.10')
Assert-Equal 'loopback: empty'          $false (Test-PointsToLoopback '')

# --- watchdog task command ---
$wc = Get-WatchdogTaskCommand 'C:\Program Files\AdGuardHome\gb-watchdog.ps1'
Assert-Equal 'watchdog cmd: runs local file' $true ($wc.Contains('-File "C:\Program Files\AdGuardHome\gb-watchdog.ps1"'))
Assert-Equal 'watchdog cmd: -Watchdog'       $true ($wc.TrimEnd().EndsWith('-Watchdog'))
Assert-Equal 'watchdog cmd: -NoProfile'      $true ($wc.Contains('-NoProfile'))
Assert-Equal 'watchdog cmd: offline'         $true (-not $wc.Contains('Invoke-RestMethod') -and -not $wc.Contains('irm'))
Assert-Equal 'watchdog: Invoke-Watchdog defined' $true ($null -ne (Get-Command Invoke-Watchdog -ErrorAction SilentlyContinue))

# --- regression: two DHCP DNS servers ended up as one upstream '109.86.2.2 8.8.8.8' and AdGuard refused to start
$two = { param($u) New-AdGuardYaml -Upstream $u -User 'gb' -PasswordHash '$2y$10$abc' -RulesPath 'C:\x\gb-rules.txt' }
foreach ($case in @(@{ N = 'space-joined'; U = @('109.86.2.2 8.8.8.8') },
                    @{ N = 'wrapped array'; U = @(, [string[]]@('109.86.2.2', '8.8.8.8')) },
                    @{ N = 'plain array'; U = [string[]]@('109.86.2.2', '8.8.8.8') })) {
    $y = & $two $case.U
    Assert-Equal "upstream ($($case.N)): first server own line"  $true ($y -match "(?m)^\s*-\s*'109\.86\.2\.2'\s*$")
    Assert-Equal "upstream ($($case.N)): second server own line" $true ($y -match "(?m)^\s*-\s*'8\.8\.8\.8'\s*$")
    Assert-Equal "upstream ($($case.N)): no joined value"        $false ($y -match '109\.86\.2\.2 8\.8\.8\.8')
}
$threw = $false; try { [void](& $two @()) } catch { $threw = $true }
Assert-Equal 'upstream: none -> throws, no broken yaml' $true $threw
$src = Get-Content "$PSScriptRoot/../block-games.ps1" -Raw
Assert-Equal 'no @() around array-returning helpers' $false ($src -match '@\((Get-DhcpUpstream|ConvertFrom-DhcpNameServer|ConvertFrom-SavedDns|Get-SavedDnsGuids)\b')

# --- script shape ---
$parseErrors = $null; $parseTokens = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path "$PSScriptRoot/../block-games.ps1").Path, [ref]$parseTokens, [ref]$parseErrors)
Assert-Equal 'script: parses' 0 @($parseErrors).Count
$paramNames = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
Assert-Equal 'script: no -NoWww parameter' $false ($paramNames -contains 'NoWww')
Assert-Equal 'script: has -AdGuardVersion and -Watchdog' $true (($paramNames -contains 'AdGuardVersion') -and ($paramNames -contains 'Watchdog'))
Assert-Equal 'removed: Get-BlockEntries gone' $null (Get-Command Get-BlockEntries -ErrorAction SilentlyContinue)

# --- pause (gb unblock): the system side is replaced by stubs, state lives in a hashtable ---
$now = [DateTime]::new(2026, 12, 22, 10, 0, 0, [DateTimeKind]::Utc)
Assert-Equal 'paused: future'        $true  (Test-Paused '2026-12-22T10:45:00.0000000Z' $now)
Assert-Equal 'paused: end reached'   $false (Test-Paused '2026-12-22T10:00:00.0000000Z' $now)
Assert-Equal 'paused: past'          $false (Test-Paused '2026-12-22T09:59:59.0000000Z' $now)
Assert-Equal 'paused: empty'         $false (Test-Paused '' $now)
Assert-Equal 'paused: garbage'       $false (Test-Paused 'tomorrow-ish' $now)

$state = @{}; $calls = [System.Collections.Generic.List[string]]::new()
$installed = $true; $switched = $false; $watchdogFails = $false
function Get-StateValue { param($Name) [string]$state[$Name] }
function Set-StateValue { param($Name, $Value) $state[$Name] = $Value }
function Test-SiteBlockInstalled { $installed }
function Get-SavedDnsGuids { return ,[string[]]@('{a}') }
function Test-AdaptersSwitched { $switched }
function Install-Watchdog { if ($watchdogFails) { throw 'no task' }; $calls.Add('watchdog') }
function Enter-DnsEmergency { $calls.Add('emergency'); $state['Emergency'] = '1' }
function Clear-DnsCacheNow { $calls.Add('flush') }
function Write-WatchdogLog { }
function Stop-PortSquatters { $calls.Add('squatters'); 0 }
$future = [DateTime]::UtcNow.AddHours(1).ToString('o'); $past = [DateTime]::UtcNow.AddMinutes(-1).ToString('o')

Suspend-GameBlock $future 6>$null
Assert-Equal 'suspend: watchdog updated before DNS' 'watchdog,emergency,flush' ($calls -join ',')
Assert-Equal 'suspend: end time stored' $future $state['UnblockUntil']

$state.Clear(); $calls.Clear(); $installed = $false
Suspend-GameBlock $future 6>$null
Assert-Equal 'suspend: no site block -> untouched' '0/0' "$($state.Count)/$($calls.Count)"

$installed = $true; $watchdogFails = $true; $err = ''
try { Suspend-GameBlock $future 6>$null } catch { $err = $_.Exception.Message }
Assert-Equal 'suspend: watchdog failure -> still blocked' 'no task||' "$err|$($state['UnblockUntil'])|$($calls -join ',')"

$err = ''; try { Suspend-GameBlock $past 6>$null } catch { $err = 'rejected' }
Assert-Equal 'suspend: past time rejected' 'rejected' $err

function Test-Path { $true }   # the state key "exists"
$calls.Clear(); $state['UnblockUntil'] = $future; $switched = $false
Invoke-Watchdog
Assert-Equal 'watchdog: paused -> does nothing' '' ($calls -join ',')
$switched = $true
Invoke-Watchdog
Assert-Equal 'watchdog: paused but switched -> unblocks again' 'emergency' ($calls -join ',')

function Get-AdapterDnsTargets { [pscustomobject]@{ InterfaceIndex = 1; InterfaceGuid = '{a}'; Name = 'eth' } }
function Get-DhcpUpstream { return ,[string[]]@('10.0.0.1') }
function Get-AdapterRegValue { '127.0.0.1' }
function Wait-AdGuardHealthy { $true }
function Test-ResolvesA { $true }
function Save-AdapterDns { }
function Set-AdapterDnsToAdGuard { $calls.Add('adguard') }
$calls.Clear(); $state['UnblockUntil'] = $past; $state['Emergency'] = '1'; $state['Upstream'] = '10.0.0.1'
Invoke-Watchdog
Assert-Equal 'watchdog: pause over -> blocks again' 'squatters,adguard,flush' ($calls -join ',')
Assert-Equal 'watchdog: pause over -> state cleared' '|0' "$($state['UnblockUntil'])|$($state['Emergency'])"
Remove-Item Function:Test-Path

# --- browser extensions: allow list parsing, then the policy with the registry replaced by stubs
$idA = 'ghbmnnjooekpmoecnnnilnnbdlolhkhi'; $idB = 'cjpalhdlnbpafiamejdnhcphjbkeiagm'
$ids = ConvertTo-ExtensionIds @('# comment', '', $idA, "https://chromewebstore.google.com/detail/ublock-origin/$idB  # ads", $idA.ToUpper(), $null, "# $idB")
Assert-Equal 'ext: ids and store links, unique, sorted' "$idB,$idA" ($ids -join ',')
Assert-Equal 'ext: bad lines skipped' 0 (ConvertTo-ExtensionIds @('ublock', '*', "x$idA", ($idA + 'a')) 3>$null).Count
Assert-Equal 'ext: bad line warns' 1 @(ConvertTo-ExtensionIds @('ublock') 3>&1 | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count
$shippedExt = @(Get-Content "$PSScriptRoot/../allow-extensions.txt")
Assert-Equal 'ext: shipped allow list is valid' 0 @(ConvertTo-ExtensionIds $shippedExt 3>&1 | Where-Object { $_ -is [Management.Automation.WarningRecord] }).Count

$reg = @{}
function Test-Path { param($Path) $reg.ContainsKey($Path) }
function New-Item { param($Path, [switch] $Force) $reg[$Path] = @{} }
function Remove-Item { param($Path, [switch] $Recurse, [switch] $Force) $reg.Remove($Path) }
function New-ItemProperty { param($Path, $Name, $Value, $PropertyType, [switch] $Force) $reg[$Path]["$Name"] = $Value }
$chrome = 'HKLM:\SOFTWARE\Policies\Google\Chrome'; $edge = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge'
Set-BrowserExtensionPolicy -AllowIds @($idA, $idB)
Set-BrowserExtensionPolicy -AllowIds @($idB)
foreach ($b in $chrome, $edge) {
    Assert-Equal "ext: everything blocked in $b" '*' $reg["$b\ExtensionInstallBlocklist"]['1']
    Assert-Equal "ext: allow list replaced, no stale ids in $b" "1=$idB" (($reg["$b\ExtensionInstallAllowlist"].GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ',')
}
Set-BrowserExtensionPolicy -AllowIds @()
Assert-Equal 'ext: empty allow list -> only the block' "$chrome\ExtensionInstallBlocklist,$edge\ExtensionInstallBlocklist" (($reg.Keys | Sort-Object) -join ',')
Set-BrowserExtensionPolicy -Restore
Assert-Equal 'ext: -Restore removes the policy' 0 $reg.Count
foreach ($f in 'Test-Path', 'New-Item', 'New-ItemProperty', 'Remove-Item') { Microsoft.PowerShell.Management\Remove-Item "Function:$f" }

if ($script:failed) { Write-Host "$script:failed test(s) failed" -ForegroundColor Red; exit 1 }
Write-Host 'All tests passed' -ForegroundColor Green
