"""Runs the encoder's test driver and FFmpeg's decoder."""
import collections
import pathlib
import struct
import subprocess

import numpy as np

ROOT = pathlib.Path(__file__).resolve().parent.parent
Frame = collections.namedtuple("Frame", "data key qp changed moved refined decoded")


class Encoder:
    def __init__(self, width, height, fps=30, bitrate=4_000_000, min_qp=20, max_qp=44, rgb=False,
                 command=1, driver=ROOT / "build/driver.elf"):
        self.size = width, height
        self.whole = (width + 15) // 16 * 16, (height + 15) // 16 * 16
        self.rgb = rgb
        self.fps = fps
        self.command = command
        self.process = subprocess.Popen([driver], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.send(0, width, height, fps, bitrate, min_qp, max_qp, int(rgb))

    def send(self, *numbers):
        self.process.stdin.write(struct.pack("<8I", *numbers, *[0] * (8 - len(numbers))))

    def encode(self, image, padding=0, us=None):
        """image has red, green and blue, one byte each."""
        height, width = image.shape[:2]
        # The fourth byte and the padding are junk that must not matter.
        raw = np.full((height, width + padding, 4), 0xa5, np.uint8)
        raw[:, :width, :3] = image if self.rgb else image[:, :, ::-1]
        self.send(self.command, raw.size, raw.shape[1] * 4, us or 1_000_000 // self.fps)
        self.process.stdin.write(raw.tobytes())
        self.process.stdin.flush()
        size, *report = struct.unpack("<6I", self.read(24))
        data = self.read(size)
        w, h = self.whole
        planes = np.frombuffer(self.read(w * h * 3 // 2), np.uint8)
        return Frame(data, bool(report[0]), *report[1:], planes)

    def read(self, size):
        data = self.process.stdout.read(size)
        if len(data) != size:
            raise RuntimeError(f"the encoder stopped with status {self.process.wait()}")
        return data

    def request_key(self):
        self.send(2)

    def set_bitrate(self, bitrate):
        self.send(3, bitrate)

    def close(self):
        self.process.stdin.close()
        self.process.stdout.close()
        if self.process.wait() != 0:
            raise RuntimeError("the encoder failed")

    def __enter__(self):
        return self

    def __exit__(self, kind, *_):
        if kind:
            self.process.kill()
        else:
            self.close()


def crop(planes, whole, size):
    """Cuts whole-macroblock planes to the size a decoder outputs."""
    w, h = whole
    # Cropping works in steps of two pixels, so odd sizes keep one more.
    cw, ch = (size[0] + 1) // 2, (size[1] + 1) // 2
    y = planes[:w * h].reshape(h, w)[:ch * 2, :cw * 2]
    u = planes[w * h:w * h * 5 // 4].reshape(h // 2, w // 2)[:ch, :cw]
    v = planes[w * h * 5 // 4:].reshape(h // 2, w // 2)[:ch, :cw]
    return np.concatenate([y.ravel(), u.ravel(), v.ravel()])


def ffmpeg_decode(stream, size):
    out = subprocess.run(
        ["ffmpeg", "-v", "error", "-xerror", "-err_detect", "explode", "-f", "h264", "-i", "-",
         "-fps_mode", "passthrough", "-f", "rawvideo", "-pix_fmt", "yuv420p", "-"],
        input=stream, capture_output=True)
    if out.returncode or out.stderr:
        raise RuntimeError("FFmpeg rejected the stream: " + out.stderr.decode()[-2000:])
    cw, ch = (size[0] + 1) // 2, (size[1] + 1) // 2
    return np.frombuffer(out.stdout, np.uint8).reshape(-1, cw * ch * 6)


def luma(image):
    r, g, b = (image[:, :, i].astype(np.float32) for i in range(3))
    return 16 + (r * 0.2126 + g * 0.7152 + b * 0.0722) * 219 / 255


def psnr(image, planes, whole):
    w, h = whole
    y = planes[:w * h].reshape(h, w)[:image.shape[0], :image.shape[1]]
    error = float(np.mean((luma(image) - y) ** 2))
    return 99.0 if error == 0 else 10 * np.log10(255 ** 2 / error)
