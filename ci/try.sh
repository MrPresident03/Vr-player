#!/bin/bash
# Runs the built app without a headset (it then draws into a window), plays a
# local 180° 3D file, one from a stand-in site and videos on a stand-in web page,
# and keeps pictures and logs. With an argument: only the runs whose names start so (a|b for several).
set -euo pipefail
cd "$(dirname "$0")"
ONLY="${1:-}"
rm -rf out work && mkdir -p out work
APP="$PWD/../player/build/VR Player.app"
LOG="$HOME/Library/Logs/VRPlayer.log"
ID=$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")

# Left eye with a test pattern, right eye with the same picture shifted
ffmpeg -v error -f lavfi -i "testsrc2=s=2048x2048:r=30:d=20" -f lavfi -i "sine=440:d=20" \
	-filter_complex "[0:v]split[l][r];[r]hue=h=40[r2];[l][r2]hstack,format=yuv420p[v]" \
	-map "[v]" -map 1:a -c:v libx265 -preset ultrafast -x265-params log-level=error -tag:v hvc1 \
	-c:a aac -movflags +faststart work/clip.mp4
ffmpeg -v error -f lavfi -i "gradients=s=640x360:d=1:seed=7" -frames:v 1 work/thumb.jpg
cp work/clip.mp4 "work/Test clip_180_SBS.mp4"
# An ordinary 3D film, eyes stacked, named like Big Buck Bunny's own release
ffmpeg -v error -f lavfi -i "testsrc2=s=1920x1080:r=30:d=20" \
	-filter_complex "[0:v]split[t][b];[t][b]vstack,format=yuv420p[v]" -map "[v]" \
	-c:v libx264 -preset ultrafast -movflags +faststart work/film_1080p_30fps_stereo_abl.mp4

# A 360° film as YouTube sends it (a cube), and the same one as a plain sphere
ffmpeg -v error -f lavfi -i "testsrc2=s=1920x960:r=30:d=20" -filter_complex \
	"[0:v]drawgrid=w=160:h=160:t=4:c=white,split[a][b];[b]v360=e:eac:w=1920:h=1080,format=yuv420p[cube];[a]format=yuv420p[ball]" \
	-map "[ball]" -c:v libx264 -preset ultrafast -movflags +faststart work/ball_360_mono.mp4 \
	-map "[cube]" -c:v libx264 -preset ultrafast -movflags +faststart work/cube.mp4
# The same chart as an ordinary video and as HDR ones, like a camera's 10-bit mode and an HDR film
python3 hdrclip.py work
hdr() { # chart, name, pixels, range, primaries, transfer, matrix
	ffmpeg -v error -loop 1 -framerate 30 -t 20 -i "work/$1.ppm" -vf "scale=out_color_matrix=$7:out_range=$4,format=$3" \
		-c:v libx265 -preset ultrafast -crf 12 -tag:v hvc1 -color_range "$4" -color_primaries "$5" -color_trc "$6" -colorspace "$7" \
		-x265-params "log-level=error:colorprim=$5:transfer=$6:colormatrix=$7:range=$([[ $4 == pc ]] && echo full || echo limited)" "work/$2.mp4"
}
hdr ordinary Chart yuv420p tv bt709 bt709 bt709
hdr hlg "Chart HLG" yuv420p10le pc bt2020 arib-std-b67 bt2020nc
hdr pq "Chart PQ" yuv420p10le tv bt2020 smpte2084 bt2020nc
cp web.html work/
# A stand-in for the photograph of the cinema: a red box where its screen is
ffmpeg -v error -i ../player/environment.jpg -frames:v 1 -vf "scale=4096:2048,eq=brightness=0.25,drawgrid=w=128:h=128:t=2:c=white@0.4,drawbox=x=2810:y=860:w=573:h=241:c=red:t=fill" -q:v 3 work/cinema_hall.jpg

# Nothing outside the bundle and the system may be needed
otool -L "$APP/Contents/MacOS/vrplayer" | tee out/libraries.txt
if otool -L "$APP/Contents/MacOS/vrplayer" | grep -E '/opt/homebrew|/usr/local'; then
	echo "The app depends on a Homebrew library"; exit 1
fi

run() { # name, seconds, arguments…
	local name="$1" seconds="$2"; shift 2
	[[ "$name" =~ ^($ONLY) ]] || return 0
	open -n "$APP" --args "$@"
	sleep "$seconds"
	screencapture -x "out/$name.png" || true
	if ! pgrep -x vrplayer >/dev/null; then
		echo "$name: the app is not running"; cp "$LOG" "out/$name.log" || true; exit 1
	fi
	pkill -x vrplayer; sleep 2
	cp "$LOG" "out/$name.log"
	echo "=== $name"; cat "out/$name.log"
}

