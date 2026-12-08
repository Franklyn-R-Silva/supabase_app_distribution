#!/usr/bin/env python3
"""Builds the README images and GIFs from rendered frames.

1. Render the frames (from the repository root):
       flutter test tool/capture_media_test.dart
2. Assemble them:
       python3 tool/build_media.py

Requires Pillow. Frames are read from screenshots/frames/<scene>/ and the
results are written to screenshots/. The banner is separate: see the comment
at the top of tool/banner.html.
"""

from __future__ import annotations

from pathlib import Path

from PIL import Image, ImageChops

ROOT = Path(__file__).resolve().parent.parent
FRAMES = ROOT / "screenshots" / "frames"
OUT = ROOT / "screenshots"


def _frames(scene: str) -> tuple[list[Path], list[int]]:
    directory = FRAMES / scene
    files = sorted(directory.glob("*.png"))
    durations_file = directory / "durations.txt"
    # Every capture writes durations.txt when it finishes; without it the
    # capture stopped partway and the frames are incomplete.
    if not files or not durations_file.exists():
        raise SystemExit(f"{scene}: no finished capture in {directory}")
    durations = [int(x) for x in durations_file.read_text().split()]
    if len(durations) != len(files):
        raise SystemExit(f"{scene}: {len(files)} frames, {len(durations)} durations")
    return files, durations


def _resize(image: Image.Image, width: int) -> Image.Image:
    height = round(image.height * width / image.width)
    return image.resize((width, height), Image.LANCZOS)


def build_gif(scene: str, width: int, name: str, colors: int = 128) -> None:
    files, durations = _frames(scene)
    frames: list[Image.Image] = []
    times: list[int] = []
    previous = None
    for file, duration in zip(files, durations):
        image = _resize(Image.open(file).convert("RGB"), width)
        # Merge frames identical to the previous one into a longer frame.
        if previous is not None and ImageChops.difference(image, previous).getbbox() is None:
            times[-1] += duration
            continue
        frames.append(image)
        times.append(duration)
        previous = image
    times[-1] += 1200  # rest on the last frame before looping

    # One palette for the whole animation, sampled across it, so colours do not
    # shift from frame to frame. No dithering: flat UI compresses far better.
    step = max(1, len(frames) // 16)
    sample = frames[::step] + [frames[-1]]
    strip = Image.new("RGB", (width, frames[0].height * len(sample)))
    for i, frame in enumerate(sample):
        strip.paste(frame, (0, i * frames[0].height))
    palette = strip.quantize(colors=colors, method=Image.Quantize.MEDIANCUT)
    quantized = [f.quantize(palette=palette, dither=Image.Dither.NONE) for f in frames]

    target = OUT / f"{name}.gif"
    quantized[0].save(
        target,
        save_all=True,
        append_images=quantized[1:],
        duration=times,
        loop=0,
        optimize=True,
        disposal=1,
    )
    print(f"{target.name}: {len(quantized)} frames, {target.stat().st_size / 1e6:.2f} MB")


def build_still(scene: str, width: int, name: str) -> None:
    files, _ = _frames(scene)
    image = _resize(Image.open(files[-1]).convert("RGB"), width)
    target = OUT / f"{name}.png"
    image.save(target, optimize=True)
    print(f"{target.name}: {image.width}x{image.height}, {target.stat().st_size / 1e6:.2f} MB")


def main() -> None:
    build_still("still_states", 1656, "states")
    build_still("still_layouts", 1656, "layouts")
    build_gif("update_flow", 360, "update-flow")
    build_gif("publish", 860, "publish")


if __name__ == "__main__":
    main()
