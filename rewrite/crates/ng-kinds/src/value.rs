//! A stored value and its encoding to `Raw`, the bytes the store keeps without decoding.
//!
//! The encoding is a tag byte and the value: 0 absent; 1 an integer, 8 bytes little-endian;
//! 2 a bool, one byte 0 or 1; 3 a string, a u32 length and UTF-8; 4 a list, a u32 count and
//! the elements; 5 a map, a u32 count and each key (u32 length, UTF-8) with its value, keys in
//! strictly increasing byte order; 6 a record, a u32 count and each sub-field identity (u32)
//! with its value, identities strictly increasing. One value has one encoding, so two equal
//! values encode to equal bytes, and the decoder refuses anything else.

use ng_model::{FieldId, Raw};
use std::collections::BTreeMap;

/// A field's value as stored. Records are keyed by sub-field identity, so a rename changes no
/// value. A quantity is an integer in its base unit (bytes, milliseconds); an enum and a
/// reference are strings.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Value {
    Absent,
    Int(i64),
    Bool(bool),
    Str(String),
    List(Vec<Value>),
    Map(BTreeMap<String, Value>),
    Record(BTreeMap<FieldId, Value>),
}

/// Nesting deeper than this is refused when decoding. A kind's type may nest as many levels
/// (`check_kind`), so every value one takes is read back.
pub(crate) const MAX_DEPTH: u32 = 32;

/// Encodes a value. Lengths are u32: a value longer than that cannot reach here, since a
/// proposal is capped at 8 MiB.
pub fn encode(v: &Value) -> Raw {
    let mut out = Vec::new();
    put(v, &mut out);
    Raw(out)
}

fn len(n: usize, out: &mut Vec<u8>) {
    let n = u32::try_from(n).unwrap_or(u32::MAX);
    out.extend_from_slice(&n.to_le_bytes());
}

fn put(v: &Value, out: &mut Vec<u8>) {
    match v {
        Value::Absent => out.push(0),
        Value::Int(n) => {
            out.push(1);
            out.extend_from_slice(&n.to_le_bytes());
        }
        Value::Bool(b) => {
            out.push(2);
            out.push(u8::from(*b));
        }
        Value::Str(s) => {
            out.push(3);
            len(s.len(), out);
            out.extend_from_slice(s.as_bytes());
        }
        Value::List(xs) => {
            out.push(4);
            len(xs.len(), out);
            for x in xs {
                put(x, out);
            }
        }
        Value::Map(m) => {
            out.push(5);
            len(m.len(), out);
            for (k, x) in m {
                len(k.len(), out);
                out.extend_from_slice(k.as_bytes());
                put(x, out);
            }
        }
        Value::Record(m) => {
            out.push(6);
            len(m.len(), out);
            for (k, x) in m {
                out.extend_from_slice(&k.0.to_le_bytes());
                put(x, out);
            }
        }
    }
}

/// Why bytes are not a value.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DecodeError(pub String);

/// Decodes a value, refusing any bytes that are not the one encoding of a value.
pub fn decode(raw: &Raw) -> Result<Value, DecodeError> {
    let mut c = Cur { b: &raw.0, at: 0 };
    let v = c.value(0)?;
    if c.at != c.b.len() {
        return Err(DecodeError(format!("{} bytes after the value", c.b.len() - c.at)));
    }
    Ok(v)
}

struct Cur<'a> {
    b: &'a [u8],
    at: usize,
}

