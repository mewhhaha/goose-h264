// The 4x4 integer transform and quantization (clause 8.5).
namespace h264;

import std;
import h264.pixels;

const ZIGZAG: u8[16] = [0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15];

// Scales by qp % 6 for positions with both coordinates even, both odd, and
// one of each. The quantizer is 2^21 / (step * norm) of the forward transform.
const FORWARD_SCALE: i32[18] = [
    13107, 5243, 8066,  11916, 4660, 7490,  10082, 4194, 6554,
    9362, 3647, 5825,  8192, 3355, 5243,  7282, 2893, 4559,
];
const INVERSE_SCALE: i32[18] = [
    10, 16, 13,  11, 18, 14,  13, 20, 16,  14, 23, 18,  16, 25, 20,  18, 29, 23,
];

struct Quantizer {
    qp: i64 = -1,
    forward: i32[16] = [0; 16],     // by raster position
    inverse: i32[16] = [0; 16],     // includes the shift by qp / 6
    shift: i32 = 0,
    round: i32 = 0,
    small: i32[16] = [0; 16],       // the largest magnitude that becomes 0
    quiet: i64 = 0,                 // a block whose differences add up to less has no levels
}

// `offset` is the rounding offset in 1/64 of a step.
fn set_qp(q: Quantizer&, qp: i64, offset: i64) {
    let round = (offset << (9 + qp / 6)) as! i32;
    if q.qp == qp && q.round == round { return; }
    q.qp = qp;
    q.shift = (15 + qp / 6) as! i32;
    q.round = round;
    for i in 16 {
        let odd = (i & 1) + ((i >> 2) & 1);
        let kind = if odd == 0 { 0 } else if odd == 2 { 1 } else { 2 };
        q.forward[i] = FORWARD_SCALE[(qp % 6) * 3 + kind];
        q.inverse[i] = INVERSE_SCALE[(qp % 6) * 3 + kind] << (qp / 6);
        q.small[i] = (((1 as i32) << q.shift) - 1 - round) / q.forward[i];
    }
    // The transform multiplies no difference by more than 4 where both
    // coordinates are odd, 2 where one is, and 1 where neither is.
    q.quiet = min(q.small[0] as i64, min(q.small[5] / 4, q.small[1] / 2)) + 1;
}

inline fn quantize(q: const Quantizer&, v: i32, i: i64) -> i32 {
    if v < 0 { return -((-v * q.forward[i & 15] + q.round) >> q.shift); }
    return (v * q.forward[i & 15] + q.round) >> q.shift;
}
// DC values went through a second transform, which doubles their scale.
inline fn quantize_dc(q: const Quantizer&, v: i32) -> i32 {
    if v < 0 { return -((-v * q.forward[0] + 2 * q.round) >> (q.shift + 1)); }
    return (v * q.forward[0] + 2 * q.round) >> (q.shift + 1);
}

inline fn lane(x: u64, i: i64) -> i32 { (((x >> (16 * i)) & 0xffff) as! i32) - 0x8000 }

inline fn forward_row(w: i32[16]&, at: i64, sum: u64) {
    let x = sum + SIGNS;
    let x0 = lane(x, 0);
    let x1 = lane(x, 1);
    let x2 = lane(x, 2);
    let x3 = lane(x, 3);
    let a = x0 + x3;
    let b = x1 + x2;
    let c = x1 - x2;
    let d = x0 - x3;
    w[at] = a + b;
    w[at + 1] = 2 * d + c;
    w[at + 2] = a - b;
    w[at + 3] = d - 2 * c;
}

// Transforms source minus prediction. Rows are four packed pixels. The
// vertical pass handles four columns per operation.
fn forward(w: i32[16]&, s: const u32[4]&, p: const u32[4]&) {
    let d0 = spread(s[0]) - spread(p[0]);
    let d1 = spread(s[1]) - spread(p[1]);
    let d2 = spread(s[2]) - spread(p[2]);
    let d3 = spread(s[3]) - spread(p[3]);
    let a = d0 + d3;
    let b = d1 + d2;
    let c = d1 - d2;
    let d = d0 - d3;
    forward_row(w, 0, a + b);
    forward_row(w, 4, 2 * d + c);
    forward_row(w, 8, a - b);
    forward_row(w, 12, d - 2 * c);
}

inline fn inverse_row(w: const i32[16]&, at: i64) -> u64 {
    let w0 = w[at];
    let w1 = w[at + 1];
    let w2 = w[at + 2];
    let w3 = w[at + 3];
    let e = w0 + w2;
    let f = w0 - w2;
    let g = (w1 >> 1) - w3;
    let h = w1 + (w3 >> 1);
    let r = ((e + h) as i64) + (((f + g) as i64) << 16) + (((f - g) as i64) << 32) + (((e - h) as i64) << 48);
    return r as! u64;
}
// Halves each signed lane of a plain sum.
inline fn halve(x: u64) -> u64 { (((x + SIGNS) >> 1) & 0x7fff7fff7fff7fff) - ONES * 0x4000 }
inline fn round_shift(x: u64) -> u64 { (((x + SIGNS + ONES * 32) >> 6) & 0x03ff03ff03ff03ff) - ONES * 0x200 }

// Adds the inverse transform of w to the prediction.
fn inverse(out: u32[4]&, w: const i32[16]&, p: const u32[4]&) {
    let r0 = inverse_row(w, 0);
    let r1 = inverse_row(w, 4);
    let r2 = inverse_row(w, 8);
    let r3 = inverse_row(w, 12);
    let e = r0 + r2;
    let f = r0 - r2;
    let g = halve(r1) - r3;
    let h = r1 + halve(r3);
    out[0] = add_clipped(p[0], round_shift(e + h));
    out[1] = add_clipped(p[1], round_shift(f + g));
    out[2] = add_clipped(p[2], round_shift(f - g));
    out[3] = add_clipped(p[3], round_shift(e - h));
}

// Quantizes w into scan order from position `first`, and replaces w by the
// scaled levels for `inverse`. Returns the number of nonzero levels.
fn quantize_block(q: const Quantizer&, w: i32[16]&, z: i32[:], first: i64) -> i64 {
    assert(z.len == 16);
    var count: i64 = 0;
    for i in first..16 {
        let at: i64 = ZIGZAG[i];
        let v = w[at];
        let small = q.small[at];
        if v <= small && v >= -small {
            z[i] = 0;
            w[at] = 0;
        } else {
            let level = quantize(q, v, at);
            z[i] = level;
            w[at] = level * q.inverse[at];
            count += 1;
        }
    }
    return count;
}

// The 4x4 Hadamard transform of the luma DC values of an Intra_16x16
// macroblock, which is its own inverse up to scale.
fn hadamard(m: i32[16]&) {
    for i in 4 {
        let a = m[i * 4] + m[i * 4 + 3];
        let b = m[i * 4 + 1] + m[i * 4 + 2];
        let c = m[i * 4 + 1] - m[i * 4 + 2];
        let d = m[i * 4] - m[i * 4 + 3];
        m[i * 4] = a + b;
        m[i * 4 + 1] = d + c;
        m[i * 4 + 2] = a - b;
        m[i * 4 + 3] = d - c;
    }
    for i in 4 {
        let a = m[i] + m[12 + i];
        let b = m[4 + i] + m[8 + i];
        let c = m[4 + i] - m[8 + i];
        let d = m[i] - m[12 + i];
        m[i] = a + b;
        m[4 + i] = d + c;
        m[8 + i] = a - b;
        m[12 + i] = d - c;
    }
}
