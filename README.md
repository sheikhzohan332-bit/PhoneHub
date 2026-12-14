# Phone Hub

Run many Android phones on a Windows PC over USB, each in its own window (powered by [scrcpy](https://github.com/Genymobile/scrcpy)).

## Install on a PC
1. Download: https://github.com/sheikhzohan332-bit/PhoneHub/archive/refs/heads/main.zip and unzip it.
2. Double-click **Start Phone Hub.bat**.
3. First time only: click **Install scrcpy**.
4. On each phone: Developer options -> USB debugging ON, plug in, tap **Allow**.

## WiFi / from anywhere (no cable)
- **USB -> WiFi**: select a USB phone and click it; then unplug the cable.
- **Add by IP...**: add a phone by `IP:port` (supports Android 11+ pairing codes).
- From another country: install [Tailscale](https://tailscale.com) on the PC and every phone (same account) and use the phone's `100.x.x.x` IP.
- Saved IP phones reconnect automatically. Right-click a phone -> **Forget this IP phone** to remove it.
- After a phone restarts, plug it in once more and click **USB -> WiFi** again.

The app checks for updates every time it opens (or click **Check update**).

## Publishing an update (owner only)
1. Edit `PhoneHub.ps1`.
2. Double-click **Publish Update.bat**, type the new version and a short note.
3. Every installed app offers the update next time it opens.
