"""Synthetic screens: text, windows, scrolling, dragging, video and noise."""
import random

import numpy as np
from PIL import Image, ImageDraw, ImageFont

WORDS = ("the quick brown fox jumps over a lazy dog while screen capture keeps every letter sharp "
         "fn main() { let x = 42; } return true if err != nil import std; 0123456789 <div class=>").split()


def page(width, height, seed=0, dark=False):
    """A window full of text with a toolbar, a sidebar and coloured words."""
    rng = random.Random(seed)
    back, ink = ((30, 30, 34), (220, 220, 220)) if dark else ((255, 255, 255), (20, 20, 20))
    image = Image.new("RGB", (width, height), back)
    draw = ImageDraw.Draw(image)
    font = ImageFont.load_default(13)
    side = width // 6
    draw.rectangle((0, 0, side, height), fill=(45, 50, 65))
    for y in range(8, height, 24):
        draw.text((8, y), rng.choice(WORDS)[:side // 8], font=font, fill=(200, 205, 215))
    for y in range(4, height, 18):
        x = side + 12 + 16 * rng.randrange(4)
        while x < width - 40 and rng.random() > 0.08:
            word = rng.choice(WORDS)
            colour = rng.choice([ink] * 5 + [(200, 60, 60), (60, 120, 220), (40, 150, 80)])
            draw.text((x, y), word, font=font, fill=colour)
            x += draw.textlength(word + " ", font=font)
    return np.array(image)


def photo(width, height, phase=0.0):
    """Smooth moving colours with fine texture, like a video."""
    y, x = np.mgrid[0:height, 0:width].astype(np.float32)
    planes = [127 + 80 * np.sin(x / (31 + 9 * c) + phase * (c + 1)) * np.cos(y / (23 + 7 * c) - phase)
              + 12 * np.sin(x * 1.3 + y * 0.7 + phase * 5) for c in range(3)]
    return np.clip(np.stack(planes, -1), 0, 255).astype(np.uint8)


def noise(width, height, seed=0):
    return np.random.default_rng(seed).integers(0, 256, (height, width, 3), dtype=np.uint8)


def still(width, height, count):
    first = page(width, height)
    return [first] * count


def typing(width, height, count):
    image = Image.fromarray(page(width, height))
    draw = ImageDraw.Draw(image)
    font = ImageFont.load_default(13)
    frames = []
    for i in range(count):
        x = width // 5 + 9 * (i % 40)
        draw.rectangle((x, height // 2, x + 9, height // 2 + 17), fill=(255, 255, 255))
        draw.text((x, height // 2), "abcdefgh"[i % 8], font=font, fill=(0, 0, 0))
        frames.append(np.array(image))
    return frames


def scrolling(width, height, count, step=37):
    """The page moves inside a frame that stays still."""
    long = page(width, height + step * count, seed=3)
    frames = []
    for i in range(count):
        frame = page(width, height, seed=3).copy() if i == 0 else frames[0].copy()
        frame[40:height - 20, width // 6 + 1:] = long[40 + step * i:height - 20 + step * i, width // 6 + 1:]
        frames.append(frame)
    return frames


def dragging(width, height, count):
    back = page(width, height, seed=5)
    window = page(width // 2, height // 2, seed=6, dark=True)
    frames = []
    for i in range(count):
        frame = back.copy()
        x, y = min(10 + 13 * i, width // 2), min(20 + 6 * i, height // 2)
        frame[y:y + window.shape[0], x:x + window.shape[1]] = window
        frames.append(frame)
    return frames


def switching(width, height, count):
    """A completely different screen every few frames."""
    pages = [page(width, height, seed=20 + i, dark=i % 2 == 1) for i in range(count // 8 + 1)]
    return [pages[i // 8] for i in range(count)]


def video(width, height, count):
    """A moving picture inside a page."""
    back = page(width, height, seed=9)
    h, w = height // 2, width // 2
    frames = []
    for i in range(count):
        frame = back.copy()
        frame[h // 2:h // 2 + h, w // 2:w // 2 + w] = photo(w, h, i * 0.11)
        frames.append(frame)
    return frames


def static(width, height, count):
    """Noise, the worst case for any encoder."""
    return [noise(width, height, i) for i in range(count)]


SCENES = {f.__name__: f for f in (still, typing, scrolling, dragging, switching, video, static)}
