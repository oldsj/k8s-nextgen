//! The codec against a peer that sends what it likes, and the bytes a node signs.

mod samples;

use ng_model::Hash;
use ng_nodeproto::bounded::{AtMost, Url};
use ng_nodeproto::frame::{Decoder, FrameError, MAX_FRAME, MAX_UNPROVEN, decode, encode};
use ng_nodeproto::v1::{self, Delivers, Exit, Hello, Item, ToControl, ToNode, Who, record_may_go};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

fn feed(d: &mut Decoder, bytes: &[u8]) -> Result<Option<Vec<u8>>, FrameError> {
    let mut rest = bytes;
    while !rest.is_empty() {
        let n = d.space().len().min(rest.len());
        d.space()[..n].copy_from_slice(&rest[..n]);
        rest = &rest[n..];
        if let Some(p) = d.filled(n)? {
            assert!(rest.is_empty(), "bytes after the frame were taken");
            return Ok(Some(p));
        }
    }
    Ok(None)
}

#[test]
fn a_length_is_refused_before_room_is_made() {
    let head = |bytes: usize| u32::try_from(bytes).expect("a u32").to_be_bytes();
    for (most, head, want) in [
        (MAX_FRAME, head(MAX_FRAME + 1), FrameError::TooLong { bytes: MAX_FRAME + 1, most: MAX_FRAME }),
        (MAX_FRAME, *b"GET ", FrameError::TooLong { bytes: 0x4745_5420, most: MAX_FRAME }),
        (MAX_FRAME, [0; 4], FrameError::Form { at: 0 }),
        (MAX_UNPROVEN, head(MAX_UNPROVEN + 1), FrameError::TooLong { bytes: MAX_UNPROVEN + 1, most: MAX_UNPROVEN }),
    ] {
        let mut d = Decoder::new(most);
        assert_eq!(feed(&mut d, &head), Err(want));
        // The connection is over, whatever comes next.
        let good = encode(&ToControl::Pong(1)).expect("a frame");
        assert_eq!(feed(&mut d, &good), Err(want));
    }
    // The most a frame may be: the peer gets room as its bytes come, not for its word.
    let mut d = Decoder::new(MAX_FRAME);
    assert_eq!(feed(&mut d, &head(MAX_FRAME)), Ok(None));
    assert!(d.space().len() <= 16 << 10);
    assert!(!d.between_frames());
}

#[test]
fn a_message_too_long_to_send_is_an_error_here() {
    let v1::Item::SecretVersion(mut s) = samples::items().swap_remove(3) else { panic!("the fourth is a secret") };
    s.fields = vec![s.fields[0].clone(); 30_000];
    assert!(matches!(encode(&ToNode::Put(Item::SecretVersion(s))), Err(FrameError::TooLong { most: MAX_FRAME, .. })));
    // The most ends one message may hold, each with all the output it may have, do fit.
    let end = samples::end(Exit::Signal(9), &[b'x'; 4096], u32::MAX);
    assert!(encode(&ToControl::Ends(AtMost::new(vec![end.clone(); 100]).expect("100"))).is_ok());
    assert!(AtMost::<_, 100>::new(vec![end; 101]).is_none());
}

