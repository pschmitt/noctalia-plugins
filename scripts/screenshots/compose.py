#!/usr/bin/env python3
"""Auto-crop captured headless Noctalia frames and build README composites."""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


CHROMA_HEX = "#010203"


def run_magick(args: list[str]) -> str:
    cmd = ["magick", *args]
    res = subprocess.run(cmd, check=True, capture_output=True, text=True)
    return res.stdout.strip()


def crop_surface(
    src: Path,
    dst: Path,
    *,
    top_skip: int = 0,
    bottom_skip: int = 0,
    pad: int = 0,
    fuzz: str = "2%",
    max_y: int | None = None,
) -> bool:
    """Crop a solid-chroma capture tightly around the rendered Noctalia surface."""
    info = run_magick(["identify", "-format", "%w %h", str(src)])
    w, h = (int(x) for x in info.split())

    region_y = max(0, top_skip)
    region_h = (max_y if max_y is not None else h - bottom_skip) - region_y
    if region_h <= 0:
        return False

    # Find bounding box of non-chroma pixels inside the search region.
    bbox_str = run_magick(
        [
            str(src),
            "-crop",
            f"{w}x{region_h}+0+{region_y}",
            "+repage",
            "-bordercolor",
            CHROMA_HEX,
            "-border",
            "1",
            "-fuzz",
            fuzz,
            "-trim",
            "-format",
            "%w %h %X %Y",
            "info:",
        ]
    )
    parts = bbox_str.split()
    if len(parts) != 4:
        return False
    bw, bh, bx, by = int(parts[0]), int(parts[1]), int(parts[2]), int(parts[3])
    if bw <= 2 or bh <= 2:
        return False

    # Undo the 1px border offset and translate back into full-image coordinates.
    x0 = max(0, bx - 1 - pad)
    y0 = max(0, region_y + by - 1 - pad)
    x1 = min(w, bx - 1 + bw + pad)
    y1 = min(h, region_y + by - 1 + bh + pad)
    cw, ch = x1 - x0, y1 - y0
    if cw <= 2 or ch <= 2:
        return False

    dst.parent.mkdir(parents=True, exist_ok=True)
    run_magick(
        [
            str(src),
            "-crop",
            f"{cw}x{ch}+{x0}+{y0}",
            "+repage",
            # Turn the backdrop around the rounded corners transparent. The
            # border makes all four corners reachable from one flood fill.
            "-alpha",
            "set",
            "-bordercolor",
            CHROMA_HEX,
            "-border",
            "1",
            "-fuzz",
            fuzz,
            "-fill",
            "none",
            "-draw",
            "alpha 0,0 floodfill",
            "-shave",
            "1x1",
            "+repage",
            "-strip",
            str(dst),
        ]
    )
    return True


def image_size(path: Path) -> tuple[int, int]:
    w, h = run_magick(["identify", "-format", "%w %h", str(path)]).split()
    return int(w), int(h)


def panel_path(repo_root: Path, name: str) -> Path:
    return repo_root / "plugins" / name / "screenshots" / "panel.png"


def scaled(src: Path, dst: Path, factor: float) -> tuple[int, int]:
    run_magick([str(src), "-filter", "Lanczos", "-resize", f"{factor * 100:.4f}%", str(dst)])
    return image_size(dst)


def paste(cmd: list[str], img: Path, x: int, y: int) -> None:
    """Append an image with a soft drop shadow at x, y to a composite command."""
    cmd.extend(
        [
            "(",
            str(img),
            "-background",
            "#000000",
            "-shadow",
            "60x24+0+0",
            ")",
            "-geometry",
            f"{x - 48:+d}{y - 32:+d}",
            "-composite",
            str(img),
            "-geometry",
            f"{x:+d}{y:+d}",
            "-composite",
        ]
    )


