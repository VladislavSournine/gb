<#
.SYNOPSIS
    Blocks game websites on a Windows PC with a local AdGuard Home DNS filter and keeps it up to date.

.DESCRIPTION
    Downloads plain-text domain lists (by default: the UT1 "games" blacklist
    plus custom-block.txt from the same GitHub repo) and builds one AdGuard rules
    file from them (every domain and its subdomains, whole zones from block-tld.txt,
    exceptions from allow-sites.txt). It installs AdGuard Home as the Windows service
    "AdGuardHome" (SHA256 of the download is checked), listening on 127.0.0.1 and ::1,
    forwarding to the school DNS taken from DHCP, and switches the DNS of the active
    adapters to it. The old settings of the adapters are saved and restored by -Remove.
    The old block (the GAME-BLOCK section in hosts, our NRPT zone rules) is removed.
    DNS-over-HTTPS is disabled in Chrome / Edge / Firefox so browsers cannot bypass the filter.
    Extensions in Chrome / Edge are blocked (installed ones are turned off), except allow-extensions.txt.

    A normal run also installs the scheduled task "GameBlock", which re-runs the
    LATEST version of this script from GitHub at every Windows startup and once
    a day. So edits to custom-block.txt or to this script reach every PC by itself.

    If a download fails (e.g. no network yet) or the lists look broken, nothing is changed.
    AdGuard and the config are only rewritten (and the service restarted) when they changed.

.PARAMETER ListUrl
    One or more URLs of plain-text lists, one domain per line. Lines starting with # are ignored.
    Default: UT1 categories games, audio-video (streams, video, music), vpn, social_networks, manga,
    plus custom-block.txt.

.PARAMETER AllowUrl
    URL of a list of domains that are never blocked, together with all their subdomains
    (default: allow-sites.txt from the repo, e.g. YouTube). Empty string = no exceptions.

.PARAMETER TldUrl
    URL of a list of whole zones to block (default: block-tld.txt from the repo).
    Empty string = no zones are blocked.

.PARAMETER Extra
    Additional domains to block on top of the lists, e.g. -Extra roblox.com,epicgames.com

.PARAMETER Remove
    Remove AdGuard Home, the scheduled tasks, the browser policies (DNS-over-HTTPS, extensions) and any old hosts/zone
    rules, and restore the DNS settings the adapters had before.

.PARAMETER NoAutoUpdate
    Block once, do not install (or remove an existing) scheduled task.

.PARAMETER FromTask
    Used by the scheduled task itself: skip task installation, retry downloads
    while the network comes up, write a log to C:\ProgramData\GameBlock\last-run.log.

.PARAMETER AdGuardVersion
    Install this AdGuard Home release (e.g. v1.0.1) instead of the pinned one; its SHA256 is taken from the
    release's checksums.txt. For trying a new version on one PC: the next GameBlock task run goes back to the pinned one (so do not combine it with -NoAutoUpdate).

.PARAMETER Watchdog
    Used by the scheduled task "GameBlockWatchdog": one local pass, never downloads anything. Keeps DNS working:
    restarts AdGuard, follows school DNS changes, and falls back to the previous DNS (unfiltered) in an emergency.

.PARAMETER PauseUntil
    Used by unblock.ps1 (gb unblock): give the adapters their previous DNS back until this time (ISO 8601, UTC).
    The watchdog switches back to AdGuard after it; a normal run of this script ends the pause at once.

.PARAMETER SkipBrowserPolicy
    Do not touch browser policies (DNS-over-HTTPS, extensions).

.EXAMPLE
    # Install on a school PC (PowerShell as Administrator):
    irm https://raw.githubusercontent.com/VladislavSournine/gb/main/block-games.ps1 | iex

