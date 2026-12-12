//! The store behind a box: `Store` returns futures of its own types and is not object safe,
//! so the one generic constructor wraps it here and nothing else names its type. Private: no
//! public item returns a reader.

use ng_model::{Budget, Caller, Index};
use ng_storeapi::{Reader, Store, StoreError};
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

pub(crate) type Fut<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

pub(crate) trait Opener: Send + Sync + 'static {
    fn latest(&self) -> Fut<'_, Result<Box<dyn Reader>, StoreError>>;
    fn at(&self, at: Index) -> Fut<'_, Result<Box<dyn Reader>, StoreError>>;
}

pub(crate) const BUDGET: Budget = Budget { caller: Caller::System, millis: 5000 };

struct Boxed<S: Store>(Arc<S>);

impl<S: Store> Opener for Boxed<S> {
    fn latest(&self) -> Fut<'_, Result<Box<dyn Reader>, StoreError>> {
        Box::pin(async move { self.0.read_latest(BUDGET).await.map(|r| Box::new(r) as Box<dyn Reader>) })
    }

    fn at(&self, at: Index) -> Fut<'_, Result<Box<dyn Reader>, StoreError>> {
        Box::pin(async move { self.0.read_at(at, BUDGET).await.map(|r| Box::new(r) as Box<dyn Reader>) })
    }
}

pub(crate) fn boxed<S: Store>(s: Arc<S>) -> Arc<dyn Opener> {
    Arc::new(Boxed(s))
}
