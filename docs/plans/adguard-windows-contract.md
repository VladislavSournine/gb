# Contract: AdGuard Home site blocking (Windows)

Design: `docs/superpowers/specs/2026-11-28-adguard-windows-design.md`

1. **CLI** `block-games.ps1 [-AdGuardVersion vX.Y.Z]` (also via `gb sites`; existing `-ListUrl -AllowUrl -TldUrl -Extra -NoAutoUpdate -FromTask -SkipBrowserPolicy` keep their meaning, `-NoWww` is dropped). It always sets up AdGuard and removes the old block: the hosts `GAME-BLOCK` section and our NRPT rules. There are no modes: every PC switches the next time its `GameBlock` task runs. `-Remove` removes AdGuard, the watchdog, the task and the policies, restores the adapter DNS, and also removes old hosts/NRPT leftovers.
2. **`ConvertTo-AdGuardRules -Lines [string[]] -Allow [string[]] -Zones [string[]]` → `string[]`**: a deduplicated `||domain^` for each list domain that is not allowed (same cleaning as `ConvertTo-CleanDomain`, no `www.` added); `@@||domain^` for each allowed domain; `||tld^` for each zone (protected zones skipped); always `||gb-health.invalid^`.
   Example: Lines `friv.com`, `FRIV.com`, `m.youtube.com`; Allow `youtube.com`; Zones `.ru` → `||friv.com^`, `||ru^`, `@@||youtube.com^`, `||gb-health.invalid^`.
3. **`ConvertFrom-DhcpNameServer -Values [string[]]` → `string[]`**: splits the registry values on spaces and commas, drops `127.*`, `::1` and invalid entries, dedupes in order. `'10.0.0.1 10.0.0.2', '10.0.0.1'` → `10.0.0.1`, `10.0.0.2`.
4. **`New-AdGuardYaml -Upstream [string[]] -User -PasswordHash -RulesPath` → `string`**: DNS on `127.0.0.1` and `::1`, port 53; HTTP on `127.0.0.1:3000`; one user; one local filter `RulesPath`; `filters_update_interval: 1`. The same input always gives the same text.
5. **`Get-WatchdogAction -Health [bool] -ViaAdGuard [bool] -Direct [bool] -UpstreamFails [int] -Emergency [bool]` → one of `None | Restore | RefreshUpstream | Restart | Emergency`**:
   - Health✓ and ViaAdGuard✓ → `Restore` if in emergency mode, else `None`.
   - Health✓, ViaAdGuard✗, Direct✓ → `RefreshUpstream` while UpstreamFails < 2, else `Emergency`.
   - Health✗ → `Restart`. The caller re-checks; if still ✗ and Direct✓ → `Emergency`.
   - ViaAdGuard✗ and Direct✗ → `None` (network down).
5b. **`Test-KillablePortOwner -ProcessId [int] -ServicePid [int] -OwnerSid [string]` → `bool`**: `$false` when the process is the AdGuardHome service process (`ProcessId -eq ServicePid`), when it is owned by SYSTEM `S-1-5-18`, LocalService `S-1-5-19` or NetworkService `S-1-5-20`, or when its owner is unknown (empty SID). `$true` only for a user process. The process name is never trusted: a student can rename their own exe.
6. **`Test-FileSha256 -Path -Expected` → `bool`**, case-insensitive.
7. **Errors.** In each case nothing is changed:
   - SHA256 mismatch → throw; the installed AdGuard and DNS stay as they are.
   - First switch with no DHCP DNS known → throw; the adapters keep their DNS.
   - Fewer than 100 domains → throw; `gb-rules.txt` is untouched.
   - No AdGuard response after install → adapters are not switched, and it is reported.