python3 site.py work 8099 & SITE=$!
python3 site.py work 8098 & OTHER=$!
trap 'kill $SITE $OTHER 2>/dev/null || true' EXIT
sleep 1

run local-file 14 "$PWD/work/Test clip_180_SBS.mp4"
run flat-film 12 "$PWD/work/film_1080p_30fps_stereo_abl.mp4"
run hdr-none 9 "$PWD/work/Chart.mp4"
run hdr-hlg 9 "$PWD/work/Chart HLG.mp4"
run hdr-pq 9 "$PWD/work/Chart PQ.mp4"
run site-list 10 --site 127.0.0.1:8099
run monitor-window 8 --monitor-window --site 127.0.0.1:8099
run site-video 14 --site 127.0.0.1:8099 --play-first

PAGE="127.0.0.1:8099/web.html"
# The page fills more of the small test window that way
defaults write "$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")" pageWidth -float 105
# Mouse and keyboard on a page, and its video in its own place
run web-page 13 --web "$PAGE?src=clip.mp4" --web-do "wait 5; move 110 150; click; wait 1; type hi there; wait 1; say"
# The site's own full-screen button puts the video in VR; Esc brings the page back
run web-video 14 --web "$PAGE?src=clip.mp4" --web-do "wait 5; move 590 545; click; wait 5; say"
run web-back 16 --web "$PAGE?src=clip.mp4" --web-do "wait 5; watch; wait 3; key 49; wait 1; say; key 53; wait 2; say"
# A player that keeps its video out of the page, from another server, and the F key
run web-cube 15 --web "$PAGE?hidden=1&src=http://127.0.0.1:8098/cube.mp4" --web-do "wait 5; watch; wait 3; key 3; wait 1; say"
run web-ball 9 "$PWD/work/ball_360_mono.mp4"
run web-start 8 --web ""
# The keyboard for the mouse comes up with the text field; what is clicked on it lands there
run web-keys 15 --web "$PAGE?src=clip.mp4" --web-do "wait 5; move 110 150; click; wait 1; tap h i space shift t o; wait 1; say"
# The bar above the page: an address from either keyboard, and the buttons
run bar-tap 16 --web "" --web-do "wait 4; bar address; wait 1; tap l o c a l; bar over home; wait 1; say"
run bar-type 18 --web "$PAGE?src=clip.mp4" --web-do "wait 4; bar address; wait 1; type localhost:8099/web.html; key 36; wait 3; say; bar over reload; wait 1"
run bar-go 20 --web "$PAGE?src=clip.mp4" --web-do "wait 4; bar home; wait 1; say; bar address; wait 1; tap l o c a l h o s t; bar larger; tap enter; wait 1; bar address; wait 1; type abc; key 123; key 51; wait 1; say"
run bar-after 22 --web "$PAGE?src=clip.mp4" --web-do "wait 4; watch; wait 3; key 53; wait 2; bar address; wait 1; tap a b c; move 110 150; click; wait 1; tap x; wait 1; say"
run web-settings 12 --web "$PAGE?src=clip.mp4" --web-do "wait 5; settings"
# A film in a photographed place, with the screen where the photo has one, and the clock
run place-film 12 "$PWD/work/film_1080p_30fps_stereo_abl.mp4" --place cinema_hall --places-from http://127.0.0.1:8099/
# One of our own places, a picture for each eye, from where the app gets it
run place-own 28 "$PWD/work/film_1080p_30fps_stereo_abl.mp4" --place jupiter
run place-again 12 --place jupiter
# Leaning 40 cm to the right and 20 cm forward: the screen goes left, the deck more than Jupiter
run lean 12 "$PWD/work/film_1080p_30fps_stereo_abl.mp4" --place jupiter --lean 40 0 -20
run place-behind 10 "$PWD/work/Test clip_180_SBS.mp4" --place cinema_hall
run place-only 9 --place cinema_hall
run place-missing 8 --place lake_pier --places-from http://127.0.0.1:8099/
for page in controls picture format place; do
	run "panel-$page" 8 "$PWD/work/film_1080p_30fps_stereo_abl.mp4" --panel "$page" "$PWD/out/shown-$page.png"
done
# The pages of the panel's window: a folder of videos, the places, the settings, and a site's videos below
mkdir -p "work/Videos/Films in 3D" "work/Videos/From the camera" "work/Videos/Golf trips"
for copy in "Northern lights_180_SBS" "Storms of Jupiter_180_SBS" "A very long name that does not fit on its card_180_SBS"; do cp work/clip.mp4 "work/Videos/$copy.mp4"; done
cp work/ball_360_mono.mp4 "work/Videos/Apollo walk_360_mono.mp4"
cp work/film_1080p_30fps_stereo_abl.mp4 "work/Videos/First tracks.mp4"
cp "work/Chart HLG.mp4" "work/Videos/Chart in HDR.mp4"
defaults write "$ID" lastBrowser files
defaults write "$ID" lastDir "$PWD/work/Videos"
for page in videos places settings; do
	run "panel-$page" 9 --place alps --panel "$page" "$PWD/out/shown-$page.png"
