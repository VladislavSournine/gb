# AdGuard Home site blocking (Windows) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** `gb sites` installs and keeps running a local AdGuard Home DNS filter instead of the big hosts file. A local watchdog makes sure the PC never stays without DNS.

**Architecture:** Everything stays in `block-games.ps1`, because it runs standalone via `irm`. Pure functions (rules, yaml, DHCP parsing, watchdog decision, hashing) are unit-tested by dot-sourcing. The Windows-only side (service, adapters, tasks) is thin orchestration on top of them. The watchdog is the same script saved locally to `C:\Program Files\AdGuardHome\gb-watchdog.ps1` and run with `-Watchdog` by the task `GameBlockWatchdog`, so it never needs the network.

**Tech Stack:** Windows PowerShell 5.1 (tests run with `pwsh` on macOS), AdGuard Home v1.0.0, no modules.

**Spec:** `docs/superpowers/specs/2026-11-28-adguard-windows-design.md`. Contract (frozen): `docs/plans/adguard-windows-contract.md`.

## Global Constraints

- Must run on Windows PowerShell 5.1: no `??`, no ternary, no `-Parallel`, no pipelines on ~80k items, and TLS 1.2 set before any download.
- AdGuard Home `v1.0.0`, asset `AdGuardHome_windows_amd64.zip`, SHA256 `538f3863db11a054087e8b31eb7417a2c4b09a4cb689e29d59a49105dad45521`, service name `AdGuardHome`, `schema_version: 35`.
- Install dir `C:\Program Files\AdGuardHome`; rules file `gb-rules.txt` and watchdog `gb-watchdog.ps1` both in it; state in `HKLM:\SOFTWARE\GameBlock` (subkey `SavedDns`); logs in `C:\ProgramData\GameBlock` (secured with the existing `Initialize-SecureDir`).
- DNS listens on `127.0.0.1` and `::1`, port 53; HTTP on `127.0.0.1:3000`; `filters_update_interval: 1`; health rule `||gb-health.invalid^`.
- Protected zones are never blocked: `com net org ua edu gov` (existing `$ProtectedTlds`).
- There are no modes. Hosts/NRPT are cleanup-only; `-NoWww` is removed.
- The secure-folder functions stay byte-identical with `block-apps.ps1` (an existing test enforces it).
- Code and comments are in English; README text is in Ukrainian, matching the existing style.
- Tests use the existing dependency-free `Assert-Equal` pattern. Run: `pwsh -NoProfile -File tests/block-games.tests.ps1`.

## Review Focus

1. **PC boots before Wi-Fi is up.** The watchdog sees no network at all and must not flip into emergency mode or restart in a loop. Test `watchdog: network down -> None` (Task 2).
2. **Task re-runs with nothing changed.** No service restart and no file rewrite. Test `rules: same input same text` (Task 1) plus `Test-SameText` (Task 1).
3. **Adapter had static DNS before the switch.** `-Remove` and emergency mode restore exactly that, not DHCP. Test `saved dns round-trip` (Task 2).
4. **A domain allowed inside a blocked zone** (`kinogo.ru` allowed, zone `.ru` blocked) must open. Real AdGuard integration test `allow beats zone` (Task 3).
5. **A broken list download or a GitHub outage during the daily run** must leave the installed AdGuard, the rules and DNS untouched. Test `install: pinned already installed -> no download` (Task 4) plus the existing minimum-100-domains check (Task 1).

---

### Task 1: Rule building

**Files:**
- Modify: `block-games.ps1`. Add `ConvertTo-AdGuardRules` and `Test-SameText`; keep `ConvertTo-CleanDomain`, `Test-Allowed`, `ConvertTo-TldNamespaces`.
- Test: `tests/block-games.tests.ps1`

**Interfaces:**
- Produces: `ConvertTo-AdGuardRules -Lines [string[]] -Allow [string[]] -Zones [string[]]` → `[string[]]`. Zones arrive in the `.ru` form from `ConvertTo-TldNamespaces`. Output order: block rules (ordinal sort), then zone rules, then `@@` rules, then `||gb-health.invalid^`.
- Produces: `Test-SameText -Path [string] -Lines [string[]]` → `[bool]`. True when the file exists with exactly these lines.

