#!/usr/bin/env python3
"""Generate (and optionally play) a 3-second 440 Hz stereo test tone."""
import argparse
import math
import struct
import wave

RATE = 48000
DURATION = 3
FREQ = 440


def write(path: str) -> None:
    w = wave.open(path, "wb")
    w.setnchannels(2)
    w.setsampwidth(2)
    w.setframerate(RATE)
    frames = bytearray()
    for i in range(RATE * DURATION):
        v = int(8000 * math.sin(2 * math.pi * FREQ * i / RATE))
        frames += struct.pack("<hh", v, v)
    w.writeframes(bytes(frames))
    w.close()


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("-o", "--output", default="test-tone.wav")
    ap.add_argument("--play", action="store_true", help="play via pw-play after generating")
    args = ap.parse_args()
    write(args.output)
    print(f"wrote {args.output}")
    if args.play:
        import subprocess
        subprocess.run(["wpctl", "set-volume", "@DEFAULT_AUDIO_SINK@", "30%"], check=False)
        subprocess.run(["pw-play", args.output], check=False)


if __name__ == "__main__":
    main()
