// Encodes raw four-byte pixels from stdin into an H.264 stream on stdout.
import std;
import os;
import h264.encoder;

fn main() {
    let argv = args();
    if argv.len != 5 {
        write_stderr("usage: encode.elf width height fps bitrate < frames.bgra > video.264\n");
        exit(2);
    }
    var numbers: i64[4] = [0; 4];
    for i in 4 {
        let v, ok = parse_int(argv[i + 1]);
        if !ok {
            write_stderr("every argument must be a whole number\n");
            exit(2);
        }
        numbers[i] = v;
    }
    let width = numbers[0];
    let height = numbers[1];
    let fps = numbers[2];

    var e = h264::Encoder {};
    h264::start(e, h264::Settings { width: width, height: height, fps: fps, bitrate: numbers[3], .. });
    let size = width * height * 4;
    var frame: u8[>..] = [];
    var out: u8[>..] = [];
    var time: i64 = 0;
    loop {
        frame.clear();
        while frame.len < size && read_stdin(frame, size - frame.len) {}
        if frame.len < size { return; }
        out.clear();
        h264::encode(e, frame, width * 4, time, out);
        write_stdout(out);
        time += 1000000 / fps;
    }
}
