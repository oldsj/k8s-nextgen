//! The store behind a box: `Store` returns futures of its own types and is not object safe,
//! so the one generic constructor wraps it here and nothing else names its type. Private: no
//! public item returns a reader.

use ng_model::{Budget, Caller, Id, Index};
use ng_storeapi::{Reader, Store, StoreError};
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

pub(crate) type Fut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

pub(crate) trait Opener: Send + Sync + 'static {
    fn latest(&self, whose: Id) -> Fut<'_, Result<Box<dyn Reader>, StoreError>>;
    fn at(&self, at: Index, whose: Id) -> Fut<'_, Result<Box<dyn Reader>, StoreError>>;
}

/// A read a request makes draws on the tenants' share of the store's connections, never on the
/// one that admission, the controllers and the nodes' sessions use. `whose` is the actor that
/// asks: its tenant's identity is not known before a read has found it.
fn budget(whose: Id) -> Budget {
    Budget { caller: Caller::Tenant(whose), millis: 5000 }
}

struct Boxed<S: Store>(Arc<S>);

impl<S: Store> Opener for Boxed<S> {
    fn latest(&self, whose: Id) -> Fut<'_, Result<Box<dyn Reader>, StoreError>> {
        Box::pin(async move { self.0.read_latest(budget(whose)).await.map(|r| Box::new(r) as Box<dyn Reader>) })
    }

    fn at(&self, at: Index, whose: Id) -> Fut<'_, Result<Box<dyn Reader>, StoreError>> {
        Box::pin(async move { self.0.read_at(at, budget(whose)).await.map(|r| Box::new(r) as Box<dyn Reader>) })
    }
}

pub(crate) fn boxed<S: Store>(s: Arc<S>) -> Arc<dyn Opener> {
    Arc::new(Boxed(s))
}
