// Arithmetic on several pixels at once in ordinary 64-bit integers. Goose has
// no vector types, so this is what makes whole blocks affordable. Pixels are
// packed with the leftmost in the lowest byte.
namespace h264;

import std;
import binary;

const EVEN: u64 = 0x00ff00ff00ff00ff;
const ONES: u64 = 0x0001000100010001;
const SIGNS: u64 = 0x8000800080008000;

// Four bytes to four 16-bit lanes and back.
inline fn spread(x: u32) -> u64 {
    var v: u64 = x;
    v = (v | (v << 16)) & 0x0000ffff0000ffff;
    return (v | (v << 8)) & EVEN;
}
inline fn pack(x: u64) -> u32 {
    let v = (x | (x >> 8)) & 0x0000ffff0000ffff;
    return (v | (v >> 16)) as! u32;
}

inline fn splat(x: i64) -> u64 { (x as! u64) * 0x0101010101010101 }

// Absolute differences of eight pixel pairs, as four lanes that each hold two
// of them. At most 128 results fit in one sum before lanes overflow.
inline fn differences(a: u64, b: u64) -> u64 {
    let de = ((a & EVEN) | (ONES << 8)) - (b & EVEN);
    let od = (((a >> 8) & EVEN) | (ONES << 8)) - ((b >> 8) & EVEN);
    // Bit 8 of a lane survives where a >= b. Elsewhere negate the low byte.
    let me = ((de >> 8) & ONES) ^ ONES;
    let mo = ((od >> 8) & ONES) ^ ONES;
    return ((de & EVEN) ^ (me * 255)) + me + ((od & EVEN) ^ (mo * 255)) + mo;
}
inline fn lane_sum(x: u64) -> i64 {
    return ((x & 0xffff) + ((x >> 16) & 0xffff) + ((x >> 32) & 0xffff) + (x >> 48)) as! i64;
}

// Bytewise averages, rounding up and down.
inline fn average_up(a: u64, b: u64) -> u64 { (a | b) - (((a ^ b) & 0xfefefefefefefefe) >> 1) }
inline fn average_down(a: u64, b: u64) -> u64 { (a & b) + (((a ^ b) & 0xfefefefefefefefe) >> 1) }

// The sum of eight pixels.
inline fn byte_sum(x: u64) -> i64 {
    return ((((x & EVEN) + ((x >> 8) & EVEN)) * ONES) >> 48) as! i64;
}

// Prediction row plus residual, clipped to a pixel. The residual lanes are
// packed as a plain sum, so a negative lane borrows from the next.
inline fn add_clipped(pred: u32, residual: u64) -> u32 {
    // The bias makes every lane positive, which undoes the borrows.
    let v = spread(pred) + residual + ONES * 0x4000;
    let low = ((v >> 14) & ONES) ^ ONES;                    // below 0
    let high = ((v + ONES * 0x3f00) >> 15) & ONES;          // above 255
    return pack(((v & EVEN) & ~(low * 255)) | (high * 255));
}
