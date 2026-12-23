// An H.264 encoder for live views of a screen (ITU-T H.264, Constrained
// Baseline). Each picture is one slice that refers only to the picture before
// it, so a decoder can show it as soon as it arrives.
namespace h264;

import std;
import binary;
import h264.bits;
import h264.cavlc;
import h264.convert;
import h264.motion;
import h264.pixels;
import h264.predict;
import h264.transform;

// Below this, levels could exceed the longest baseline escape code.
const MIN_QP: i64 = 10;
const MAX_QP: i64 = 51;

struct Settings {
    width: i64,                 // in pixels, from 1 to 8192
    height: i64,
    fps: i64 = 30,              // the highest rate, which only selects the level
    bitrate: i64 = 4000000,     // bits per second, or 0 to always use min_qp
    burst_ms: i64 = 250,        // how much delay one large change may add
    min_qp: i64 = 20,           // the quality that a still picture settles at
    max_qp: i64 = 44,
    order: Order = Order.Bgr,
}

struct Report {
    bytes: i64 = 0,             // 0 if there was nothing to send
    key: bool = false,
    qp: i64 = 0,                // at the start of the picture
    changed: i64 = 0,           // macroblocks whose pixels differ from before
    moved: i64 = 0,             // of those, found elsewhere in the last picture
    refined: i64 = 0,           // unchanged ones sent again at a higher quality
}

const INTER: u8 = 0;
const INTRA: u8 = 1;

struct Block {                  // what later macroblocks need to know of one
    x: i16 = 0,                 // motion in whole pixels
    y: i16 = 0,
    kind: u8 = 0,
    still: bool = false,        // coded as an exact copy of the same place
    quality: u8 = 0,            // QP of the coding its pixels go back to
    counts: u8[24] = [0; 24],   // coefficients per 4x4 block: 16 Y, 4 Cb, 4 Cr
    modes: u8[16] = [2; 16],    // Intra_4x4 modes, or 2
}

root struct Encoder {
    set: Settings = Settings { width: 16, height: 16, .. },
    cols: i64 = 0,              // size in macroblocks
    rows: i64 = 0,
    level: i64 = 0,
    reach: i64 = 0,             // the longest vertical motion the level allows
    // The last picture given, filled up to whole macroblocks, as words of two
    // pixels with their fourth bytes cleared.
    screen: u64[>..] = [],
    // New pixels of each changed macroblock, 128 words each, until the search
    // for motion no longer needs the old ones. slots[mb] tells where, or -1.
    fresh: u64[>..] = [],
    slots: i32[>..] = [],
    moves: i8[>..] = [],        // which move explains a changed macroblock, or -1
    planes: u64[>..] = [],      // two decoded pictures, each Y, then Cb, then Cr
    front: i64 = 0,             // which of the two is the last one sent
    blocks: Block[>..] = [],
    before: u8[>..] = [],       // each quality in the last picture, for moves
    search: Search = Search {},
    started: bool = false,
    want_key: bool = true,
    frame: i64 = 0,             // frame_num
    idr: i64 = 0,
    cursor: i64 = 0,            // where refinement continues
    stale: i64 = 0,             // macroblocks that refinement could improve
    time_us: i64 = 0,
    debt: i64 = 0,              // bits sent beyond what the bitrate allowed so far
    cost: f64[2] = [6000.0, 3000.0],    // bits per macroblock at step 1: P, I
}

const LEVELS: i64[45] = [       // level_idc, macroblocks per second, per picture
    10, 1485, 99,  11, 3000, 396,  12, 6000, 396,  13, 11880, 396,  21, 19800, 792,
    22, 20250, 1620,  30, 40500, 1620,  31, 108000, 3600,  32, 216000, 5120,  40, 245760, 8192,
    42, 522240, 8704,  50, 589824, 22080,  51, 983040, 36864,  52, 2073600, 36864,  62, 16711680, 139264,
];

const CHROMA_QP: u8[22] = [29, 30, 31, 32, 32, 33, 34, 34, 35, 35, 36, 36, 37, 37, 37, 38, 38, 38, 39, 39, 39, 39];
fn chroma_qp(qp: i64) -> i64 { if qp < 30 { qp } else { CHROMA_QP[qp - 30] } }

// Raster positions of the 4x4 luma blocks in coding order.
const SCAN: u8[16] = [0, 1, 4, 5, 2, 3, 6, 7, 8, 9, 12, 13, 10, 11, 14, 15];
// Whether the block above and to the right is already decoded, for blocks not
// in the top row, by raster position.
const HAS_CORNER: bool[16] = [
    true, true, true, true,  true, false, true, false,  true, true, true, false,  true, false, true, false,
];
// Table 9-4: codeNum for each coded_block_pattern.
const INTRA_PATTERNS: u8[48] = [
    47, 31, 15, 0, 23, 27, 29, 30, 7, 11, 13, 14, 39, 43, 45, 46, 16, 3, 5, 10, 12, 19, 21, 26,
    28, 35, 37, 42, 44, 1, 2, 4, 8, 17, 18, 20, 24, 6, 9, 22, 25, 32, 33, 34, 36, 40, 38, 41,
];
const INTER_PATTERNS: u8[48] = [
    0, 16, 1, 2, 4, 8, 32, 3, 5, 10, 12, 15, 47, 7, 11, 13, 14, 6, 9, 31, 35, 37, 42, 44,
    33, 34, 36, 40, 39, 43, 45, 46, 17, 18, 20, 24, 19, 21, 26, 28, 23, 27, 29, 30, 22, 25, 38, 41,
];
fn invert_patterns(from: u8[48]) -> u8[48] {
    var out: u8[48] = [0; 48];
    for p, i in from { out[p] = i as! u8; }
    return out;
}
const INTRA_CODES: u8[48] = invert_patterns(INTRA_PATTERNS);
const INTER_CODES: u8[48] = invert_patterns(INTER_PATTERNS);

// The macroblock being coded. s is the source, p the prediction and r the
// decoded result, each as rows of words.
struct Work {
    sy: u64[32] = [0; 32], su: u64[8] = [0; 8], sv: u64[8] = [0; 8],
    py: u64[32] = [0; 32], pu: u64[8] = [0; 8], pv: u64[8] = [0; 8],
    ry: u64[32] = [0; 32], ru: u64[8] = [0; 8], rv: u64[8] = [0; 8],
    ey: Edge = Edge {}, eu: Edge = Edge {}, ev: Edge = Edge {},
    beyond: u32 = 0,            // four pixels above the macroblock to the right
    sides: i64 = 0,
    levels: i32[384] = [0; 384],
    luma_dc: i32[16] = [0; 16],
    chroma_dc: i32[8] = [0; 8],
    counts: u8[24] = [0; 24],
    modes: u8[16] = [2; 16],
    luma: i64 = 0,              // coded_block_pattern, luma and chroma parts
    chroma: i64 = 0,
    qp: i64 = 0,
    written_qp: i64 = 0,        // what the decoder has as the last QP
    lambda: i64 = 0,            // what one bit is worth in absolute differences
    intra: Quantizer = Quantizer {},
    intra_chroma: Quantizer = Quantizer {},
    inter: Quantizer = Quantizer {},
    inter_chroma: Quantizer = Quantizer {},
    skips: i64 = 0,             // skipped macroblocks not yet written
}

