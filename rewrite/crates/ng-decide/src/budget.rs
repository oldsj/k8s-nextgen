//! How often a controller may decide about one object (ADR 0030), so that a loop is bounded
//! whatever makes it.

/// Until when a decision is held, on the running clock; None: it may be made now. `past` is when
/// the controller's decisions about the object were stored, the oldest first. One is made when
/// fewer than `budget` of them lie in the last `budget` x `refill_ms`, or none in the last
/// `refill_ms`.
pub fn held_until(past: &[i64], budget: u32, refill_ms: i64, running: i64) -> Option<i64> {
    let budget = usize::try_from(budget).unwrap_or(usize::MAX).max(1);
    let newest = past.last()?;
    let nth = past.get(past.len().checked_sub(budget)?)?;
    let whole = refill_ms.saturating_mul(i64::try_from(budget).unwrap_or(i64::MAX));
    let until = newest.saturating_add(refill_ms).min(nth.saturating_add(whole));
    (until > running).then_some(until)
}

/// How far back a decision counts.
pub fn counts_for(budget: u32, refill_ms: i64) -> i64 {
    refill_ms.saturating_mul(i64::from(budget.max(1)))
}
