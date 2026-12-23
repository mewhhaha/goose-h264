// Intra prediction (clause 8.3).
namespace h264;

import std;
import h264.pixels;

const ALL_SIDES: i64 = 3;
const HAS_LEFT: i64 = 1;
const HAS_TOP: i64 = 2;

// The four rows of every Intra_4x4 prediction, two rows to a word.
struct Small { rows: u64[18] }

inline fn stack(low: u64, high: u64) -> u64 { (low & 0xffffffff) | (high << 32) }

// `left` holds the pixels to the left from the top down, `top` the eight above
// and above right. Modes that need a side the block lacks stay undefined.
fn predict_small(out: Small&, left: u32, corner: u8, top: u64, sides: i64) {
    let m = &out.rows;
    let above = top & 0xffffffff;
    m[0] = above * 0x100000001;
    m[1] = m[0];
    let l0 = (left & 255) as u64;
    let l1 = ((left >> 8) & 255) as u64;
    let l2 = ((left >> 16) & 255) as u64;
    let l3 = (left >> 24) as u64;
    m[2] = l0 * 0x01010101 | l1 * 0x0101010100000000;
    m[3] = l2 * 0x01010101 | l3 * 0x0101010100000000;
    let dc = if sides == ALL_SIDES { (byte_sum(above) + byte_sum(left) + 4) >> 3 }
        else if sides == HAS_LEFT { (byte_sum(left) + 2) >> 2 }
        else if sides == HAS_TOP { (byte_sum(above) + 2) >> 2 }
        else { 128 };
    m[4] = splat(dc);
    m[5] = m[4];

    // The diagonal modes read filtered pixels along the edge, which runs from
    // the bottom left pixel (0) past the corner (4) to the top right one (12).
    let p = (byte_swap(left) as u64) | ((corner as u64) << 32) | (top << 40);
    let h = top >> 56;
    let q = (top >> 24) | (h << 40) | (h << 48) | (h << 56);
    let p1 = (p >> 8) | (q << 56);
    let q1 = (q >> 8) | (h << 56);
    // f2[i] is the mean of i and i + 1. f3[i] weighs i - 1, i, i + 1 by 1 2 1.
    let f2 = average_up(p, p1);
    let g2 = average_up(q, q1);
    let f3 = average_up(average_down((p << 8) | l3, p1), p);
    let g3 = average_up(average_down((q << 8) | (p >> 56), q1), q);

    m[6] = stack((f3 >> 48) | (g3 << 16), (f3 >> 56) | (g3 << 8));      // diagonal down left
    m[7] = stack(g3, g3 >> 8);
    m[8] = stack(f3 >> 32, f3 >> 24);                                   // diagonal down right
    m[9] = stack(f3 >> 16, f3 >> 8);
    m[10] = stack(f2 >> 32, f3 >> 32);                                  // vertical right
    m[11] = stack((f2 >> 32 << 8) | ((f3 >> 24) & 255), (f3 >> 32 << 8) | ((f3 >> 16) & 255));
    // Horizontal down reads f2 and f3 interleaved, then f3 along the top.
    let pairs = (f2 & 0xff) | ((f3 & 0xff00)) | ((f2 & 0xff00) << 8) | ((f3 & 0xff0000) << 8)
        | ((f2 & 0xff0000) << 16) | ((f3 & 0xff000000) << 16) | ((f2 & 0xff000000) << 24) | ((f3 & 0xff00000000) << 24);
    m[12] = stack((pairs >> 48) | (f3 >> 40 << 16), pairs >> 32);
    m[13] = stack(pairs >> 16, pairs);
    m[14] = stack((f2 >> 40) | (g2 << 24), (f3 >> 48) | (g3 << 16));    // vertical left
    m[15] = stack((f2 >> 48) | (g2 << 16), (f3 >> 56) | (g3 << 8));
    let up = ((f2 >> 16) & 0xff) | ((f3 >> 8) & 0xff00) | ((f2 << 8) & 0xff0000) | ((f3 << 16) & 0xff000000)
        | ((f2 & 0xff) << 32) | ((f3 & 0xff) << 40) | (l3 << 48) | (l3 << 56);
    m[16] = stack(up, up >> 16);                                        // horizontal up
    m[17] = stack(up >> 32, (up >> 48) | (l3 * 0x01010000));
}

// Whether a mode only reads the sides that exist.
inline fn small_allowed(mode: i64, sides: i64) -> bool {
    if sides == ALL_SIDES { return true; }
    // Vertical and the two down left modes read the top. Horizontal and
    // horizontal up read the left. The rest, except DC, read both.
    if sides == HAS_TOP { return mode == 0 || mode == 2 || mode == 3 || mode == 7; }
    if sides == HAS_LEFT { return mode == 1 || mode == 2 || mode == 8; }
    return mode == 2;
}

