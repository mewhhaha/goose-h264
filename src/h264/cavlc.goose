// Entropy coding of transform coefficients (clause 9.2).
namespace h264;

import std;
import h264.bits;

// Table 9-5 as length and code, indexed by [16 * 4 * class + 4 * total + ones]
// with total from 0 to 16. The classes are 0 <= nC < 2, 2 <= nC < 4 and
// 4 <= nC < 8. From nC = 8 on the code has a fixed length.
const TOKEN_SIZE: u8[204] = [
    1, 0, 0, 0,  6, 2, 0, 0,  8, 6, 3, 0,  9, 8, 7, 5,  10, 9, 8, 6,  11, 10, 9, 7,
    13, 11, 10, 8,  13, 13, 11, 9,  13, 13, 13, 10,  14, 14, 13, 11,  14, 14, 14, 13,
    15, 15, 14, 14,  15, 15, 15, 14,  16, 15, 15, 15,  16, 16, 16, 15,  16, 16, 16, 16,
    16, 16, 16, 16,
    2, 0, 0, 0,  6, 2, 0, 0,  6, 5, 3, 0,  7, 6, 6, 4,  8, 6, 6, 4,  8, 7, 7, 5,
    9, 8, 8, 6,  11, 9, 9, 6,  11, 11, 11, 7,  12, 11, 11, 9,  12, 12, 12, 11,
    12, 12, 12, 11,  13, 13, 13, 12,  13, 13, 13, 13,  13, 14, 13, 13,  14, 14, 14, 13,
    14, 14, 14, 14,
    4, 0, 0, 0,  6, 4, 0, 0,  6, 5, 4, 0,  6, 5, 5, 4,  7, 5, 5, 4,  7, 5, 5, 4,
    7, 6, 6, 4,  7, 6, 6, 4,  8, 7, 7, 5,  8, 8, 7, 6,  9, 8, 8, 7,
    9, 9, 8, 8,  9, 9, 9, 8,  10, 9, 9, 9,  10, 10, 10, 10,  10, 10, 10, 10,
    10, 10, 10, 10,
];
const TOKEN_CODE: u8[204] = [
    1, 0, 0, 0,  5, 1, 0, 0,  7, 4, 1, 0,  7, 6, 5, 3,  7, 6, 5, 3,  7, 6, 5, 4,
    15, 6, 5, 4,  11, 14, 5, 4,  8, 10, 13, 4,  15, 14, 9, 4,  11, 10, 13, 12,
    15, 14, 9, 12,  11, 10, 13, 8,  15, 1, 9, 12,  11, 14, 13, 8,  7, 10, 9, 12,
    4, 6, 5, 8,
    3, 0, 0, 0,  11, 2, 0, 0,  7, 7, 3, 0,  7, 10, 9, 5,  7, 6, 5, 4,  4, 6, 5, 6,
    7, 6, 5, 8,  15, 6, 5, 4,  11, 14, 13, 4,  15, 10, 9, 4,  11, 14, 13, 12,
    8, 10, 9, 8,  15, 14, 13, 12,  11, 10, 9, 12,  7, 11, 6, 8,  9, 8, 10, 1,
    7, 6, 5, 4,
    15, 0, 0, 0,  15, 14, 0, 0,  11, 15, 13, 0,  8, 12, 14, 12,  15, 10, 11, 11,  11, 8, 9, 10,
    9, 14, 13, 9,  8, 10, 9, 8,  15, 14, 13, 13,  11, 14, 10, 12,  15, 10, 13, 12,
    11, 14, 9, 12,  8, 10, 13, 8,  13, 7, 9, 12,  9, 12, 11, 10,  5, 8, 7, 6,
    1, 4, 3, 2,
];
// The same for chroma DC, where nC is -1, with total from 0 to 4.
const DC_TOKEN_SIZE: u8[20] = [2, 0, 0, 0,  6, 1, 0, 0,  6, 6, 3, 0,  6, 7, 7, 6,  6, 8, 8, 7];
const DC_TOKEN_CODE: u8[20] = [1, 0, 0, 0,  7, 1, 0, 0,  4, 6, 1, 0,  3, 3, 2, 5,  2, 3, 2, 0];

