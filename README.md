# goose-h264

An H.264 video encoder for Goose programs, written in Goose without any C. It
is made for live views of a screen: every picture can be shown as soon as it
arrives, unchanged areas cost nothing, and scrolled pages and dragged windows
are recognized as motion.

This is a first version. It produces Constrained Baseline video, the profile
that browsers accept over WebRTC. It only encodes.

## Use

Place [src/h264](src/h264) next to your program's main file.

```goose
import std;
import h264.encoder;

fn main() {
    var encoder = h264::Encoder {};
    h264::start(encoder, h264::Settings { width: 640, height: 480, bitrate: 3000000, .. });

    // Four bytes per pixel: blue, green, red, and one that is ignored.
    var pixels: u8[>..] = [];
    pixels.resize(640 * 480 * 4, 200);
    var video: u8[>..] = [];
    let report = h264::encode(encoder, pixels, 640 * 4, 0, video);
    assert(report.key && report.bytes == video.len);

    // The same picture again needs no data.
    video.clear();
    h264::encode(encoder, pixels, 640 * 4, 33333, video);
    assert(video.len == 0);
}
```

- `encode` takes the pixels, the bytes per row and the capture time in
  microseconds. It appends one access unit in the Annex B format, with the
  parameter sets in front of each key frame.
- Keep calling it at your frame rate even when nothing changes. After a large
  change it sends a rough picture first and sharpens it in later calls. Once
  that is done it appends nothing.
- `encode_with` is `encode` with a block that it runs after each row of
  macroblocks and between earlier steps, for programs with one thread:
  `h264::encode_with(encoder, pixels, stride, time, video) { take_sound(); };`
- `request_key` makes the next picture decodable on its own. Call it when a
  viewer joins or reports a loss, since each picture depends on the last.
- `set_bitrate` follows a new estimate of the connection.
- `Settings` also has the frame rate, the byte order (`order: h264::Order.Rgb`
  for red first), the quality limits, and `burst_ms`, the delay that one large
  change may add. A `bitrate` of 0 keeps the quality at `min_qp` instead.

[src/encode.goose](src/encode.goose) is a complete program that encodes raw
frames from stdin:

```sh
./build.sh src/encode.goose
./build/encode.elf 1920 1080 30 4000000 < frames.bgra > video.264
```

[build.sh](build.sh) downloads and verifies goosew v2026.6-24 and wtime-aot
v0.18.48 on Linux x86-64, then produces a Wasm file and a standalone ELF. With
its flags no array can exceed 64 MiB, which limits pictures to about 16
million pixels.

## Limits

- **No deblocking filter.** The stream turns it off, which keeps text sharp
  and encoding fast. Photos and video show blocks at low bitrates.
- **Whole-pixel motion only**, on whole macroblocks, so video inside the
  screen takes more bits than it could.
- One slice per picture, one reference picture and one thread.
- At 1080p and 30 frames per second the stream is level 4.0. WebRTC offers
  often name level 3.1 (`42e01f`), which covers 720p. The session has to
  negotiate a higher level for 1080p.
- It has been checked with FFmpeg and with Chromium, whose software decoder is
  also FFmpeg's. No unrelated decoder and no hardware decoder has been tried.

## Speed

1920x1080 at a fixed quality (QP 24), on one thread of a shared 2.3 GHz Intel
Xeon:

| Scene | First frame | Later frames | Changed | Found by motion | Later sizes |
|---|---:|---:|---:|---:|---:|
| still | 71 ms | 1.6 ms | 0% | 0% | 0.0 KB |
| typing | 69 ms | 2.1 ms | 0% | 0% | 0.1 KB |
| scrolling | 67 ms | 15.5 ms | 26% | 96% | 10.8 KB |
| dragging | 72 ms | 9.2 ms | 13% | 96% | 5.3 KB |
| video | 81 ms | 33.1 ms | 26% | 0% | 30.5 KB |

The scenes are synthetic, see [tests/scenes.py](tests/scenes.py). Each number
is a median over frames, using the fastest of five rounds for each frame. A
change of the whole screen takes as long as a first frame, so it misses a 33
ms deadline. To repeat this, run `./build.sh tests/bench.goose` and then
`python3 tests/bench.py`.

## Tests

```sh
python3 -m pip install -r tests/requirements.txt
./build.sh tests/driver.goose
python3 tests/test.py       # needs FFmpeg
python3 tests/browser.py    # needs Playwright with a Chromium that has H.264
```

Both compare every decoded sample with what the encoder predicted, over text,
scrolling, dragging, video and noise. `test.py` also covers QP 10 to 51, odd
sizes, key frame requests and the bitrate.

## Patents

H.264 is covered by patents, and the license of this code grants no rights to
them. [Via LA](https://www.via-la.com/licensing-2/avc-h%20264/) runs the
patent pool. Its public summary lists no royalty for the first 100,000 units a
year. Check with a lawyer before you ship a product with it.

## License

[MIT](LICENSE)