// Prepares an encoder. Call it again to change the size or the settings,
// which starts a new stream.
fn start(e: Encoder&, s: Settings) {
    assert(s.width > 0 && s.height > 0 && s.width <= 8192 && s.height <= 8192);
    assert(s.min_qp >= MIN_QP && s.min_qp <= s.max_qp && s.max_qp <= MAX_QP);
    assert(s.fps > 0 && s.bitrate >= 0 && s.burst_ms > 0);
    e.set = s;
    e.cols = (s.width + 15) / 16;
    e.rows = (s.height + 15) / 16;
    let count = e.cols * e.rows;
    let longest = max(e.cols, e.rows);
    var i: i64 = 0;
    while i < 42 && (LEVELS[i + 1] < count * s.fps || LEVELS[i + 2] < count
        || LEVELS[i + 2] * 8 < longest * longest) { i += 3; }
    e.level = LEVELS[i];
    e.reach = if e.level >= 31 { 511 } else if e.level >= 21 { 255 } else if e.level >= 11 { 127 } else { 63 };
    e.screen.clear();
    e.screen.resize(count * 128, 0);
    e.planes.clear();
    e.planes.resize(count * 96, 0);
    e.slots.clear();
    e.slots.resize(count, -1);
    e.moves.clear();
    e.moves.resize(count, -1);
    e.blocks.clear();
    e.blocks.resize(count, Block {});
    e.before.clear();
    e.before.resize(count, 0);
    e.fresh.clear();
    e.started = false;
    e.want_key = true;
    e.debt = 0;
    e.cursor = 0;
}

// Makes the next picture decodable on its own, as a viewer that joins or
// loses data needs.
fn request_key(e: Encoder&) { e.want_key = true; }

// Follows a new estimate of the connection without restarting the stream.
fn set_bitrate(e: Encoder&, bitrate: i64) {
    assert(bitrate >= 0);
    e.set.bitrate = bitrate;
}

// Bit positions double as the quantizer step grows: 2^((qp - 4) / 6).
const STEPS: f64[6] = [0.625, 0.6875, 0.8125, 0.875, 1.0, 1.125];
fn step(qp: i64) -> f64 { STEPS[qp % 6] * ((1 as i64) << (qp / 6)) }

fn choose_qp(w: Work&, qp: i64) {
    w.qp = qp;
    w.lambda = max(1, (step(qp) * 0.4) as! i64);
    set_qp(w.intra, qp, 21);
    set_qp(w.intra_chroma, chroma_qp(qp), 21);
    set_qp(w.inter, qp, 11);
    set_qp(w.inter_chroma, chroma_qp(qp), 11);
}

// --- Taking in a picture ------------------------------------------------------

// Reads the pixels of one macroblock as 16 rows of 8 words, repeating the last
// column and row past the edge of the picture.
fn fetch(e: const Encoder&, pixels: const u8[:], stride: i64, x: i64, y: i64, to: u64[128]&) {
    const keep: u64 = 0x00ffffff00ffffff;
    if x * 16 + 16 <= e.set.width && y * 16 + 16 <= e.set.height {
        for r in 16 {
            let at = (y * 16 + r) * stride + x * 64;
            let p = pixels[at..at + 64];
            assert(p.len == 64);
            for i in 8 { to[r * 8 + i] = binary::u64le(p, i * 8) & keep; }
        }
        return;
    }
    for r in 16 {
        let row = min(y * 16 + r, e.set.height - 1) * stride;
        for i in 8 {
            let a = binary::u32le(pixels, row + min(x * 16 + i * 2, e.set.width - 1) * 4);
            let b = binary::u32le(pixels, row + min(x * 16 + i * 2 + 1, e.set.width - 1) * 4);
            to[r * 8 + i] = (a | ((b as u64) << 32)) & keep;
        }
    }
}

// Whether 16 rows of 16 new pixels equal the old ones.
fn matches(old: const u64[:], at: i64, width: i64, pixels: const u8[:], from: i64, stride: i64) -> bool {
    const keep: u64 = 0x00ffffff00ffffff;
    for r in 16 {
        let a = old[at + r * width..at + r * width + 8];
        let p = pixels[from + r * stride..from + r * stride + 64];
        assert(a.len == 8 && p.len == 64);
        let d = (a[0] ^ binary::u64le(p, 0)) | (a[1] ^ binary::u64le(p, 8))
            | (a[2] ^ binary::u64le(p, 16)) | (a[3] ^ binary::u64le(p, 24))
            | (a[4] ^ binary::u64le(p, 32)) | (a[5] ^ binary::u64le(p, 40))
            | (a[6] ^ binary::u64le(p, 48)) | (a[7] ^ binary::u64le(p, 56));
        if (d & keep) != 0 { return false; }
    }
    return true;
}

// Compares the picture with the last one. Returns how many macroblocks differ.
fn find_changes(e: Encoder&, pixels: const u8[:], stride: i64) -> i64 {
    var now: u64[128] = [0; 128];
    var changed: i64 = 0;
    e.fresh.clear();
    let width = e.cols * 8;
    for y in e.rows {
        for x in e.cols {
            let inside = x * 16 + 16 <= e.set.width && y * 16 + 16 <= e.set.height;
            var same = e.started;
            if same && inside {
                same = matches(e.screen[..], (y * 16 * width + x * 8), width, pixels, y * 16 * stride + x * 64, stride);
            }
            if !same || !inside { fetch(e, pixels, stride, x, y, now); }
            if same && !inside {
                for r in 16 {
                    let at = (y * 16 + r) * width + x * 8;
                    let old = e.screen[at..at + 8];
                    let new = now[r * 8..r * 8 + 8];
                    assert(old.len == 8 && new.len == 8);
                    let d = (old[0] ^ new[0]) | (old[1] ^ new[1]) | (old[2] ^ new[2]) | (old[3] ^ new[3])
                        | (old[4] ^ new[4]) | (old[5] ^ new[5]) | (old[6] ^ new[6]) | (old[7] ^ new[7]);
                    if d != 0 { same = false; break; }
                }
            }
            e.moves[y * e.cols + x] = -1;
            if same { e.slots[y * e.cols + x] = -1; continue; }
            e.slots[y * e.cols + x] = changed as! i32;
            e.fresh.append(now);
            changed += 1;
        }
    }
    return changed;
}

// Whether macroblock (x, y) equals the old picture displaced by m.
fn moved_by(e: const Encoder&, old: const u8[:], x: i64, y: i64, m: Move) -> bool {
    let left = x * 16 + m.x;
    let top = y * 16 + m.y;
    if left < 0 || top < 0 || left + 16 > e.cols * 16 || top + 16 > e.rows * 16 { return false; }
    if m.y > e.reach || m.y < -e.reach || m.x > 2000 || m.x < -2000 { return false; }
    let slot = e.slots[y * e.cols + x] * 128;
    let new = e.fresh[slot..slot + 128];
    for r in 16 {
        let at = ((top + r) * e.cols * 16 + left) * 4;
        let p = old[at..at + 64];
        assert(p.len == 64);
        for i in 8 { if binary::u64le(p, i * 8) != new[r * 8 + i] { return false; } }
    }
    return true;
}

