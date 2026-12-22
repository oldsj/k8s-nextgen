//! The three raftpb messages the Go log holds, by hand: Entry, HardState and ConfChange.
//! etcd raft's raft.proto is proto2 with optional fields, so a field is written when it is
//! set, even to zero. Each field keeps whether it was present, so a decoded message encodes
//! back to the same bytes. protobuf-go writes fields in field-number order.

#[derive(Debug, Clone, Default, PartialEq)]
pub struct Entry {
    pub typ: Option<u64>,   // 1: EntryNormal 0, EntryConfChange 1, EntryConfChangeV2 2
    pub term: Option<u64>,  // 2
    pub index: Option<u64>, // 3
    pub data: Option<Vec<u8>>, // 4
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct HardState {
    pub term: Option<u64>,   // 1
    pub vote: Option<u64>,   // 2
    pub commit: Option<u64>, // 3
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct ConfChange {
    pub id: Option<u64>,      // 1
    pub typ: Option<u64>,     // 2: AddNode 0
    pub node_id: Option<u64>, // 3
    pub context: Option<Vec<u8>>, // 4
}

fn put_varint(b: &mut Vec<u8>, mut v: u64) {
    while v >= 0x80 {
        b.push((v as u8) | 0x80);
        v >>= 7;
    }
    b.push(v as u8);
}

fn get_varint(b: &[u8], at: &mut usize) -> Result<u64, String> {
    let mut v = 0u64;
    for shift in (0..64).step_by(7) {
        let c = *b.get(*at).ok_or("varint past the end")?;
        *at += 1;
        v |= ((c & 0x7f) as u64) << shift;
        if c < 0x80 {
            return Ok(v);
        }
    }
    Err("varint too long".into())
}

enum Field<'a> {
    Varint(u64),
    Bytes(&'a [u8]),
}

fn fields(b: &[u8]) -> Result<Vec<(u64, Field<'_>)>, String> {
    let mut out = Vec::new();
    let mut at = 0;
    while at < b.len() {
        let key = get_varint(b, &mut at)?;
        let (num, wire) = (key >> 3, key & 7);
        match wire {
            0 => out.push((num, Field::Varint(get_varint(b, &mut at)?))),
            2 => {
                let n = get_varint(b, &mut at)? as usize;
                let s = b.get(at..at + n).ok_or("bytes past the end")?;
                at += n;
                out.push((num, Field::Bytes(s)));
            }
            _ => return Err(format!("wire type {wire} for field {num} is not one raftpb uses here")),
        }
    }
    Ok(out)
}

fn varint_field(b: &mut Vec<u8>, num: u64, v: Option<u64>) {
    if let Some(v) = v {
        put_varint(b, num << 3);
        put_varint(b, v);
    }
}

fn bytes_field(b: &mut Vec<u8>, num: u64, v: &Option<Vec<u8>>) {
    if let Some(v) = v {
        put_varint(b, (num << 3) | 2);
        put_varint(b, v.len() as u64);
        b.extend_from_slice(v);
    }
}

impl Entry {
    pub fn decode(b: &[u8]) -> Result<Entry, String> {
        let mut e = Entry::default();
        for (num, f) in fields(b)? {
            match (num, f) {
                (1, Field::Varint(v)) => e.typ = Some(v),
                (2, Field::Varint(v)) => e.term = Some(v),
                (3, Field::Varint(v)) => e.index = Some(v),
                (4, Field::Bytes(v)) => e.data = Some(v.to_vec()),
                (n, _) => return Err(format!("entry: unexpected field {n}")),
            }
        }
        Ok(e)
    }
    pub fn encode(&self) -> Vec<u8> {
        let mut b = Vec::with_capacity(16 + self.data.as_ref().map_or(0, |d| d.len()));
        varint_field(&mut b, 1, self.typ);
        varint_field(&mut b, 2, self.term);
        varint_field(&mut b, 3, self.index);
        bytes_field(&mut b, 4, &self.data);
        b
    }
    pub fn data(&self) -> &[u8] {
        self.data.as_deref().unwrap_or(&[])
    }
}

impl HardState {
    pub fn decode(b: &[u8]) -> Result<HardState, String> {
        let mut h = HardState::default();
        for (num, f) in fields(b)? {
            match (num, f) {
                (1, Field::Varint(v)) => h.term = Some(v),
                (2, Field::Varint(v)) => h.vote = Some(v),
                (3, Field::Varint(v)) => h.commit = Some(v),
                (n, _) => return Err(format!("hard state: unexpected field {n}")),
            }
        }
        Ok(h)
    }
    pub fn encode(&self) -> Vec<u8> {
        let mut b = Vec::with_capacity(32);
        varint_field(&mut b, 1, self.term);
        varint_field(&mut b, 2, self.vote);
        varint_field(&mut b, 3, self.commit);
        b
    }
}

impl ConfChange {
    pub fn decode(b: &[u8]) -> Result<ConfChange, String> {
        let mut c = ConfChange::default();
        for (num, f) in fields(b)? {
            match (num, f) {
                (1, Field::Varint(v)) => c.id = Some(v),
                (2, Field::Varint(v)) => c.typ = Some(v),
                (3, Field::Varint(v)) => c.node_id = Some(v),
                (4, Field::Bytes(v)) => c.context = Some(v.to_vec()),
                (n, _) => return Err(format!("conf change: unexpected field {n}")),
            }
        }
        Ok(c)
    }
    pub fn encode(&self) -> Vec<u8> {
        let mut b = Vec::new();
        varint_field(&mut b, 1, self.id);
        varint_field(&mut b, 2, self.typ);
        varint_field(&mut b, 3, self.node_id);
        bytes_field(&mut b, 4, &self.context);
        b
    }
}
