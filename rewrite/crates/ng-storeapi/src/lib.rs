//! The `Store` and `Reader` traits and their errors.
//!
//! Typed in by slice 0 from FOUNDATION.md, "The contract between the store and the core". Track C
//! builds against `ng-memstore` first; track S implements `Store` in `ng-member`.
#![forbid(unsafe_code)]

use ng_model::{
    Budget, Changes, Committed, EntryRow, Hash, Id, Index, Page, Paged, Point, Proposal, RefRow,
    RequestRow, Row,
};

/// Why a commit or the opening of a reader failed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StoreError {
    NotLeader { leader: Option<u64> },
    Unknown,
    TooLarge,
    NotYet,
    Busy,
    Stopped,
    /// The engine under the store failed in a way no other variant names: what it said.
    Engine(String),
}

/// Why a call on a reader failed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ReadError {
    Expired,
    Reset,
    Engine(String),
}

/// The store, as the core sees it.
pub trait Store: Send + Sync + 'static {
    type Reader: Reader;
    /// Logs, replicates and applies one proposal. Returns after the apply. `TooLarge` and
    /// `NotLeader`: it was not logged. After any other error it may still commit.
    fn commit(&self, p: Proposal) -> impl Future<Output = Result<Committed, StoreError>> + Send;
    /// The store now: waits on the leadership check, then on the apply of everything committed before it.
    fn read_latest(
        &self,
        b: Budget,
    ) -> impl Future<Output = Result<Self::Reader, StoreError>> + Send;
    /// The store as of an index this member has applied. No leadership check: the answer names its read point.
    fn read_at(
        &self,
        at: Index,
        b: Budget,
    ) -> impl Future<Output = Result<Self::Reader, StoreError>> + Send;
    /// The commit time and running time the next entry would get. Admission takes identities' time bits here.
    fn now(&self) -> (i64, i64);
    /// The term this member leads in, in which no other member ever leads and this one in no
    /// other process. `NotLeader` when it does not lead. Asked after `read_latest`.
    fn term(&self) -> Result<u64, StoreError>;
}

/// The store at one read point. Calls block; hold one at a time and drop it before the next.
pub trait Reader: Send + 'static {
    fn point(&self) -> Point;
    /// Live, retiring or retired.
    fn get(&self, id: Id) -> Result<Option<Row>, ReadError>;
    /// Live only.
    fn find(&self, tenant: Id, kind: Id, name: &str) -> Result<Option<Row>, ReadError>;
    /// Live and retiring.
    fn list(&self, tenant: Id, kind: Id, page: Page) -> Result<Paged<Row>, ReadError>;
    /// Newest first.
    fn history(&self, id: Id, page: Page) -> Result<Paged<Row>, ReadError>;
    /// Decisions that belong to it.
    fn about(&self, target: Id, page: Page) -> Result<Paged<Row>, ReadError>;
    fn refs_from(&self, from: Id) -> Result<Vec<RefRow>, ReadError>;
    /// By obligation, holder, field and position.
    fn refs_to(&self, target: Id, page: Page) -> Result<Paged<RefRow>, ReadError>;
    /// Those that wait for a name that no object has taken, in the same order.
    fn waiting(&self, tenant: Id, kind: Id, name: &str, page: Page) -> Result<Paged<RefRow>, ReadError>;
    fn request(&self, actor: Id, id: Id) -> Result<Option<RequestRow>, ReadError>;
    fn entry(&self, at: Index) -> Result<Option<EntryRow>, ReadError>;
    /// Entries Applied for a tenant.
    fn count(&self, tenant: Id, changesets_only: bool) -> Result<u64, ReadError>;
    /// The last entry at or before a commit time.
    fn index_at(&self, time: i64) -> Result<Option<Index>, ReadError>;
    /// `Reset` when not held. A part ends with a whole entry, and holds at most `limit` changes or
    /// the store's own limit, but for one entry that is larger, which is given whole.
    fn changed(&self, after: Index, limit: u32) -> Result<Changes, ReadError>;
    /// Objects, references and requests, in identity order.
    fn digest(&self) -> Result<Hash, ReadError>;
}
