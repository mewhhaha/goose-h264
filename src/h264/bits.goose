// Bit writing (clause 7.2 and 9.1) and NAL units in the Annex B byte stream.
namespace h264;

import std;

// Holds a payload as big-endian words. `used` bits of `last` are pending,
// always under 64, and the bits above them are leftovers to ignore.
root struct Bits {
    words: u64[>..] = [],
    last: u64 = 0,
    used: i64 = 0,
}

fn reset(b: Bits&) {
    b.words.clear();
    b.last = 0;
    b.used = 0;
}

fn bit_count(b: const Bits&) -> i64 { b.words.len * 64 + b.used }

// Writes the low n bits of v, for n up to 32. Higher bits of v must be zero.
fn put(b: Bits&, v: u64, n: i64) {
    let free = 64 - b.used;
    if n < free {
        b.last = (b.last << n) | v;
        b.used += n;
    } else {
        let rest = n - free;
        b.words.push((b.last << free) | (v >> rest));
        b.last = v;
        b.used = rest;
    }
}

// ue(v)
fn put_ue(b: Bits&, v: i64) {
    let code = (v + 1) as! u64;
    let size = 64 - clz(code) as i64;
    put(b, 0, size - 1);
    put(b, code, size);
}

// se(v)
fn put_se(b: Bits&, v: i64) { put_ue(b, if v > 0 { 2 * v - 1 } else { -2 * v }); }

// rbsp_trailing_bits
fn finish_payload(b: Bits&) {
    put(b, 1, 1);
    put(b, 0, (8 - (b.used & 7)) & 7);
}

// A position to return to, for discarding a macroblock that grew too large.
struct Mark { words: i64, last: u64, used: i64 }

fn mark(b: const Bits&) -> Mark { Mark { b.words.len, b.last, b.used } }
fn rewind(b: Bits&, m: Mark) {
    b.words.resize(m.words, 0);
    b.last = m.last;
    b.used = m.used;
}

// Appends one NAL unit with its start code, escaping the payload so that no
// start code appears inside. The payload must end on a byte.
fn put_nal(out: u8[>..]&, header: u8, b: Bits&) {
    assert(b.used % 8 == 0);
    out.append([0, 0, 0, 1, header]);
    var zeros: i64 = 0;
    let rest = b.used / 8;
    if rest > 0 { b.words.push(b.last << (64 - b.used)); }
    let size = if rest > 0 { b.words.len * 8 - 8 + rest } else { b.words.len * 8 };
    var left = size;
    for w in b.words {
        for i in min(left, 8) {
            let byte = (w >> (56 - 8 * i)) as! u8;
            if zeros == 2 && byte <= 3 {
                out.push(3);
                zeros = 0;
            }
            out.push(byte);
            zeros = if byte == 0 { zeros + 1 } else { 0 };
        }
        left -= 8;
    }
}