// Explains changed macroblocks by motion where it can. Returns the moves.
fn find_moves(e: Encoder&, changed: i64) -> Move[3], i64 {
    var moves: Move[3] = [Move {}; 3];
    begin_search(e.search);
    let every = max(1, changed / 96);
    var taken: i64 = 0;
    var x0 = e.cols;
    var x1: i64 = 0;
    var y0 = e.rows;
    var y1: i64 = 0;
    for y in e.rows {
        for x in e.cols {
            let slot: i64 = e.slots[y * e.cols + x];
            if slot < 0 { continue; }
            x0 = min(x0, x);
            x1 = max(x1, x + 1);
            y0 = min(y0, y);
            y1 = max(y1, y + 1);
            if slot % every == 0 && taken < 160 && add_sample(e.search, e.fresh[slot * 128..slot * 128 + 128], x * 16, y * 16) {
                taken += 1;
            }
        }
    }
    if taken < 3 { return moves, 0; }
    let old = bytes_of(e.screen[..]);
    scan(e.search, old, e.cols * 64, x0 * 16, y0 * 16, x1 * 16, y1 * 16);
    let count = best_moves(e.search, moves, max(3, taken / 16));
    if count == 0 { return moves, 0; }
    for y in e.rows {
        for x in e.cols {
            if e.slots[y * e.cols + x] < 0 { continue; }
            for i in count {
                if moved_by(e, old, x, y, moves[i]) { e.moves[y * e.cols + x] = i as! i8; break; }
            }
        }
    }
    return moves, count;
}

// Replaces changed macroblocks of the last picture by the new ones.
fn keep_changes(e: Encoder&) {
    let width = e.cols * 8;
    for y in e.rows {
        for x in e.cols {
            let slot: i64 = e.slots[y * e.cols + x];
            if slot < 0 { continue; }
            let new = e.fresh[slot * 128..slot * 128 + 128];
            for r in 16 {
                let at = (y * 16 + r) * width + x * 8;
                let to = e.screen[at..at + 8];
                let from = new[r * 8..r * 8 + 8];
                assert(to.len == 8 && from.len == 8);
                for i in 8 { to[i] = from[i]; }
            }
        }
    }
}

// --- Prediction from the last picture -----------------------------------------

inline fn plane_size(e: const Encoder&) -> i64 { e.cols * e.rows * 32 }     // words of Y
inline fn plane_at(e: const Encoder&, which: i64) -> i64 { which * e.cols * e.rows * 48 }

fn read_rows(old: const u8[:], at: i64, stride: i64, out: u64[32]&) {
    for r in 16 {
        let p = old[at + r * stride..at + r * stride + 16];
        assert(p.len == 16);
        out[2 * r] = binary::u64le(p, 0);
        out[2 * r + 1] = binary::u64le(p, 8);
    }
}

// Chroma has half the resolution, so an odd motion falls between its pixels.
fn read_chroma(old: const u8[:], at: i64, stride: i64, half_x: bool, half_y: bool, out: u64[8]&) {
    for r in 8 {
        let i = at + r * stride;
        let a = binary::u64le(old, i);
        if !half_x && !half_y {
            out[r] = a;
        } else if !half_y {
            out[r] = average_up(a, binary::u64le(old, i + 1));
        } else if !half_x {
            out[r] = average_up(a, binary::u64le(old, i + stride));
        } else {
            let b = binary::u64le(old, i + 1);
            let c = binary::u64le(old, i + stride);
            let d = binary::u64le(old, i + stride + 1);
            let even = (((a & EVEN) + (b & EVEN) + (c & EVEN) + (d & EVEN) + 2 * ONES) >> 2) & EVEN;
            let odd = ((((a >> 8) & EVEN) + ((b >> 8) & EVEN) + ((c >> 8) & EVEN) + ((d >> 8) & EVEN) + 2 * ONES) >> 2) & EVEN;
            out[r] = even | (odd << 8);
        }
    }
}

// Fills w.p with macroblock (x, y) of the last picture displaced by m.
fn predict_motion(e: const Encoder&, w: Work&, x: i64, y: i64, m: Move) {
    let old = bytes_of(e.planes[..]);
    let base = plane_at(e, e.front) * 8;
    let width = e.cols * 16;
    let px = x * 16 + m.x;
    let py = y * 16 + m.y;
    read_rows(old, base + py * width + px, width, w.py);
    let half = width / 2;
    let cx = px >> 1;
    let cy = py >> 1;
    let u = base + plane_size(e) * 8 + cy * half + cx;
    let v = u + e.cols * e.rows * 64;
    read_chroma(old, u, half, (px & 1) != 0, (py & 1) != 0, w.pu);
    read_chroma(old, v, half, (px & 1) != 0, (py & 1) != 0, w.pv);
}

fn difference(a: const u64[32]&, b: const u64[32]&) -> i64 {
    var s: u64 = 0;
    for i in 32 { s += differences(a[i], b[i]); }
    return lane_sum(s);
}
fn difference(a: const u64[8]&, b: const u64[8]&) -> i64 {
    var s: u64 = 0;
    for i in 8 { s += differences(a[i], b[i]); }
    return lane_sum(s);
}

// The luma difference for one motion, giving up once it reaches `limit`.
fn try_motion(old: const u8[:], at: i64, stride: i64, s: const u64[32]&, limit: i64) -> i64 {
    var sum: i64 = 0;
    for q in 4 {
        var part: u64 = 0;
        for r in q * 4..q * 4 + 4 {
            let p = old[at + r * stride..at + r * stride + 16];
            assert(p.len == 16);
            part += differences(s[2 * r], binary::u64le(p, 0)) + differences(s[2 * r + 1], binary::u64le(p, 8));
        }
        sum += lane_sum(part);
        if sum >= limit { return limit; }
    }
    return sum;
}

inline fn moves_like(b: const Block&) -> bool { b.kind == INTER }

// The motion that a decoder expects from the neighbours (8.4.1.3), and the
// one that a skipped macroblock takes.
fn expect_motion(e: const Encoder&, x: i64, y: i64) -> Move, Move {
    let at = y * e.cols + x;
    var refs: i64 = 0;
    var a = Move {};
    var b = Move {};
    var c = Move {};
    var only = Move {};
    var still = x == 0 || y == 0;
    if x > 0 {
        let n = &e.blocks[at - 1];
        if moves_like(n) {
            a = Move { n.x, n.y };
            only = a;
            refs += 1;
            if a.x == 0 && a.y == 0 { still = true; }
        }
        if y == 0 { return a, Move {}; }
    }
    if y > 0 {
        let n = &e.blocks[at - e.cols];
        if moves_like(n) {
            b = Move { n.x, n.y };
            only = b;
            refs += 1;
            if b.x == 0 && b.y == 0 { still = true; }
        }
        let diagonal = if x + 1 < e.cols { at - e.cols + 1 } else if x > 0 { at - e.cols - 1 } else { -1 };
        if diagonal >= 0 {
            let d = &e.blocks[diagonal];
            if moves_like(d) {
                c = Move { d.x, d.y };
                only = c;
                refs += 1;
            }
        }
    }
    let m = if refs == 1 { only } else { Move { middle(a.x, b.x, c.x), middle(a.y, b.y, c.y) } };
    return m, if still { Move {} } else { m };
}
inline fn middle(a: i64, b: i64, c: i64) -> i64 { max(min(a, b), min(max(a, b), c)) }

inline fn motion_bits(d: i64) -> i64 {
    if d == 0 { return 1; }
    return 2 * (64 - clz((if d > 0 { 8 * d } else { -8 * d + 1 }) as! u64) as i64) - 1;
}

