//! The mistakes of checks/compile, one per feature: each is a way a controller's function could
//! try to write, reach the store or read the clock, and each must fail to compile. Each takes
//! the view, the observations and the due times the way `outcomes::decide` does.

use crate::outcomes::{Observed, Said, Times, View};

/// decide-write: change what was read. The view came by shared reference.
#[cfg(feature = "mistake-write-view")]
pub fn write_view(view: &View, observed: &Observed, times: &Times) -> Said {
    view.object.state = crate::outcomes::State::Retired;
    crate::outcomes::decide(view, observed, times)
}

/// decide-store: reach the store. It is in a crate this one does not depend on.
#[cfg(feature = "mistake-store")]
pub fn reach_store(view: &View, observed: &Observed, times: &Times) -> Said {
    let _store: Option<&dyn ng_storeapi::Reader> = None;
    crate::outcomes::decide(view, observed, times)
}

/// decide-clock: read the clock. There is no standard library here to read it from.
#[cfg(feature = "mistake-clock")]
pub fn read_clock(view: &View, observed: &Observed, times: &Times) -> Said {
    let _now = std::time::Instant::now();
    crate::outcomes::decide(view, observed, times)
}
