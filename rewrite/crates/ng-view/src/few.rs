//! How many long answers each actor has in the making. A turn bounds what an actor reads at once,
//! and is given back while an answer waits for something to happen: this bounds those.

use ng_model::Id;
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

#[derive(Clone, Default)]
pub(crate) struct Few(Arc<Mutex<BTreeMap<Id, usize>>>);

/// One of them, until it is dropped.
pub(crate) struct One {
    of: Few,
    actor: Id,
}

impl Few {
    fn all(&self) -> MutexGuard<'_, BTreeMap<Id, usize>> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// One more for an actor. None: it has as many as it may.
    pub fn one(&self, actor: Id, most: usize) -> Option<One> {
        let mut all = self.all();
        let has = all.entry(actor).or_default();
        if *has >= most {
            return None;
        }
        *has += 1;
        Some(One { of: self.clone(), actor })
    }
}

impl Drop for One {
    fn drop(&mut self) {
        let mut all = self.of.all();
        if let Some(has) = all.get_mut(&self.actor) {
            *has -= 1;
            if *has == 0 {
                all.remove(&self.actor);
            }
        }
    }
}
