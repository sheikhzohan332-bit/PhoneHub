# FS REMOTE

Run many Android phones on a Windows PC over USB, WiFi or the internet, each in its own window (powered by [scrcpy](https://github.com/Genymobile/scrcpy)). Dark dashboard with a card per phone: battery, Android version, connection, and one-click Screen / Mic / Camera / Files.

## Install on a PC
1. Download: https://github.com/sheikhzohan332-bit/PhoneHub/archive/refs/heads/main.zip and unzip it.
2. Double-click **FS REMOTE.exe** (or **FS REMOTE.bat**).
   - You can also send someone just `FS REMOTE.exe` on its own: the first time it runs, it downloads the app into `%LOCALAPPDATA%\FS REMOTE`.
   - Windows may show "Windows protected your PC" the first time (the exe isn't signed): click **More info -> Run anyway**.
3. First time only: click **Install scrcpy**.
4. On each phone: Developer options -> USB debugging ON, plug in, tap **Allow**.

## WiFi / from anywhere (no cable)
- **Pair with QR** (Android 11+, same WiFi): phone -> Developer options -> Wireless debugging -> *Pair device with QR code*, scan the code on the PC.
- **USB -> WiFi**: select a USB phone and click it; then unplug the cable.
- **Add by IP...**: add a phone by `IP:port` (supports Android 11+ pairing codes).
- From another country: install [Tailscale](https://tailscale.com) on the PC and every phone (same account) and use the phone's `100.x.x.x` IP.
- Saved IP phones reconnect automatically. Right-click a phone -> **Forget this IP phone** to remove it.
- After a phone restarts, plug it in once more and click **USB -> WiFi** again.

## Phone cards
- Click a card to select it (the action bar appears), double-click to open or close its screen, right-click for more.
- Drop files on a card to send them to that phone only.
- **Settings** in the sidebar holds the mirroring options (auto-open, screen off, stay awake, picture size...).

## Actions
Works on the selected phones, or on ALL ready phones when nothing is selected.
- **Send files** to the phone's Download folder (or drag files onto the list; `.apk` files get installed).
- **Phone mic -> PC** (Android 11+) and **Phone camera back / front** (Android 12+).
- Install APK, screenshot, open link, type text, wake up, Home, restart.
- Right-click a phone -> **Rename phone...** to give it your own name. Battery % and Android version show in the list.

The app checks for updates every time it opens (or click **Check update**).

## Publishing an update (owner only)
1. Edit `PhoneHub.ps1`.
2. Double-click **Publish Update.bat**, type the new version and a short note.
3. Every installed app offers the update next time it opens.

`FS REMOTE.exe` is only a launcher, so it does not change when you publish updates. Rebuild it only if you edit `tools\launcher.cs`: run `tools\build-exe.ps1`.
