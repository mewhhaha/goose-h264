"""Checks that FFmpeg shows exactly the pixels the encoder expects.

Run ./build.sh tests/driver.goose first.
"""
import concurrent.futures
import sys

import numpy as np

import codec
import scenes


def run(images, size, change=None, padding=0, rgb=False, **settings):
    """Encodes, decodes with FFmpeg, compares, and returns every frame."""
    frames, stream, expected = [], b"", []
    with codec.Encoder(*size, rgb=rgb, **settings) as encoder:
        for i, image in enumerate(images):
            if change:
                change(encoder, i)
            frame = encoder.encode(image, padding)
            frames.append(frame)
            stream += frame.data
            if frame.data:
                expected.append(codec.crop(frame.decoded, encoder.whole, size))
        whole = encoder.whole
    decoded = codec.ffmpeg_decode(stream, size)
    assert len(decoded) == len(expected), (len(decoded), len(expected))
    for i, (a, b) in enumerate(zip(decoded, expected)):
        assert np.array_equal(a, b), f"picture {i} differs in {np.count_nonzero(a != b)} samples"
    return frames, stream, whole


def scene(name, size, count, **settings):
    run(scenes.SCENES[name](*size, count), size, **settings)


def sharpens():
    """A still picture must reach full quality and then cost nothing."""
    images = scenes.still(640, 360, 90)
    frames, _, whole = run(images, (640, 360), bitrate=500_000)
    assert frames[0].qp > 20 and frames[-1].data == b""
    best = codec.psnr(images[0], frames[-1].decoded, whole)
    assert best > codec.psnr(images[0], frames[0].decoded, whole) + 3 and best > 44, best


def follows_motion():
    """Scrolling and dragging must be recognized, by odd distances as well."""
    for step in (16, 37):
        frames, _, _ = run(scenes.scrolling(960, 540, 6, step), (960, 540), bitrate=0)
        for frame in frames[2:]:
            assert frame.moved > frame.changed * 0.7, (step, frame.moved, frame.changed)
    frames, _, _ = run(scenes.dragging(960, 540, 6), (960, 540), bitrate=0)
    for frame in frames[1:]:
        assert frame.moved > frame.changed * 0.5, (frame.moved, frame.changed)


def sharpens_without_bitrate():
    """Dropping the bitrate limit must finish a picture that is still rough."""
    images = scenes.still(640, 360, 4)

    def change(encoder, i):
        if i == 1:
            encoder.set_bitrate(0)
    frames, _, whole = run(images, (640, 360), change, bitrate=500_000)
    assert frames[0].qp > 20 and frames[1].refined > 0, frames[1].refined
    assert frames[2].data == b"" and codec.psnr(images[0], frames[1].decoded, whole) > 44


def keeps_bitrate():
    for name in ("scrolling", "switching", "video"):
        for rate in (1_000_000, 4_000_000):
            frames, stream, _ = run(scenes.SCENES[name](640, 360, 60), (640, 360), bitrate=rate)
            # Two seconds, the allowed burst, and some room for misjudgement.
            assert len(stream) * 8 < rate * (2 + 0.25) * 1.25, (name, rate, len(stream) * 8)


def answers_requests():
    images = scenes.typing(320, 240, 12)

    def change(encoder, i):
        if i == 5:
            encoder.request_key()
        if i == 8:
            encoder.set_bitrate(300_000)
    frames, stream, _ = run(images, (320, 240), change)
    assert [i for i, f in enumerate(frames) if f.key] == [0, 5]
    # The stream must also decode when joined at the second key frame.
    tail = b"".join(f.data for f in frames[5:])
    assert len(codec.ffmpeg_decode(tail, (320, 240))) == sum(1 for f in frames[5:] if f.data)


def pixel_layouts():
    images = scenes.video(200, 120, 4)
    plain = run(images, (200, 120))[1]
    assert run(images, (200, 120), rgb=True)[1] == plain
    assert run(images, (200, 120), padding=13)[1] == plain


def lets_others_run():
    """encode_with must call its block often and encode the same."""
    for name in ("scrolling", "still"):
        images = scenes.SCENES[name](640, 360, 12)
        assert run(images, (640, 360), command=4)[1] == run(images, (640, 360))[1]


def colours():
    """Flat colours must convert to the BT.709 values within rounding."""
    for r, g, b in [(0, 0, 0), (255, 255, 255), (255, 0, 0), (0, 255, 0), (0, 0, 255), (12, 200, 99)]:
        image = np.full((32, 32, 3), (r, g, b), np.uint8)
        frame = run([image], (32, 32), bitrate=0, min_qp=10)[0][0]
        y = (0.2126 * r + 0.7152 * g + 0.0722 * b)
        want = [16 + y * 219 / 255, 128 + (b - y) / 1.8556 * 224 / 255, 128 + (r - y) / 1.5748 * 224 / 255]
        got = [frame.decoded[0], frame.decoded[1024], frame.decoded[1280]]
        assert all(abs(float(a) - c) <= 1.6 for a, c in zip(got, want)), ((r, g, b), got, want)


def main():
    checks = [(f.__name__, f, (), {}) for f in
              (sharpens, sharpens_without_bitrate, follows_motion, keeps_bitrate, answers_requests, pixel_layouts, lets_others_run, colours)]
    for name in scenes.SCENES:
        for qp in (10, 11, 15, 22, 27, 35, 44, 51):
            checks.append((f"{name} at QP {qp}", scene, (name, (176, 144), 6), dict(bitrate=0, min_qp=qp, max_qp=51)))
        checks.append((f"{name} at 1 Mbit/s", scene, (name, (640, 360), 30), dict(bitrate=1_000_000)))
    for size in [(1, 1), (2, 2), (15, 17), (16, 16), (17, 16), (33, 50), (16, 200), (200, 16), (641, 359)]:
        checks.append((f"size {size}", scene, ("video", size, 4), {}))
        checks.append((f"noise of size {size}", scene, ("static", size, 4), dict(bitrate=0)))
    failed = 0
    with concurrent.futures.ProcessPoolExecutor(max_workers=3) as pool:
        futures = [(name, pool.submit(f, *args, **settings)) for name, f, args, settings in checks]
        for name, future in futures:
            try:
                future.result()
            except Exception as error:
                failed += 1
                print(f"FAILED {name}: {error!r}")
    print(f"{len(checks) - failed} of {len(checks)} checks passed")
    sys.exit(failed > 0)


if __name__ == "__main__":
    main()
