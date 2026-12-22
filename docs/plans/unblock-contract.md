# Contract: `gb unblock` (temporary unblock of sites and programs)

Approved 2026-12-22.

## Commands (`unblock.ps1`)

- `gb unblock 45` - sites and programs open for 45 minutes. `gb unblock` - until 00:00 local time.
- Run again during a pause: the end time is replaced (longer or shorter).
- `gb unblock -Cancel` - block again now.
- Example: `gb unblock 45` at 10:00 -> `Unblocked until 22.12 10:45.`
- Errors, nothing changed: minutes not a whole number >= 1; a download fails; the reblock task cannot be registered.
- Neither block installed -> `Nothing is blocked on this PC.`, no task left behind.

## Approaches

1. Own SYSTEM task that restores the block, offline, at the exact time (picked by the user).
2. Only the watchdog: up to 5 min late, and PCs with only `gb apps` have no watchdog.
3. Remove and reinstall: needs internet, loses the `-Strict` / `-AuditOnly` mode.

## Parts

- **Task `GameBlockReblock`**: at the end time, then every 5 min, and at startup. Runs local copies of the scripts from
  `C:\Program Files\GameBlock` (admin-only). Does nothing before the end time; removes itself once programs are blocked.
- **Sites** (`block-games.ps1 -PauseUntil <ISO time>`): `UnblockUntil` in `HKLM\SOFTWARE\GameBlock` + the existing
  emergency mode (previous DNS). While paused, the watchdog and the `GameBlock` task do not switch back. After it,
  the watchdog's normal `Restore` does, and it retries every 5 min. Unreadable time = not paused.
- **Programs** (`block-apps.ps1 -Pause` / `-Resume`): the policy XML is kept in `HKLM\SOFTWARE\GameBlockApps`, an empty
  policy is applied; `-Resume` applies the saved one and deletes the key only after success.
- Manual `gb sites` / `gb apps` (any mode) during a pause end it for that part.

## Not covered

- A game started during the pause runs until it is closed: AppLocker checks launches only.
