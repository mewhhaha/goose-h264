"""Decodes encoded scenes with Chromium's WebCodecs and compares every pixel.

Needs Playwright with a Chromium that can decode H.264.
"""
import base64
import functools
import http.server
import json
import os
import pathlib
import subprocess
import tempfile
import threading

import codec
import scenes

SIZE = 640, 360
PAGE = """
async ({units, codec}) => {
  const frames = [];
  let failure = null;
  const decoder = new VideoDecoder({
    output: f => frames.push(f), error: e => { failure = String(e); }});
  const config = {codec, optimizeForLatency: true};
  if (!(await VideoDecoder.isConfigSupported(config)).supported) return {failure: 'not supported'};
  decoder.configure(config);
  units.forEach(([key, data], i) => decoder.decode(new EncodedVideoChunk({
    type: key ? 'key' : 'delta', timestamp: i * 33333, data: Uint8Array.from(atob(data), c => c.charCodeAt(0))})));
  await decoder.flush();
  const hashes = [];
  let space = null;
  for (const f of frames) {
    const bytes = new Uint8Array(f.allocationSize());
    await f.copyTo(bytes);
    const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes));
    hashes.push(f.format + ' ' + Array.from(hash, b => b.toString(16).padStart(2, '0')).join(''));
    space = f.colorSpace.toJSON();
    f.close();
  }
  return {failure, hashes, space};
}
"""
SCRIPT = """
const {chromium} = require('playwright');
const fs = require('fs');
(async () => {
  const [url, input, output] = process.argv.slice(2);
  const browser = await chromium.launch();
  const page = await browser.newPage();
  await page.goto(url);
  const run = eval('(' + fs.readFileSync(input + '/page.js', 'utf8') + ')');
  const results = {};
  for (const [name, scene] of Object.entries(JSON.parse(fs.readFileSync(input + '/scenes.json'))))
    results[name] = await page.evaluate(run, scene);
  fs.writeFileSync(output, JSON.stringify(results));
  await browser.close();
})().catch(e => { console.error(e); process.exit(1); });
"""


class Quiet(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *_):
        pass


def main():
    import hashlib
    streams, expected = {}, {}
    for name, make in scenes.SCENES.items():
        units, hashes = [], []
        with codec.Encoder(*SIZE, bitrate=3_000_000) as encoder:
            for image in make(*SIZE, 20):
                frame = encoder.encode(image)
                if frame.data:
                    units.append((frame.key, base64.b64encode(frame.data).decode()))
                    planes = codec.crop(frame.decoded, encoder.whole, SIZE)
                    hashes.append("I420 " + hashlib.sha256(planes.tobytes()).hexdigest())
        first = base64.b64decode(units[0][1])
        streams[name] = {"units": units, "codec": "avc1." + first[5:8].hex()}
        expected[name] = hashes
    with tempfile.TemporaryDirectory() as folder:
        folder = pathlib.Path(folder)
        (folder / "index.html").write_text("<!doctype html><title>test</title>")
        (folder / "scenes.json").write_text(json.dumps(streams))
        (folder / "page.js").write_text(PAGE.strip())
        (folder / "run.js").write_text(SCRIPT)
        # WebCodecs only exists on secure origins, which include localhost.
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=folder))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        subprocess.run(["node", folder / "run.js", f"http://localhost:{server.server_port}/", folder, folder / "out.json"],
                       check=True, timeout=300, env=os.environ)
        results = json.loads((folder / "out.json").read_text())
        server.shutdown()
    for name, result in results.items():
        assert not result["failure"], (name, result["failure"])
        assert result["hashes"] == expected[name], (name, "pixels differ", len(result["hashes"]), len(expected[name]))
        print(name, streams[name]["codec"], len(result["hashes"]), "frames match", result["space"])


if __name__ == "__main__":
    main()
