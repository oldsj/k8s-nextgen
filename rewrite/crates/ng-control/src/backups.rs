//! controller:backups: one run for all volumes of a set, ordered when the first of them is due (ADR
//! 0006). Nothing is here yet, and it is not among [`crate::controllers`].
//!
//! Its declaration reads every volume, workload and record by the path `all`, and it is asked about
//! each volume. So a start, and each audit, reads the square of the volumes: with 1,200 of them an audit
//! took about 3 s, though it answered nothing. What is read has to go down before it is asked.
