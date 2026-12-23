// Finds how parts of the screen moved, such as a scrolled page or a dragged
// window, by looking up small patterns of the new picture in the old one.
namespace h264;

import std;
import binary;

struct Move { x: i64 = 0, y: i64 = 0 }

struct Sample { key: u64 = 0, x: i32 = 0, y: i32 = 0 }
struct Vote { x: i32 = 0, y: i32 = 0, count: i32 = 0 }

// Tables for one search. They are large, so an encoder keeps one of them.
struct Search {
    filter: u64[1024] = [0; 1024],
    samples: Sample[1024] = [Sample {}; 1024],
    votes: Vote[4096] = [Vote {}; 4096],
}

const MAX_MOVES: i64 = 3;

// A pattern is 16 pixels of one row, hashed as the polynomial of its eight
// words in this base. That lets a scan slide along a row at a fixed cost.
const BASE: u64 = 0x9e3779b97f4a7c15;
const BASE_8: u64 = BASE * BASE * BASE * BASE * BASE * BASE * BASE * BASE;

inline fn finish_key(h: u64) -> u64 { (h ^ (h >> 32)) * 0xd6e8feb86659fd93 }
inline fn filter_bit(key: u64) -> i64 { (key >> 48) as! i64 }
inline fn first_slot(key: u64) -> i64 { ((key >> 36) & 1023) as! i64 }

fn begin_search(s: Search&) {
    for i in s.filter.len { s.filter[i] = 0; }
    for i in s.samples.len { s.samples[i] = Sample {}; }
    for i in s.votes.len { s.votes[i] = Vote {}; }
}

// Offers a changed macroblock at (x, y) to look for. It takes four rows next
// to each other, so that a search of every fourth row must meet one of them.
// Returns whether the macroblock had enough detail to tell places apart.
fn add_sample(s: Search&, rows: const u64[:], x: i64, y: i64) -> bool {
    var run: i64 = 0;
    for r in 16 {
        let row = rows[r * 8..r * 8 + 8];
        var edges: i64 = 0;
        for i in 7 { if row[i] != row[i + 1] { edges += 1; } }
        run = if edges >= 3 { run + 1 } else { 0 };
        if run < 4 { continue; }
        for k in r - 3..r + 1 {
            var h: u64 = 0;
            for w in rows[k * 8..k * 8 + 8] { h = h * BASE + w; }
            let key = finish_key(h);
            let bit = filter_bit(key);
            s.filter[bit >> 6] |= (1 as u64) << (bit & 63);
            var slot = first_slot(key);
            while s.samples[slot].key != 0 && s.samples[slot].key != key { slot = (slot + 1) & 1023; }
            s.samples[slot] = Sample { key, x as! i32, (y + k) as! i32 };
        }
        return true;
    }
    return false;
}

// Looks through the old picture between the given pixel bounds. `stride` is
// in bytes.
fn scan(s: Search&, old: const u8[:], stride: i64, x0: i64, y0: i64, x1: i64, y1: i64) {
    var y = (y0 + 3) / 4 * 4;
    while y < y1 {
        let row = old[y * stride + x0 * 4..y * stride + x1 * 4];
        // One hash for windows that start at even pixels and one for odd ones.
        var even: u64 = 0;
        var odd: u64 = 0;
        for i in 7 {
            even = even * BASE + binary::u64le(row, i * 8);
            odd = odd * BASE + binary::u64le(row, i * 8 + 4);
        }
        var gone_even: u64 = 0;
        var gone_odd: u64 = 0;
        var x: i64 = 0;
        let end = x1 - x0 - 16;
        while x <= end {
            let p = row[x * 4..];
            assert(p.len >= 64);
            even = even * BASE + binary::u64le(p, 56) - gone_even * BASE_8;
            gone_even = binary::u64le(p, 0);
            look_up(s, finish_key(even), x + x0, y);
            if x < end {
                assert(p.len >= 68);
                odd = odd * BASE + binary::u64le(p, 60) - gone_odd * BASE_8;
                gone_odd = binary::u64le(p, 4);
                look_up(s, finish_key(odd), x + x0 + 1, y);
            }
            x += 2;
        }
        y += 4;
    }
}

inline fn look_up(s: Search&, key: u64, x: i64, y: i64) {
    let bit = filter_bit(key);
    if ((s.filter[bit >> 6] >> (bit & 63)) & 1) != 0 { count_match(s, key, x, y); }
}

fn count_match(s: Search&, key: u64, x: i64, y: i64) {
    var slot = first_slot(key);
    while s.samples[slot].key != 0 && s.samples[slot].key != key { slot = (slot + 1) & 1023; }
    if s.samples[slot].key == key { vote(s, x - s.samples[slot].x, y - s.samples[slot].y); }
}

fn vote(s: Search&, x: i64, y: i64) {
    if x == 0 && y == 0 { return; }
    var slot = (((x * 31337 + y) * 0x9e3779b1) >> 12) & 4095;
    for _ in 16 {
        let v .= s.votes[slot];
        if v.count == 0 {
            v.x = x as! i32;
            v.y = y as! i32;
        }
        if v.x == x && v.y == y {
            v.count += 1;
            return;
        }
        slot = (slot + 1) & 4095;
    }
}

// The displacements with the most votes, best first. Returns how many.
fn best_moves(s: const Search&, moves: Move[3]&, least: i64) -> i64 {
    var found: i64 = 0;
    var limit: i64 = 1 << 30;
    var limit_at: i64 = -1;
    while found < MAX_MOVES {
        var best: i64 = -1;
        for v, i in s.votes {
            if v.count < least || v.count > limit || (v.count == limit && i <= limit_at) { continue; }
            if best < 0 || v.count > s.votes[best].count { best = i; }
        }
        if best < 0 { break; }
        moves[found] = Move { s.votes[best].x, s.votes[best].y };
        limit = s.votes[best].count;
        limit_at = best;
        found += 1;
    }
    return found;
}
