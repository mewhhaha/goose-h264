# Contributing to goose-h264

Everything is written from ITU-T H.264, in Goose alone. Never copy from or
translate x264, which is GPL, or any other encoder. FFmpeg and Chromium only
serve as decoders in the tests.

The required path is `goosew` direct Wasm, then `wtime-aot`. Goose has no
vector types, so hot code works on packed pixels in 64-bit integers, as
[pixels.goose](src/h264/pixels.goose) does. goosew merges byte loads into one
wide load but not byte stores, which is why pictures are arrays of `u64`.

## Before a change lands

Run this at both `GOOSE_OPT=-O0` and `-O2`:

```sh
./build.sh tests/driver.goose
python3 tests/test.py
python3 tests/browser.py
```

The encoder's own picture must equal the decoder's in every sample. One
difference spreads through all later pictures, so never allow a tolerance.
Measure speed changes with `tests/bench.py` and update the README.
