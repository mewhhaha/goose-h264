// RGB to BT.709 limited range Y'CbCr with 4:2:0 chroma.
namespace h264;

import std;
import h264.pixels;

// The order of the first three bytes of each four-byte pixel. The fourth byte
// is ignored.
enum Order { Bgr, Rgb }

const PAIR: u64 = 0x000000ff000000ff;

// Reads the 16x16 pixels that start at rgb[at], where each row takes `stride`
// words of two pixels. Works on two pixels per multiplication, in 16.16 fixed
// point. Chroma is the mean of each 2x2 square, so it sits at the centre.
fn convert(rgb: const u64[:], at: i64, stride: i64, order: Order, y: u64[32]&, u: u64[8]&, v: u64[8]&) {
    let swapped = order == Order.Rgb;
    // The first byte of a pixel is blue for Bgr and red for Rgb.
    let y0: u64 = if swapped { 11966 } else { 4064 };
    let y2: u64 = if swapped { 4064 } else { 11966 };
    for r in 8 {
        let a = rgb[at + 2 * r * stride..at + 2 * r * stride + 8];
        let b = rgb[at + (2 * r + 1) * stride..at + (2 * r + 1) * stride + 8];
        assert(a.len == 8 && b.len == 8);
        var cu: u64 = 0;
        var cv: u64 = 0;
        for h in 2 {
            var ya: u64 = 0;
            var yb: u64 = 0;
            for k in 4 {
                let p = a[h * 4 + k];
                let q = b[h * 4 + k];
                let p0 = p & PAIR;
                let p1 = (p >> 8) & PAIR;
                let p2 = (p >> 16) & PAIR;
                let q0 = q & PAIR;
                let q1 = (q >> 8) & PAIR;
                let q2 = (q >> 16) & PAIR;
                let s = ((p0 * y0 + p1 * 40254 + p2 * y2 + 0x0010800000108000) >> 16) & PAIR;
                let t = ((q0 * y0 + q1 * 40254 + q2 * y2 + 0x0010800000108000) >> 16) & PAIR;
                ya |= ((s | (s >> 24)) & 0xffff) << (16 * k);
                yb |= ((t | (t >> 24)) & 0xffff) << (16 * k);
                let c0 = p0 + q0;
                let c1 = p1 + q1;
                let c2 = p2 + q2;
                let first = ((c0 + (c0 >> 32)) & 0xffff) as! i64;
                let green = ((c1 + (c1 >> 32)) & 0xffff) as! i64;
                let third = ((c2 + (c2 >> 32)) & 0xffff) as! i64;
                let blue = if swapped { third } else { first };
                let red = if swapped { first } else { third };
                let x = h * 4 + k;
                cu |= (((28784 * blue - 22189 * green - 6595 * red + 0x2020000) >> 18) as! u64) << (8 * x);
                cv |= (((28784 * red - 26145 * green - 2639 * blue + 0x2020000) >> 18) as! u64) << (8 * x);
            }
            y[4 * r + h] = ya;
            y[4 * r + 2 + h] = yb;
        }
        u[r] = cu;
        v[r] = cv;
    }
}
