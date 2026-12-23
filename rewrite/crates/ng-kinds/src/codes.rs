//! The diagnosis codes the type system gives. They keep the first build's numbering, which
//! the conformance cases check.

// Numbers given up for good. R0115, of a workload whose files a node's set could not carry: a set
// has no size limit since ADR 0033.
pub const REQUIRED: &str = "P0101"; // a required field is missing
pub const TYPE: &str = "P0102"; // a value has the wrong type
pub const UNKNOWN: &str = "P0103"; // the kind has no such field
pub const RANGE: &str = "P0104"; // a value is out of its range or too long
pub const ENUM: &str = "P0105"; // a value is not one of the enum's values
pub const NAME: &str = "P0106"; // a reference, map key or name is not valid
pub const TWICE: &str = "P0201"; // named twice
pub const RELEASE_READ: &str = "P0501"; // a field this release's own code reads
pub const DECISION: &str = "P0502"; // a decision kind, written only by the release
pub const KIND_KIND: &str = "P0503"; // the kind that describes kinds
pub const KIND_DELETE: &str = "P0504"; // deleting a kind is not built
pub const NOT_BUILT: &str = "P0505"; // a construct or step this release does not build
pub const FIELD_TYPE: &str = "P0508"; // a field's type changed with no migration step
pub const FIELD_REMOVED: &str = "P0509"; // a field removed
pub const FIELD_REQUIRED: &str = "P0510"; // a new field that is required, so has no default
pub const NARROWED: &str = "P0511"; // a release narrows a constraint, or makes a field required
pub const KIND_SHAPE: &str = "P0512"; // a release changes a kind's class or converges, or its copied facts but to add a new field
pub const KIND_REMOVED: &str = "P0513"; // a release drops a kind it made
pub const DIAGNOSIS_GONE: &str = "P0514"; // a release drops a diagnosis or changes its facts
pub const KIND_TAKEN: &str = "P0515"; // a release's new kind has the name of one a tenant declared
pub const NOT_COMPATIBLE: &str = "P0516"; // any other change a release may not bring
pub const KIND_AND_OBJECT: &str = "P0518"; // a changeset that changes a kind writes an object of it
pub const STEP: &str = "P0518"; // a migration step that cannot apply
pub const DECL_CYCLE: &str = "P0801"; // the controllers' reads and writes form a cycle
pub const DECL_UNKNOWN: &str = "P0802"; // a declaration names what does not exist
pub const SEED_FIELD: &str = "P0519"; // a person's change to a seed kind's field, other than adding one
