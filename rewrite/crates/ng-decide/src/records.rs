//! The DNS records of a domain's hosts (ADR 0025). A host's row is written before its record and
//! ends after it, so whatever ends in between, the row says where a record of the cluster's may be.
//! A host whose name was somebody else's from the start has no row, and is looked at again and again.

use alloc::collections::{BTreeMap, BTreeSet};
use alloc::vec::Vec;

/// A domain's hosts.
#[derive(Clone, Debug, Default)]
pub struct Hosts<'a> {
    /// The address that each host is to lead to, and what for.
    pub wanted: BTreeMap<&'a str, (&'a str, &'a str)>,
    /// The hosts with a row, and what it has of these.
    pub rows: BTreeMap<&'a str, (&'a str, &'a str)>,
    /// The hosts where the last look found nothing that somebody else wrote.
    pub free: BTreeSet<&'a str>,
    /// The hosts that no record of the cluster's is at any more.
    pub gone: BTreeSet<&'a str>,
    /// The hosts whose record is another domain's now, in the same zone.
    pub passed: BTreeSet<&'a str>,
}

/// The rows to write, or if there are none, what to do at which names.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Next<'a> {
    pub insert: Vec<&'a str>,
    pub update: Vec<&'a str>,
    pub end: Vec<&'a str>,
    /// To be looked at, and nothing written there: they have no row.
    pub look: Vec<&'a str>,
    /// To hold their address, unless somebody else wrote there.
    pub keep: Vec<&'a str>,
    /// To hold nothing of the cluster's.
    pub clear: Vec<&'a str>,
}

impl Next<'_> {
    pub fn writes(&self) -> bool {
        !(self.insert.is_empty() && self.update.is_empty() && self.end.is_empty())
    }
}

pub fn next<'a>(h: &Hosts<'a>) -> Next<'a> {
    let mut n = Next::default();
    for (host, to) in &h.wanted {
        let list = match h.rows.get(host) {
            Some(had) if had != to => &mut n.update,
            Some(_) => &mut n.keep,
            None if h.free.contains(host) => &mut n.insert,
            None => &mut n.look,
        };
        list.push(host);
    }
    for host in h.rows.keys().filter(|host| !h.wanted.contains_key(*host)) {
        let list = if h.gone.contains(host) || h.passed.contains(host) { &mut n.end } else { &mut n.clear };
        list.push(host);
    }
    n
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::vec;

    #[test]
    fn a_row_comes_before_its_record_and_goes_after_it() {
        let mut h = Hosts::default();
        h.wanted.insert("a", ("1", "route r"));
        assert_eq!(next(&h), Next { look: vec!["a"], ..Next::default() }, "nothing is written where there is no row");
        h.free.insert("a");
        assert_eq!(next(&h), Next { insert: vec!["a"], ..Next::default() });
        h.rows.insert("a", ("1", "route r"));
        assert_eq!(next(&h), Next { keep: vec!["a"], ..Next::default() });
        h.wanted.insert("a", ("2", "route r"));
        assert_eq!(next(&h), Next { update: vec!["a"], ..Next::default() });
        h.wanted.clear();
        assert_eq!(next(&h), Next { clear: vec!["a"], ..Next::default() }, "a row stays for as long as its record may be there");
        h.gone.insert("a");
        assert_eq!(next(&h), Next { end: vec!["a"], ..Next::default() });
    }
}