// Tables 9-7 and 9-8, indexed by [16 * (total - 1) + zeros].
const ZEROS_SIZE: u8[240] = [
    1, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 9,
    3, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 6, 6, 6, 6, 0,
    4, 3, 3, 3, 4, 4, 3, 3, 4, 5, 5, 6, 5, 6, 0, 0,
    5, 3, 4, 4, 3, 3, 3, 4, 3, 4, 5, 5, 5, 0, 0, 0,
    4, 4, 4, 3, 3, 3, 3, 3, 4, 5, 4, 5, 0, 0, 0, 0,
    6, 5, 3, 3, 3, 3, 3, 3, 4, 3, 6, 0, 0, 0, 0, 0,
    6, 5, 3, 3, 3, 2, 3, 4, 3, 6, 0, 0, 0, 0, 0, 0,
    6, 4, 5, 3, 2, 2, 3, 3, 6, 0, 0, 0, 0, 0, 0, 0,
    6, 6, 4, 2, 2, 3, 2, 5, 0, 0, 0, 0, 0, 0, 0, 0,
    5, 5, 3, 2, 2, 2, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    4, 4, 3, 3, 1, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    4, 4, 2, 1, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    3, 3, 1, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    2, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
];
const ZEROS_CODE: u8[240] = [
    1, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 3, 2, 1,
    7, 6, 5, 4, 3, 5, 4, 3, 2, 3, 2, 3, 2, 1, 0, 0,
    5, 7, 6, 5, 4, 3, 4, 3, 2, 3, 2, 1, 1, 0, 0, 0,
    3, 7, 5, 4, 6, 5, 4, 3, 3, 2, 2, 1, 0, 0, 0, 0,
    5, 4, 3, 7, 6, 5, 4, 3, 2, 1, 1, 0, 0, 0, 0, 0,
    1, 1, 7, 6, 5, 4, 3, 2, 1, 1, 0, 0, 0, 0, 0, 0,
    1, 1, 5, 4, 3, 3, 2, 1, 1, 0, 0, 0, 0, 0, 0, 0,
    1, 1, 1, 3, 3, 2, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0,
    1, 0, 1, 3, 2, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0,
    1, 0, 1, 3, 2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 1, 1, 2, 1, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
];
// Table 9-9 (a), indexed by [4 * (total - 1) + zeros].
const DC_ZEROS_SIZE: u8[12] = [1, 2, 3, 3,  1, 2, 2, 0,  1, 1, 0, 0];
const DC_ZEROS_CODE: u8[12] = [1, 1, 1, 0,  1, 1, 0, 0,  1, 0, 0, 0];

// Table 9-10, indexed by [16 * (min(zeros left, 7) - 1) + run].
const RUN_SIZE: u8[112] = [
    1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    1, 2, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    2, 2, 2, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    2, 2, 2, 3, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    2, 2, 3, 3, 3, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    2, 3, 3, 3, 3, 3, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    3, 3, 3, 3, 3, 3, 3, 4, 5, 6, 7, 8, 9, 10, 11, 0,
];
const RUN_CODE: u8[112] = [
    1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    3, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    3, 2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    3, 2, 3, 2, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    3, 0, 1, 3, 2, 5, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    7, 6, 5, 4, 3, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0,
];

// Writes one residual block. z holds the levels in scan order: 16 of them, 15
// for a block whose DC travels separately, or 4 for chroma DC. nc is the
// average count of the neighbouring blocks and unused for chroma DC.
fn put_block(b: Bits&, z: const i32[:], nc: i64) {
    let size = z.len;
    // Nonzero levels and the zeros before each, from the highest frequency.
    var level: i32[16] = [0; 16];
    var run: u8[16] = [0; 16];
    var total: i64 = 0;
    var zeros: i64 = 0;
    var i = size - 1;
    while i >= 0 && z[i] == 0 { i -= 1; }
    while i >= 0 {
        level[total & 15] = z[i];
        i -= 1;
        var r: i64 = 0;
        while i >= 0 && z[i] == 0 { r += 1; i -= 1; }
        run[total & 15] = r as! u8;
        zeros += r;
        total += 1;
    }
    var ones: i64 = 0;
    while ones < 3 && ones < total && (level[ones] == 1 || level[ones] == -1) { ones += 1; }

    if size == 4 {
        put(b, DC_TOKEN_CODE[total * 4 + ones], DC_TOKEN_SIZE[total * 4 + ones]);
    } else if nc >= 8 {
        put(b, if total == 0 { 3 } else { ((total - 1) * 4 + ones) as! u64 }, 6);
    } else {
        let at = (if nc >= 4 { 136 } else if nc >= 2 { 68 } else { 0 }) + total * 4 + ones;
        put(b, TOKEN_CODE[at], TOKEN_SIZE[at]);
    }
    if total == 0 { return; }

    if ones > 0 {
        var signs: u64 = 0;
        for k in ones { signs = signs * 2 + (if level[k] < 0 { 1 } else { 0 }); }
        put(b, signs, ones);
    }
    var suffix: i64 = if total > 10 && ones < 3 { 1 } else { 0 };
    for k in ones..total {
        let v: i64 = level[k & 15];
        let size = if v < 0 { -v } else { v };
        var code = if v > 0 { 2 * v - 2 } else { -2 * v - 1 };
        if k == ones && ones < 3 { code -= 2; }
        if suffix == 0 && code < 14 {
            put(b, 1, code + 1);
        } else if suffix == 0 && code < 30 {
            put(b, 1, 15);
            put(b, (code - 14) as! u64, 4);
        } else if code < (15 << suffix) {
            put(b, 1, (code >> suffix) + 1);
            put(b, (code & ((1 << suffix) - 1)) as! u64, suffix);
        } else {
            // Baseline has no longer escape. MIN_QP keeps levels within it.
            let rest = code - (15 << max(suffix, 1));
            assert(rest < 4096);
            put(b, 1, 16);
            put(b, rest as! u64, 12);
        }
        if suffix == 0 { suffix = 1; }
        if size > (3 << (suffix - 1)) && suffix < 6 { suffix += 1; }
    }

    if total == size { return; }
    if size == 4 {
        let at = (total - 1) * 4 + zeros;
        put(b, DC_ZEROS_CODE[at], DC_ZEROS_SIZE[at]);
    } else {
        let at = (total - 1) * 16 + zeros;
        put(b, ZEROS_CODE[at], ZEROS_SIZE[at]);
    }
    for k in total - 1 {
        if zeros == 0 { return; }
        let r: i64 = run[k & 15];
        let at = (min(zeros, 7) - 1) * 16 + r;
        put(b, RUN_CODE[at], RUN_SIZE[at]);
        zeros -= r;
    }
}
