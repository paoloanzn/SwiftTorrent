<h1><img src="SwiftTorrent.png" width="48" height="48" align="middle" alt=""> SwiftTorrent</h1>

A lightweight, native BitTorrent client for macOS.

<p align="center"><img src="SwiftTorrent-window.png" width="480" alt="SwiftTorrent main window on macOS"></p>

## Install

**Apple silicon · macOS 15 or later**

The first DMG is coming soon. Once it’s available, [download SwiftTorrent.dmg](https://github.com/paoloanzn/SwiftTorrent/releases/latest/download/SwiftTorrent.dmg), open it, and drag **SwiftTorrent** into **Applications**.

<details>
<summary>Download and open the DMG from Terminal</summary>

```sh
curl -fL https://github.com/paoloanzn/SwiftTorrent/releases/latest/download/SwiftTorrent.dmg -o ~/Downloads/SwiftTorrent.dmg && open ~/Downloads/SwiftTorrent.dmg
```

</details>

<details>
<summary>Build from source now</summary>

From the project folder, with Swift 6 and Homebrew installed:

```sh
brew install libtorrent-rasterbar
./build-app.sh
open SwiftTorrent.app
```

</details>

## How to use

1. Drop a `.torrent` file onto the window or press **⌘O** to open one. For a magnet link, press **⌘L** and paste it.
2. Choose where to save your files and start the download.
3. Click the magnifying glass to show your files in Finder.

Completed downloads keep seeding until you pause them or quit. When you reopen SwiftTorrent, active transfers resume and paused ones stay paused.
