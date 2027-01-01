# VR Player

A small, fast VR video player for a PlayStation VR2 connected to an Apple Silicon Mac through Sony's PC adapter. It plays your own video files, videos on websites such as DeoVR and YouTube, sites that offer their videos to VR players, and your Mac's own screens. No games.

- 180°, 360°, fisheye, and ordinary 2D and 3D films on a virtual screen
- Side-by-side and top-and-bottom 3D, picked up from the file name, the file itself or the site
- A small web browser on a big screen; **Watch in VR** wraps the page's playing video around you
- Your Mac's screens on a large curved screen around you, with your own mouse and keyboard
- Video goes from the Mac's hardware decoder straight to the headset, with no screen capture in between
- Places to watch in, lit by the film: a space deck at Jupiter or Saturn, the Moon, under an aurora, in the mountains (with real depth), and photographs of a cinema, a theatre, a beach…; and a clock
- Mouse and keyboard control; remembers your place and picture settings for each video

## Install

1. Download `VR-Player.dmg` from the [latest release](../../releases/latest).
2. Open it and drag **VR Player** into **Applications**.
3. Open it. macOS will refuse the first time, because the app isn't signed with a paid Apple developer account. Go to System Settings → Privacy & Security, scroll down and click **Open Anyway**.
4. If your videos are in Downloads, Documents, on the Desktop or on another drive, macOS asks whether VR Player may read them. Click **Allow** on the monitor. It asks again after every update. If the list in the headset stays empty, a window on the monitor says what to do.

Needs macOS 15 or later. The headset's USB cable needs a USB 3 port or adapter. MKV files also need `brew install ffmpeg`.

## Use

- Connect and switch on the headset **before** opening the app, and set the "PS VR2" display to *Extended*, 120 Hz.
- Move the mouse to show the panel, click to choose. **Videos** lists your files, starting in Movies; the rail on its left leads to the web, sites, your Mac's screens, places and settings. Over a video you get a bar with the controls; it goes away by itself, or with a click beside it.
- **Add site…** in the window on your monitor adds a site; it then appears under **Sites** in the headset. The site must publish an open list in the [DeoVR format](https://deovr.com/app/doc). deovr.com itself has closed its own: use the web browser for it.

### Mouse

While you wear the headset the mouse belongs to it. Take the headset off and it is back on the Mac.

| Mouse | Watching | On a web page |
|---|---|---|
| Move | Shows the panel | Moves the pointer |
| Click | Pause / play | Click |
| Wheel | Screen size; in a 180°/360° video the zoom, towards or away from what you look at | Scrolls |
| Right button + wheel (or Shift + wheel) | Screen nearer or farther; in a 180°/360° video the 3D nearer or farther | Screen nearer or farther |
| Right button + move | Puts the screen anywhere; tilts a 180°/360° scene | Puts the screen anywhere |
| Wheel pressed | Recentre | Recentre |
| Side buttons | −15 s, +15 s | Back, forward |

The sliders button in the bar (**Picture**) has all of it too. Over a web page that is behind the gear.

### If it makes you queasy

- Keep the screen small enough to see all four of its edges, 55–70°. A picture that fills the whole view feels like moving whenever the camera moves.
- The screen and the room stay in place when you lean. The player first learns how your headset reports its position: look around a few times until it says so. **Stays put when you lean** in **Picture** or **Settings** turns it off. 180°/360° videos can't do this.

### Sharper videos

- **Sharpness** in **Picture** makes every video crisper as it plays, web videos too. 50% is the start; 0% leaves the picture alone.
- **HDR videos** (iPhone, the 10-bit mode of 360° cameras, HDR films) are shown with the colours, contrast and brightness of ordinary ones. **U** turns that off and on, to compare.

### When a VR video is too close

Some 180° videos are filmed so close that your eyes have to cross. Look at what is too close, then:

1. Turn the **wheel** down to zoom out. That also eases your eyes.
2. If it still strains, hold the **right button** and turn the wheel down to push the 3D back. A few steps are enough: too many and the far background doubles.

Both have sliders in **Picture**, and both are remembered for each video. **A** undoes them.

### Places and the clock

**Places** (the mountains) changes what is around the screen. The first five are made for this player, with a picture for each eye. A place is fetched the first time you choose it (5–60 MB) and kept on the Mac. **Light** dims them. The clock can sit above the screen, stay in view, or be off.

### Your Mac's screens

Click **My Mac** in the headset's panel, or **Show Mac in headset** in the window on your monitor. Your screens come up bent around you, and the mouse and keyboard work on the Mac as always, in every app.

- **The button on the headset**, or **⌃⌥V**, brings up the panel: size, distance, height, curve, sound, place, and **Close**. Press again (or click beside it, or **Esc**) and the mouse is back on the Mac. Hold the button to centre the screen in front of you.
- macOS has to allow it first: a window on your monitor says what to click. macOS then asks once more whether VR Player may "bypass the window picker": click **Allow**. It asks again after every update. Nothing is saved or sent.
- The headset shows about 19 pixels per degree, a monitor on a desk 40 or more. Everyday text is readable, small print wants a larger screen (**Size**) or larger text on the page (⌘ +).
- Copy-protected films (Netflix, Apple TV) stay black.

### Websites

Click **Web** in the headset's panel. The mouse and keyboard then belong to the page; the wheel scrolls.

1. Open DeoVR, YouTube or any address, and start a video.
2. Click **Watch in VR**, or the site's own full-screen button.
3. **Esc** goes back to the page. **F** and **G** change the shape and 3D layout if the guess was wrong.

- For a sharp picture, choose a high quality in the site's own player (on YouTube: the gear, 2160p or more).
- Clicking a text field brings up a keyboard for the mouse; the keyboard button in the bar does too. The real keyboard always works.
- To sign in, take the headset off: the page is then a normal window on your monitor. Google may refuse to sign in here; YouTube works without.
- YouTube may send VR180 videos to browsers in 2D only. Copy-protected films (Netflix and the like) stay black.
- While the browser is open in the headset, the Mac's sound output is the headset; it is switched back afterwards.

| Key | | Key | |
|---|---|---|---|
| Space | Play / pause | F | Picture shape (360, 180, fisheye, flat) |
| ← → | 15 seconds | G | 3D layout |
| ↑ ↓ | Volume | R | Recentre |
| 9 0 | Brightness | J | Subtitles |
| + − | Screen size; zoom in 180°/360° | A | Undo all picture changes |
| , . | 3D closer / farther | U | HDR colours on / off |
| B | See the room | Esc | Close what is open, else quit |

The log is `~/Library/Logs/VRPlayer.log`.

## Build

Every push to `main` builds and releases the app on GitHub. On a Mac: `brew install libusb`, then `make -C player app` and `player/play`.

## Credits

Based on [GAV PSVR2 Player](https://github.com/GAVProject/gav-psvr2-player-mac) by Andrey Gerasimov and [nguyenthanhson's version](https://github.com/nguyenthanhson/gav-psvr2-player-mac) of it (MIT). The headset protocol comes from Monado, and the way web pages are drawn without screen capture from [Halliday](https://github.com/ThiagoTelho/halliday) by Thiago Telho; see [THIRD-PARTY.md](THIRD-PARTY.md). The photographs are from [Poly Haven](https://polyhaven.com) (CC0). Our own places use maps, photographs and models from NASA; Jupiter's and Saturn's maps are by Askaniy Anpilogov, with NASA / JPL-Caltech / SSI / SwRI / MSSS / ASI / INAF / JIRAM and Björn Jónsson (CC BY 3.0).