- [ ] **Step 1: Write failing tests**
```powershell
Assert-Equal 'rules: contract example' @('||friv.com^','||ru^','@@||youtube.com^','||gb-health.invalid^') `
  (ConvertTo-AdGuardRules -Lines @('friv.com','FRIV.com','m.youtube.com') -Allow @('youtube.com') -Zones @('.ru'))
Assert-Equal 'rules: urls cleaned, no www added' @('||friv.com^','||gb-health.invalid^') (ConvertTo-AdGuardRules -Lines @('https://FRIV.com/x','# c','1.2.3.4') -Allow @() -Zones @())
Assert-Equal 'rules: same input same text' (ConvertTo-AdGuardRules -Lines @('b.com','a.com') -Allow @() -Zones @()) (ConvertTo-AdGuardRules -Lines @('a.com','b.com') -Allow @() -Zones @())
Assert-Equal 'rules: custom-block all valid' $true ((ConvertTo-AdGuardRules -Lines (Get-Content "$PSScriptRoot/../custom-block.txt") -Allow @() -Zones @()) -contains '||tiktok.com^')
$tmp = Join-Path ([IO.Path]::GetTempPath()) "gb-test-$PID"; New-Item -ItemType Directory $tmp -Force | Out-Null
Assert-Equal 'sametext: missing file' $false (Test-SameText -Path "$tmp/none.txt" -Lines @('a'))
```
Add one equal-file case and one different-file case.

- [ ] **Step 2: Run, expect FAIL** (`ConvertTo-AdGuardRules` not recognized).
- [ ] **Step 3: Implement.** Use HashSet plus `[Array]::Sort` with an ordinal comparer, no pipelines, the same as `Get-BlockEntries`. Allowed domains are skipped via `Test-Allowed`, and each allowed domain is emitted once as `@@||d^`.
- [ ] **Step 4: Run the whole suite, expect PASS.**
- [ ] **Step 5: Commit** `feat(sites): build AdGuard rules from lists, allow list and zones`.

### Task 2: Watchdog and system helpers (pure)

**Files:**
- Modify: `block-games.ps1`
- Test: `tests/block-games.tests.ps1`

**Interfaces:**
- Produces, as in contract items 3, 5, 5b and 6: `ConvertFrom-DhcpNameServer -Values [string[]]` → `[string[]]`; `Get-WatchdogAction -Health -ViaAdGuard -Direct [bool] -UpstreamFails [int] -Emergency [bool]` → `[string]`; `Test-KillablePortOwner -ProcessId [int] -ServicePid [int] -OwnerSid [string]` → `[bool]`; `Test-FileSha256 -Path -Expected` → `[bool]`.
- Produces: `ConvertTo-SavedDns -Servers [string[]]` → `[string]` (`'dhcp'` for an empty list, otherwise comma-joined) and `ConvertFrom-SavedDns -Value [string]` → `[string[]]` (empty for `'dhcp'`).

- [ ] **Step 1: Write failing tests.** Cover every row of contract item 5, including `Assert-Equal 'watchdog: network down -> None' 'None' (Get-WatchdogAction -Health $true -ViaAdGuard $false -Direct $false -UpstreamFails 5 -Emergency $false)`, `'RefreshUpstream'` at UpstreamFails 1 and `'Emergency'` at 2, `'Restore'` when emergency and healthy, `'Restart'` when Health is false. DHCP: the contract example plus `'::1'`, `'127.0.0.1'` and `'junk'` dropped, comma-separated input, `$null` input → empty. Port owner: see contract 5b (service PID, system SIDs, empty SID → false; user SID → true, even for a renamed exe). SHA: a temp file with known content (`'abc'` without newline = `ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad`), with an upper-case expected value → true, and a wrong value → false. Saved DNS round-trip: `@()` ↔ `'dhcp'` and `@('1.1.1.1','8.8.8.8')` ↔ `'1.1.1.1,8.8.8.8'`.
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement.** Validate IPs with `[Net.IPAddress]::TryParse` and keep IPv4 only. For SHA use `Get-FileHash -Algorithm SHA256`.
- [ ] **Step 4: Run, expect PASS.**
- [ ] **Step 5: Commit** `feat(sites): watchdog decision and DNS/port/hash helpers`.

### Task 3: AdGuard config (`New-AdGuardYaml`), checked against real AdGuard

**Files:**
- Modify: `block-games.ps1`. Add constants `$AdGuardVersion`, `$AdGuardSha256`, `$AdGuardDir`, `$AdGuardUser = 'gb'`, `$AdGuardPasswordHash`, and the function `New-AdGuardYaml`.
- Test: `tests/block-games.tests.ps1` (text checks); create `tests/adguard-integration.tests.ps1` (optional, runs only when `$env:ADGUARD_EXE` points to an AdGuard binary; skips with an INFO line otherwise, like `GAMEBLOCK_LIST_FILE`).

**Interfaces:**
- Produces: `New-AdGuardYaml -Upstream [string[]] -User [string] -PasswordHash [string] -RulesPath [string] [-DnsPort 53] [-HttpAddress '127.0.0.1:3000'] [-BindHosts @('127.0.0.1','::1')]` → `[string]`. The last three parameters exist so the integration test can use unprivileged ports on macOS.

- [ ] **Step 1: Get the reference yaml.** In the scratchpad, download `AdGuardHome_darwin_arm64.zip` v1.0.0, start it with `-w <tmp> --no-check-update -c <tmp>/a.yaml`, finish the wizard via `POST /control/install/configure` (web 127.0.0.1:3001, dns 127.0.0.1:5354), and keep the resulting yaml as the shape to follow. Not committed.
- [ ] **Step 2: Generate the password hash once:** `htpasswd -nbBC 10 gb "$(openssl rand -base64 32)" | cut -d: -f2`. Paste it into `$AdGuardPasswordHash` and never store the password.
- [ ] **Step 3: Write failing text tests:** contains `schema_version: 35`; `bind_hosts` lists `127.0.0.1` and `::1`; `port: 53`; `address: 127.0.0.1:3000`; each upstream listed under `upstream_dns`; the filter `url:` equals RulesPath and the rules path is listed in `safe_fs_patterns`; `protection_enabled: true`; `filtering_enabled: true`; `filters_update_interval: 1`; two calls give identical text; quote paths in single quotes, so `C:\Program Files\...` stays literal.
- [ ] **Step 4: Write the integration test** (against the darwin binary in Step 1). It writes a rules file from `ConvertTo-AdGuardRules -Lines @('friv.com') -Allow @('kinogo.ru') -Zones @('.ru')` and a yaml with `-DnsPort 5354 -HttpAddress 127.0.0.1:3001 -BindHosts @('127.0.0.1')`, starts AdGuard and resolves via `dig @127.0.0.1 -p 5354` (or `Resolve-DnsName` on Windows):
  - `friv.com`, `www.friv.com`, `any.ru` and `gb-health.invalid` → `0.0.0.0`;
  - `kinogo.ru` and `github.com` → not `0.0.0.0` (name `allow beats zone`).

  Stop the process at the end.
- [ ] **Step 5: Implement `New-AdGuardYaml`.** Use a here-string template from the Step 1 shape, with only the keys that differ from the defaults plus the ones above. The query log stays on with `interval: 24h`; statistics stay on.
- [ ] **Step 6: Run both test files** (`ADGUARD_EXE=<path> pwsh -File tests/adguard-integration.tests.ps1`), expect PASS. If `||ru^` or `@@` does not behave as expected, STOP and report: that is a design question.
- [ ] **Step 7: Commit** `feat(sites): AdGuard config generator + integration test`.

### Task 4: Install, switch DNS, migrate, remove (orchestration)

**Files:**
- Modify: `block-games.ps1`:
  - Add the parameters `-AdGuardVersion` and `-Watchdog` (used in Task 5); drop `-NoWww`.
  - Rewrite `Invoke-GameBlock`.
  - Delete `Get-BlockEntries`, `ConvertTo-HostsLines`, `Add-BlockSection`, `Get-BlockSectionEntries` and `Test-TldBlockActive`, plus the `$WwwSuffixLabels` constant.
  - Reduce `Set-TldBlock` to `Remove-TldBlock`, which removes our NRPT rules only.
- Modify: `tests/block-games.tests.ps1`. Remove the tests of the deleted functions; keep the cleaning, zone and section-removal tests.

**Interfaces:**
- Consumes: Tasks 1–3.
- Produces: `Test-NeedsAdGuardInstall -InstalledVersion [string] -WantedVersion [string]` → `[bool]` (pure, tested); `Install-AdGuard -Version -Sha256`; `Get-AdapterDnsTargets` → active adapters (`Get-NetAdapter -Physical | ? Status -eq Up` plus any up adapter with IPv4); `Save-AdapterDns` / `Restore-AdapterDns` (registry `SavedDns\<InterfaceGuid>`, saved only if not yet saved); `Set-AdapterDnsToAdGuard` (IPv4 `127.0.0.1`, IPv6 `::1`); `Get-DhcpUpstream` (reads `DhcpNameServer` of the target adapters via `ConvertFrom-DhcpNameServer`); `Remove-OldHostsBlock` (`Remove-BlockSection` + `Write-HostsFile`, only when the section exists, then one `ipconfig /flushdns`).

- [ ] **Step 1: Write failing tests** for `Test-NeedsAdGuardInstall`: same version → false (`install: pinned already installed -> no download`), different → true, empty installed → true. Also check that the script has no `-NoWww` parameter: `(Get-Command ConvertTo-AdGuardRules)` loads, and `[scriptblock]::Create((Get-Content block-games.ps1 -Raw))` parses.
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement `Install-AdGuard`.**
  - Download to a temp folder and run `Test-FileSha256`; on a mismatch, throw before touching anything.
  - Stop the service if it exists, extract with `Expand-Archive` (the zip contains `AdGuardHome\AdGuardHome.exe`) into `$AdGuardDir`, then run `-s install` if there is no service and start it.
  - Write the installed version to `HKLM:\SOFTWARE\GameBlock\AdGuardVersion`.
  - With `-AdGuardVersion` given, take the SHA from that release's `checksums.txt` (line ending `./AdGuardHome_windows_amd64.zip`) instead of the constant.
- [ ] **Step 4: Implement `Invoke-GameBlock`, in this order:**
  1. Admin check.
  2. Download the lists, allow list and zones (existing retry logic). Build the rules and throw if there are fewer than `$MinExpectedDomains`.
  3. Get the upstream from DHCP. If it is empty and nothing is in the current yaml, throw: first switch without DHCP DNS.
  4. Install or upgrade AdGuard if needed.
  5. Write `gb-rules.txt` and `AdGuardHome.yaml` only when they differ (`Test-SameText`), and restart the service if either changed.
  6. Wait up to 20 s for `gb-health.invalid` to resolve to `0.0.0.0` via `127.0.0.1`. If it never does, throw "AdGuard not answering, DNS not switched".
  7. Save and switch the adapter DNS.
  8. `Remove-OldHostsBlock`, then `Remove-TldBlock`.
  9. `Set-BrowserDohPolicy`, then install the watchdog (Task 5).
  10. Install the `GameBlock` task (unchanged) unless `-FromTask` or `-NoAutoUpdate`.
- [ ] **Step 5: Implement `-Remove`.** Unregister the watchdog task and `GameBlock`, restore the adapter DNS, stop the service and run `-s uninstall`, delete `$AdGuardDir` and the `HKLM:\SOFTWARE\GameBlock` key, then do the old cleanup (hosts section, NRPT) and restore the DoH policy.
- [ ] **Step 6: Run the suite, expect PASS**, plus a parse check of the whole script.
- [ ] **Step 7: Commit** `feat(sites): gb sites installs AdGuard Home, switches DNS, removes hosts/NRPT block`.

### Task 5: Watchdog runtime and task

**Files:**
- Modify: `block-games.ps1`
- Test: `tests/block-games.tests.ps1`

**Interfaces:**
- Consumes: `Get-WatchdogAction`, `Test-KillablePortOwner`, `ConvertFrom-DhcpNameServer`, the adapter functions, and `New-AdGuardYaml` (Tasks 2–4).
- Produces: `Get-WatchdogTaskCommand -Path [string]` → `[string]` (pure, tested); `Install-Watchdog` (writes the running script's own text, captured at the top of the script as `$script:SelfText = $MyInvocation.MyCommand.ScriptBlock.ToString()`, to `$AdGuardDir\gb-watchdog.ps1`; if empty, downloads `$ScriptUrl`; registers the task `GameBlockWatchdog` as SYSTEM, at startup + every 5 min); `Invoke-Watchdog` (one pass, logs to `C:\ProgramData\GameBlock\watchdog.log`, rotates over 1 MB).

- [ ] **Step 1: Write failing tests.**
  - `Get-WatchdogTaskCommand 'C:\Program Files\AdGuardHome\gb-watchdog.ps1'` contains `-File "C:\Program Files\AdGuardHome\gb-watchdog.ps1"`, contains `-Watchdog` and `-NoProfile`, and has no `Invoke-RestMethod`: the watchdog works offline.
  - The full script text, run through `[scriptblock]::Create`, defines `Invoke-Watchdog`.
- [ ] **Step 2: Run, expect FAIL.**
- [ ] **Step 3: Implement `Invoke-Watchdog`.** Follow the design steps 1–6:
  - Keep `UpstreamFails` and `Emergency` in `HKLM:\SOFTWARE\GameBlock`.
  - Run the checks with `Resolve-DnsName -DnsOnly -QuickTimeout`, using `-Server 127.0.0.1` for Health and ViaAdGuard and `-Server <first DHCP DNS>` for Direct.
  - Find the port owner with `Get-NetUDPEndpoint -LocalPort 53` (OwningProcess) plus `Get-CimInstance Win32_Process` → `GetOwnerSid`, service PID from `Get-CimInstance Win32_Service -Filter "Name=AdGuardHome"`.
  - Act as follows: `Restart` → restart and re-check once, then `Emergency` if still not healthy and Direct is true; `Emergency` → `Restore-AdapterDns` and set the flag; `Restore` → `Set-AdapterDnsToAdGuard` and clear the flag; `RefreshUpstream` → regenerate the yaml with the new upstream and restart.
  - When not in emergency mode, switch new adapters too.
  - In `-Watchdog` mode the script must never download anything.
- [ ] **Step 4: Wire `-Watchdog`** in the run block at the bottom: secure the log folder, call `Invoke-Watchdog`, catch everything and log it. The task must never fail loudly.
- [ ] **Step 5: Run the suite, expect PASS.**
- [ ] **Step 6: Commit** `feat(sites): local watchdog keeps DNS working (emergency fallback to previous DNS)`.

### Task 6: User-facing docs and help

**Files:**
- Modify: `README.md` (sections «Що робить скрипт», «Автооновлення», «Параметри», «Обмеження», «Відкат: коротко», the check line `ping friv.com`), `gb.ps1` (help line for `gb sites`), `tests/gb.tests.ps1` only if the help text is asserted.

- [ ] **Step 1:** Rewrite the README parts to describe:
  - AdGuard instead of hosts, and the watchdog and its log;
  - the pilot command from a branch, with `-NoAutoUpdate`;
  - `-AdGuardVersion`;
  - the new check: `Resolve-DnsName friv.com` → `0.0.0.0`;
  - `-Remove`.

  Drop `-NoWww` and the NRPT text.
- [ ] **Step 2:** Change the `gb.ps1` help to: `gb sites  block sites (local AdGuard Home DNS filter) + auto-update`.
- [ ] **Step 3:** Run all four test files, expect PASS.
- [ ] **Step 4: Commit** `docs: README and gb help for AdGuard-based site blocking`.
