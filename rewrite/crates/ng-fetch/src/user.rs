//! The user an image names, as numbers, by the image's own `/etc/passwd` and `/etc/group`. The
//! rules are `runc`'s: a name that is a number is always the number; a user with no group of its
//! own gets the one in its line, or 0.

use crate::fault::{fault, form, shown};
use ng_nodeproto::bounded::UpTo;
use ng_nodeproto::v1::{Fault, ImageForm, Reason, User};

pub fn find(spec: &str, passwd: &[u8], group: &[u8]) -> Result<User, Fault> {
    let (user, wanted) = spec.split_once(':').unwrap_or((spec, ""));
    let user = if user.is_empty() { "0" } else { user };
    // name:password:uid:gid:... A line that is not that is passed over.
    let line = passwd.split(|b| *b == b'\n').find_map(|line| {
        let mut fields = line.split(|b| *b == b':');
        let (name, uid, gid) = (
            fields.next()?,
            number(fields.nth(1)?)?,
            number(fields.next()?)?,
        );
        let this = if user.parse::<u32>().is_ok() {
            user.parse() == Ok(uid)
        } else {
            name == user.as_bytes()
        };
        this.then_some((uid, gid))
    });
    let unknown = |what: &str, name: &str| {
        fault(
            Reason::UserUnknown,
            &format!("the image has no {what} {}", shown(name.as_bytes())),
        )
    };
    let (uid, own) = match line {
        Some(found) => found,
        None => (user.parse().map_err(|_| unknown("user", user))?, 0),
    };
    let gid = if wanted.is_empty() {
        own
    } else if let Ok(gid) = wanted.parse() {
        gid
    } else {
        // name:password:gid:members
        let found = group.split(|b| *b == b'\n').find_map(|line| {
            let mut fields = line.split(|b| *b == b':');
            (fields.next()? == wanted.as_bytes()).then(|| number(fields.nth(1)?))?
        });
        found.ok_or_else(|| unknown("group", wanted))?
    };
    let within = |n: u32| {
        UpTo::new(n).ok_or_else(|| form(ImageForm::Config, &format!("its user is number {n}")))
    };
    Ok(User {
        uid: within(uid)?,
        gid: within(gid)?,
    })
}

fn number(field: &[u8]) -> Option<u32> {
    std::str::from_utf8(field).ok()?.parse().ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    const PASSWD: &[u8] =
        b"root:x:0:0:root:/root:/bin/sh\nbroken\nbad:x:one:2::\npostgres:x:70:71::/:/bin/sh\n\
        1000:x:5:6::/:\nbig:x:70000:1::/:";
    const GROUP: &[u8] = b"root:x:0:\n\nwheel:x:10:root\npostgres:x:72:";

    fn ids(spec: &str) -> Option<(u32, u32)> {
        find(spec, PASSWD, GROUP)
            .ok()
            .map(|u| (u.uid.get(), u.gid.get()))
    }

    #[test]
    fn users_by_name_and_by_number() {
        for (spec, want) in [
            ("", Some((0, 0))),
            ("postgres", Some((70, 71))),
            ("70", Some((70, 71))),
            // A number is a number, though a user has it for a name.
            ("1000", Some((1000, 0))),
            ("1000:1000", Some((1000, 1000))),
            ("postgres:wheel", Some((70, 10))),
            (":wheel", Some((0, 10))),
            ("70:postgres", Some((70, 72))),
            ("nobody", None),
            ("postgres:nobody", None),
            ("bad", None),
            ("-1", None),
            ("4294967296", None),
        ] {
            assert_eq!(ids(spec), want, "{spec:?}");
        }
        assert!(matches!(
            find("nobody", PASSWD, GROUP),
            Err(Fault {
                reason: Reason::UserUnknown,
                ..
            })
        ));
    }
}
