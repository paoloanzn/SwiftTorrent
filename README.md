<h1><img src="SwiftTorrent.png" width="48" height="48" align="middle" alt=""> SwiftTorrent</h1>

A small SwiftUI BitTorrent client for macOS. Swift owns the UI and recovery files. A C bridge calls libtorrent 2.1, which handles peer discovery, networking, piece verification and disk I/O. Payload bytes never cross the Swift bridge.

## Install

For Apple silicon Macs running macOS 15 or newer. No Homebrew required. Once the first release is published, [download SwiftTorrent.dmg](https://github.com/paoloanzn/SwiftTorrent/releases/latest/download/SwiftTorrent.dmg) and open it, or run this in Terminal:

```sh
curl -fL https://github.com/paoloanzn/SwiftTorrent/releases/latest/download/SwiftTorrent.dmg -o ~/Downloads/SwiftTorrent.dmg && open ~/Downloads/SwiftTorrent.dmg
```

Drag **SwiftTorrent** onto **Applications**, eject the disk image, then launch SwiftTorrent from Applications.

## Build and launch

Use Swift 6 or later (Apple Command Line Tools) and Homebrew on macOS 14 or newer:

```sh
brew install libtorrent-rasterbar
./build-app.sh
open SwiftTorrent.app
```

This produces an optimized, ad-hoc-signed app for the build Mac. It uses the installed Homebrew libraries, so leave them installed. Rebuild after a libtorrent ABI change. For development, run `swift run`.

## Publish a release

In **Settings → Secrets and variables → Actions**, add these repository secrets:

- `DEVELOPER_ID_P12_BASE64`: export the **Developer ID Application** certificate and private key from Keychain Access as a password-protected `.p12`, then copy its contents with `base64 -i signing.p12 | pbcopy`.
- `DEVELOPER_ID_P12_PASSWORD`: the export password.
- `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_SPECIFIC_PASSWORD`: the Apple Account email, Developer Team ID and an app-specific password for notarization.

Run **Actions → macOS release → Run workflow** to test packaging without credentials or publication. To publish from a tested commit, push a new version tag, for example:

```sh
git tag v1.1.0
git push origin v1.1.0
```

GitHub Actions runs the tests, bundles the libraries, signs the app and disk image, submits the DMG to Apple for notarization, staples the ticket and attaches `SwiftTorrent.dmg` to a new GitHub release.

## Use

- Press **⌘O** or drop a `.torrent` file onto the window. Press **⌘L** to paste a magnet link. Confirm the destination before starting.
- Each transfer gets its own subfolder. Use the magnifying glass to reveal it in Finder. Removing a transfer stops it and forgets its state, keeping both complete and partial files.
- Completed downloads seed until paused, removed or the app quits. Quitting saves the active/paused state for the next launch. Closing the window quits the app.
- BitTorrent shares your IP address with other peers and may upload pieces while downloading. Only open trusted files and share content you have permission to distribute.

## Recovery and performance

Quit normally with **⌘Q**. Reopen the same app to resume active transfers from the last checkpoint. Don't remove or re-add the torrent, and leave the download folder in place. Version 1.1 uses the same records as 1.0. If an old build saved a transfer as paused during an error, press Resume once. A manual pause persists.

SwiftTorrent requests a process-only soft file limit of 4,096 (or retains a higher limit). It budgets peer connections and cached files against the actual limit, leaving space for the UI, listeners and saves. On descriptor exhaustion it reduces both budgets, flushes cached handles and retries the transfer automatically with delays from 1 to 30 seconds. Recovery runs in the app even if the transfer is temporarily paused by libtorrent. Other disk errors require attention.

The speedometer menu controls session uploads. **Automatic** compares 20-second windows of payload throughput and current TCP latency. Under upload load on expensive/constrained networks or rising latency it tests an upload limit, drops it if unhelpful, and probes for more capacity over time. **2 MB/s** sets a fixed upload ceiling, **Unlimited** turns off upload limiting. There is no application download cap or external speed test. The app samples its own TCP sockets locally; with fewer than three usable RTTs it leaves the request horizon at libtorrent's default. Results vary with the swarm and carrier.

Swift refreshes active transfers once per second outside the UI actor. The engine paces new connections based on pending handshakes and peer counts, and uses multiple DHT bootstrap routers without adding public trackers. Hover over connected/known peers for discovery details or right-click a row to ask existing trackers for peers, respecting their minimum interval.

Resume records in `~/Library/Application Support/SwiftTorrent/Transfers/` include metadata, tracker URLs, progress and save paths. Treat them as private. Writes are atomic on add, pause/resume, every 30 seconds for changed transfers and at normal shutdown. If recovery fails, the original record stays on disk.

Run `swift test -c release` to exercise local, tracker-free transfers with public peer discovery disabled. The suite measures a 32 MiB loopback download from a magnet link, checks the bytes, and tests pause, restart, piece verification, invalid inputs, duplicates, removal and adaptive upload decisions. A separate test process temporarily exhausts its own descriptors and checks recovery and checkpoint state. Loopback timing includes peer setup and metadata exchange. It is not a prediction of public swarm speeds.