.EXAMPLE
    # With parameters:
    & ([scriptblock]::Create((irm https://raw.githubusercontent.com/VladislavSournine/gb/main/block-games.ps1))) -Remove
#>
[CmdletBinding()]
param(
    [string[]] $ListUrl   = @(
        'https://raw.githubusercontent.com/olbat/ut1-blacklists/master/blacklists/games/domains',
        'https://raw.githubusercontent.com/olbat/ut1-blacklists/master/blacklists/audio-video/domains',
        'https://raw.githubusercontent.com/olbat/ut1-blacklists/master/blacklists/vpn/domains',
        'https://raw.githubusercontent.com/olbat/ut1-blacklists/master/blacklists/social_networks/domains',
        'https://raw.githubusercontent.com/olbat/ut1-blacklists/master/blacklists/manga/domains',
        'https://raw.githubusercontent.com/VladislavSournine/gb/main/custom-block.txt'
    ),
    [string]   $AllowUrl  = 'https://raw.githubusercontent.com/VladislavSournine/gb/main/allow-sites.txt',
    [string]   $TldUrl    = 'https://raw.githubusercontent.com/VladislavSournine/gb/main/block-tld.txt',
    [string[]] $Extra     = @(),
    [switch]   $Remove,
    [switch]   $NoAutoUpdate,
    [switch]   $FromTask,
    [switch]   $Watchdog,
    [string]   $PauseUntil = '',
    [string]   $AdGuardVersion = '',
    [switch]   $SkipBrowserPolicy,
    [string]   $HostsPath = "$env:SystemRoot\System32\drivers\etc\hosts"
)

# this script's own text, for the local watchdog copy (empty when it cannot be read; see Get-SelfScriptText)
try { $script:SelfText = $MyInvocation.MyCommand.ScriptBlock.ToString() } catch { $script:SelfText = '' }

$RequestedAdGuardVersion = $AdGuardVersion   # the pinned constant below reuses this name
$ScriptUrl   = 'https://raw.githubusercontent.com/VladislavSournine/gb/main/block-games.ps1'
$ExtensionAllowUrl = 'https://raw.githubusercontent.com/VladislavSournine/gb/main/allow-extensions.txt'
$TaskName    = 'GameBlock'
$LogDir      = "$env:ProgramData\GameBlock"
$MarkerBegin = '# >>> GAME-BLOCK BEGIN (managed by block-games.ps1, do not edit) >>>'
$MarkerEnd   = '# <<< GAME-BLOCK END <<<'
$MinExpectedDomains = 100   # sanity check: a broken download must not wipe the existing block
$TldComment    = 'GameBlock'   # tags our NRPT rules, so rules made by anyone else are never touched
$ProtectedTlds = @('com', 'net', 'org', 'ua', 'edu', 'gov')   # GitHub (auto-update) and Ukrainian sites must keep working

$CleanDomainRegex = [regex]'^(?=.{1,253}$)([a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?\.)+[a-z0-9-]{2,63}$'
$IpRegex          = [regex]'^\d{1,3}(\.\d{1,3}){3}$'

# Pinned AdGuard Home build (Windows amd64 zip); the download is refused unless its SHA256 matches.
$AdGuardVersion = 'v1.0.0'
$AdGuardSha256  = '538f3863db11a054087e8b31eb7417a2c4b09a4cb689e29d59a49105dad45521'
$AdGuardDir     = "$env:ProgramFiles\AdGuardHome"
$StateKey       = 'HKLM:\SOFTWARE\GameBlock'
$AdapterRegBase = 'HKLM:\SYSTEM\CurrentControlSet\Services'
$AdGuardUser    = 'gb'
# bcrypt of a random password that was discarded: nobody can log in to the API or web UI, on purpose; everything is set through this file
$AdGuardPasswordHash = '$2y$10$FkI/7a58Yl02jn5gGZWLjudmMcMg8QnuxRzZ0qfH6NenRxwkDORki'

function ConvertTo-CleanDomain {
    <# Normalizes one raw line into a bare domain, or returns $null if the line is not a blockable domain. #>
    param([string] $Line)
    if ($null -eq $Line) { return $null }
    $d = $Line.Trim().ToLowerInvariant()
    if ($d -eq '' -or $d.StartsWith('#')) { return $null }
    $d = $d -replace '\s+#.*$', ''              # trailing comment
    $d = $d -replace '^(0\.0\.0\.0|127\.0\.0\.1)\s+', ''   # already in hosts format
    $d = $d -replace '^[a-z]+://', ''           # scheme
    $d = $d -replace '[/:?].*$', ''             # path / port / query
    $d = $d.TrimEnd('.')
    if ($IpRegex.IsMatch($d)) { return $null }  # raw IPs can't be blocked by a DNS filter
    if (-not $CleanDomainRegex.IsMatch($d)) { return $null }
    return $d
}

function Test-Allowed {
    <# True when $Domain or any parent domain of it is in $AllowSet (m.youtube.com -> youtube.com). #>
    param([string] $Domain, [System.Collections.Generic.HashSet[string]] $AllowSet)
    $d = $Domain
    while ($true) {
        if ($AllowSet.Contains($d)) { return $true }
        $dot = $d.IndexOf('.'); if ($dot -lt 0) { return $false }
        $d = $d.Substring($dot + 1)
    }
}

function ConvertTo-TldNamespaces {
    <# Raw block-tld.txt lines -> sorted unique zones ('.tv') for ConvertTo-AdGuardRules. Comments, junk and protected zones are skipped. #>
    param([string[]] $Lines)
    $set = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($line in $Lines) {
        if ($null -eq $line) { continue }
        $t = ($line -replace '#.*$', '').Trim().ToLowerInvariant().TrimStart('.')
        if ($t -notmatch '^([a-z]{2,63}|xn--[a-z0-9-]{1,59})$') { continue }
        if ($ProtectedTlds -contains $t) { Write-Warning "Zone .$t is never blocked (skipped)."; continue }
        [void]$set.Add(".$t")
    }
    $sorted = [string[]]::new($set.Count)
    $set.CopyTo($sorted)
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    return ,$sorted
}

# --- AdGuard Home ---

function ConvertTo-AdGuardRules {
    <# List lines + allow list + zones ('.ru') -> AdGuard rules: sorted unique "||d^" blocks (no www. added, allowed domains
       skipped), then sorted unique "/regex/" lines (bad regex skipped with a warning), then "||zone^" in the given order, then sorted "@@||d^" for the allowed domains, then the health probe.
       No pipelines on purpose: Windows PowerShell 5.1 is slow with them on ~80k items. #>
    param([string[]] $Lines, [string[]] $Allow = @(), [string[]] $Zones = @())
    $allowSet = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($a in $Allow) { $c = ConvertTo-CleanDomain $a; if ($c) { [void]$allowSet.Add($c) } }
    $set = [System.Collections.Generic.HashSet[string]]::new()
    $regexSet = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($line in $Lines) {
        if ($null -eq $line) { continue }
        $r = $line.Trim()
        if ($r.Length -gt 2 -and $r.StartsWith('/') -and $r.EndsWith('/')) {   # "/geometry-?dash/" = AdGuard regex rule
            $r = $r.ToLowerInvariant()
            try { [void][regex]::new($r.Substring(1, $r.Length - 2)); [void]$regexSet.Add($r) }
            catch { Write-Warning "Bad regex rule skipped: $r" }
            continue
        }
        if ($CleanDomainRegex.IsMatch($line) -and -not $IpRegex.IsMatch($line)) { $d = $line }
        else { $d = ConvertTo-CleanDomain $line; if (-not $d) { continue } }
        if ($allowSet.Count -and (Test-Allowed $d $allowSet)) { continue }
        [void]$set.Add($d)
    }
    $blocks = [string[]]::new($set.Count)
    $set.CopyTo($blocks)
    [Array]::Sort($blocks, [StringComparer]::Ordinal)
    $allows = [string[]]::new($allowSet.Count)
    $allowSet.CopyTo($allows)
    [Array]::Sort($allows, [StringComparer]::Ordinal)
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($b in $blocks) { $out.Add("||$b^") }
    $regexes = [string[]]::new($regexSet.Count)
    $regexSet.CopyTo($regexes)
    [Array]::Sort($regexes, [StringComparer]::Ordinal)
    foreach ($r in $regexes) { $out.Add($r) }
    $zoneSeen = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($z in $Zones) {
        if ($null -eq $z) { continue }
        $t = $z.Trim().ToLowerInvariant().TrimStart('.')
        if ($t -eq '' -or $ProtectedTlds -contains $t) { continue }
        if ($zoneSeen.Add($t)) { $out.Add("||$t^") }
    }
    foreach ($a in $allows) { $out.Add("@@||$a^") }
    $out.Add('||gb-health.invalid^')
    return ,$out.ToArray()
}

function ConvertFrom-DhcpNameServer {
    <# Registry NameServer / DhcpNameServer values -> unique IPv4 addresses in order. Splits on spaces and commas;
       loopback (127.*), IPv6 and junk are dropped. $null gives an empty array. #>
    param([string[]] $Values)
    $seen = [System.Collections.Generic.HashSet[string]]::new()
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($v in $Values) {
        if ($null -eq $v) { continue }
        foreach ($tok in ($v -split '[\s,]+')) {
            if ($tok -eq '') { continue }
            $ip = $null
            if (-not [Net.IPAddress]::TryParse($tok, [ref]$ip)) { continue }
            if ($ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { continue }
            $s = $ip.ToString()
            if ($s.StartsWith('127.')) { continue }
            if ($seen.Add($s)) { $out.Add($s) }
        }
    }
    return ,$out.ToArray()
}

function Get-WatchdogAction {
    <# Decides what the watchdog does from one health probe: None, Restore, RefreshUpstream, Restart or Emergency.
       Health false returns Restart even when Direct is false (restarting is harmless); the caller re-checks after
       the restart and calls this again with the new probe results. #>
    param([bool] $Health, [bool] $ViaAdGuard, [bool] $Direct, [int] $UpstreamFails, [bool] $Emergency)
    if (-not $Health) { return 'Restart' }
    if ($ViaAdGuard) { if ($Emergency) { return 'Restore' } else { return 'None' } }
    if (-not $Direct) { return 'None' }
    if ($UpstreamFails -lt 2) { return 'RefreshUpstream' }
    return 'Emergency'
}

function Test-Paused {
    <# True while the gb unblock end time (ISO 8601, UTC) is ahead. Empty or unreadable = not paused, so the block stays. #>
    param([string] $Until, [DateTime] $Now = [DateTime]::UtcNow)
    $end = [DateTime]::MinValue
    if (-not [DateTime]::TryParse($Until, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$end)) { return $false }
    return ($end.ToUniversalTime() -gt $Now.ToUniversalTime())
}

function Test-KillablePortOwner {
    <# True only for a user process holding port 53. False for the AdGuardHome service process ($ServicePid, 0 when the
       service is not running), for system accounts (SYSTEM, LocalService, NetworkService) and for an unknown owner.
       The process name is never trusted: a student can name their own resolver AdGuardHome.exe. #>
    param([int] $ProcessId, [int] $ServicePid, [string] $OwnerSid)
    if ($ServicePid -gt 0 -and $ProcessId -eq $ServicePid) { return $false }
    if ([string]::IsNullOrWhiteSpace($OwnerSid)) { return $false }
    if ($OwnerSid -in @('S-1-5-18', 'S-1-5-19', 'S-1-5-20')) { return $false }
    return $true
}

function Test-AdGuardVersionFormat {
    <# True for a release tag like v1.2.3 (nothing else is ever put into a download URL). #>
    param([string] $Version)
    return ($Version -cmatch '^v\d{1,3}\.\d{1,3}\.\d{1,3}\z')
}

function Test-PointsToLoopback {
    <# True when a registry NameServer value (comma or space separated) contains 127.0.0.1 or ::1. #>
    param([string] $NameServer)
    $tokens = @($NameServer -split '[\s,]+' | Where-Object { $_ })
    return [bool]($tokens | Where-Object { $_ -eq '127.0.0.1' -or $_ -eq '::1' })
}

function Test-FileSha256 {
    <# True when the file's SHA256 equals $Expected (case-insensitive). #>
    param([string] $Path, [string] $Expected)
    return [string]::Equals((Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash, $Expected.Trim(), [StringComparison]::OrdinalIgnoreCase)
}

function New-AdGuardYaml {
    <# AdGuardHome.yaml text for the pinned AdGuard Home version: DNS on $BindHosts:$DnsPort, one local filter file, one user.
       Same input, same output. Paths and the hash are single-quoted with ' doubled, as YAML requires. #>
    param(
        [string[]] $Upstream, [string] $User, [string] $PasswordHash, [string] $RulesPath,
        [int] $DnsPort = 53, [string] $HttpAddress = '127.0.0.1:3000', [string[]] $BindHosts = @('127.0.0.1', '::1')
    )
    $q = { param($v) "'" + ([string]$v).Replace("'", "''") + "'" }
    $bind = ($BindHosts | ForEach-Object { '    - ' + (& $q $_) }) -join "`n"
    # one valid IPv4 per entry, whatever shape arrived ('a b' from a wrapped array made AdGuard refuse to start)
    $Upstream = ConvertFrom-DhcpNameServer $Upstream
    if ($Upstream.Count -eq 0) { throw 'New-AdGuardYaml: no valid upstream DNS server.' }
    $ups = ($Upstream | ForEach-Object { '    - ' + (& $q $_) }) -join "`n"
    $rules = & $q $RulesPath
    $text = @"
http:
  address: $(& $q $HttpAddress)
users:
  - name: $(& $q $User)
    password: $(& $q $PasswordHash)
dns:
  bind_hosts:
$bind
  port: $DnsPort
  upstream_dns:
$ups
  bootstrap_dns: []
querylog:
  interval: 24h
  enabled: true
filters:
  - enabled: true
    url: $rules
    name: gb-rules
    id: 1
whitelist_filters: []
user_rules: []
filtering:
  protection_enabled: true
  filtering_enabled: true
  filters_update_interval: 1
  blocking_mode: default
  safe_fs_patterns:
    - $rules
schema_version: 35
"@
    return ($text -split "`r?`n") -join "`n"
}

function ConvertTo-SavedDns {
    <# Adapter DNS servers -> text for the state file: 'dhcp' for none, else comma-joined. #>
    param([string[]] $Servers)
    if (-not $Servers -or $Servers.Count -eq 0) { return 'dhcp' }
    return ($Servers -join ',')
}

function ConvertFrom-SavedDns {
    <# Inverse of ConvertTo-SavedDns: empty array for 'dhcp' or an empty value. #>
    param([string] $Value)
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value.Trim() -eq 'dhcp') { return ,([string[]]@()) }
    return ,([string[]]$Value.Trim().Split(','))
}

function Remove-BlockSection {
    <# Returns hosts content without the managed section (everything else is kept as-is). #>
    param([string[]] $HostsLines)
    $out = [System.Collections.Generic.List[string]]::new()
    $inside = $false
    foreach ($l in $HostsLines) {
        if ($l -eq $MarkerBegin) { $inside = $true;  continue }
        if ($l -eq $MarkerEnd)   { $inside = $false; continue }
        if (-not $inside) { $out.Add($l) }
    }
    # drop trailing blank lines left behind
    while ($out.Count -gt 0 -and $out[$out.Count - 1].Trim() -eq '') { $out.RemoveAt($out.Count - 1) }
    return ,$out.ToArray()
}

function Get-TaskCommand {
    <# The command the scheduled task runs: fetches the latest script from GitHub; with no answer it runs the local
       copy (the watchdog file is the full script), whose start-up check can restore DNS and then reach GitHub.
       No double quotes: the text goes into -Command "...". PS 5.1 on some PCs doesn't offer TLS 1.2 by default. #>
    param([string] $Url, [string] $LocalPath)
    $u = $Url.Replace("'", "''"); $l = $LocalPath.Replace("'", "''")
    return '[Net.ServicePointManager]::SecurityProtocol = ''Tls12''; $c = $null; ' +
        "try { `$c = Invoke-RestMethod -UseBasicParsing -TimeoutSec 60 '$u' } catch { }; " +
        'if ($c) { & ([scriptblock]::Create($c)) -FromTask } ' +
        "elseif (Test-Path -LiteralPath '$l') { & '$l' -FromTask }"
}

function Get-WatchdogTaskCommand {
    <# Arguments of the watchdog task: runs the local file, nothing is downloaded. #>
    param([string] $Path)
    return "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Path`" -Watchdog"
}

function Install-GameBlockTask {
    $cmd      = Get-TaskCommand $ScriptUrl "$AdGuardDir\gb-watchdog.ps1"
    $action   = New-ScheduledTaskAction -Execute 'powershell.exe' `
                -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -Command `"$cmd`""
    $boot     = New-ScheduledTaskTrigger -AtStartup
    $boot.Delay = 'PT1M'                                   # give the network a minute
    $daily    = New-ScheduledTaskTrigger -Daily -At 7:40am  # for PCs that are never rebooted
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries `
                -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 30) `
                -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 10)
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($boot, $daily) `
        -Settings $settings -Principal $principal -Description "Keeps the AdGuard Home site filter up to date from $ScriptUrl" -Force | Out-Null
    Write-Host "Auto-update installed: task '$TaskName' runs at startup and daily at 7:40." -ForegroundColor Green
}

function Uninstall-GameBlockTask {
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "Scheduled task '$TaskName' removed."
    }
}

function Uninstall-WatchdogTask {
    if (Get-ScheduledTask -TaskName 'GameBlockWatchdog' -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName 'GameBlockWatchdog' -Confirm:$false
        Write-Host "Scheduled task 'GameBlockWatchdog' removed."
    }
}

function Set-BrowserDohPolicy {
    <# Disables (or with -Restore, un-sets) DNS-over-HTTPS so browsers use the AdGuard filter. #>
    param([switch] $Restore)
    $policies = @(
        @{ Path = 'HKLM:\SOFTWARE\Policies\Google\Chrome';             Name = 'DnsOverHttpsMode'; Value = 'off'; Type = 'String' },
        @{ Path = 'HKLM:\SOFTWARE\Policies\Microsoft\Edge';            Name = 'DnsOverHttpsMode'; Value = 'off'; Type = 'String' },
        @{ Path = 'HKLM:\SOFTWARE\Policies\Mozilla\Firefox\DNSOverHTTPS'; Name = 'Enabled';      Value = 0;     Type = 'DWord'  },
        @{ Path = 'HKLM:\SOFTWARE\Policies\Mozilla\Firefox\DNSOverHTTPS'; Name = 'Locked';       Value = 1;     Type = 'DWord'  }
    )
    foreach ($p in $policies) {
        if ($Restore) {
            Remove-ItemProperty -Path $p.Path -Name $p.Name -ErrorAction SilentlyContinue
        } else {
            if (-not (Test-Path $p.Path)) { New-Item -Path $p.Path -Force | Out-Null }
            New-ItemProperty -Path $p.Path -Name $p.Name -Value $p.Value -PropertyType $p.Type -Force | Out-Null
        }
    }
}

function ConvertTo-ExtensionIds {
    <# allow-extensions.txt lines (an extension ID or a store link with it) -> sorted unique IDs. Bad lines are skipped with a warning. #>
    param([string[]] $Lines)
    $ids = foreach ($line in $Lines) {
        $l = "$line".Trim() -replace '(^|\s+)#.*$', ''
        if ($l -eq '') { continue }
        $m = [regex]::Match($l.ToLowerInvariant(), '(?<![a-z0-9])[a-p]{32}(?![a-z0-9])')
        if ($m.Success) { $m.Value } else { Write-Warning "allow-extensions.txt: no extension ID, line skipped: $l" }
    }
    return ,[string[]]@($ids | Sort-Object -Unique)
}

function Set-BrowserExtensionPolicy {
    <# Chrome and Edge: nobody can install extensions and installed ones are turned off, except $AllowIds. -Restore lifts it. #>
    param([string[]] $AllowIds = @(), [switch] $Restore)
    foreach ($browser in 'HKLM:\SOFTWARE\Policies\Google\Chrome', 'HKLM:\SOFTWARE\Policies\Microsoft\Edge') {
        $block = "$browser\ExtensionInstallBlocklist"; $allow = "$browser\ExtensionInstallAllowlist"
        if (Test-Path $allow) { Remove-Item -Path $allow -Recurse -Force }   # no IDs left from an older list
        if ($Restore) {
            if (Test-Path $block) { Remove-Item -Path $block -Recurse -Force }
            continue
        }
        if ($AllowIds.Count -gt 0) {
            New-Item -Path $allow -Force | Out-Null
            for ($i = 0; $i -lt $AllowIds.Count; $i++) {
                New-ItemProperty -Path $allow -Name "$($i + 1)" -Value $AllowIds[$i] -PropertyType String -Force | Out-Null
            }
        }
        if (-not (Test-Path $block)) { New-Item -Path $block -Force | Out-Null }
        New-ItemProperty -Path $block -Name '1' -Value '*' -PropertyType String -Force | Out-Null
    }
}

function Write-HostsFile {
    param([string] $Path, [string[]] $Lines)
    $backup = "$Path.game-block.bak"
    if (-not (Test-Path $backup)) { Copy-Item $Path $backup -Force }   # keep the ORIGINAL hosts once
    $tmp = "$Path.tmp"
    [System.IO.File]::WriteAllLines($tmp, $Lines, [System.Text.Encoding]::ASCII)
    # the DNS Client service locks hosts while it re-reads it (after a flush or NRPT change), on slow PCs for minutes
    try {
        for ($i = 1; ; $i++) {
            try { Copy-Item $tmp $Path -Force -ErrorAction Stop; break }
            catch [System.IO.IOException] {
                if ($i -ge 30) { throw "hosts is still locked after 60 s (DNS Client busy?), not changed: $($_.Exception.Message)" }
                if ($i -eq 1) { Write-Host "$(Get-Date -Format HH:mm:ss) hosts is busy (Windows is reading it), waiting..." }
                Start-Sleep -Seconds 2
            }
        }
    } finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
}

function Get-ListText {
    <# Downloads one list; when run by the task, retries while the network comes up after boot. #>
    param([string] $Url, [int] $Attempts)
    for ($i = 1; ; $i++) {
        try { return (Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop).Content }
        catch {
            if ($i -ge $Attempts) { throw }
            Write-Host "  download failed ($($_.Exception.Message)), retry $i/$($Attempts - 1) in 20 s..."
            Start-Sleep -Seconds 20
        }
    }
}

# --- secure folder: these three functions are kept IDENTICAL in block-apps.ps1 and block-games.ps1
#     (each script runs standalone via irm; tests/apps.tests.ps1 checks the copies match).
#     By default any user may create folders under ProgramData, so a student could pre-create ours,
#     plant files or swap it for a junction pointing elsewhere.

function New-LockedDirSecurity {
    <# Administrators + SYSTEM full control, nothing inherited from ProgramData, owner Administrators. #>
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in 'S-1-5-32-544', 'S-1-5-18') {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($sid), 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    }
    $acl.SetOwner([Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))
    return $acl
}

function Test-TrustedOwner {
    <# True when an administrator owns the file/folder: Administrators, SYSTEM, the admin running now, or any member
       of the local Administrators group (Windows makes the teacher's own account the owner of what they create). #>
    param([string] $Path)
    $owner = (Get-Acl -LiteralPath $Path).GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($owner -in @('S-1-5-32-544', 'S-1-5-18', [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)) { return $true }
    # not available in 32-bit PowerShell, fails on groups with orphaned SIDs: then only the SIDs above count
    $admins = @(); try { $admins = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | ForEach-Object { $_.SID.Value }) } catch { }
    return ($admins -contains $owner)
}

function Initialize-SecureDir {
    <# Makes $Path a real folder owned by an administrator and locked to Administrators + SYSTEM.
       A link or a student-made folder is renamed aside (renaming never follows a link, nothing is deleted)
       and a fresh folder is created WITH the locked ACL, so there is no gap between create and lock.
       An administrator-owned folder cannot be renamed or deleted by a student, so it is safe to re-lock in place. #>
    param([string] $Path)
    $isLink = { ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) -ne 0 }
    $exists = $true; try { [void][IO.File]::GetAttributes($Path) } catch { $exists = $false }   # GetAttributes does not follow links
    if ($exists -and ((& $isLink) -or -not (Test-TrustedOwner $Path))) {
        $aside = "$Path.untrusted-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
        [IO.Directory]::Move($Path, $aside)
        Write-Warning "$Path was not created by an administrator (or is a link): moved to $aside"
        $exists = $false
    }
    if ($exists) {
        Set-Acl -LiteralPath $Path -AclObject (New-LockedDirSecurity) -ErrorAction Stop
    } elseif ($PSVersionTable.PSEdition -eq 'Core') {
        [void][IO.FileSystemAclExtensions]::Create([IO.DirectoryInfo]::new($Path), (New-LockedDirSecurity))
    } else {
        [void][IO.Directory]::CreateDirectory($Path, (New-LockedDirSecurity))
    }
    # final check: a student racing us (re-creating the folder or a link right after the rename) ends here
    if ((& $isLink) -or -not (Test-TrustedOwner $Path)) { throw "$Path could not be secured (link or not owned by an administrator)." }
}

function Initialize-LogDir {
    <# The task runs as SYSTEM and writes last-run.log here. After the folder is secured nobody but admins can add
       anything to it, but a file or link planted earlier may still sit at the log path: remove it without
       following it, and refuse to log if anything is still there. #>
    Initialize-SecureDir $LogDir
    $log = "$LogDir\last-run.log"
    $attr = $null; try { $attr = [IO.File]::GetAttributes($log) } catch { }
    if ($null -ne $attr) {
        # Directory.Delete (non-recursive) removes a junction itself; File.Delete removes a file or a file link
        if ($attr -band [IO.FileAttributes]::Directory) { [IO.Directory]::Delete($log) } else { [IO.File]::Delete($log) }
    }
    $left = $true; try { [void][IO.File]::GetAttributes($log) } catch { $left = $false }
    if ($left) { throw "$log could not be removed." }
}

# --- AdGuard Home: install, DNS switch, cleanup ---

function Test-NeedsAdGuardInstall {
    <# True when the installed version differs from the wanted one or is unknown (empty). #>
    param([string] $InstalledVersion, [string] $WantedVersion)
    if ([string]::IsNullOrWhiteSpace($InstalledVersion)) { return $true }
    return ($InstalledVersion.Trim() -ne $WantedVersion.Trim())
}

function Get-TextSha256 {
    <# SHA256 (upper-case hex) of the UTF-8 bytes of $Text. #>
    param([string] $Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)))).Replace('-', '') }
    finally { $sha.Dispose() }
}

function Find-AdGuardZipSha256 {
    <# The hash from a release's checksums.txt line that ends in ./AdGuardHome_windows_amd64.zip, or $null. #>
    param([string] $ChecksumsText)
    foreach ($l in ($ChecksumsText -split "`r?`n")) {
        if ($l -match '^\s*([0-9a-fA-F]{64})\s+\*?\./AdGuardHome_windows_amd64\.zip\s*$') { return $Matches[1] }
    }
    return $null
}

function Get-StateValue {
    param([string] $Name)
    try { return [string](Get-ItemProperty -Path $StateKey -Name $Name -ErrorAction Stop).$Name } catch { return '' }
}

function Set-StateValue {
    param([string] $Name, [string] $Value)
    if (-not (Test-Path $StateKey)) { New-Item -Path $StateKey -Force | Out-Null }
    New-ItemProperty -Path $StateKey -Name $Name -Value $Value -PropertyType String -Force | Out-Null
}

function Get-AdapterDnsTargets {
    <# Up adapters that have IPv4 enabled: objects with InterfaceIndex, InterfaceGuid and Name. #>
    $v4 = @(Get-NetIPInterface -AddressFamily IPv4)
    foreach ($a in @(Get-NetAdapter | Where-Object Status -eq 'Up')) {
        if ($v4 | Where-Object { $_.InterfaceIndex -eq $a.ifIndex }) {
            [pscustomobject]@{ InterfaceIndex = $a.ifIndex; InterfaceGuid = $a.InterfaceGuid; Name = $a.Name }
        }
    }
}

function Get-AdapterRegValue {
    <# One value of an adapter's TCP/IP interface key (Tcpip or Tcpip6), '' when missing. #>
    param([string] $Guid, [string] $Stack, [string] $Name)
    try { return [string](Get-ItemProperty -Path "$AdapterRegBase\$Stack\Parameters\Interfaces\$Guid" -Name $Name -ErrorAction Stop).$Name }
    catch { return '' }
}

function Get-DhcpUpstream {
    <# DNS servers the DHCP server gave to the target adapters (loopback and IPv6 dropped). #>
    param($Targets)
    $values = [System.Collections.Generic.List[string]]::new()
    foreach ($t in $Targets) { $values.Add((Get-AdapterRegValue $t.InterfaceGuid 'Tcpip' 'DhcpNameServer')) }
    return ,[string[]](ConvertFrom-DhcpNameServer $values.ToArray())
}

function Save-AdapterDns {
    <# Remembers each adapter's static DNS servers (or 'dhcp') in the state key, only when nothing is saved for it yet:
       once the adapter points to us, its current value is ours and must not overwrite the original. #>
    param($Targets)
    foreach ($t in $Targets) {
        $key = "$StateKey\SavedDns\$($t.InterfaceGuid)"
        if (Test-Path $key) { continue }
        $v4 = ConvertTo-SavedDns (ConvertFrom-DhcpNameServer (Get-AdapterRegValue $t.InterfaceGuid 'Tcpip' 'NameServer'))
        $v6 = [string[]]@((Get-AdapterRegValue $t.InterfaceGuid 'Tcpip6' 'NameServer') -split '[\s,]+' | Where-Object { $_ -and $_ -ne '::1' })
        New-Item -Path $key -Force | Out-Null
        New-ItemProperty -Path $key -Name 'V4' -Value $v4 -PropertyType String -Force | Out-Null
        New-ItemProperty -Path $key -Name 'V6' -Value (ConvertTo-SavedDns $v6) -PropertyType String -Force | Out-Null
    }
}

function Test-AdaptersSwitched {
    <# True when any of the saved adapters currently has 127.0.0.1 / ::1 as its DNS server. #>
    param([string[]] $SavedGuids)
    foreach ($g in $SavedGuids) {
        foreach ($stack in 'Tcpip', 'Tcpip6') {
            if (Test-PointsToLoopback (Get-AdapterRegValue $g $stack 'NameServer')) { return $true }
        }
    }
    return $false
}

function Get-SavedDnsGuids {
    <# Adapter GUIDs that have a saved DNS value in the state key. #>
    if (-not (Test-Path "$StateKey\SavedDns")) { return ,[string[]]@() }
    return ,[string[]]@(Get-ChildItem "$StateKey\SavedDns" | ForEach-Object { $_.PSChildName })
}

function Restore-AdapterDns {
    <# Puts back what Save-AdapterDns saved, for EVERY saved adapter, also ones that are absent or disabled now: the
       registry is written directly, and live too when the adapter is up. Up adapters without a saved value are reset
       to DHCP only if they point to us. -KeepSaved keeps the saved values (emergency: we switch back later); without
       it each saved key is deleted after its registry write succeeded. Returns $true when every saved adapter was
       restored. #>
    param([switch] $KeepSaved)
    $allOk = $true
    $up = @{}
    foreach ($a in @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object Status -eq 'Up')) { $up[[string]$a.InterfaceGuid] = $a }
    $savedGuids = Get-SavedDnsGuids
    foreach ($guid in $savedGuids) {
        $key = "$StateKey\SavedDns\$guid"
        try {
            $p = Get-ItemProperty -Path $key -ErrorAction Stop
            $v4 = [string]$p.V4; $v6 = [string]$p.V6
            $s4 = ConvertFrom-SavedDns $v4; $s6 = ConvertFrom-SavedDns $v6   # no @(): it would wrap the array in another one
            foreach ($pair in @(@('Tcpip', $s4), @('Tcpip6', $s6))) {
                $ifKey = "$AdapterRegBase\$($pair[0])\Parameters\Interfaces\$guid"
                if (Test-Path $ifKey) { New-ItemProperty -Path $ifKey -Name NameServer -Value (@($pair[1]) -join ',') -PropertyType String -Force -ErrorAction Stop | Out-Null }
            }
            if ($up.ContainsKey($guid)) {
                try {
                    $idx = $up[$guid].ifIndex
                    if ($v4.Trim() -eq 'dhcp' -and $v6.Trim() -eq 'dhcp') { Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses -ErrorAction Stop }
                    else {
                        # reset first: setting only IPv4 servers would leave ::1 live on an adapter that had no IPv6 DNS
                        Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses -ErrorAction Stop
                        Set-DnsClientServerAddress -InterfaceIndex $idx -ServerAddresses @($s4 + $s6) -ErrorAction Stop
                    }
                } catch { Write-Warning "DNS of adapter $guid restored in the registry, not applied live: $($_.Exception.Message)" }
            }
            if (-not $KeepSaved) { Remove-Item -Path $key -Recurse -Force -ErrorAction Stop }
        } catch {
            $allOk = $false
            Write-Warning "DNS of adapter $guid not restored: $($_.Exception.Message)"
        }
    }
    foreach ($guid in @($up.Keys)) {
        if ($savedGuids -contains $guid) { continue }
        if (Test-AdaptersSwitched @($guid)) {
            try { Set-DnsClientServerAddress -InterfaceIndex $up[$guid].ifIndex -ResetServerAddresses -ErrorAction Stop }
            catch { $allOk = $false; Write-Warning "DNS of adapter $guid not reset: $($_.Exception.Message)" }
        }
    }
    return $allOk
}

function Enter-DnsEmergency {
    <# AdGuard is not usable: give the adapters their old DNS back (unfiltered beats no internet) and tell the
       watchdog to switch back once AdGuard is healthy. #>
    [void](Restore-AdapterDns -KeepSaved)
    Set-StateValue 'Emergency' '1'
}

function Clear-DnsCacheNow { ipconfig /flushdns | Out-Null }

function Test-SiteBlockInstalled {
    <# True when gb sites was run on this PC: our service exists and adapters have a saved DNS to go back to. #>
    return [bool]((Get-Service AdGuardHome -ErrorAction SilentlyContinue) -and (Get-SavedDnsGuids).Count -gt 0)
}

function Suspend-GameBlock {
    <# gb unblock: previous DNS until $Until. Uses the emergency mode, which the watchdog already knows how to leave. #>
    param([string] $Until)
    if (-not (Test-Paused $Until)) { throw "-PauseUntil '$Until' is not a time in the future." }
    if (-not (Test-SiteBlockInstalled)) { Write-Host 'Sites: not blocked on this PC.'; return }
    $before = Get-StateValue 'UnblockUntil'
    Set-StateValue 'UnblockUntil' $Until
    # an older local watchdog does not know about the pause and would switch back within 5 minutes
    try { Install-Watchdog } catch { Set-StateValue 'UnblockUntil' $before; throw }
    Enter-DnsEmergency
    Clear-DnsCacheNow
    Write-Host 'Sites: unblocked. Restart the browser if a site still does not open.'
}

function Set-AdapterDnsToAdGuard {
    param($Targets)
    foreach ($t in $Targets) {
        Set-DnsClientServerAddress -InterfaceIndex $t.InterfaceIndex -ServerAddresses @('127.0.0.1', '::1')
    }
}

function Get-AdGuardServicePid {
    <# Process id of the running AdGuardHome service, 0 when none. #>
    try {
        $svc = Get-CimInstance Win32_Service -Filter "Name='AdGuardHome'" -ErrorAction Stop
        if ($svc -and $svc.ProcessId) { return [int]$svc.ProcessId }
    } catch { }
    return 0
}

function Get-Port53Owners {
    <# UDP endpoints and listening TCP sockets on port 53 that can answer 127.0.0.1 / ::1: bound to loopback or to the
       wildcard (0.0.0.0 / ::). Objects with LocalAddress, OwningProcess and Loopback ($true for 127.0.0.1 / ::1).
       A student can squat on any of these, so all of them are checked. #>
    $addrs = @('127.0.0.1', '::1', '0.0.0.0', '::')
    $out = @()
    try { $out += @(Get-NetUDPEndpoint -LocalPort 53 -ErrorAction Stop) } catch { }
    try { $out += @(Get-NetTCPConnection -LocalPort 53 -State Listen -ErrorAction Stop) } catch { }
    return @($out | Where-Object { $addrs -contains $_.LocalAddress } | ForEach-Object {
        [pscustomobject]@{ LocalAddress = $_.LocalAddress; OwningProcess = [int]$_.OwningProcess
                           Loopback = ($_.LocalAddress -eq '127.0.0.1' -or $_.LocalAddress -eq '::1') } })
}

function Stop-PortSquatters {
    <# Kills user processes that hold port 53 on loopback (see Test-KillablePortOwner). Returns how many were killed. #>
    $killed = 0
    $svcPid = Get-AdGuardServicePid
    foreach ($procId in @(Get-Port53Owners | ForEach-Object { $_.OwningProcess } | Select-Object -Unique)) {
        try {
            $wp = Get-CimInstance Win32_Process -Filter "ProcessId=$procId" -ErrorAction Stop
            if (-not $wp) { continue }
            $sid = [string](Invoke-CimMethod -InputObject $wp -MethodName GetOwnerSid -ErrorAction Stop).Sid
            if (Test-KillablePortOwner -ProcessId $procId -ServicePid $svcPid -OwnerSid $sid) {
                Stop-Process -Id $procId -Force -ErrorAction Stop
                $killed++
                Write-Warning "Stopped process $($wp.Name) (pid $procId, $($wp.ExecutablePath)) that was holding DNS port 53."
            }
        } catch { Write-Warning "Could not check or stop pid ${procId}: $($_.Exception.Message)" }
    }
    return $killed
}

function Wait-AdGuardHealthy {
    <# True once gb-health.invalid resolves to 0.0.0.0 through 127.0.0.1 AND the AdGuardHome service is running AND
       every loopback port-53 UDP endpoint belongs to that service (a student resolver cannot fake health), within
       $TimeoutSec. #>
    param([int] $TimeoutSec = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        try {
            $r = @(Resolve-DnsName gb-health.invalid -Server 127.0.0.1 -DnsOnly -QuickTimeout -Type A -ErrorAction Stop)
            if ($r | Where-Object { $_.IPAddress -eq '0.0.0.0' }) {
                $svcPid = Get-AdGuardServicePid
                $owners = @(Get-Port53Owners | Where-Object { $_.Loopback })
                if ($svcPid -gt 0 -and $owners.Count -gt 0 -and -not ($owners | Where-Object { $_.OwningProcess -ne $svcPid })) { return $true }
            }
        } catch { }
        if ((Get-Date) -ge $deadline) { return $false }
        Start-Sleep -Seconds 1
    }
}

function Repair-AdGuard {
    <# Last try before giving up on AdGuard (used by gb sites and the watchdog). It may still be loading its rules,
       so wait first; then kill port-53 squatters (a student must not be able to push the PC into unfiltered
       emergency mode) and restart the service, running or hung. True when AdGuard is healthy. #>
    param([int] $TimeoutSec = 30)
    if (Wait-AdGuardHealthy -TimeoutSec $TimeoutSec) { return $true }
    [void](Stop-PortSquatters)
    try { Restart-Service AdGuardHome -Force -ErrorAction Stop } catch { Write-Warning "AdGuardHome restart failed: $($_.Exception.Message)" }
    return (Wait-AdGuardHealthy -TimeoutSec 30)
}

function Get-AdGuardRelease {
    <# Download URL and SHA256 for a version. The pinned version uses the constants; any other takes the hash from
       that release's checksums.txt. #>
    param([string] $Version)
    $base = "https://github.com/AdguardTeam/AdGuardHome/releases/download/$Version"
    $sha = $AdGuardSha256
    if ($Version -ne $AdGuardVersion) {
        $c = (Invoke-WebRequest -Uri "$base/checksums.txt" -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop).Content
        if ($c -is [byte[]]) { $c = [Text.Encoding]::UTF8.GetString($c) }
        $sha = Find-AdGuardZipSha256 $c
        if (-not $sha) { throw "No AdGuardHome_windows_amd64.zip line in $base/checksums.txt" }
    }
    return [pscustomobject]@{ Url = "$base/AdGuardHome_windows_amd64.zip"; Sha256 = $sha }
}

function Get-AdGuardExe {
    <# Downloads the release zip into a work folder inside $AdGuardDir (admin-only), checks its SHA256 (a mismatch
       throws before anything is changed) and returns the path of the extracted AdGuardHome.exe. #>
    param([string] $Version)
    $rel = Get-AdGuardRelease $Version
    $work = "$AdGuardDir\download"
    if (Test-Path $work) { Remove-Item $work -Recurse -Force }
    New-Item -ItemType Directory -Path $work | Out-Null
    Write-Host "$(Get-Date -Format HH:mm:ss) Downloading AdGuard Home $Version"
    Invoke-WebRequest -Uri $rel.Url -OutFile "$work\ag.zip" -UseBasicParsing -TimeoutSec 600 -ErrorAction Stop
    if (-not (Test-FileSha256 -Path "$work\ag.zip" -Expected $rel.Sha256)) {
        Remove-Item $work -Recurse -Force
        throw "AdGuard Home ${Version}: SHA256 does not match, not installed."
    }
    Expand-Archive -Path "$work\ag.zip" -DestinationPath "$work\x" -Force
    $exe = "$work\x\AdGuardHome\AdGuardHome.exe"
    if (-not (Test-Path -LiteralPath $exe)) { throw "AdGuardHome.exe not found in the AdGuard Home $Version zip." }
    return $exe
}

function Install-AdGuardService {
    & "$AdGuardDir\AdGuardHome.exe" -s install -c "$AdGuardDir\AdGuardHome.yaml" -w "$AdGuardDir" --no-check-update | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "AdGuardHome -s install failed (exit code $LASTEXITCODE)." }
}

function Uninstall-AdGuardService {
    if (Get-Service AdGuardHome -ErrorAction SilentlyContinue) { Stop-Service AdGuardHome -Force -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath "$AdGuardDir\AdGuardHome.exe") {
        & "$AdGuardDir\AdGuardHome.exe" -s uninstall | Out-Null
        if ($LASTEXITCODE -ne 0) { Write-Warning "AdGuardHome -s uninstall returned exit code $LASTEXITCODE." }
    }
}

function Write-AdGuardFile {
    param([string] $Path, [string] $Text)
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
}

function Clear-AdGuardFilterCache {
    <# Deletes AdGuard's own copy of the rules (<WorkDir>/data/filters). AdGuard loads that copy at start and re-reads
       our rules file only on its hourly refresh, so without this new sites stay unblocked. Call with the service stopped. #>
    param([string] $WorkDir)
    $cache = Join-Path (Join-Path $WorkDir 'data') 'filters'
    if (Test-Path -LiteralPath $cache) { Remove-Item -LiteralPath $cache -Recurse -Force -ErrorAction Stop }
}

function Update-AdGuard {
    <# Brings the AdGuard Home service to the wanted exe, rules and config; writes files and restarts the service
       only when something changed. Hashes are of OUR generated texts, never of the yaml on disk (AdGuard rewrites
       that file itself). Returns after the service answers; throws if it does not. #>
    param([string] $Version, [string] $RulesText, [string] $YamlText)
    $exePath = "$AdGuardDir\AdGuardHome.exe"; $rulesPath = "$AdGuardDir\gb-rules.txt"; $yamlPath = "$AdGuardDir\AdGuardHome.yaml"
    $installed = ''; if (Test-Path -LiteralPath $exePath) { $installed = Get-StateValue 'AdGuardVersion' }
    $newExe = $null
    if (Test-NeedsAdGuardInstall -InstalledVersion $installed -WantedVersion $Version) { $newExe = Get-AdGuardExe $Version }

    $rulesHash = Get-TextSha256 $RulesText; $yamlHash = Get-TextSha256 $YamlText
    $changed = ($null -ne $newExe) -or
        ((Get-StateValue 'RulesHash') -ne $rulesHash) -or ((Get-StateValue 'ConfigHash') -ne $yamlHash) -or
        -not (Test-Path -LiteralPath $rulesPath) -or -not (Test-Path -LiteralPath $yamlPath)
    $svc = Get-Service AdGuardHome -ErrorAction SilentlyContinue

    if ($changed) {
        if ($svc -and $svc.Status -ne 'Stopped') { Stop-Service AdGuardHome -ErrorAction Stop }
        if ($newExe) {
            for ($i = 1; ; $i++) {   # the old exe stays locked for a moment after the service stopped
                try { Copy-Item -LiteralPath $newExe -Destination $exePath -Force -ErrorAction Stop; break }
                catch [System.IO.IOException] {
                    if ($i -ge 10) { throw "AdGuardHome.exe could not be replaced: $($_.Exception.Message)" }
                    Start-Sleep -Seconds 1
                }
            }
        }
        Write-AdGuardFile $rulesPath $RulesText
        try { Clear-AdGuardFilterCache -WorkDir $AdGuardDir }   # failing here keeps the old rules, not the PC offline
        catch { Write-Warning "AdGuard filter cache not cleared, new sites apply within an hour: $($_.Exception.Message)" }
        Write-AdGuardFile $yamlPath $YamlText      # before the first install, so the setup wizard never starts
        if (-not $svc) { Install-AdGuardService }
        Write-Host "AdGuard Home $Version configured."
    }
    $svc = Get-Service AdGuardHome -ErrorAction Stop
    if ($svc.Status -ne 'Running') { [void](Stop-PortSquatters); Start-Service AdGuardHome -ErrorAction Stop }
    if (-not (Wait-AdGuardHealthy)) {
        [void](Stop-PortSquatters)
        if (-not (Wait-AdGuardHealthy)) { throw 'AdGuard not answering, DNS not switched' }
    }
    if ($changed) {
        Set-StateValue 'RulesHash' $rulesHash; Set-StateValue 'ConfigHash' $yamlHash; Set-StateValue 'AdGuardVersion' $Version
    }
    if ($newExe) { Remove-Item "$AdGuardDir\download" -Recurse -Force -ErrorAction SilentlyContinue }
}

# --- watchdog ---

function Test-WatchdogScriptText {
    <# True when $Text parses without errors and defines Invoke-Watchdog. #>
    param([string] $Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $errors = $null
    [void][Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$errors)
    return (-not $errors -and $Text.Contains('function Invoke-Watchdog'))
}

function Get-SelfScriptText {
    <# The full text of this script: the running copy when it is usable, else a download from $ScriptUrl. Throws if neither is. #>
    if (Test-WatchdogScriptText $script:SelfText) { return [string]$script:SelfText }
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $t = Invoke-RestMethod -UseBasicParsing -TimeoutSec 60 -Uri $ScriptUrl
    if (-not (Test-WatchdogScriptText ([string]$t))) { throw "The script text from $ScriptUrl is not usable for the watchdog." }
    return [string]$t
}

function Install-Watchdog {
    <# Writes the full script next to AdGuard (only when it changed) and registers the SYSTEM task "GameBlockWatchdog":
       at startup and every 5 minutes. The local copy runs offline, and also is the fallback of the daily task. #>
    Initialize-SecureDir $AdGuardDir
    $path = "$AdGuardDir\gb-watchdog.ps1"
    $text = Get-SelfScriptText
    $same = $false
    if (Test-Path -LiteralPath $path -PathType Leaf) { try { $same = [string]::Equals([IO.File]::ReadAllText($path), $text, [StringComparison]::Ordinal) } catch { } }
    if (-not $same) { [IO.File]::WriteAllText($path, $text, [Text.UTF8Encoding]::new($true)) }   # BOM: 5.1 reads non-ASCII right

    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument (Get-WatchdogTaskCommand $path)
    $boot = New-ScheduledTaskTrigger -AtStartup
    $boot.Delay = 'PT1M'   # let the AdGuard service load its rules before the first check
    # 5.1 needs RepetitionDuration with RepetitionInterval; [TimeSpan]::MaxValue is rejected by Register-ScheduledTask
    $every = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -ExecutionTimeLimit (New-TimeSpan -Minutes 4) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName 'GameBlockWatchdog' -Action $action -Trigger @($boot, $every) -Settings $settings `
        -Principal $principal -Description 'Keeps DNS working: restarts AdGuard Home, falls back to the previous DNS if it fails' -Force | Out-Null
    Write-Host "Watchdog installed: task 'GameBlockWatchdog' runs at startup and every 5 minutes." -ForegroundColor Green
}

function Write-WatchdogLog {
    <# One timestamped line in watchdog.log; the file moves to watchdog.log.1 when it is over 1 MB. #>
    param([string] $Message)
    if ($script:WatchdogLogOk -eq $false) { return }   # the log folder could not be secured
    $log = "$LogDir\watchdog.log"
    # never write through a link (SYSTEM would write wherever it points): delete the link itself, not its target
    foreach ($p in @($log, "$log.1")) {
        $attr = $null; try { $attr = [IO.File]::GetAttributes($p) } catch { }
        if ($null -ne $attr -and ($attr -band [IO.FileAttributes]::ReparsePoint)) {
            if ($attr -band [IO.FileAttributes]::Directory) { [IO.Directory]::Delete($p) } else { [IO.File]::Delete($p) }
        }
    }
    if ((Test-Path -LiteralPath $log) -and (Get-Item -LiteralPath $log).Length -gt 1MB) { Move-Item -LiteralPath $log -Destination "$log.1" -Force }
    Add-Content -LiteralPath $log -Value "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $Message" -Encoding UTF8
}

function Test-ResolvesA {
    <# True when github.com has an A record from $Server. #>
    param([string] $Server)
    if (-not $Server) { return $false }
    try { return [bool]@(Resolve-DnsName github.com -Server $Server -DnsOnly -QuickTimeout -Type A -ErrorAction Stop | Where-Object { $_.Type -eq 'A' }).Count }
    catch { return $false }
}

function Invoke-Watchdog {
    <# One local pass: never downloads anything, logs only when something happens. #>
    if (-not (Test-Path $StateKey)) { return }   # gb was never installed here

    # 0. gb unblock: keep the previous DNS until its end time, then go on as after an emergency
    $until = Get-StateValue 'UnblockUntil'
    if (Test-Paused $until) {
        if (Test-AdaptersSwitched (Get-SavedDnsGuids)) { Enter-DnsEmergency }   # a run that started before the pause switched back
        return
    }
    if ($until) { Set-StateValue 'UnblockUntil' ''; Write-WatchdogLog 'gb unblock is over' }

    $killed = Stop-PortSquatters
    if ($killed -gt 0) { Write-WatchdogLog "stopped $killed user process(es) holding port 53" }

    # 1. school DNS changed -> new config
    $targets = @(Get-AdapterDnsTargets)
    $upstream = Get-DhcpUpstream $targets   # no @(): it would wrap the array in another one
    if ($upstream.Count -eq 0) { $upstream = ConvertFrom-DhcpNameServer (Get-StateValue 'Upstream') }
    $saved = Get-StateValue 'Upstream'
    if ($upstream.Count -gt 0 -and ($upstream -join ',') -ne $saved) {
        $yaml = (New-AdGuardYaml -Upstream $upstream -User $AdGuardUser -PasswordHash $AdGuardPasswordHash -RulesPath "$AdGuardDir\gb-rules.txt") + "`n"
        Write-AdGuardFile "$AdGuardDir\AdGuardHome.yaml" $yaml
        Set-StateValue 'ConfigHash' (Get-TextSha256 $yaml)
        Set-StateValue 'Upstream' ($upstream -join ',')
        Restart-Service AdGuardHome -Force -ErrorAction SilentlyContinue
        $ok = Wait-AdGuardHealthy -TimeoutSec 30
        Write-WatchdogLog "upstream changed to $($upstream -join ','), AdGuard restarted (healthy: $ok)"
    }

    # 2. checks
    $health = $false; try { $health = [bool](Wait-AdGuardHealthy -TimeoutSec 3) } catch { }
    $via = Test-ResolvesA '127.0.0.1'
    $direct = Test-ResolvesA ([string]($upstream | Select-Object -First 1))
    $emergency = ((Get-StateValue 'Emergency') -eq '1')
    $fails = 0; [void][int]::TryParse((Get-StateValue 'UpstreamFails'), [ref]$fails)

    # 3. act
    $action = Get-WatchdogAction -Health $health -ViaAdGuard $via -Direct $direct -UpstreamFails $fails -Emergency $emergency
    switch ($action) {
        'None' { if ($via) { Set-StateValue 'UpstreamFails' '0' } }
        'Restore' {
            Save-AdapterDns $targets   # adapters plugged in during the emergency keep their own DNS for later restores
            Set-AdapterDnsToAdGuard $targets
            Set-StateValue 'Emergency' '0'; Set-StateValue 'UpstreamFails' '0'
            $emergency = $false
            Clear-DnsCacheNow   # addresses of blocked sites looked up without the filter
            Write-WatchdogLog 'AdGuard is healthy again: DNS switched back to it'
        }
        'RefreshUpstream' {
            Set-StateValue 'UpstreamFails' ([string]($fails + 1))
            Restart-Service AdGuardHome -Force -ErrorAction SilentlyContinue
            Write-WatchdogLog "AdGuard answers but cannot resolve (fail $($fails + 1)): service restarted"
        }
        'Restart' {
            Write-WatchdogLog 'AdGuard is not healthy: repairing'
            $health = [bool](Repair-AdGuard -TimeoutSec 30)
            if (-not $health -and $direct -and -not $emergency) {
                Enter-DnsEmergency; $emergency = $true
                Write-WatchdogLog 'emergency: DNS restored to previous servers (unfiltered)'
            }
        }
        'Emergency' {
            if (-not $emergency) {
                Enter-DnsEmergency; $emergency = $true
                Write-WatchdogLog 'emergency: AdGuard cannot resolve, DNS restored to previous servers (unfiltered)'
            }
        }
    }

    # 4. new adapters (USB Ethernet etc.), only while AdGuard is usable
    if (-not $emergency -and $health) {
        $new = @($targets | Where-Object { -not (Test-PointsToLoopback (Get-AdapterRegValue $_.InterfaceGuid 'Tcpip' 'NameServer')) })
        if ($new.Count -gt 0) {
            Save-AdapterDns $new
            Set-AdapterDnsToAdGuard $new
            Write-WatchdogLog "switched new adapter(s) to AdGuard: $(($new | ForEach-Object { $_.Name }) -join ', ')"
        }
    }
}

function Remove-OldHostsBlock {
    <# Removes the old GAME-BLOCK section from hosts. Returns $true when hosts was changed (the caller flushes DNS once). #>
    $current = @(Get-Content -Path $HostsPath -ErrorAction Stop)
    if ($current -notcontains $MarkerBegin) { return $false }
    Write-HostsFile -Path $HostsPath -Lines (Remove-BlockSection $current)
    Write-Host 'Old hosts block removed.'
    return $true
}

function Remove-TldBlock {
    <# Removes our old NRPT zone rules (tagged with $TldComment; rules made by anyone else are never touched).
       Returns $true when rules were removed. #>
    try {
        $ours = @(Get-DnsClientNrptRule | Where-Object { $_.Comment -eq $TldComment })
        foreach ($r in $ours) { Remove-DnsClientNrptRule -Name $r.Name -Force | Out-Null }
        if ($ours.Count) { Write-Host 'Old zone rules (NRPT) removed.' }
        return ($ours.Count -gt 0)
    } catch { Write-Warning "Zone rules not removed: $($_.Exception.Message)"; return $false }
}

function Invoke-GameBlock {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) { throw 'Run PowerShell as Administrator.' }

    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'   # the progress bar makes Invoke-WebRequest much slower in 5.1

    if ($Remove) {
        Uninstall-WatchdogTask
        Uninstall-GameBlockTask
        if (Test-Path $StateKey) { [void](Restore-AdapterDns) }
        Uninstall-AdGuardService
        # the exe stays locked for a moment after the service stopped
        for ($i = 1; (Test-Path -LiteralPath $AdGuardDir) -and $i -le 10; $i++) {
            try { Remove-Item -LiteralPath $AdGuardDir -Recurse -Force -ErrorAction Stop }
            catch { if ($i -eq 10) { Write-Warning "$AdGuardDir not removed: $($_.Exception.Message)" } else { Start-Sleep -Seconds 1 } }
        }
        if ((Get-SavedDnsGuids).Count -eq 0) { Remove-Item -Path $StateKey -Recurse -Force -ErrorAction SilentlyContinue }
        else { Write-Warning 'Some adapters could not be restored; their saved DNS is kept in the state key.' }
        [void](Remove-OldHostsBlock); [void](Remove-TldBlock)
        if (-not $SkipBrowserPolicy) { Set-BrowserDohPolicy -Restore; Set-BrowserExtensionPolicy -Restore }
        ipconfig /flushdns | Out-Null
        Write-Host 'Game block removed, DNS settings restored.' -ForegroundColor Green
        return
    }

    if ($PauseUntil) { Suspend-GameBlock $PauseUntil; return }
    if ($FromTask -and (Test-Paused (Get-StateValue 'UnblockUntil'))) {
        Write-Host 'gb unblock is active: nothing changed, the lists are updated on the next run.'
        return
    }

    if ($RequestedAdGuardVersion -and -not (Test-AdGuardVersionFormat $RequestedAdGuardVersion)) {
        throw "-AdGuardVersion '$RequestedAdGuardVersion' is not a release tag like v1.2.3."
    }

    # 0. a dead AdGuard from an earlier run must not cut off the internet we need for the downloads.
    #    Only helps when this script is already running (local copy, see Get-TaskCommand); between runs the
    #    watchdog task (offline, local copy) is what recovers a PC whose AdGuard died.
    $savedAtStart = Get-SavedDnsGuids
    if ($savedAtStart.Count -gt 0 -and (Test-AdaptersSwitched $savedAtStart) -and -not (Repair-AdGuard -TimeoutSec 5)) {
        Write-Warning 'AdGuard is not answering: DNS restored to previous servers (unfiltered) until it recovers.'
        Enter-DnsEmergency
    }

    # 1. lists -> rules; any failure here changes nothing
    $attempts = 1; if ($FromTask) { $attempts = 10 }
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($url in $ListUrl) {
        Write-Host "$(Get-Date -Format HH:mm:ss) Downloading list: $url"
        $lines.AddRange([string[]]((Get-ListText -Url $url -Attempts $attempts) -split "`r?`n"))
    }
    $lines.AddRange([string[]]$Extra)
    $allow = @()
    if ($AllowUrl) {
        Write-Host "Downloading exceptions: $AllowUrl"
        $allow = (Get-ListText -Url $AllowUrl -Attempts $attempts) -split "`r?`n"
    }
    $zones = @()
    if ($TldUrl) {
        Write-Host "$(Get-Date -Format HH:mm:ss) Downloading blocked zones: $TldUrl"
        $zones = ConvertTo-TldNamespaces ((Get-ListText -Url $TldUrl -Attempts $attempts) -split "`r?`n")
    }
    $extensionIds = @()
    if (-not $SkipBrowserPolicy) {
        Write-Host "Downloading allowed browser extensions: $ExtensionAllowUrl"
        $extensionIds = ConvertTo-ExtensionIds ((Get-ListText -Url $ExtensionAllowUrl -Attempts $attempts) -split "`r?`n")
    }
    Write-Host "$(Get-Date -Format HH:mm:ss) Processing..."
    $rules = ConvertTo-AdGuardRules -Lines $lines.ToArray() -Allow $allow -Zones $zones
    $domainCount = 0
    foreach ($r in $rules) { if ($r.StartsWith('||')) { $domainCount++ } }
    $domainCount -= ($zones.Count + 1)   # zone rules and the health rule are not list domains
    if ($domainCount -lt $MinExpectedDomains) {
        throw "Only $domainCount domains parsed - list looks broken, nothing changed."
    }

    # 2. upstream: DHCP DNS of the active adapters, else the last one that worked
    $targets = @(Get-AdapterDnsTargets)
    $upstream = Get-DhcpUpstream $targets   # no @(): it would wrap the array in another one
    if ($upstream.Count -eq 0) { $upstream = ConvertFrom-DhcpNameServer (Get-StateValue 'Upstream') }
    if ($upstream.Count -eq 0) { throw 'No DNS server from DHCP known; DNS not switched.' }

    # 3. install / update AdGuard (files only when changed)
    $version = $AdGuardVersion; if ($RequestedAdGuardVersion) { $version = $RequestedAdGuardVersion }
    try {
    Initialize-SecureDir $AdGuardDir
    $yaml = (New-AdGuardYaml -Upstream $upstream -User $AdGuardUser -PasswordHash $AdGuardPasswordHash -RulesPath "$AdGuardDir\gb-rules.txt") + "`n"
    Update-AdGuard -Version $version -RulesText (($rules -join "`n") + "`n") -YamlText $yaml
    Set-StateValue 'Upstream' ($upstream -join ',')

    # 4. switch the adapters, remove the old block (one flush)
    if ($FromTask -and (Test-Paused (Get-StateValue 'UnblockUntil'))) {   # gb unblock was run while the lists were downloading
        Write-Host 'gb unblock is active: DNS not switched.'
        return
    }
    Save-AdapterDns $targets
    Set-StateValue 'UnblockUntil' ''   # gb sites ends gb unblock
    Set-AdapterDnsToAdGuard $targets
    Set-StateValue 'Emergency' '0'; Set-StateValue 'UpstreamFails' '0'
    } catch {
        $msg = $_.Exception.Message
        if ((Get-SavedDnsGuids).Count -gt 0 -and -not (Repair-AdGuard -TimeoutSec 5)) {
            Write-Warning "AdGuard failed: $msg. DNS restored to previous servers (unfiltered) until it recovers."
            Enter-DnsEmergency
        }
        throw
    }
    $flush = $false
    if (Remove-OldHostsBlock) { $flush = $true }
    if (Remove-TldBlock)      { $flush = $true }
    if ($flush) { ipconfig /flushdns | Out-Null }
    if (-not $SkipBrowserPolicy) { Set-BrowserDohPolicy; Set-BrowserExtensionPolicy -AllowIds $extensionIds }

    if ($FromTask)         { }                          # the task must not re-register itself
    elseif ($NoAutoUpdate) { Uninstall-GameBlockTask }
    else                   { Install-GameBlockTask }
    # after the daily task, so a failure here cannot leave the PC without it; loud, because without the watchdog a
    # crashed AdGuard is not recovered until the next run
    try { Install-Watchdog } catch { Write-Warning "WATCHDOG NOT INSTALLED: $($_.Exception.Message). Run gb sites again." ; throw }

    Write-Host "Blocking $domainCount domains and $($zones.Count) zones through AdGuard Home $version." -ForegroundColor Green
    if (-not $FromTask) { Write-Host 'Done. Restart browsers to apply.' -ForegroundColor Green }
}

# Run unless dot-sourced (tests dot-source the file to load the functions only).
if ($MyInvocation.InvocationName -ne '.') {
    if ($Watchdog) {
        # the task must never fail loudly, and never downloads anything
        # an unsafe log folder must not stop the recovery itself: run without a log then
        $script:WatchdogLogOk = $true
        try { Initialize-SecureDir $LogDir } catch { $script:WatchdogLogOk = $false }
        try { Invoke-Watchdog }
        catch { try { Write-WatchdogLog "error: $($_.Exception.Message)" } catch { } }
        exit 0
    }
    if ($FromTask) {
        # an unsafe log folder must not stop the block update itself: run without a log then
        $logOk = $true
        try { Initialize-LogDir } catch { $logOk = $false; Write-Warning "Log disabled: $($_.Exception.Message)" }
        if ($logOk) { Start-Transcript -Path "$LogDir\last-run.log" -Force | Out-Null }
        try { Invoke-GameBlock } finally { if ($logOk) { Stop-Transcript | Out-Null } }
    } else {
        Invoke-GameBlock
    }
}