// Searches for the motion with the least difference, counting its own cost.
fn search_motion(e: const Encoder&, w: const Work&, x: i64, y: i64, expected: Move, moves: const Move[3]&, count: i64) -> Move, i64 {
    let old = bytes_of(e.planes[..]);
    let width = e.cols * 16;
    let base = plane_at(e, e.front) * 8 + y * 16 * width + x * 16;
    let low_x = max(-x * 16, -2000);
    let low_y = max(-y * 16, -e.reach);
    let high_x = min((e.cols - 1 - x) * 16, 2000);
    let high_y = min((e.rows - 1 - y) * 16, e.reach);
    var best = Move {};
    var cost = try_motion(old, base, width, w.sy, 1 << 30) + w.lambda * (motion_bits(-expected.x) + motion_bits(-expected.y));
    fn consider(m: Move) {
        if m.x < low_x || m.y < low_y || m.x > high_x || m.y > high_y { return; }
        if m.x == best.x && m.y == best.y { return; }
        let own = w.lambda * (motion_bits(m.x - expected.x) + motion_bits(m.y - expected.y));
        if own >= cost { return; }
        let d = own + try_motion(old, base + m.y * width + m.x, width, w.sy, cost - own);
        if d < cost {
            cost = d;
            best = m;
        }
    }
    let enough = w.lambda * 24;
    if cost > enough {
        consider(expected);
        if x > 0 { let n = &e.blocks[y * e.cols + x - 1]; consider(Move { n.x, n.y }); }
        if y > 0 { let n = &e.blocks[(y - 1) * e.cols + x]; consider(Move { n.x, n.y }); }
        for i in count { consider(moves[i]); }
        // Walk downhill, in shrinking steps, unless this looks like new content.
        var size: i64 = 4;
        var walks: i64 = 0;
        while size > 0 && cost > enough && cost < 5000 && walks < 12 {
            let from = best;
            consider(Move { from.x + size, from.y });
            consider(Move { from.x - size, from.y });
            consider(Move { from.x, from.y + size });
            consider(Move { from.x, from.y - size });
            if best.x == from.x && best.y == from.y { size /= 2; }
            walks += 1;
        }
    }
    return best, cost;
}

// --- Coding one macroblock ----------------------------------------------------

// The 4x4 block at raster position i of a luma or chroma block.
inline fn cut(b: const u64[32]&, i: i64) -> u32[4] {
    let shift = 32 * (i & 1);
    let at = (i >> 2) * 8 + ((i >> 1) & 1);
    return [(b[at] >> shift) as! u32, (b[at + 2] >> shift) as! u32, (b[at + 4] >> shift) as! u32, (b[at + 6] >> shift) as! u32];
}
inline fn paste(b: u64[32]&, i: i64, v: const u32[4]&) {
    let shift = 32 * (i & 1);
    let at = (i >> 2) * 8 + ((i >> 1) & 1);
    let mask = (0xffffffff as u64) << shift;
    for r in 4 { b[at + 2 * r] = (b[at + 2 * r] & ~mask) | ((v[r] as u64) << shift); }
}
inline fn cut(b: const u64[8]&, i: i64) -> u32[4] {
    let shift = 32 * (i & 1);
    let at = (i >> 1) * 4;
    return [(b[at] >> shift) as! u32, (b[at + 1] >> shift) as! u32, (b[at + 2] >> shift) as! u32, (b[at + 3] >> shift) as! u32];
}
inline fn paste(b: u64[8]&, i: i64, v: const u32[4]&) {
    let shift = 32 * (i & 1);
    let at = (i >> 1) * 4;
    let mask = (0xffffffff as u64) << shift;
    for r in 4 { b[at + r] = (b[at + r] & ~mask) | ((v[r] as u64) << shift); }
}

// Whether a block is so close to its prediction that no level can remain.
inline fn is_quiet(q: const Quantizer&, s: const u32[4]&, p: const u32[4]&) -> bool {
    let a = differences(s[0] | ((s[1] as u64) << 32), p[0] | ((p[1] as u64) << 32));
    let b = differences(s[2] | ((s[3] as u64) << 32), p[2] | ((p[3] as u64) << 32));
    return lane_sum(a + b) < q.quiet;
}

// Codes the source minus the prediction of a whole macroblock at once.
fn code_inter_luma(w: Work&) {
    var t: i32[16] = [0; 16];
    var out: u32[4] = [0; 4];
    w.luma = 0;
    for i in 16 {
        let from = cut(w.sy, i);
        let p = cut(w.py, i);
        if is_quiet(w.inter, from, p) {
            for k in 16 { w.levels[i * 16 + k] = 0; }
            w.counts[i] = 0;
            paste(w.ry, i, p);
            continue;
        }
        forward(t, from, p);
        let n = quantize_block(w.inter, t, w.levels[i * 16..i * 16 + 16], 0);
        w.counts[i] = n as! u8;
        if n == 0 {
            paste(w.ry, i, p);
        } else {
            w.luma |= 1 << ((i >> 3) * 2 + ((i >> 1) & 1));
            inverse(out, t, p);
            paste(w.ry, i, out);
        }
    }
}

fn code_large_luma(w: Work&) {
    var t: i32[256] = [0; 256];
    var one: i32[16] = [0; 16];
    var dc: i32[16] = [0; 16];
    var out: u32[4] = [0; 4];
    let q = &w.intra;
    w.luma = 0;
    for i in 16 {
        let from = cut(w.sy, i);
        let pred = cut(w.py, i);
        forward(one, from, pred);
        dc[i] = one[0];
        let n = quantize_block(q, one, w.levels[i * 16..i * 16 + 16], 1);
        w.counts[i] = n as! u8;
        if n != 0 { w.luma = 15; }
        for k in 16 { t[i * 16 + k] = one[k]; }
    }
    hadamard(dc);
    for i in 16 {
        let at: i64 = ZIGZAG[i];
        let v = dc[at];
        let level = quantize_dc(q, if v < 0 { -((-v) >> 1) } else { v >> 1 });
        w.luma_dc[i] = level;
        dc[at] = level;
    }
    hadamard(dc);
    for i in 16 {
        // inverse[0] already holds the shift by qp / 6.
        let v = (dc[i] * q.inverse[0] + 2) >> 2;
        for k in 16 { one[k] = t[i * 16 + k]; }
        one[0] = v;
        let p = cut(w.py, i);
        if v == 0 && w.counts[i] == 0 { paste(w.ry, i, p); continue; }
        inverse(out, one, p);
        paste(w.ry, i, out);
    }
}