impl Cur<'_> {
    fn take(&mut self, n: usize) -> Result<&[u8], DecodeError> {
        let end = self.at.checked_add(n).filter(|e| *e <= self.b.len());
        let Some(end) = end else {
            return Err(DecodeError(format!("cut short at byte {}", self.at)));
        };
        let s = &self.b[self.at..end];
        self.at = end;
        Ok(s)
    }

    fn u32(&mut self) -> Result<u32, DecodeError> {
        let s = self.take(4)?;
        Ok(u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
    }

    fn string(&mut self) -> Result<String, DecodeError> {
        let n = self.u32()? as usize;
        let s = self.take(n)?;
        String::from_utf8(s.to_vec()).map_err(|_| DecodeError("a string is not UTF-8".into()))
    }

    fn value(&mut self, depth: u32) -> Result<Value, DecodeError> {
        if depth > MAX_DEPTH {
            return Err(DecodeError("nested too deep".into()));
        }
        let tag = self.take(1)?[0];
        match tag {
            0 => Ok(Value::Absent),
            1 => {
                let s = self.take(8)?;
                let mut b = [0u8; 8];
                b.copy_from_slice(s);
                Ok(Value::Int(i64::from_le_bytes(b)))
            }
            2 => match self.take(1)?[0] {
                0 => Ok(Value::Bool(false)),
                1 => Ok(Value::Bool(true)),
                b => Err(DecodeError(format!("a bool byte is {b}"))),
            },
            3 => Ok(Value::Str(self.string()?)),
            4 => {
                let n = self.u32()?;
                let mut xs = Vec::new();
                for _ in 0..n {
                    xs.push(self.value(depth + 1)?);
                }
                Ok(Value::List(xs))
            }
            5 => {
                let n = self.u32()?;
                let mut m = BTreeMap::new();
                let mut last: Option<String> = None;
                for _ in 0..n {
                    let k = self.string()?;
                    if last.as_ref().is_some_and(|l| *l >= k) {
                        return Err(DecodeError("map keys are not in increasing order".into()));
                    }
                    let x = self.value(depth + 1)?;
                    last = Some(k.clone());
                    m.insert(k, x);
                }
                Ok(Value::Map(m))
            }
            6 => {
                let n = self.u32()?;
                let mut m = BTreeMap::new();
                let mut last: Option<u32> = None;
                for _ in 0..n {
                    let k = self.u32()?;
                    if last.is_some_and(|l| l >= k) {
                        return Err(DecodeError("record identities are not in increasing order".into()));
                    }
                    let x = self.value(depth + 1)?;
                    last = Some(k);
                    m.insert(FieldId(k), x);
                }
                Ok(Value::Record(m))
            }
            t => Err(DecodeError(format!("unknown tag {t}"))),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> Value {
        let mut m = BTreeMap::new();
        m.insert("a".to_owned(), Value::Int(-1));
        m.insert("b".to_owned(), Value::Bool(true));
        let mut r = BTreeMap::new();
        r.insert(FieldId(3), Value::Str("x".into()));
        r.insert(FieldId(9), Value::Absent);
        Value::List(vec![Value::Map(m), Value::Record(r), Value::Str("héllo".into())])
    }

    #[test]
    fn round_trip() {
        let v = sample();
        assert_eq!(decode(&encode(&v)), Ok(v));
    }

    #[test]
    fn fixed_bytes() {
        assert_eq!(encode(&Value::Int(1)).0, vec![1, 1, 0, 0, 0, 0, 0, 0, 0]);
        assert_eq!(encode(&Value::Str("ab".into())).0, vec![3, 2, 0, 0, 0, b'a', b'b']);
        assert_eq!(encode(&Value::Absent).0, vec![0]);
    }

    #[test]
    fn refuses_other_bytes() {
        // A trailing byte, a bool of 2, an unknown tag, a cut string.
        assert!(decode(&Raw(vec![0, 0])).is_err());
        assert!(decode(&Raw(vec![2, 2])).is_err());
        assert!(decode(&Raw(vec![7])).is_err());
        assert!(decode(&Raw(vec![3, 5, 0, 0, 0, b'a'])).is_err());
        // Map keys out of order: "b" then "a".
        let bad = vec![5, 2, 0, 0, 0, 1, 0, 0, 0, b'b', 0, 1, 0, 0, 0, b'a', 0];
        assert!(decode(&Raw(bad)).is_err());
        // Record identities repeated.
        let bad = vec![6, 2, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0];
        assert!(decode(&Raw(bad)).is_err());
    }
}