done
# Its buttons, clicked: a video from the list, pause, the timeline, speed, shape, size, place, back to the list and to the video
run panel-clicks 30 --panel-do "wait 4; say; click 320 292; wait 4; say; click 640 760; drag 640 687 400 687; wait 1; say; click 853 760; click 916 760; click 940 443; say; \
click 976 760; drag 900 272 1050 272; drag 360 760 286 760; say; click 1036 760; click 250 461; say; click 640 20; say; click 184 760; say; click 96 158; say; click 640 300; say"
# A folder with more than fits
for i in $(seq -w 30); do ln work/clip.mp4 "work/Videos/Golf trips/Hole $i.mp4"; done
run panel-scroll 18 --panel-do "wait 4; click 829 178; wait 2; wheel 9; wait 3; say; click 320 500; wait 3; say"
run panel-sites 9 --site 127.0.0.1:8099 --place moon --panel sites "$PWD/out/shown-sites.png"
run panel-web 12 --web "$PAGE?src=clip.mp4" --panel web "$PWD/out/shown-web.png"
# A 180° 3D video zoomed out and pushed back (its own copy: both are remembered), and opened again
cp work/clip.mp4 "work/Zoom clip_180_SBS.mp4"
run zoom-out 13 "$PWD/work/Zoom clip_180_SBS.mp4" --zoom 45 0
run zoom-again 10 "$PWD/work/Zoom clip_180_SBS.mp4"
run zoom-depth 13 "$PWD/work/Zoom clip_180_SBS.mp4" --zoom 100 20
run zoom-ball 13 "$PWD/work/ball_360_mono.mp4" --zoom 60 4
run zoom-panel 8 "$PWD/work/Zoom clip_180_SBS.mp4" --panel screen "$PWD/out/shown-zoom.png"
# macOS asking for access: the list takes long, the window about it comes and goes
defaults write "$ID" lastBrowser files
run slow-list 7 --slow-list 30 --monitor-window
run slow-done 14 --slow-list 5 --monitor-window
# The Mac's own screens: a picture of this one bent around the head, and its page of the panel
screencapture -x work/desk.png
run desk-picture 9 --desktop --desk-from "$PWD/work/desk.png"
run desk-panel 9 --desktop --desk-from "$PWD/work/desk.png" --panel desktop "$PWD/out/shown-desktop.png"
# The real ones: first macOS says no, then it is allowed (only possible on a machine like this one)
run desk-denied 8 --desktop --monitor-window
if [[ desk-real =~ ^($ONLY) ]]; then
	sudo sqlite3 "/Library/Application Support/com.apple.TCC/TCC.db" "INSERT OR REPLACE INTO access
		(service, client, client_type, auth_value, auth_reason, auth_version, indirect_object_identifier, flags, last_modified)
		VALUES ('kTCCServiceScreenCapture', '$(plutil -extract CFBundleIdentifier raw "$APP/Contents/Info.plist")', 0, 2, 4, 1, 'UNUSED', 0, strftime('%s','now'))" \
		&& echo "screen capture allowed for the checks" || echo "could not allow screen capture"
	sudo pkill tccd || true
fi
run desk-real 14 --desktop
# The headset comes off: the same page as a window on the monitor
run web-monitor 14 --web "$PAGE?src=clip.mp4" --web-do "wait 4; off; wait 2; on; wait 2; off; wait 1"
run web-again 14 --web "$PAGE?src=clip.mp4" --web-do "wait 4; off; wait 2; on; wait 2; say; watch; wait 2; say"