fn code_chroma(w: Work&, q: const Quantizer&) {
    w.chroma = 0;
    code_chroma_plane(w, q, w.su, w.pu, w.ru, 0);
    code_chroma_plane(w, q, w.sv, w.pv, w.rv, 1);
}
fn code_chroma_plane(w: Work&, q: const Quantizer&, s: const u64[8]&, p: const u64[8]&, r: u64[8]&, plane: i64) {
    var t: i32[64] = [0; 64];
    var one: i32[16] = [0; 16];
    var out: u32[4] = [0; 4];
    var dc: i32[4] = [0; 4];
    for i in 4 {
        let from = cut(s, i);
        let pred = cut(p, i);
        forward(one, from, pred);
        dc[i] = one[0];
        let at = 256 + plane * 64 + i * 16;
        let n = quantize_block(q, one, w.levels[at..at + 16], 1);
        w.counts[16 + plane * 4 + i] = n as! u8;
        if n != 0 { w.chroma = 2; }
        for k in 16 { t[i * 16 + k] = one[k]; }
    }
    var level: i32[4] = [0; 4];
    level[0] = quantize_dc(q, dc[0] + dc[1] + dc[2] + dc[3]);
    level[1] = quantize_dc(q, dc[0] - dc[1] + dc[2] - dc[3]);
    level[2] = quantize_dc(q, dc[0] + dc[1] - dc[2] - dc[3]);
    level[3] = quantize_dc(q, dc[0] - dc[1] - dc[2] + dc[3]);
    for i in 4 {
        w.chroma_dc[plane * 4 + i] = level[i];
        if level[i] != 0 && w.chroma == 0 { w.chroma = 1; }
    }
    dc[0] = level[0] + level[1] + level[2] + level[3];
    dc[1] = level[0] - level[1] + level[2] - level[3];
    dc[2] = level[0] + level[1] - level[2] - level[3];
    dc[3] = level[0] - level[1] - level[2] + level[3];
    for i in 4 {
        let pred = cut(p, i);
        for k in 16 { one[k] = t[i * 16 + k]; }
        one[0] = (dc[i] * q.inverse[0]) >> 1;
        if one[0] == 0 && w.counts[16 + plane * 4 + i] == 0 { paste(r, i, pred); continue; }
        inverse(out, one, pred);
        paste(r, i, out);
    }
}

// The Intra_4x4 mode that the neighbours suggest (8.3.1.1).
fn expect_mode(e: const Encoder&, w: const Work&, at: i64, i: i64) -> i64 {
    let bx = i & 3;
    let by = i >> 2;
    if (bx == 0 && (w.sides & HAS_LEFT) == 0) || (by == 0 && (w.sides & HAS_TOP) == 0) { return 2; }
    let a = if bx > 0 { w.modes[i - 1] } else { e.blocks[at - 1].modes[i + 3] };
    let b = if by > 0 { w.modes[i - 4] } else { e.blocks[at - e.cols].modes[i + 12] };
    return min(a, b);
}

// Codes luma in 4x4 blocks, each predicted from the ones before it. Stops and
// returns false once that costs more than `limit`.
fn code_small_luma(e: const Encoder&, w: Work&, at: i64, limit: i64) -> bool {
    var t: i32[16] = [0; 16];
    var out: u32[4] = [0; 4];
    var small = Small { [0; 18] };
    var cost = w.lambda * 4;
    w.luma = 0;
    for scan in SCAN {
        let i: i64 = scan;
        let bx = i & 3;
        let by = i >> 2;
        // Gather the edge from the neighbours or from blocks already decoded.
        var top: u64 = 0;
        var corner: u8 = 0;
        var left: u32 = 0;
        var sides = ALL_SIDES;
        if by == 0 {
            let a = w.ey.top[0];
            let b = w.ey.top[1];
            top = if bx == 0 { a } else if bx == 1 { (a >> 32) | (b << 32) } else if bx == 2 { b } else { (b >> 32) | ((w.beyond as u64) << 32) };
            corner = if bx == 0 { w.ey.corner } else { edge_top(w.ey, bx * 4 - 1) as! u8 };
            sides = w.sides | HAS_LEFT;
        } else {
            let a = w.ry[by * 8 - 2];
            let b = w.ry[by * 8 - 1];
            top = if bx == 0 { a } else if bx == 1 { (a >> 32) | (b << 32) } else if bx == 2 { b } else { b >> 32 };
            if !HAS_CORNER[i] { top = (top & 0xffffffff) | (((top >> 24) & 255) * 0x0101010100000000); }
            corner = if bx == 0 { w.ey.left[by * 4 - 1] } else { ((if bx < 3 { a } else { b }) >> ((bx * 32 - 8) & 63)) as! u8 };
        }
        if bx == 0 {
            sides = (sides & HAS_TOP) | (w.sides & HAS_LEFT);
            left = binary::u32le(w.ey.left, by * 4);
        } else {
            let from = by * 8 + ((bx - 1) >> 1);
            let shift = 24 + 32 * ((bx - 1) & 1);
            for r in 4 { left |= (((w.ry[from + 2 * r] >> shift) & 255) as! u32) << (8 * r); }
        }
        predict_small(small, left, corner, top, sides);

        let s = cut(w.sy, i);
        let s0 = s[0] | ((s[1] as u64) << 32);
        let s1 = s[2] | ((s[3] as u64) << 32);
        let expected = expect_mode(e, w, at, i);
        var mode = expected;
        var best: i64 = 1 << 30;
        if small_allowed(expected, sides) {
            best = w.lambda + lane_sum(differences(s0, small.rows[expected * 2]) + differences(s1, small.rows[expected * 2 + 1]));
        }
        if best > w.lambda {
            for m in 9 {
                if m == expected || !small_allowed(m, sides) { continue; }
                let d = 4 * w.lambda + lane_sum(differences(s0, small.rows[m * 2]) + differences(s1, small.rows[m * 2 + 1]));
                if d < best {
                    best = d;
                    mode = m;
                    if d == 4 * w.lambda { break; }
                }
            }
        }
        cost += best;
        if cost >= limit { return false; }
        w.modes[i] = mode as! u8;
        let p0 = small.rows[mode * 2];
        let p1 = small.rows[mode * 2 + 1];
        let p: u32[4] = [p0 as! u32, (p0 >> 32) as! u32, p1 as! u32, (p1 >> 32) as! u32];
        if p0 == s0 && p1 == s1 {
            for k in 16 { w.levels[i * 16 + k] = 0; }
            w.counts[i] = 0;
            paste(w.ry, i, p);
            continue;
        }
        forward(t, s, p);
        let n = quantize_block(w.intra, t, w.levels[i * 16..i * 16 + 16], 0);
        w.counts[i] = n as! u8;
        if n == 0 { paste(w.ry, i, p); continue; }
        w.luma |= 1 << ((i >> 3) * 2 + ((i >> 1) & 1));
        inverse(out, t, p);
        paste(w.ry, i, out);
    }
    return true;
}

// Reads the decoded pixels around macroblock (x, y).
fn read_edges(e: const Encoder&, w: Work&, x: i64, y: i64) {
    let base = plane_at(e, 1 - e.front);
    let chroma = base + plane_size(e);
    let size = e.cols * e.rows * 8;
    w.sides = (if x > 0 { HAS_LEFT } else { 0 }) | (if y > 0 { HAS_TOP } else { 0 });
    let at = base + y * 32 * e.cols + x * 2;
    let small = chroma + y * 8 * e.cols + x;
    if y > 0 {
        let above = at - 2 * e.cols;
        w.ey.top[0] = e.planes[above];
        w.ey.top[1] = e.planes[above + 1];
        w.eu.top[0] = e.planes[small - e.cols];
        w.ev.top[0] = e.planes[small + size - e.cols];
        w.beyond = if x + 1 < e.cols { e.planes[above + 2] as! u32 } else { ((w.ey.top[1] >> 56) as! u32) * 0x01010101 };
    }
    if x > 0 {
        for r in 16 { w.ey.left[r] = (e.planes[at + r * 2 * e.cols - 1] >> 56) as! u8; }
        for r in 8 {
            w.eu.left[r] = (e.planes[small + r * e.cols - 1] >> 56) as! u8;
            w.ev.left[r] = (e.planes[small + size + r * e.cols - 1] >> 56) as! u8;
        }
    }
    if x > 0 && y > 0 {
        w.ey.corner = (e.planes[at - 2 * e.cols - 1] >> 56) as! u8;
        w.eu.corner = (e.planes[small - e.cols - 1] >> 56) as! u8;
        w.ev.corner = (e.planes[small + size - e.cols - 1] >> 56) as! u8;
    }
}

