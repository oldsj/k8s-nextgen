//! The decision budget's answers on the trace of the first build's `TestBudgetUneven`
//! (internal/controllers/hold_test.go), one line per step: now, until, held, in milliseconds.
//! twin/run.sh runs the Go function on the same trace and compares.

use decide::{Ms, budget_end};

/// The Go test's `decideAt`: the newest decision's time and the bth newest's.
fn decide_at(times: &[Ms], b: i64, refill: Ms, now: Ms) -> (Ms, bool) {
    if (times.len() as i64) < b {
        return (Ms(0), false);
    }
    budget_end(b, refill, 2, times[times.len() - 1], times[times.len() - b as usize], now)
}

fn main() {
    let (b, refill) = (5, Ms(100));
    let mut times: Vec<Ms> = Vec::new();
    let (mut now, mut seed) = (Ms(0), 7u32);
    for _ in 0..5000 {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        // Go's `seed>>20%180` is (seed>>20)%180: shifts and % bind alike there. Not in Rust.
        now = Ms(now.0 + ((seed >> 20) % 180) as i64);
        let (until, mut held) = decide_at(&times, b, refill, now);
        println!("{} {} {}", now.0, until.0, held);
        if held && (seed >> 8) % 3 == 0 {
            now = until;
            held = false;
        }
        if !held {
            times.push(now);
        }
    }
    println!("decisions {}", times.len());
}