/// One volume more than a run may have, and a repository's name that leads elsewhere at the target.
#[test]
fn an_order_of_backups_is_refused_whole() {
    let line = String::from_utf8(encode(&ToNode::Put(Item::Backup(samples::backup()))).expect("a frame")[4..].to_vec()).expect("JSON");
    let one = &line[line.find(r#"{"volume""#).expect("a member")..line.find(r#",{"volume""#).expect("another")];
    assert!(decode::<ToNode>(line.as_bytes()).is_ok());
    let more = line.replacen(one, &format!("{one},{one}"), 1);
    assert!(decode::<ToNode>(more.as_bytes()).is_err());
    assert!(decode::<ToNode>(line.replacen("0202-0b0b", "0202/../0b", 1).as_bytes()).is_err());
    assert!(!format!("{:?}", samples::backup()).contains("0d0d"), "a key is printed");
}

/// Whoever sends a hello has proved nothing, so it stays small whatever the node runs, and what
/// the node runs has no place in it.
#[test]
fn a_hello_is_small() {
    let mut hello = samples::hello(true);
    let sent = encode(&hello).expect("a frame");
    assert!(sent.len() < 4096, "{}", sent.len());
    let found = String::from_utf8(sent[4..].to_vec()).expect("JSON").replacen(r#"},"proof""#, r#","found":[]},"proof""#, 1);
    assert!(found.contains("found") && decode::<Hello>(found.as_bytes()).is_err());
    hello.body.facts.kernel = "x".repeat(MAX_UNPROVEN);
    assert!(matches!(encode(&hello), Err(FrameError::TooLong { most: MAX_UNPROVEN, .. })));
}

#[test]
fn a_message_has_one_form() {
    let good = r#"{"SetBegin":{"version":7,"from":null}}"#;
    assert!(decode::<ToNode>(good.as_bytes()).is_ok());
    for (bad, why) in [
        (r#"{"SetBegin":{"version":7,"from":null,"path":"/x"}}"#, "an unknown field"),
        (r#"{"SetBegin":{"version":7}}"#, "a missing field, though null would be read for it"),
        (r#"{"SetBegin":{"version":7,"version":7,"from":null}}"#, "a field twice"),
        (r#"{"SetBegin":{"from":null,"version":7}}"#, "another order"),
        (r#"{"SetBegin":{"version": 7,"from":null}}"#, "white space"),
        (r#"{"SetBegin":{"version":7,"from":null}} "#, "something after"),
        (r#"{"SetBegin":{"version":7.0,"from":null}}"#, "another spelling of a number"),
        (r#"{"SetBegin":{"version":-7,"from":null}}"#, "a negative count"),
        (r#"{"SetBegin":{"version":7,"from":null},"Ping":1}"#, "two messages"),
        (r#"{"Hello":{}}"#, "another direction's message"),
        (r#"{"\u0053etBegin":{"version":7,"from":null}}"#, "an escape that is not needed"),
    ] {
        assert!(decode::<ToNode>(bad.as_bytes()).is_err(), "{why} was read");
    }
}

/// A secret the control plane sends malformed must not reach the node's log by the error.
#[test]
fn an_error_does_not_repeat_what_was_there() {
    let line = String::from_utf8(encode(&ToNode::Put(samples::items().swap_remove(3))).expect("a frame")[4..].to_vec());
    let hex = "68756e74657232";
    let line = line.expect("JSON");
    assert!(line.contains(hex));
    let err = decode::<ToNode>(line.replace(hex, "hunter2").as_bytes()).expect_err("not hex");
    assert!(!format!("{err} {err:?}").contains("hunter"), "{err:?}");
    let ok = decode::<ToNode>(line.as_bytes()).expect("read");
    assert!(!format!("{ok:?}").contains(hex) && format!("{ok:?}").contains("[7 secret bytes]"), "{ok:?}");
}

/// The context, the exporter, and the very bytes of the hello's body as it was sent.
#[test]
fn the_transcript_is_the_bytes_sent() {
    let hello = samples::hello(false);
    let sent = encode(&hello).expect("a frame");
    let read: Hello = decode(&sent[4..]).expect("read");
    let t = v1::transcript(&[7; 32], &read.body).expect("a transcript");
    assert_eq!(&t[..14], b"nextgen node 1");
    assert_eq!(&t[14..46], &[7; 32]);
    let sent = String::from_utf8_lossy(&sent[4..]).into_owned();
    assert!(sent.starts_with(&format!("{{\"body\":{},\"proof\":", String::from_utf8_lossy(&t[46..]))));
    assert_eq!(ng_nodeproto::hello_protocol(sent.as_bytes()), Ok(1));
    // A hello of a later version, whose other fields this release does not know.
    let later = br#"{"body":{"protocol":2,"mesh":"x"},"proof":"","more":1}"#;
    assert_eq!(ng_nodeproto::hello_protocol(later), Ok(2));
    assert!(decode::<Hello>(later).is_err());
}

fn transcript<'a>(items: impl IntoIterator<Item = &'a Item>) -> Vec<u8> {
    let sha256 = |i: &Item| Hash(Sha256::digest(i.json().expect("JSON")).into());
    let named: BTreeMap<_, _> = items.into_iter().map(|i| (i.id(), sha256(i))).collect();
    v1::set_transcript(&named).expect("bytes")
}

/// Two ends agree on a set when every item is the same in all it says, in whatever order it came.
#[test]
fn the_digest_is_over_what_the_items_say() {
    let mut items = samples::items();
    let before = transcript(&items);
    assert!(before == transcript(items.iter().rev()), "the order it came in changes the digest");
    assert!(before.starts_with(br#"[[{"Instance":"0b0b"#));
    // What is hashed is what was sent.
    let sent = encode(&ToNode::Put(items[0].clone())).expect("a frame");
    assert_eq!(sent[4..], [br#"{"Put":"#, items[0].json().expect("JSON").as_slice(), b"}"].concat());
    // The same names, and one route now leads nowhere.
    let route = items.iter_mut().find_map(|i| if let Item::Route(r) = i { Some(r) } else { None }).expect("a route");
    route.backends.clear();
    assert_ne!(before, transcript(&items));
}

/// A job that ran and ended, whose agent then starts again: at no point may the node hold a set
/// that asks for the job and no record that it ran.
#[test]
fn a_record_goes_when_its_end_is_stored_and_nothing_asks_for_it() {
    let Item::Instance(job) = samples::items().swap_remove(1) else { panic!("the second is a job") };
    let mut set = BTreeMap::from([(Item::Instance(job.clone()).id(), Item::Instance(job.clone()))]);
    let goes = |stored, set: &BTreeMap<_, _>| record_may_go(job.id, job.generation, stored, Some(set));
    assert!(!goes(false, &set) && !goes(true, &set), "it is asked for");
    // An agent that just started has no set, which does not say that nothing is asked.
    assert!(!record_may_go(job.id, job.generation, true, None));
    let next = v1::Instance { generation: job.generation + 1, ..job.clone() };
    set.insert(Item::Instance(next.clone()).id(), Item::Instance(next));
    assert!(!goes(false, &set) && goes(true, &set), "another generation is asked for");
    assert!(!goes(false, &BTreeMap::new()) && goes(true, &BTreeMap::new()), "nothing is");
}

/// A route narrowed to a list lets in those on the list, so an empty list lets in no one.
#[test]
fn an_empty_list_lets_no_one_in() {
    let all = samples::items();
    let mut signed_in = all.iter().filter_map(|i| if let Item::LiveSignIn(l) = i { Some(l) } else { None });
    let (own, theirs) = (signed_in.next().expect("one by a code"), signed_in.next().expect("one by a provider"));
    let person = own.person.expect("a person of the store");
    for (who, let_in) in [
        (Who::Public, [true, true, true]),
        (Who::SignedIn, [true, true, false]),
        (Who::Groups(vec!["family".into()]), [false, true, false]),
        (Who::Groups(vec!["friends".into()]), [false, false, false]),
        (Who::Groups(Vec::new()), [false, false, false]),
        (Who::Members(vec![person]), [true, false, false]),
        (Who::Members(Vec::new()), [false, false, false]),
    ] {
        assert_eq!([Some(own), Some(theirs), None].map(|l| who.lets_in(l)), let_in, "{who:?}");
    }
}

/// By generation, term and count in turn, whatever their digits; and one text for each.
#[test]
fn a_session_number_has_an_order_and_one_text() {
    let read = |s: &str| s.parse::<v1::SessionNo>();
    let rising = ["1.7.12", "1.7.100", "1.8.1", "1.10.1", "2.1.1"].map(|s| read(s).expect("a number"));
    assert!(rising.is_sorted_by(|a, b| a < b), "{rising:?}");
    assert_eq!(rising[0].to_string(), "1.7.12");
    for bad in ["", "1.42", "1.7.12.1", "1.07.12", "1.+7.12", "1.7.-1", "1.7. 12"] {
        assert!(read(bad).is_err(), "{bad:?}");
    }
}

/// SplitMix64: numbers that are the same in every run.
struct Numbers(u64);

impl Numbers {
    fn below(&mut self, n: usize) -> usize {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        usize::try_from((z ^ (z >> 31)) % (n as u64)).expect("below a usize")
    }
}

/// Recorded frames, damaged at random and arriving in random parts: nothing panics, room stays
/// near what arrived, and whatever is read is written again as the same bytes.
#[test]
fn damaged_frames() {
    let mut r = Numbers(1);
    let all: Vec<(&str, Vec<u8>)> = samples::all()
        .iter()
        .filter(|(kind, _)| *kind != "Join")
        .flat_map(|(k, text)| text.lines().map(|l| (*k, l.as_bytes().to_vec())).collect::<Vec<_>>())
        .collect();
    let (mut read, mut refused, mut unfinished) = (0, 0, 0);
    for _ in 0..60_000 {
        let (kind, line) = &all[r.below(all.len())];
        let mut payload = line.clone();
        for _ in 0..r.below(4) {
            let at = r.below(payload.len().max(1)).min(payload.len());
            match r.below(6) {
                0 if at < payload.len() => payload[at] = u8::try_from(r.below(256)).expect("a byte"),
                1 if at < payload.len() => payload[at] = b"{}[]\",:0123456789abcdefnul\\"[r.below(27)],
                2 => payload.insert(at, b"{}[]\",:0123456789abcdefnul\\"[r.below(27)]),
                3 if at < payload.len() => drop(payload.remove(at)),
                4 => payload.truncate(at),
                _ => {
                    let part = payload[at..payload.len().min(at + r.below(40))].to_vec();
                    payload.splice(at..at, part);
                }
            }
        }
        // Mostly the true length; otherwise one near it, or any at all.
        let said = match r.below(8) {
            0 => payload.len() + r.below(3),
            1 => r.below(1 << 32),
            _ => payload.len(),
        };
        let mut bytes = u32::try_from(said).expect("a u32").to_be_bytes().to_vec();
        bytes.extend_from_slice(&payload);
        let (mut d, mut rest, mut arrived) = (Decoder::new(MAX_FRAME), bytes.as_slice(), 0);
        let end = loop {
            let room = d.space().len();
            assert!(room > 0 && room <= 16 << 10);
            if rest.is_empty() {
                break None;
            }
            let n = room.min(rest.len()).min(1 + r.below(300));
            d.space()[..n].copy_from_slice(&rest[..n]);
            rest = &rest[n..];
            arrived += n;
            match d.filled(n) {
                Ok(None) => {}
                Ok(Some(p)) => {
                    assert_eq!(p.len() + 4, arrived);
                    break Some(samples::again(kind, &p).map(|again| assert_eq!(&again[4..], p)));
                }
                Err(e) => break Some(Err(e)),
            }
        };
        match end {
            Some(Ok(())) => read += 1,
            Some(Err(_)) => refused += 1,
            None => unfinished += 1,
        }
    }
    assert!(read > 1000 && refused > 1000 && unfinished > 100, "{read} read, {refused} refused, {unfinished} unfinished");
}

/// What a node delivers is a type here and a word in the store. Neither has one that the other lacks.
#[test]
fn the_seed_has_a_word_for_each_thing_a_node_delivers() {
    let seed: serde_json::Value = serde_json::from_str(include_str!("../../../seed/kinds.json")).expect("the seed");
    let named = |all: &serde_json::Value, name: &str| all.as_array().expect("a list").iter().find(|x| x["name"] == name).expect(name).clone();
    let field = named(&named(&seed["kinds"], "node_facts")["fields"], "delivers");
    let words: Vec<&str> = field["type"]["elem"]["values"].as_array().expect("words").iter().filter_map(|w| w.as_str()).collect();
    assert_eq!(words, Delivers::ALL.iter().map(|d| d.word()).collect::<Vec<_>>());
    for d in Delivers::ALL {
        assert_eq!(Delivers::from_word(d.word()), Some(*d));
    }
    assert_eq!(Delivers::from_word("a later one"), None);
}

/// A gateway sends browsers to these, so none leads off TLS or hides where it goes.
#[test]
fn a_url_is_over_tls_and_names_a_host() {
    let read = |s: &str| s.parse::<Url>().is_ok();
    assert!(read("https://id.example.com/authorize?x=1") && read("https://id.example.com:8443"));
    for bad in ["", "http://id.example.com/", "https://", "https:///x", "https://you@id.example.com/", "https://id.example.com/#x", "https://id.example.com/a b", "https://id.example.com\\x", "HTTPS://id.example.com/"] {
        assert!(!read(bad), "{bad:?}");
    }
    assert!(!read(&format!("https://id.example.com/{}", "a".repeat(2048))));
}
