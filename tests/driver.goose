// Encodes raw frames from stdin and also prints the encoder's own idea of
// what a decoder will show. See tests/test.py.
import std;
import os;
import binary;
import h264.encoder;

fn read_exactly(out: u8[>..]&, size: i64) -> bool {
    out.clear();
    while out.len < size { if !read_stdin(out, size - out.len) { return false; } }
    return true;
}

fn main() {
    var head: u8[>..] = [];
    var frame: u8[>..] = [];
    var out: u8[>..] = [];
    var e = h264::Encoder {};
    var time: i64 = 0;
    var report = h264::Report {};
    // Each message has a command and seven numbers. A command of 0 starts an
    // encoder, 1 encodes a frame, 2 asks for a key frame, 3 sets the bitrate.
    // 4 encodes a frame too and checks how often the encoder lets others run.
    while read_exactly(head, 32) {
        fn number(i: i64) -> i64 { binary::u32le(head, i * 4) as i64 }
        match number(0) {
            0 => h264::start(e, h264::Settings {
                width: number(1), height: number(2), fps: number(3), bitrate: number(4),
                min_qp: number(5), max_qp: number(6), order: if number(7) != 0 { h264::Order.Rgb } else { h264::Order.Bgr }, ..
            }),
            1, 4 => {
                let size = number(1);
                let stride = number(2);
                time += number(3);
                assert(read_exactly(frame, size));
                out.clear();
                if number(0) == 1 {
                    report = h264::encode(e, frame, stride, time, out);
                } else {
                    var calls: i64 = 0;
                    report = h264::encode_with(e, frame, stride, time, out) { calls += 1; };
                    assert(calls > (if report.bytes > 0 { e.rows } else { 0 }));
                }
                var answer: u8[>..] = [];
                binary::write_u32le(answer, out.len as! u32);
                for v in [report.key as! i64, report.qp, report.changed, report.moved, report.refined] {
                    binary::write_u32le(answer, v as! u32);
                }
                write_stdout(answer);
                write_stdout(out);
                write_stdout(h264::decoded(e));
                flush_stdout();
            },
            2 => h264::request_key(e),
            _ => h264::set_bitrate(e, number(1)),
        }
    }
}
