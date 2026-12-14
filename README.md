# Phone Hub

Run many Android phones on a Windows PC over USB, each in its own window (powered by [scrcpy](https://github.com/Genymobile/scrcpy)).

## Install on a PC
1. Download: https://github.com/sheikhzohan332-bit/PhoneHub/archive/refs/heads/main.zip and unzip it.
2. Double-click **Start Phone Hub.bat**.
3. First time only: click **Install scrcpy**.
4. On each phone: Developer options -> USB debugging ON, plug in, tap **Allow**.

The app checks for updates every time it opens (or click **Check update**).

## Publishing an update (owner only)
1. Edit `PhoneHub.ps1`.
2. Double-click **Publish Update.bat**, type the new version and a short note.
3. Every installed app offers the update next time it opens.
