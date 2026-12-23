//! How many requests each actor has in hand (ADR 0022): from the check of its token until it is
//! answered. A body is read only by a request that has a place, so one actor makes the server
//! hold so many bodies and no more, however slowly it sends them.

use ng_model::Id;
use std::collections::HashMap;
use std::sync::{Arc, Mutex, PoisonError};

/// By the actor's identity; an actor with nothing in hand is not here.
#[derive(Clone, Default)]
pub(crate) struct Hands(Arc<Mutex<HashMap<Id, usize>>>);

/// One request in hand, until it is dropped.
pub struct Hand {
    hands: Hands,
    actor: Id,
}

impl Hands {
    /// A place for one more request of an actor, or how many it has when that is `most`.
    pub fn take(&self, actor: Id, most: usize) -> Result<Hand, usize> {
        let mut held = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let n = held.get(&actor).copied().unwrap_or(0);
        if n >= most {
            return Err(n);
        }
        held.insert(actor, n + 1);
        Ok(Hand { hands: self.clone(), actor })
    }
}

impl Drop for Hand {
    fn drop(&mut self) {
        let mut held = self.hands.0.lock().unwrap_or_else(PoisonError::into_inner);
        match held.get(&self.actor) {
            Some(n) if *n > 1 => {
                let left = n - 1;
                held.insert(self.actor, left);
            }
            Some(_) | None => {
                held.remove(&self.actor);
            }
        }
    }
}
