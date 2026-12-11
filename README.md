# gemini-anc

Control active noise cancellation on **Devialet Gemini II** earbuds from macOS,
over BLE — no companion app needed. A single Swift file talking to the Devialet
Audio GATT service.

<img src="docs/menu.png" alt="ANC menu-bar menu" width="250">

## Requirements

- macOS 13 or later (Apple Silicon or Intel).
- **Devialet Gemini II** specifically. Other earbuds are not supported.
- Bluetooth on, and Bluetooth permission granted on first run (see below).

## Build

```sh
swiftc -O anc.swift -o anc
```

## Usage

```sh
anc on            # noise cancellation
anc off           # neutral
anc transparency  # let ambient sound through
anc status        # print the current mode + battery (left / right / case)
```

`anc status` reads the mode and all three battery levels over one connection, e.g.:

```
ANC on
left  34%
right 34%
case  0%
```

Bluetooth must be on and the buds powered/in range. First run scans for the
buds; later runs reconnect directly (see below).

## Menu-bar app

A tiny menu-bar front end that shells out to `anc`. Build it as a
double-clickable app:

```sh
./build-app.sh      # builds ANC.app with both binaries bundled
open ANC.app        # or just double-click it in Finder
```

Double-clicking ANC.app launches it straight into the menu bar — no Terminal,
no Dock icon. The menu-bar icon reflects the current mode, and the menu shows a
checkmark plus a battery line for both buds (low buds are flagged; the case level
is CLI-only, via `anc status`). A **Start at Login** item keeps it running across
reboots. Each action does a fresh BLE reconnect, so expect ~1.5–2.5s per click,
and the menu shows the reason when the buds can't be reached.

To run the front end bare instead: `swiftc -O ancbar.swift -o ancbar && ./ancbar`
(double-clicking the bare binary opens Terminal; the `.app` does not). It finds
the `anc` binary via `$ANC_BIN`, else the `anc` sibling next to it.

## Distribution (.dmg)

