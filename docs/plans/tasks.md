# Tasks

## AdGuard Home site blocking (Windows), branch `feature/adguard-windows`

Plan: `docs/superpowers/plans/2026-11-28-adguard-windows.md`

- [x] Rule building (`ConvertTo-AdGuardRules`)
- [x] Watchdog decision and DNS/port/hash helpers
- [x] AdGuard config generator + integration test against real AdGuard v1.0.0 (macOS)
- [x] Install / switch DNS / migrate from hosts+NRPT / `-Remove` / `-AdGuardVersion`
- [x] Local watchdog task `GameBlockWatchdog` + offline fallback of the daily task
- [x] README and `gb` help
- [ ] Pilot on one school laptop (branch URL, `-NoAutoUpdate`): service, adapters, firewall, emergency mode, port 53
- [ ] Merge to `main` (all PCs switch on their next `GameBlock` run); then plain `gb sites` on the pilot PC
- [ ] After the switch: decide which zones in `block-tld.txt` to uncomment

## Later (not started)

- `GameBlock` task: extra trigger at user logon, so a student's logon pulls fresh lists
- Admins unfiltered: switch adapter DNS by the active console session (logon / unlock / session switch + watchdog): any non-admin account → AdGuard, members of Administrators → previous DNS; the watchdog must respect it

- `gb add <url>`: prefilled GitHub issue form + Action → `custom-block.txt`
- `gb check`: BitLocker, student admin rights, exe from user folders
- macOS version (separate rules: Roblox allowed)
- Firefox / Opera / Brave: block extensions there too (Chrome and Edge are done: `Set-BrowserExtensionPolicy`)