// The pixels around a macroblock, for one plane. Chroma uses half of them.
struct Edge {
    top: u64[2] = [0; 2],
    left: u8[16] = [0; 16],
    corner: u8 = 0,
}

inline fn edge_top(e: const Edge&, i: i64) -> i64 { ((e.top[(i >> 3) & 1] >> (8 * (i & 7))) & 255) as! i64 }

inline fn clip(x: i64) -> i64 { if x < 0 { 0 } else if x > 255 { 255 } else { x } }

// Fills a block of 16 or 8 pixels square by fitting a plane to the edge.
fn predict_plane(out: u64[:], e: const Edge&, size: i64) {
    let half = size / 2;
    let last = size - 1;
    var h: i64 = 0;
    var v: i64 = 0;
    for i in 1..half {
        h += i * (edge_top(e, half - 1 + i) - edge_top(e, half - 1 - i));
        v += i * ((e.left[half - 1 + i] as i64) - e.left[half - 1 - i]);
    }
    h += half * (edge_top(e, last) - e.corner);
    v += half * ((e.left[last] as i64) - e.corner);
    let b = if size == 16 { (5 * h + 32) >> 6 } else { (17 * h + 16) >> 5 };
    let c = if size == 16 { (5 * v + 32) >> 6 } else { (17 * v + 16) >> 5 };
    let a = 16 * (e.left[last] + edge_top(e, last));
    let words = size / 8;
    for y in size {
        var at = a - (half - 1) * b + (y - half + 1) * c + 16;
        for x in words {
            var w: u64 = 0;
            for i in 8 {
                w |= (clip(at >> 5) as! u64) << (8 * i);
                at += b;
            }
            out[y * words + x] = w;
        }
    }
}

fn left_sum(e: const Edge&, from: i64, n: i64) -> i64 {
    var s: i64 = 0;
    for v in e.left[from..from + n] { s += v; }
    return s;
}

// Intra_16x16 modes: vertical, horizontal, DC, plane.
fn predict_large(out: u64[32]&, e: const Edge&, mode: i64, sides: i64) {
    match mode {
        0 => { for y in 16 { out[2 * y] = e.top[0]; out[2 * y + 1] = e.top[1]; } },
        1 => { for y in 16 { out[2 * y] = splat(e.left[y]); out[2 * y + 1] = out[2 * y]; } },
        2 => {
            var sum: i64 = 0;
            if (sides & HAS_TOP) != 0 { sum += byte_sum(e.top[0]) + byte_sum(e.top[1]); }
            if (sides & HAS_LEFT) != 0 { sum += left_sum(e, 0, 16); }
            let dc = if sides == ALL_SIDES { (sum + 16) >> 5 } else if sides != 0 { (sum + 8) >> 4 } else { 128 };
            for i in 32 { out[i] = splat(dc); }
        },
        _ => predict_plane(out, e, 16),
    }
}

// Chroma modes: DC, horizontal, vertical, plane.
fn predict_chroma(out: u64[8]&, e: const Edge&, mode: i64, sides: i64) {
    match mode {
        0 => {
            let top = (sides & HAS_TOP) != 0;
            let left = (sides & HAS_LEFT) != 0;
            for by in 2 {
                var row: u64 = 0;
                for bx in 2 {
                    let t = byte_sum((e.top[0] >> (32 * bx)) & 0xffffffff);
                    let l = left_sum(e, 4 * by, 4);
                    let dc = if sides == 0 { 128 }
                        else if sides == ALL_SIDES && bx == by { (t + l + 4) >> 3 }
                        else if top && (bx > by || !left || bx == by) { (t + 2) >> 2 }
                        else { (l + 2) >> 2 };
                    row |= (splat(dc) & 0xffffffff) << (32 * bx);
                }
                for y in 4 { out[by * 4 + y] = row; }
            }
        },
        1 => { for y in 8 { out[y] = splat(e.left[y]); } },
        2 => { for y in 8 { out[y] = e.top[0]; } },
        _ => predict_plane(out, e, 8),
    }
}
inline fn large_allowed(mode: i64, sides: i64) -> bool {
    match mode { 0 => (sides & HAS_TOP) != 0, 1 => (sides & HAS_LEFT) != 0, 2 => true, _ => sides == ALL_SIDES }
}
inline fn chroma_allowed(mode: i64, sides: i64) -> bool {
    match mode { 0 => true, 1 => (sides & HAS_LEFT) != 0, 2 => (sides & HAS_TOP) != 0, _ => sides == ALL_SIDES }
}
