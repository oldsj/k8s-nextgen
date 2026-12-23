//! One diagnosis is open at a time, and is written when it opens and when it ends.

use ng_decide::diagnoses::*;

fn view(seen: Option<Seen>, ended: Option<Ended>, open: Option<&str>) -> View {
    View {
        name: "page".into(),
        live: true,
        image: "page:1".into(),
        runs_rev: Some("1.2".into()),
        open: open.map(|code| Open { code: code.into(), rev: "1.2".into() }),
        ended,
        seen,
    }
}

fn crash(was_ready: bool) -> Option<Ended> {
    Some(Ended { code: Some(3), ran_ms: 40, was_ready })
}

fn no_image() -> Option<Seen> {
    Some(Seen::NoImage { error: "none".into() })
}

fn opens(v: &View) -> &'static str {
    match decide(v) {
        Answer::Open { code, .. } => code,
        other @ (Answer::Nothing(_) | Answer::End { .. } | Answer::Forget(_)) => panic!("{other:?}"),
    }
}

fn ends(v: &View) -> &'static str {
    match decide(v) {
        Answer::End { reason, .. } => reason,
        other @ (Answer::Nothing(_) | Answer::Open { .. } | Answer::Forget(_)) => panic!("{other:?}"),
    }
}

fn quiet(v: &View) {
    assert!(matches!(decide(v), Answer::Nothing(_)), "{:?}", decide(v));
}

#[test]
fn each_cause_opens_its_code_once() {
    assert_eq!(opens(&view(no_image(), None, None)), "R0101");
    assert_eq!(opens(&view(Some(Seen::NotReady), crash(false), None)), "R0102");
    quiet(&view(no_image(), None, Some("R0101")));
    quiet(&view(None, crash(false), Some("R0102")));
    quiet(&view(Some(Seen::NotReady), crash(true), None));
    quiet(&view(Some(Seen::Ready), None, None));
    quiet(&view(None, None, None));
}

#[test]
fn it_ends_when_ready_or_when_something_else_is_wrong() {
    assert_eq!(ends(&view(Some(Seen::Ready), None, Some("R0102"))), "ready");
    assert_eq!(ends(&view(no_image(), None, Some("R0102"))), "replaced");
    // Between two tries it is not known to be well.
    quiet(&view(Some(Seen::NotReady), None, Some("R0102")));
    quiet(&view(None, None, Some("R0102")));
    let mut v = view(Some(Seen::NotReady), None, Some("R0102"));
    v.runs_rev = Some("1.3".into());
    assert_eq!(ends(&v), "replaced");
    v.live = false;
    assert!(matches!(decide(&v), Answer::Forget(_)));
}