fn write_result(e: Encoder&, w: const Work&, x: i64, y: i64) {
    let base = plane_at(e, 1 - e.front);
    let chroma = base + plane_size(e);
    let size = e.cols * e.rows * 8;
    let at = base + y * 32 * e.cols + x * 2;
    let small = chroma + y * 8 * e.cols + x;
    for r in 16 {
        e.planes[at + r * 2 * e.cols] = w.ry[2 * r];
        e.planes[at + r * 2 * e.cols + 1] = w.ry[2 * r + 1];
    }
    for r in 8 {
        e.planes[small + r * e.cols] = w.ru[r];
        e.planes[small + size + r * e.cols] = w.rv[r];
    }
}

// Copies an unchanged macroblock from the last picture.
fn copy_still(e: Encoder&, x: i64, y: i64) {
    let from = plane_at(e, e.front);
    let to = plane_at(e, 1 - e.front);
    let at = y * 32 * e.cols + x * 2;
    for r in 16 {
        let i = at + r * 2 * e.cols;
        e.planes[to + i] = e.planes[from + i];
        e.planes[to + i + 1] = e.planes[from + i + 1];
    }
    let small = plane_size(e) + y * 8 * e.cols + x;
    let size = e.cols * e.rows * 8;
    for r in 8 {
        let i = small + r * e.cols;
        e.planes[to + i] = e.planes[from + i];
        e.planes[to + size + i] = e.planes[from + size + i];
    }
}

// --- Writing one macroblock ---------------------------------------------------

// The average coefficient count of the blocks to the left and above (9.2.1).
fn context(e: const Encoder&, w: const Work&, at: i64, i: i64) -> i64 {
    var a: i64 = 0;
    var b: i64 = 0;
    var left = true;
    var top = true;
    if i < 16 {
        if (i & 3) != 0 { a = w.counts[i - 1]; }
        else if (w.sides & HAS_LEFT) != 0 { a = e.blocks[at - 1].counts[i + 3]; }
        else { left = false; }
        if i >= 4 { b = w.counts[i - 4]; }
        else if (w.sides & HAS_TOP) != 0 { b = e.blocks[at - e.cols].counts[i + 12]; }
        else { top = false; }
    } else {
        if (i & 1) != 0 { a = w.counts[i - 1]; }
        else if (w.sides & HAS_LEFT) != 0 { a = e.blocks[at - 1].counts[i + 1]; }
        else { left = false; }
        if (i & 2) != 0 { b = w.counts[i - 2]; }
        else if (w.sides & HAS_TOP) != 0 { b = e.blocks[at - e.cols].counts[i + 2]; }
        else { top = false; }
    }
    if left && top { return (a + b + 1) >> 1; }
    return a + b;
}

fn put_qp(b: Bits&, w: Work&) {
    put_se(b, w.qp - w.written_qp);
    w.written_qp = w.qp;
}

fn put_residual(e: const Encoder&, b: Bits&, w: const Work&, at: i64, large: bool) {
    if large { put_block(b, w.luma_dc[..], context(e, w, at, 0)); }
    for scan, k in SCAN {
        if ((w.luma >> (k >> 2)) & 1) == 0 { continue; }
        let i: i64 = scan;
        put_block(b, w.levels[i * 16 + (if large { 1 } else { 0 })..i * 16 + 16], context(e, w, at, i));
    }
    if w.chroma != 0 {
        put_block(b, w.chroma_dc[..4], 0);
        put_block(b, w.chroma_dc[4..], 0);
    }
    if w.chroma == 2 {
        for i in 16..24 { put_block(b, w.levels[i * 16 + 1..i * 16 + 16], context(e, w, at, i)); }
    }
}

// The raw samples, for the rare macroblock that would break the limit of 3200
// bits on any other kind.
fn put_raw(b: Bits&, w: Work&, inter_slice: bool) {
    put_ue(b, if inter_slice { 30 } else { 25 });
    put(b, 0, (8 - (bit_count(b) & 7)) & 7);
    fn words(v: const u64[:]) {
        for x in v { put(b, byte_swap(x as! u32), 32); put(b, byte_swap((x >> 32) as! u32), 32); }
    }
    words(w.sy[..]);
    words(w.su[..]);
    words(w.sv[..]);
    w.ry = w.sy;
    w.ru = w.su;
    w.rv = w.sv;
    w.counts = [16; 24];
    w.modes = [2; 16];
}

// Codes macroblock (x, y) without looking at the last picture. The decision
// between block sizes compares prediction differences. `limit` is what the
// best motion costs. Returns false, having written nothing, if that is less.
fn code_intra(e: Encoder&, b: Bits&, w: Work&, x: i64, y: i64, inter_slice: bool, limit: i64) -> bool {
    let at = y * e.cols + x;
    read_edges(e, w, x, y);
    var large: i64 = 2;
    var large_cost: i64 = 1 << 30;
    for m in 4 {
        if !large_allowed(m, w.sides) { continue; }
        predict_large(w.py, w.ey, m, w.sides);
        let d = difference(w.sy, w.py) + w.lambda * 4;
        if d < large_cost {
            large_cost = d;
            large = m;
        }
        if d == w.lambda * 4 { break; }
    }
    let use_small = large_cost > w.lambda * 12 && code_small_luma(e, w, at, min(limit, large_cost));
    if !use_small && large_cost >= limit { return false; }

    var tone: i64 = 0;
    var tone_cost: i64 = 1 << 30;
    for m in 4 {
        if !chroma_allowed(m, w.sides) { continue; }
        predict_chroma(w.pu, w.eu, m, w.sides);
        predict_chroma(w.pv, w.ev, m, w.sides);
        let d = difference(w.su, w.pu) + difference(w.sv, w.pv) + w.lambda * (if m == 0 { 1 } else if m == 3 { 5 } else { 3 });
        if d < tone_cost {
            tone_cost = d;
            tone = m;
        }
        if d <= w.lambda { break; }
    }
    predict_chroma(w.pu, w.eu, tone, w.sides);
    predict_chroma(w.pv, w.ev, tone, w.sides);
    code_chroma(w, w.intra_chroma);

    if w.skips >= 0 && inter_slice { put_ue(b, w.skips); }
    w.skips = 0;
    let place = mark(b);
    let qp = w.written_qp;
    if use_small {
        put_ue(b, if inter_slice { 5 } else { 0 });
        for scan in SCAN {
            let i: i64 = scan;
            let mode: i64 = w.modes[i];
            let expected = expect_mode(e, w, at, i);
            if mode == expected { put(b, 1, 1); }
            else { put(b, (if mode > expected { mode - 1 } else { mode }) as! u64, 4); }
        }
        put_ue(b, tone);
        put_ue(b, INTRA_CODES[w.luma + 16 * w.chroma]);
        if w.luma + w.chroma != 0 {
            put_qp(b, w);
            put_residual(e, b, w, at, false);
        }
    } else {
        w.modes = [2; 16];
        predict_large(w.py, w.ey, large, w.sides);
        code_large_luma(w);
        put_ue(b, (if inter_slice { 6 } else { 1 }) + large + 4 * w.chroma + (if w.luma != 0 { 12 } else { 0 }));
        put_ue(b, tone);
        put_qp(b, w);
        put_residual(e, b, w, at, true);
    }
    if bit_count(b) - (place.words * 64 + place.used) > 3200 {
        rewind(b, place);
        w.written_qp = qp;
        put_raw(b, w, inter_slice);
    }
    finish_block(e, w, x, y, INTRA, Move {});
    return true;
}

