#!/bin/bash
# Runs the built app without a headset (it then draws into a window), plays a
# local 180° 3D file and one from a stand-in site, and keeps pictures and logs.
set -euo pipefail
cd "$(dirname "$0")"
rm -rf out work && mkdir -p out work
APP="$PWD/../player/build/VR Player.app"
LOG="$HOME/Library/Logs/VRPlayer.log"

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

# Nothing outside the bundle and the system may be needed
otool -L "$APP/Contents/MacOS/vrplayer" | tee out/libraries.txt
if otool -L "$APP/Contents/MacOS/vrplayer" | grep -E '/opt/homebrew|/usr/local'; then
	echo "The app depends on a Homebrew library"; exit 1
fi

run() { # name, seconds, arguments…
	local name="$1" seconds="$2"; shift 2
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
trap 'kill $SITE 2>/dev/null || true' EXIT
sleep 1

run local-file 14 "$PWD/work/Test clip_180_SBS.mp4"
run flat-film 12 "$PWD/work/film_1080p_30fps_stereo_abl.mp4"
run site-list 10 --site 127.0.0.1:8099
run monitor-window 8 --monitor-window --site 127.0.0.1:8099
run site-video 14 --site 127.0.0.1:8099 --play-first

grep -q "half-equirect 180°, stereo SBS" out/local-file.log
grep -q "decodable: yes" out/local-file.log
grep -q "flat screen, stereo top/bottom" out/flat-film.log
grep -q "2 categories, 13 entries" out/site-list.log
grep -q "h265 2048" out/site-video.log
grep -q "half-equirect 180°, stereo SBS" out/site-video.log
grep -q "decodable: yes" out/site-video.log
echo "Try-out passed"
