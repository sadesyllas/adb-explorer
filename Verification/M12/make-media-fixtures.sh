#!/bin/sh
set -eu

# FFmpeg generates disposable test inputs. ADB Explorer does not use it.
if [ "$#" -ne 2 ]; then
    echo "Usage: $0 EXISTING_JPEG_FIXTURE_DIR REPLACEMENT_PNG" >&2
    exit 2
fi
root=$1
replacement=$2
ffmpeg_fixture() {
    ffmpeg -hide_banner -loglevel error -nostdin -n "$@"
}

ffmpeg_fixture -f lavfi -i 'color=c=navy:s=640x480' -vf 'drawbox=x=180:y=100:w=280:h=280:c=yellow:t=fill' \
    -frames:v 1 "$root/0001.png"
ffmpeg_fixture -f lavfi -i 'color=c=black:s=640x480' -vf 'drawbox=x=180:y=100:w=280:h=280:c=magenta:t=fill' \
    -frames:v 1 "$replacement"
ffmpeg_fixture -f lavfi -i 'testsrc=duration=2:size=320x240:rate=8' "$root/0002.gif"
ffmpeg_fixture -f lavfi -i 'testsrc2=duration=2:size=320x240:rate=8' -f apng -plays 0 "$root/0003.png"
ffmpeg_fixture -f lavfi -i 'testsrc2=duration=3:size=640x360:rate=24' -c:v libx264 -pix_fmt yuv420p \
    -movflags +faststart "$root/0004.mp4"
ffmpeg_fixture -f lavfi -i 'smptebars=duration=2:size=640x360:rate=24' -c:v libx265 -pix_fmt yuv420p \
    -x265-params log-level=error -tag:v hvc1 "$root/0005.mov"
ffmpeg_fixture -f lavfi -i 'sine=frequency=440:duration=2' -i "$root/0001.png" -map 0:a -map 1:v \
    -c:a libmp3lame -c:v mjpeg -disposition:v attached_pic "$root/0006.mp3"
audio='aevalsrc=0.65*sin(2*PI*440*t)*sin(2*PI*t/5):s=44100:d=5'
ffmpeg_fixture -f lavfi -i "$audio" -c:a aac "$root/0007.m4a"
ffmpeg_fixture -f lavfi -i "$audio" -c:a flac "$root/0008.flac"
ffmpeg_fixture -f lavfi -i "$audio" -c:a pcm_s16le "$root/0009.wav"
printf '\377\330\377\340corrupt synthetic data' > "$root/0010.jpg"
ffmpeg_fixture -f lavfi -i 'testsrc2=duration=2:size=320x240:rate=8' -f lavfi -i "$audio" \
    -c:v libvpx-vp9 -c:a libopus -shortest "$root/0011.mkv"
ffmpeg_fixture -f lavfi -i "$audio" -c:a vorbis -strict experimental -ac 2 "$root/0012.ogg"
cp "$root/0001.png" "$root/0013.unknownmedia"
cp "$root/0004.mp4" "$root/0014.unknownmedia"
cp "$root/0009.wav" "$root/0015.unknownmedia"
printf '%s\n' 'Synthetic text. Finder should retain its usual icon.' > "$root/0016.txt"
python3 - "$root/0006.mp3" "$root/0017.mp3" <<'PY'
from pathlib import Path
import sys

source, target = map(Path, sys.argv[1:])
data = bytearray(source.read_bytes())
start = data.index(b"\xff\xd8\xff")
end = data.index(b"\xff\xd9", start) + 2
data[start:end] = bytes(end - start)
with target.open("xb") as output:
    output.write(data)
PY
cp "$root/0004.mp4" "$root/IMG_3150a.mp4"
cp "$root/0006.mp3" "$root/IMG_3296a.mp3"
