//! Plaintext layout of a data packet. All integers are little-endian.
//!
//! ```text
//! flags       u8    bit 0: wants confirmation, bit 1: closing
//! ack_packet  u64   highest packet number received, plus one (0 = none)
//! ack_event   u32   next event number expected
//! first_event u32   number of the first event below
//! count       u8
//! count times:
//!   x, y      i32   movement total when the event happened
//!   len       u8
//!   bytes
//! x, y        i32   movement total after all events above
//! ```

use crate::MAX_EVENT;

pub const FLAG_WANTS_ACK: u8 = 1;
pub const FLAG_CLOSE: u8 = 2;
const HEADER: usize = 1 + 8 + 4 + 4 + 1;
const TRAILER: usize = 8;

/// Running movement total. Wraps; only differences matter.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Total {
    pub x: i32,
    pub y: i32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QueuedEvent {
    pub at: Total,
    pub bytes: Vec<u8>,
}

impl QueuedEvent {
    fn wire_len(&self) -> usize {
        9 + self.bytes.len()
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Data {
    pub flags: u8,
    pub ack_packet: u64,
    pub ack_event: u32,
    pub first_event: u32,
    pub events: Vec<QueuedEvent>,
    pub total: Total,
}

/// Writes a packet holding as many events as fit in `limit` bytes and returns
/// how many did. If some did not fit, the packet's movement stops at the last
/// one included, so the receiver never moves past an event it has not seen.
pub fn encode<'a>(
    out: &mut Vec<u8>,
    limit: usize,
    head: &Data,
    events: impl ExactSizeIterator<Item = &'a QueuedEvent>,
) -> usize {
    out.clear();
    out.push(head.flags);
    out.extend_from_slice(&head.ack_packet.to_le_bytes());
    out.extend_from_slice(&head.ack_event.to_le_bytes());
    out.extend_from_slice(&head.first_event.to_le_bytes());
    out.push(0);
    let available = events.len();
    let (mut count, mut last) = (0usize, None);
    for e in events {
        debug_assert!(e.bytes.len() <= MAX_EVENT);
        if count == u8::MAX as usize || out.len() + e.wire_len() + TRAILER > limit {
            break;
        }
        put_total(out, e.at);
        out.push(e.bytes.len() as u8);
        out.extend_from_slice(&e.bytes);
        last = Some(e.at);
        count += 1;
    }
    out[HEADER - 1] = count as u8;
    let total = if count == available { head.total } else { last.unwrap_or(head.total) };
    put_total(out, total);
    count
}

fn put_total(out: &mut Vec<u8>, t: Total) {
    out.extend_from_slice(&t.x.to_le_bytes());
    out.extend_from_slice(&t.y.to_le_bytes());
}

/// Reads a packet, or returns `None` if it is malformed in any way.
pub fn decode(bytes: &[u8]) -> Option<Data> {
    let mut r = Reader(bytes);
    let flags = r.u8()?;
    let ack_packet = u64::from_le_bytes(r.array()?);
    let ack_event = u32::from_le_bytes(r.array()?);
    let first_event = u32::from_le_bytes(r.array()?);
    let count = r.u8()?;
    let mut events = Vec::with_capacity(count as usize);
    for _ in 0..count {
        let at = r.total()?;
        let len = r.u8()? as usize;
        events.push(QueuedEvent { at, bytes: r.take(len)?.to_vec() });
    }
    let total = r.total()?;
    r.0.is_empty().then_some(Data { flags, ack_packet, ack_event, first_event, events, total })
}

struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        if n > self.0.len() {
            return None;
        }
        let (head, tail) = self.0.split_at(n);
        self.0 = tail;
        Some(head)
    }
    fn array<const N: usize>(&mut self) -> Option<[u8; N]> {
        self.take(N)?.try_into().ok()
    }
    fn u8(&mut self) -> Option<u8> {
        Some(self.take(1)?[0])
    }
    fn total(&mut self) -> Option<Total> {
        Some(Total { x: i32::from_le_bytes(self.array()?), y: i32::from_le_bytes(self.array()?) })
    }
}