def build_at_a_glance(repo_root: Path, out_path: Path) -> None:
    """Compose all detail panels at one common scale in three packed columns."""
    names = [
        "ha",
        "ha-ai-usage",
        "obs-studio",
        "syncthing",
        "timewarrior",
        "battery-icon",
        "duo-status",
        "mic-state",
        "fan-control",
        "screencast",
        "lan-mouse",
    ]
    panels = {n: p for n in names if (p := panel_path(repo_root, n)).exists()}
    if not panels:
        print("No panel screenshots available for plugins-at-a-glance.png", file=sys.stderr)
        return

    cols, col_w, gutter, outer = 3, 800, 48, 64
    factor = min(1.0, col_w / max(image_size(p)[0] for p in panels.values()))

    with tempfile.TemporaryDirectory() as tmp:
        cards = []
        for name, src in panels.items():
            card = Path(tmp) / f"{name}.png"
            w, h = scaled(src, card, factor)
            cards.append((h, w, card))
        # Tallest first into the shortest column keeps the columns even.
        cards.sort(key=lambda c: c[0], reverse=True)
        columns: list[list[tuple[int, int, Path]]] = [[] for _ in range(cols)]
        heights = [0] * cols
        for card in cards:
            i = heights.index(min(heights))
            columns[i].append(card)
            heights[i] += card[0] + gutter

        inner_h = max(heights) - gutter
        canvas_w = outer * 2 + cols * col_w + (cols - 1) * gutter
        cmd = ["-size", f"{canvas_w}x{outer * 2 + inner_h}", "gradient:#171b2b-#0d0f17"]
        for i, column in enumerate(columns):
            spare = inner_h - sum(c[0] for c in column)
            gap = spare // (len(column) - 1) if len(column) > 1 else 0
            y = outer
            for h, w, card in column:
                x = outer + i * (col_w + gutter) + (col_w - w) // 2
                paste(cmd, card, x, y)
                y += h + min(gap, gutter * 3)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        run_magick([*cmd, "-strip", str(out_path)])


def build_hero(repo_root: Path, bar_strip: Path | None, out_path: Path) -> None:
    """Compose the main README hero: the bar strip above three panels."""
    panels = [
        p for n in ("timewarrior", "ha-ai-usage", "syncthing") if (p := panel_path(repo_root, n)).exists()
    ]
    if not panels or bar_strip is None or not bar_strip.exists():
        print("Missing inputs for noctalia-plugins-hero.png", file=sys.stderr)
        return

    canvas_w, outer, gutter = 2720, 72, 56
    with tempfile.TemporaryDirectory() as tmp:
        bar = Path(tmp) / "bar.png"
        bar_w, bar_h = scaled(bar_strip, bar, min(1.0, (canvas_w - outer * 2) / image_size(bar_strip)[0]))

        avail = canvas_w - outer * 2 - gutter * (len(panels) - 1)
        factor = min(1.0, avail / sum(image_size(p)[0] for p in panels))
        cards = []
        for i, src in enumerate(panels):
            card = Path(tmp) / f"{i}.png"
            cards.append((card, *scaled(src, card, factor)))

        panels_y = outer + bar_h + gutter
        canvas_h = panels_y + max(h for _, _, h in cards) + outer
        cmd = ["-size", f"{canvas_w}x{canvas_h}", "gradient:#232a45-#0d0f17"]
        paste(cmd, bar, (canvas_w - bar_w) // 2, outer)
        x = (canvas_w - sum(w for _, w, _ in cards) - gutter * (len(cards) - 1)) // 2
        for card, w, _ in cards:
            paste(cmd, card, x, panels_y)
            x += w + gutter
        out_path.parent.mkdir(parents=True, exist_ok=True)
        run_magick([*cmd, "-strip", str(out_path)])


def main() -> int:
    parser = argparse.ArgumentParser(description="Crop and composite Noctalia plugin screenshots")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_crop = sub.add_parser("crop", help="Crop a captured surface against the chroma backdrop")
    p_crop.add_argument("src", type=Path)
    p_crop.add_argument("dst", type=Path)
    p_crop.add_argument("--top-skip", type=int, default=0)
    p_crop.add_argument("--bottom-skip", type=int, default=0)
    p_crop.add_argument("--max-y", type=int, default=None)
    p_crop.add_argument("--pad", type=int, default=8)
    p_crop.add_argument("--fuzz", default="2%")

    p_comp = sub.add_parser("composites", help="Generate root README hero and at-a-glance images")
    p_comp.add_argument("--repo-root", type=Path, required=True)
    p_comp.add_argument("--bar-strip", type=Path, default=None)

    args = parser.parse_args()
    if args.cmd == "crop":
        ok = crop_surface(
            args.src,
            args.dst,
            top_skip=args.top_skip,
            bottom_skip=args.bottom_skip,
            max_y=args.max_y,
            pad=args.pad,
            fuzz=args.fuzz,
        )
        return 0 if ok else 1

    if args.cmd == "composites":
        build_hero(args.repo_root, args.bar_strip, args.repo_root / "assets" / "noctalia-plugins-hero.png")
        build_at_a_glance(args.repo_root, args.repo_root / "assets" / "plugins-at-a-glance.png")
        return 0

    return 2


if __name__ == "__main__":
    if shutil.which("magick") is None:
        print("magick (ImageMagick) is required on PATH", file=sys.stderr)
        sys.exit(1)
    sys.exit(main())
