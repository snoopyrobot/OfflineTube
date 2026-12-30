# OfflineTube

Personal offline video player for iPhone (iOS 17+). Plays mp4, mov and m4v.

## Get it on your phone from Windows

1. **Build.** Create a private GitHub repo, choose *uploading an existing file*, and drag in
   everything inside this folder, including `.github`. Open the **Actions** tab, wait for
   *Build IPA* to finish, then download the **OfflineTube** artifact and unzip it to get `OfflineTube.ipa`.
2. **Install.** Install [Sideloadly](https://sideloadly.io) and the non-Microsoft-Store versions of
   iTunes and iCloud it asks for. Plug in the phone, drag in the `.ipa`, enter your Apple ID, press Start.
3. **Trust it.** On the phone: Settings > General > VPN & Device Management > trust your Apple ID.
   Then turn on Settings > Privacy & Security > Developer Mode (the phone restarts).

With a free Apple ID the app stops opening after 7 days. Reinstall over the top with Sideloadly
(it can auto-refresh) and your videos stay. **Don't delete the app: that deletes the videos.**

## Adding videos

Tap **+** to import from Files or Photos, or copy files into *On My iPhone > OfflineTube* in the
Files app (or over USB using iTunes File Sharing). mkv and webm must be converted to mp4 first.

## Player

- Swipe left/right on the title area to flip videos, down to minimize.
- Rotate for full screen. Speed, AirPlay and picture in picture are in the video controls.
- Long-press a video in Library to add it to a playlist, rename or delete it.

If the build fails, open the failed run and copy the *Show errors* output.

## Importing from YouTube

The helper in `helper/helper.py` runs on the PC and starts with Windows (shortcut in `shell:startup`).
Open http://localhost:8787 on the PC for the address and code, and enter them in the app's **YouTube** tab.
Phone and PC must be on the same Wi-Fi. Imports are mp3 with cover art unless you pick Video; long-press a
song and tap **Get Video** to swap it for the mp4. The helper's log is `%LOCALAPPDATA%\OfflineTubeHelper\helper.log`.