fn finish_block(e: Encoder&, w: const Work&, x: i64, y: i64, kind: u8, m: Move) {
    write_result(e, w, x, y);
    let k = &e.blocks[y * e.cols + x];
    k.kind = kind;
    k.still = false;
    k.x = m.x as! i16;
    k.y = m.y as! i16;
    k.counts = w.counts;
    k.modes = w.modes;
    // An exact copy leaves nothing to refine.
    k.quality = if w.ry == w.sy && w.ru == w.su && w.rv == w.sv { 0 } else { w.qp as! u8 };
}

// Codes macroblock (x, y) as motion m from the last picture plus a residual.
fn code_motion(e: Encoder&, b: Bits&, w: Work&, x: i64, y: i64, m: Move, expected: Move, skip: Move) {
    let at = y * e.cols + x;
    w.sides = (if x > 0 { HAS_LEFT } else { 0 }) | (if y > 0 { HAS_TOP } else { 0 });
    predict_motion(e, w, x, y, m);
    code_inter_luma(w);
    code_chroma(w, w.inter_chroma);
    w.modes = [2; 16];
    if w.luma + w.chroma == 0 && m.x == skip.x && m.y == skip.y {
        w.skips += 1;
        finish_block(e, w, x, y, INTER, m);
        return;
    }
    put_ue(b, w.skips);
    w.skips = 0;
    let place = mark(b);
    let qp = w.written_qp;
    put_ue(b, 0);
    put_se(b, (m.x - expected.x) * 4);
    put_se(b, (m.y - expected.y) * 4);
    put_ue(b, INTER_CODES[w.luma + 16 * w.chroma]);
    if w.luma + w.chroma != 0 {
        put_qp(b, w);
        put_residual(e, b, w, at, false);
    }
    if bit_count(b) - (place.words * 64 + place.used) > 3200 {
        rewind(b, place);
        w.written_qp = qp;
        put_raw(b, w, true);
        finish_block(e, w, x, y, INTRA, Move {});
        return;
    }
    finish_block(e, w, x, y, INTER, m);
}

// Codes a macroblock whose pixels are where they were, or only moved by m. No
// residual is needed: the decoded pixels are as good as they were there.
fn code_copy(e: Encoder&, b: Bits&, w: Work&, x: i64, y: i64, m: Move, expected: Move, skip: Move, quality: u8) {
    let still = m.x == 0 && m.y == 0;
    // After two copies in a row, the picture being written, which is the one
    // from before the last, already has these pixels.
    let settled = still && e.blocks[y * e.cols + x].still;
    if settled {
    } else if still {
        copy_still(e, x, y);
    } else {
        predict_motion(e, w, x, y, m);
        w.ry = w.py;
        w.ru = w.pu;
        w.rv = w.pv;
        write_result(e, w, x, y);
    }
    if m.x == skip.x && m.y == skip.y {
        w.skips += 1;
    } else {
        put_ue(b, w.skips);
        w.skips = 0;
        put_ue(b, 0);
        put_se(b, (m.x - expected.x) * 4);
        put_se(b, (m.y - expected.y) * 4);
        put_ue(b, 0);
    }
    if !settled { e.blocks[y * e.cols + x] = Block { m.x as! i16, m.y as! i16, INTER, still, quality, .. }; }
}

// --- Writing a picture --------------------------------------------------------

fn put_parameters(e: const Encoder&, out: u8[>..]&) {
    var b = Bits {};
    put(b, 66, 8);                  // profile_idc: Baseline,
    put(b, 0xe0, 8);                // and constrained to what others also decode
    put(b, e.level as! u64, 8);
    put_ue(b, 0);                   // seq_parameter_set_id
    put_ue(b, 4);                   // log2_max_frame_num_minus4: 8 bits
    put_ue(b, 2);                   // pic_order_cnt_type: output in coding order
    put_ue(b, 1);                   // max_num_ref_frames
    put(b, 0, 1);                   // gaps_in_frame_num_value_allowed_flag
    put_ue(b, e.cols - 1);
    put_ue(b, e.rows - 1);
    put(b, 3, 2);                   // frame_mbs_only_flag, direct_8x8_inference_flag
    let right = (e.cols * 16 - e.set.width) / 2;
    let bottom = (e.rows * 16 - e.set.height) / 2;
    put(b, if right + bottom > 0 { 1 } else { 0 }, 1);
    if right + bottom > 0 {
        put_ue(b, 0);
        put_ue(b, right);
        put_ue(b, 0);
        put_ue(b, bottom);
    }
    put(b, 1, 1);                   // vui_parameters_present_flag
    put(b, 0, 2);                   // no aspect ratio, no overscan
    put(b, 1, 1);                   // video_signal_type_present_flag
    put(b, 5, 3);                   // video_format: unspecified
    put(b, 0, 1);                   // limited range
    put(b, 1, 1);
    put(b, 0x010101, 24);           // BT.709 primaries, transfer and matrix
    put(b, 1, 1);                   // chroma_loc_info_present_flag
    put_ue(b, 1);                   // centred
    put_ue(b, 1);
    put(b, 0, 4);                   // no timing, no HRD, no pic_struct
    put(b, 1, 1);                   // bitstream_restriction_flag
    put(b, 1, 1);                   // motion_vectors_over_pic_boundaries_flag
    put_ue(b, 0);
    put_ue(b, 0);
    put_ue(b, 13);                  // log2 of the longest motion, in quarter pixels
    put_ue(b, 11);
    put_ue(b, 0);                   // max_num_reorder_frames: show at once
    put_ue(b, 1);                   // max_dec_frame_buffering
    finish_payload(b);
    put_nal(out, 0x67, b);

    reset(b);
    put_ue(b, 0);                   // pic_parameter_set_id
    put_ue(b, 0);                   // seq_parameter_set_id
    put(b, 0, 2);                   // CAVLC, no field information
    put_ue(b, 0);                   // one slice group
    put_ue(b, 0);                   // one reference picture
    put_ue(b, 0);
    put(b, 0, 3);                   // no weighted prediction
    put_se(b, 0);                   // pic_init_qp 26
    put_se(b, 0);
    put_se(b, 0);                   // chroma_qp_index_offset
    put(b, 4, 3);                   // deblocking_filter_control_present_flag only
    finish_payload(b);
    put_nal(out, 0x68, b);
}

fn put_slice_header(e: const Encoder&, b: Bits&, key: bool, qp: i64) {
    put_ue(b, 0);                   // first_mb_in_slice
    put_ue(b, if key { 7 } else { 5 });
    put_ue(b, 0);                   // pic_parameter_set_id
    put(b, e.frame as! u64, 8);
    if key {
        put_ue(b, e.idr);
        put(b, 0, 2);               // dec_ref_pic_marking
    } else {
        put(b, 0, 3);               // default references, sliding window
    }
    put_se(b, qp - 26);
    put_ue(b, 1);                   // no deblocking, which would blur text
}

