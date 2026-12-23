"""Measures the time per 1080p frame for each scene.

Prints a Markdown table of medians over the frames after the first, taking the
fastest of several rounds for each frame because other work on a shared
machine only ever adds time. The first argument is the number of rounds.

Run ./build.sh tests/bench.goose first.
"""
import statistics
import subprocess
import sys

import numpy as np

import codec
import scenes

SIZE = 1920, 1080
COUNT = 10


def main():
    rounds = int(sys.argv[1]) if len(sys.argv) > 1 else 5
    print("| Scene | First frame | Later frames | Changed | Found by motion | Later sizes |")
    print("|---|---:|---:|---:|---:|---:|")
    for name in ("still", "typing", "scrolling", "dragging", "video"):
        raw = b"".join(np.dstack([image[:, :, ::-1], np.zeros(image.shape[:2], np.uint8)]).tobytes()
                       for image in scenes.SCENES[name](*SIZE, COUNT))
        times, facts = [], None
        for _ in range(rounds):
            out = subprocess.run([codec.ROOT / "build/bench.elf", *map(str, SIZE), "0", "24"],
                                 input=raw, check=True, capture_output=True).stdout
            lines = [[int(v) for v in line.split()] for line in out.splitlines()]
            times.append([line[0] / 1e6 for line in lines])
            facts = lines
        best = [min(t) for t in zip(*times)]
        size, changed, moved = (statistics.median(line[i] for line in facts[1:]) for i in (1, 2, 3))
        print(f"| {name} | {best[0]:.0f} ms | {statistics.median(best[1:]):.1f} ms | {changed / 8160:.0%} | "
              f"{moved / max(changed, 1):.0%} | {size / 1000:.1f} KB |")


if __name__ == "__main__":
    main()
