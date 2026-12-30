# VR Player

A small, fast VR video player for a PlayStation VR2 connected to an Apple Silicon Mac through Sony's PC adapter. It plays your own video files, videos on websites such as DeoVR and YouTube, and sites that offer their videos to VR players. Nothing else: no games, no desktop windows.

- 180°, 360°, fisheye, and ordinary 2D and 3D films on a virtual screen
- Side-by-side and top-and-bottom 3D, picked up from the file name, the file itself or the site
- A small web browser on a big screen; **Watch in VR** wraps the page's playing video around you
- Video goes from the Mac's hardware decoder straight to the headset, with no screen capture in between
- Mouse and keyboard control; remembers your place and picture settings for each video

## Install

1. Download `VR-Player.dmg` from the [latest release](../../releases/latest).
2. Open it and drag **VR Player** into **Applications**.
3. Open it. macOS will refuse the first time, because the app isn't signed with a paid Apple developer account. Go to System Settings → Privacy & Security, scroll down and click **Open Anyway**.

Needs macOS 15 or later. The headset's USB cable needs a USB 3 port or adapter. MKV files also need `brew install ffmpeg`.

## Use

- Connect and switch on the headset **before** opening the app, and set the "PS VR2" display to *Extended*, 120 Hz.
- Move the mouse to show the panel, click to choose. **Files** lists your videos, starting in Movies.
- **Add site…** in the window on your monitor adds a site; it then appears under **Sites** in the headset. The site must publish an open list in the [DeoVR format](https://deovr.com/app/doc). deovr.com itself has closed its own: use the web browser for it.

### Websites

Click **🌐 Web** in the headset's panel. The mouse and keyboard then belong to the page; the wheel scrolls.

1. Open DeoVR, YouTube or any address, and start a video.
2. Click **Watch in VR**, or the site's own full-screen button.
3. **Esc** goes back to the page. **F** and **G** change the shape and 3D layout if the guess was wrong.

- For a sharp picture, choose a high quality in the site's own player (on YouTube: the gear, 2160p or more).
- To sign in, take the headset off: the page is then a normal window on your monitor. Google may refuse to sign in here; YouTube works without.
- YouTube may send VR180 videos to browsers in 2D only. Copy-protected films (Netflix and the like) stay black.
- While the browser is open in the headset, the Mac's sound output is the headset; it is switched back afterwards.

| Key | | Key | |
|---|---|---|---|
| Space | Play / pause | F | Picture shape (360, 180, fisheye, flat) |
| ← → | 15 seconds | G | 3D layout |
| ↑ ↓ | Volume | R | Recentre |
| 9 0 | Brightness | J | Subtitles |
| Wheel, + − | Screen size (2D and 3D films) | A | Undo all picture changes |
| B | See the room | Esc | Quit |

The log is `~/Library/Logs/VRPlayer.log`.

## Build

Every push to `main` builds and releases the app on GitHub. On a Mac: `brew install libusb`, then `make -C player app` and `player/play`.

## Credits

Based on [GAV PSVR2 Player](https://github.com/GAVProject/gav-psvr2-player-mac) by Andrey Gerasimov and [nguyenthanhson's version](https://github.com/nguyenthanhson/gav-psvr2-player-mac) of it (MIT). The headset protocol comes from Monado, and the way web pages are drawn without screen capture from [Halliday](https://github.com/ThiagoTelho/halliday) by Thiago Telho; see [THIRD-PARTY.md](THIRD-PARTY.md).
