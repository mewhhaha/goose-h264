// Prints the time to encode each raw frame given on stdin. See tests/bench.py.
// Arguments: width height bitrate min_qp
import std;
import os;
import h264.encoder;

fn main() {
    let argv = args();
    fn number(i: i64) -> i64 {
        let v, ok = parse_int(argv[i]);
        assert(ok);
        v
    }
    let width = number(1);
    let height = number(2);
    let size = width * height * 4;
    var frame: u8[>..] = [];
    var out: u8[>..] = [];
    var e = h264::Encoder {};
    h264::start(e, h264::Settings { width: width, height: height, bitrate: number(3), min_qp: number(4), .. });
    var time: i64 = 0;
    loop {
        frame.clear();
        while frame.len < size && read_stdin(frame, size - frame.len) {}
        if frame.len < size { return; }
        out.clear();
        let start = clock_ns();
        let r = h264::encode(e, frame, width * 4, time, out);
        print(clock_ns() - start, " ", r.bytes, " ", r.changed, " ", r.moved);
        time += 33333;
    }
}