// Encodes a picture of four-byte pixels and appends it to `out` as an Annex B
// access unit. `stride` is the distance between rows in bytes and `time_us`
// the time of capture, which must not go backwards. If the picture is the same
// as the last one and that one has already reached full quality, it appends
// nothing. Keep calling at the usual rate until then, so that a still picture
// sharpens.
fn encode(e: Encoder&, pixels: const u8[:], stride: i64, time_us: i64, out: u8[>..]&) -> Report {
    return encode_with(e, pixels, stride, time_us, out) { };
}

// The same for programs with one thread that have other work which cannot wait
// for a whole picture. Calls `F` between the steps and after each row of
// macroblocks. `F` must leave the encoder and the pixels alone.
fn encode_with<F>(e: Encoder&, pixels: const u8[:], stride: i64, time_us: i64, out: u8[>..]&) -> Report {
    assert(e.cols > 0);
    assert(stride >= e.set.width * 4 && pixels.len >= (e.set.height - 1) * stride + e.set.width * 4);
    let key = e.want_key || !e.started;
    let before = out.len;
    let total = e.cols * e.rows;
    let min_qp = e.set.min_qp;

    // What the bitrate allows.
    let passed = clamp(time_us - e.time_us, 0, 1000000);
    e.time_us = time_us;
    let income = e.set.bitrate * passed / 1000000;
    e.debt = max(0, e.debt - income);

    var r = Report { key: key, .. };
    r.changed = find_changes(e, pixels, stride);
    F();
    if r.changed == 0 && !key && e.stale == 0 { return r; }
    var moves: Move[3] = [Move {}; 3];
    var move_count: i64 = 0;
    if !key && r.changed >= 8 { moves, move_count = find_moves(e, r.changed); }
    F();
    keep_changes(e);
    F();
    if move_count > 0 {
        for i in total {
            if e.moves[i] >= 0 { r.moved += 1; }
            e.before[i] = e.blocks[i].quality;
        }
    }

    // Predict the size from how much there is to code and what that took in
    // earlier pictures, and take the best quality that fits.
    let work = if key { total } else { r.changed - r.moved };
    let kind = if key { 1 } else { 0 };
    let burst = e.set.bitrate * e.set.burst_ms / 1000;
    let target = max(burst - e.debt, max(income / 2, 8000));
    var qp = min_qp;
    if e.set.bitrate > 0 {
        while qp < e.set.max_qp && e.cost[kind] * work / step(qp) > target { qp += 1; }
    }
    // Whatever a small change leaves goes to sharpening the rest.
    // Without a bitrate to keep, nothing holds that back.
    var spare: i64 = if e.set.bitrate == 0 { 1 << 40 } else { 0 };
    if e.set.bitrate > 0 && !key && e.debt <= burst / 4 {
        spare = max(income, 8000) - (e.cost[0] * work / step(qp)) as! i64;
    }
    if r.changed == 0 && !key && spare <= 0 { return r; }
    r.qp = qp;

    if key {
        put_parameters(e, out);
        e.frame = 0;
        e.idr = 1 - e.idr;
        e.want_key = false;
    }
    var b = Bits {};
    var w = Work {};
    put_slice_header(e, b, key, qp);
    w.written_qp = qp;
    choose_qp(w, qp);
    var start_qp = qp;
    var done: i64 = 0;
    var refine_bits: i64 = 0;
    e.stale = 0;
    let cursor = if e.cursor < total { e.cursor } else { 0 };
    e.cursor = 0;
    for y in e.rows {
        for x in e.cols {
            let at = y * e.cols + x;
            let changed = e.slots[at] >= 0;
            if key {
                convert(e.screen[..], y * 128 * e.cols + x * 8, e.cols * 8, e.set.order, w.sy, w.su, w.sv);
                code_intra(e, b, w, x, y, false, 1 << 30);
                done += 1;
            } else {
                let expected, skip = expect_motion(e, x, y);
                let quality = e.blocks[at].quality;
                if !changed {
                    let better = if e.set.bitrate == 0 { min_qp } else { max(min_qp, (quality as i64) - 10) };
                    if quality <= min_qp || refine_bits >= spare || at < cursor {
                        code_copy(e, b, w, x, y, Move {}, expected, skip, quality);
                        if quality > min_qp && at >= cursor && e.cursor == 0 { e.cursor = at; }
                    } else {
                        let used = bit_count(b);
                        choose_qp(w, better);
                        convert(e.screen[..], y * 128 * e.cols + x * 8, e.cols * 8, e.set.order, w.sy, w.su, w.sv);
                        code_motion(e, b, w, x, y, Move {}, expected, skip);
                        choose_qp(w, start_qp);
                        refine_bits += bit_count(b) - used;
                        r.refined += 1;
                    }
                } else {
                    let i = e.moves[at];
                    if i >= 0 && ((moves[i].x | moves[i].y) & 1) == 0 {
                        code_copy(e, b, w, x, y, moves[i], expected, skip, moved_quality(e, x, y, moves[i]));
                    } else {
                        convert(e.screen[..], y * 128 * e.cols + x * 8, e.cols * 8, e.set.order, w.sy, w.su, w.sv);
                        if i >= 0 {
                            // Half a chroma pixel is lost, so send the rest.
                            code_motion(e, b, w, x, y, moves[i], expected, skip);
                        } else {
                            let m, cost = search_motion(e, w, x, y, expected, moves, move_count);
                            if cost <= w.lambda * 24 || !code_intra(e, b, w, x, y, true, cost) {
                                code_motion(e, b, w, x, y, m, expected, skip);
                            }
                            done += 1;
                        }
                    }
                }
            }
            if e.blocks[at].quality > min_qp { e.stale += 1; }
        }
        // Correct the prediction as the picture goes on.
        if e.set.bitrate > 0 && done > 0 && done < work {
            let expected = target * done / work;
            let used = bit_count(b) - refine_bits;
            let predicted = (e.cost[kind] * work / step(qp)) as! i64;
            if used > expected + target / 16 && start_qp < e.set.max_qp { start_qp += 1; }
            else if used < expected - target / 8 && start_qp > min_qp && predicted > target / 2 { start_qp -= 1; }
            choose_qp(w, start_qp);
        }
        F();
    }
    if w.skips > 0 { put_ue(b, w.skips); }
    finish_payload(b);
    let size = bit_count(b);
    put_nal(out, if key { 0x65 } else { 0x41 }, b);
    e.front = 1 - e.front;
    e.frame = (e.frame + 1) & 255;
    e.started = true;
    if work >= 8 {
        let average = (step(qp) + step(start_qp)) / 2.0;
        e.cost[kind] = (e.cost[kind] + clamp((size - refine_bits) * average / work, 50.0, 60000.0)) / 2.0;
    }
    r.bytes = out.len - before;
    e.debt += r.bytes * 8;
    return r;
}

// The worst quality among the macroblocks that a moved one overlaps.
fn moved_quality(e: const Encoder&, x: i64, y: i64, m: Move) -> u8 {
    var q: u8 = 0;
    let px = x * 16 + m.x;
    let py = y * 16 + m.y;
    for by in py / 16..(py + 15) / 16 + 1 {
        for bx in px / 16..(px + 15) / 16 + 1 { q = max(q, e.before[by * e.cols + bx]); }
    }
    return q;
}

// The last picture as a decoder shows it: Y, Cb and Cr one after the other,
// each filled up to whole macroblocks.
fn decoded(e: const Encoder&) -> const u8[:] {
    let size = e.cols * e.rows * 48;
    return bytes_of(e.planes[e.front * size..e.front * size + size]);
}