Download `ANC.dmg` from the [latest release](https://github.com/andiparker/gemini-anc/releases/latest),
open it, and drag **ANC** onto the Applications shortcut. The release build is
signed with a Developer ID and notarized by Apple, so it opens with no Gatekeeper
warning.

Build it yourself:

```sh
./build-dmg.sh      # builds ANC.app, then packages ANC.dmg (unsigned)
```

An unsigned local build opens fine on the machine that built it. To produce a
signed + notarized DMG, set your Developer ID identity and a stored `notarytool`
profile, then run the same script:

```sh
SIGN_ID="Developer ID Application: NAME (TEAMID)" NOTARY_PROFILE=<profile> ./build-dmg.sh
```

`SIGN_ID` signs the binaries and bundle with the hardened runtime; `NOTARY_PROFILE`
submits the DMG to Apple and staples the ticket. Create the profile once with
`xcrun notarytool store-credentials`. Both require a paid Apple Developer account.

## Troubleshooting

- **First run asks for Bluetooth access.** Grant it in the prompt, or later in System
  Settings → Privacy & Security → Bluetooth. Until granted, everything shows an error.
- **"Earbuds not found":** take the buds out of the case and make sure they aren't
  actively connected to another device. Keep them near the Mac: the first find ignores
  weak signals so it can't pick up someone else's buds. A cold first find can take up to ~10s.
- **"Bluetooth is off":** turn Bluetooth on.
- **Bluetooth prompt again after replacing the app.** macOS ties the Bluetooth grant to the app's code
  signature, not just the bundle id, so installing a differently-signed build (e.g. a local build over
  a release install) can trigger a fresh permission prompt.
- The menu bar shows the specific reason (Bluetooth off, access needed, earbuds not
  found) rather than a generic failure.

## Running the CLI from the app

The `anc` CLI is bundled inside the app at `ANC.app/Contents/MacOS/anc`. To use it from
a terminal, symlink it onto your `PATH`:

```sh
ln -s "/Applications/ANC.app/Contents/MacOS/anc" /usr/local/bin/anc
```

## How it works

The buds don't advertise a name or service UUID, so the tool finds them by
Devialet's Bluetooth company id (`0x0258`) in the manufacturer data, connects to
the Audio service, and reads/writes the `CurrentAncConfiguration` characteristic
(`uint8`: `0` on / `1` off / `2` transparency).

After the first connect it caches the peripheral's UUID to
`~/Library/Application Support/ANC/peer` and reconnects to it directly on later
runs, skipping the scan-for-advertisement wait. A cache left at the legacy
`~/.anc-peer` path by older versions is read once and then deleted. Warm runs
are ~1.5–2.5s versus ~8–13s cold. If the cached device is stale or out of
range, it falls back to a fresh scan.

## Changelog

### v1.0.7 — 2026-12-10
- Mode writes are now confirmed by reading the ANC characteristic back after the GATT write lands: a
  matching value is a verified success, a mismatching one fails instead of reporting success, and a
  read that errors or never answers stays a GATT-confirmed success with a stderr note (so firmware
  that cannot read the characteristic is not broken).
- The connect watchdog now covers cold-scan connects too: one that never completes rotates to the
  next candidate (or fails) after ~5s instead of waiting out the full 25s timeout.
- The cached peripheral UUID moved from `~/.anc-peer` to `~/Library/Application Support/ANC/peer`
  (directory 0700, file 0600). A cache left at the old path is read once and then deleted, so it
  cannot be orphaned.
- An incomplete `status` read (a service that never answered within the grace period) now says so on
  stderr instead of silently finishing with partial results.
- Build no longer rewrites the tracked `icon.png`: a stale icon is regenerated into a temp dir for
  the bundle only. CI trigger behavior is documented (no functional change).
- Known residual: a legacy `~/.anc-peer` file holding a corrupt (unreadable) UUID is not deleted,
  since cleanup is tied to a successful read; it is a harmless invalid-UUID dotfile.

### v1.0.6 — 2026-12-10
- A peripheral callback from a device that was already swapped out (stale-cache fallback, candidate
  rotation, or a Bluetooth reset) is now ignored instead of mutating the current attempt: a late
  connect failure can no longer orphan an in-flight connect, a late write error can no longer kill a
  healthy retry, and the cached-device memory can no longer be set to the stale device.
- Cold-scan advertiser samples now expire after 5s: a stranger's buds that advertised once and left
  can no longer outrank ours advertising right now.
- A wrong non-Gemini Devialet device that errors during service discovery now rotates to the
  next-strongest candidate like one without the audio service, instead of killing a cold-scan run.
- The cold-scan pick loop is epoch-scoped: a Bluetooth reset mid-scan can no longer leave a stale
  loop racing the post-reset scan's own loop.
- `~/.anc-peer` is now created at 0600 in one step (no window where the UUID is world-readable) and
  a legacy cache left loose by older versions is repaired on the next save.
- The menu bar shows salvaged battery readings when `status` fails to read the ANC mode, instead of
  discarding the partial result; the mode checkmarks still clear because no mode can be confirmed.
- Quitting the app now terminates an in-flight op instead of leaving it holding the BLE connection
  until its timeout.
- A missing or broken `anc` helper binary reports itself as such instead of a generic "Unavailable".
- Menu-open refreshes are throttled to one per 30s (each is a full BLE reconnect); the Refresh item
  and launch still always hit the radio.
- Build/release hardening: race-free temp paths (the notarization zip keeps its `.zip` suffix), DMG
  size derived from the app bundle instead of a hardcoded 20m, and the Gatekeeper gate fails with a
  named reason. Added a minimal CI workflow (universal build + selftest).

### v1.0.5 — 2026-12-04
- Cached-device reconnect no longer cancels a slow-but-working connection at 3s: a pending connect
  gets one short extra window before falling back to a fresh scan. The overall timeout rose to 25s
  so the stale-cache fallback plus a slow cold scan still fits inside it.
- Bluetooth state is handled exactly once per power cycle, and a Bluetooth *reset* mid-run restarts
  the connection from scratch instead of stalling to the timeout.
- A wrong or non-Gemini Devialet device picked during a cold scan no longer kills the run — the
  next-strongest advertiser above the proximity floor is tried instead, in both the mode-set and
  status paths (a battery-only device, e.g. the case, no longer answers `status`).
- `anc status` no longer stalls to the full timeout when one service never calls back: it finishes
  with partial results after a short grace period, scoped to the device that scheduled it. It also
  exits non-zero (and the menu bar shows why) when the ANC mode itself can't be read, instead of
  reporting a silent success.
- Menu-bar error mapping now covers write/discovery failures and an unreadable mode. On any failure
  the mode checkmarks are cleared (we can't confirm the buds' mode) and the battery line no longer
  sticks on "Switching…" after a mode change — it restores the last confirmed levels.
- Cold-scan device choice now ranks advertisers by their most recent signal sample instead of their
  peak, so a device that drifted away can't keep winning "nearest".
- The menu-bar app locates the bundled `anc` via the real executable path rather than argv[0].
- Build scripts fail fast if the icon/background-image generators fail to compile.

### v1.0.4 — 2026-11-26
- The proximity floor now applies to a lone device too, so a stranger's buds that
  happen to be the only ones advertising are no longer used. Keep your buds near
  the Mac for the first find.
- The device is only remembered after an ANC read/write succeeds on it, not on
  bare connect.
- Fix the stale-saved-device fallback: it exited with "disconnected" instead of
  rescanning.
- `anc selftest` now actually fails on a broken check (its asserts were compiled
  out of optimized builds).

### v1.0.3 — 2026-09-07
- Stricter cold-scan pairing so it won't connect to a stranger's Gemini II: a
  lone device is used, but when several are in range it picks the nearest above a
  signal-strength floor. After the first pairing it only reconnects to your
  saved device.
- Sign the DMG container in addition to the app.

### v1.0.2 — 2026-09-07
- Menu shows the actual reason on failure (Bluetooth off, access needed, earbuds
  not found) instead of a generic "unavailable".
- A failed mode switch is reported as failed, not painted as success.
- First-run Bluetooth permission handled; distinct off / denied / unsupported states.
- `status` tolerates a flaky battery read and still shows partial results.
- Menu-bar icon reflects the current mode; low buds flagged; a click made during a
  refresh is queued. Added Start at Login.
- Cached-device recovery, faster failures, and build/release hardening (git-tag
  versioning, safer DMG mounting, unstyled-DMG guard).

### v1.0.1 — 2026-09-07
- Added the required Bluetooth usage description; the notarized app was otherwise
  terminated on Bluetooth access on a clean machine.
- Universal build (Apple Silicon + Intel) pinned to macOS 13, replacing an
  arm64-only binary tied to the build host's OS.
- App bundle notarized and stapled, not just the DMG, so it opens offline.
- Bundle version metadata; README corrections.

### v1.0 — 2026-09-05
- Initial release: menu-bar app and CLI to switch Noise Cancellation /
  Transparency / Off and read battery over BLE. Signed with a Developer ID and
  notarized.

## Security notes

- `$ANC_BIN`: the menu-bar app will execute whatever path this variable points
  to; only set it if you trust your environment.
- The Devialet BLE protocol is unauthenticated: the `minRSSI`/candidate
  selection is anti-confusion (picking YOUR buds), not a security boundary —
  anything in range can speak the same GATT characteristic.
- The cached peripheral UUID is stored at `0600`.

## Notes

- macOS only (uses CoreBluetooth).
- Unofficial and unaffiliated with Devialet. Protocol found by inspection; may
  break with firmware changes.