has() { # run, text
	[[ "$1" =~ ^($ONLY) ]] || return 0
	grep -q -- "$2" "out/$1.log" || { echo "$1: “$2” is missing"; FAILED=1; }
}
FAILED=0
has local-file "half-equirect 180°, stereo SBS"
has local-file "decodable: yes"
has flat-film "flat screen, stereo top/bottom"
has hdr-none "BT.709, ordinary colours"
has hdr-hlg "10-bit, full range, BT.2020, HDR (HLG)"
has hdr-pq "10-bit, video range, BT.2020, HDR (PQ)"
has hdr-hlg "HDR (HLG): converted"
has site-list "2 categories, 13 entries"
has site-video "h265 2048"
has site-video "half-equirect 180°, stereo SBS"
has site-video "decodable: yes"
has web-page "pressed, typed hi there"
has web-video "watching in VR: 4096×2048, half-equirect 180°, stereo SBS"
has web-video "say.*\|\[check\] watching"
has web-back "\[check\] watching.*paused"
has web-back "\[check\] page"
has web-cube "watching in VR: 1920×1080, flat screen, mono"
has web-cube "projection: 360° cube"
# The chart's upper colours look the same whichever way the video wrote them down
if [[ hdr-hlg =~ ^($ONLY) ]]; then
	colours() { ffmpeg -v error -i "out/$1.png" -vf "crop=iw*0.28:ih*0.022:iw*0.157:ih*0.508,scale=8:1:flags=area,format=rgb24" -f rawvideo - | od -An -v -tu1 | tr -s ' \n' ' '; }
	want=$(colours hdr-none); echo "hdr-none: $want"
	for kind in hlg pq; do
		got=$(colours "hdr-$kind"); echo "hdr-$kind: $got"
		echo "$want|$got" | awk -F'|' '{ n = split($1, a, " "); m = split($2, b, " ")
			for (i = 1; i <= n; i++) { d = a[i] - b[i]; if (d < 0) d = -d; if (d > most) most = d; if (a[i] > top) top = a[i] }
			print "  apart by " most " of 255 at most"; exit !(n == 24 && m == 24 && top > 120 && most <= 8) }' \
			|| { echo "hdr-$kind: the colours are not those of the ordinary video"; FAILED=1; }
	done
fi
# Not blank: the page's colours are on the screen (a blank window is all grey)
if [[ web-monitor =~ ^($ONLY) ]]; then
	ffmpeg -v error -i out/web-monitor.png -vf "crop=iw*0.5:ih*0.3:iw*0.05:ih*0.4,signalstats,metadata=print:key=lavfi.signalstats.SATAVG:file=-" -f null - \
		| sed -n 's/.*SATAVG=//p' | awk '{ exit !($1 > 20) }' || { echo "web-monitor: the page is blank"; FAILED=1; }
fi
# The keyboard is not only there but seen: its keys are lighter than the start page
if [[ bar-tap =~ ^($ONLY) ]]; then
	ffmpeg -v error -i out/bar-tap.png -vf "crop=iw*0.3:ih*0.06:iw*0.12:ih*0.69,format=gray,signalstats,metadata=print:key=lavfi.signalstats.YAVG:file=-" -f null - \
		| sed -n 's/.*YAVG=//p' | awk '{ print "bar-tap: brightness " $1; ok = $1 > 40 } END { exit !ok }' || { echo "bar-tap: the keyboard can't be seen"; FAILED=1; }
fi
has web-keys "typed hi To"
has bar-tap "address “local” being typed, keyboard"
has bar-type "address “http://localhost:8099/web.html”"
has bar-go "address “”$"
has bar-go "opening localhost"
has bar-go "address “ac” being typed$"
has bar-after "typed x”"
has zoom-out "zoom: 45%"
has zoom-depth "3D depth: 20"
has place-own "\\[room\\] Jupiter, 8192×8192"
has lean "head=+40,+0,-20cm"
has place-film "Cinema is here"
has place-film "\\[room\\] Cinema, 4096×2048"
has place-missing "can't fetch Lake pier: answer 404"
has desk-picture "\\[desktop\\] running"
has desk-picture "desk=picture"
has desk-denied "\\[desktop\\] denied"
has desk-denied "\\[desktop\\] window about access"
if [[ desk-real =~ ^($ONLY) ]]; then grep -a "\[desktop\]\| desk=" out/desk-real.log | head -12; fi
for page in videos places settings sites web controls picture format place; do has "panel-$page" "shapes drawn in"; done
has panel-clicks "panel up, videos, Videos, scrolled 0; nothing playing"
has panel-clicks "seek to 4 s" # (the picture then is the next key frame's)
has panel-clicks "panel up, player.* paused at"
has panel-clicks "1.25×, Flat"
has panel-clicks "panel up, player + picture.*screen 130°, volume 0%"
has panel-clicks "player + place.*Dark"
has panel-clicks "panel up, videos.*film\|panel up, videos.*paused"
has panel-clicks "panel away, player"
has panel-scroll "Golf trips, scrolled 1[0-9][0-9][0-9]; nothing"
has panel-scroll "Hole [12][0-9] playing"
has panel-sites "2 categories, 13 entries"
if grep -hE "\[panel\] (off the panel|overlap|no symbol)" out/*.log | sort -u | tee out/panel-faults.txt | grep .; then FAILED=1; fi
has slow-list "window about access opened"
has slow-done "macOS has its answer"
has web-again "\\[check\\] page.*2560×1544"
has web-again "\\[check\\] watching.*4096×2048"
[[ $FAILED == 0 ]] || exit 1
echo "Try-out passed"
