//! One end of a connection, as a state machine with no I/O.

use crate::packet::{self, Data, QueuedEvent, Total, FLAG_CLOSE, FLAG_WANTS_ACK};
use crate::{MAX_DATAGRAM, MAX_EVENT};
use hkdf::Hkdf;
use sha2::Sha256;
use snow::{Builder, HandshakeState, StatelessTransportState};
use std::collections::VecDeque;

/// Microseconds on any clock that never goes backwards.
pub type Micros = u64;

/// Forward secrecy comes from the ephemeral keys; the pre-shared key proves
/// both sides know the pairing code from the very first message.
const NOISE: &str = "Noise_NNpsk0_25519_ChaChaPoly_BLAKE2s";
const PROLOGUE: &[u8] = b"onetrackpad-udp-v1";

const KIND_HELLO: u8 = 1;
const KIND_REPLY: u8 = 2;
const KIND_DATA: u8 = 3;
/// kind, connection id
const SHORT_HEADER: usize = 1 + 4;
/// kind, connection id, packet number
const DATA_HEADER: usize = SHORT_HEADER + 8;
const TAG: usize = 16;

const KEEPALIVE: Micros = 250_000;
const DEAD_AFTER: Micros = 1_500_000;
const HANDSHAKE_GIVE_UP: Micros = 5_000_000;
const MIN_RESEND: Micros = 8_000;
const MAX_RESEND: Micros = 250_000;
const FIRST_RESEND: Micros = 30_000;
const MAX_QUEUED: usize = 4096;
const MAX_PENDING: usize = 4;
/// Movement is carried in sixteenths of a point.
const UNITS: f64 = 16.0;

#[derive(Clone, Debug, PartialEq)]
pub enum Event {
    Connected,
    /// Movement since the last one reported.
    Motion {
        dx: f64,
        dy: f64,
    },
    Input(Vec<u8>),
    Closed(CloseReason),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CloseReason {
    /// No connection could be made. A wrong pairing code looks like this too.
    HandshakeTimedOut,
    TimedOut,
    ByPeer,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SendError {
    NotConnected,
    TooLarge,
    /// The peer has stopped confirming and the queue is full.
    QueueFull,
}

struct Connecting {
    id: u32,
    noise: Box<HandshakeState>,
    hello: Vec<u8>,
    started: Micros,
    next_send: Micros,
    interval: Micros,
}

/// A hello we answered, kept until the peer proves it is live by using the keys.
struct Pending {
    id: u32,
    hello: Vec<u8>,
    reply: Vec<u8>,
    keys: StatelessTransportState,
    since: Micros,
}

struct Session {
    id: u32,
    keys: StatelessTransportState,

    // Sending
    next_packet: u64,
    total: Total,
    remainder: (f64, f64),
    events: VecDeque<QueuedEvent>,
    first_event: u32,
    /// State has changed since the last packet that carried all of it.
    unsent: bool,
    /// First packet that carried the whole current state, until confirmed.
    awaiting: Option<u64>,
    owes_ack: bool,
    last_send: Micros,
    resend: Micros,
    backoff: u32,
    rtt: Option<Micros>,
    /// Send times of recent packets that asked for confirmation.
    timing: VecDeque<(u64, Micros)>,

    // Receiving
    next_expected: u64,
    applied: Total,
    next_event: u32,
    last_heard: Micros,
}

enum Role {
    Initiator(Option<Connecting>),
    Responder(Vec<Pending>),
}

pub struct Endpoint {
    psk: [u8; 32],
    role: Role,
    session: Option<Session>,
    outbox: VecDeque<Vec<u8>>,
    inbox: VecDeque<Event>,
    plain: Vec<u8>,
}

impl Endpoint {
    /// Starts connecting to a peer that is listening with the same secret.
    pub fn connect(secret: &[u8], now: Micros) -> Self {
        let mut e = Self::new(secret, Role::Initiator(None));
        let id = random_id();
        let mut noise = Box::new(e.builder().build_initiator().expect("valid Noise parameters"));
        let mut hello = vec![0; MAX_DATAGRAM];
        short_header(&mut hello, KIND_HELLO, id);
        let n = noise.write_message(&id.to_le_bytes(), &mut hello[SHORT_HEADER..]).expect("buffer is large enough");
        hello.truncate(SHORT_HEADER + n);
        e.role = Role::Initiator(Some(Connecting { id, noise, hello, started: now, next_send: now, interval: 50_000 }));
        e
    }

    /// Waits for a peer that knows the same secret.
    pub fn listen(secret: &[u8]) -> Self {
        Self::new(secret, Role::Responder(Vec::new()))
    }

    fn new(secret: &[u8], role: Role) -> Self {
        let mut psk = [0; 32];
        Hkdf::<Sha256>::new(Some(b"OneTrackpad"), secret).expand(b"noise-psk-v1", &mut psk).expect("valid length");
        Self { psk, role, session: None, outbox: VecDeque::new(), inbox: VecDeque::new(), plain: Vec::new() }
    }

    fn builder(&self) -> Builder<'_> {
        Builder::new(NOISE.parse().expect("valid Noise name")).psk(0, &self.psk).prologue(PROLOGUE)
    }

    pub fn is_connected(&self) -> bool {
        self.session.is_some()
    }

    /// Smoothed round-trip time, once known.
    pub fn round_trip(&self) -> Option<Micros> {
        self.session.as_ref()?.rtt
    }

    /// Time since the peer was last heard from.
    pub fn silence(&self, now: Micros) -> Option<Micros> {
        Some(now.saturating_sub(self.session.as_ref()?.last_heard))
    }

    /// Adds pointer movement. Never queues: only the running total is sent.
    pub fn motion(&mut self, dx: f64, dy: f64) {
        let Some(s) = &mut self.session else { return };
        if !dx.is_finite() || !dy.is_finite() {
            return;
        }
        // Carry fractions too small to send, so slow movement is not lost.
        let (x, y) = (dx * UNITS + s.remainder.0, dy * UNITS + s.remainder.1);
        let (ix, iy) = (x.round() as i32, y.round() as i32);
        s.remainder = ((x - ix as f64).clamp(-1.0, 1.0), (y - iy as f64).clamp(-1.0, 1.0));
        if (ix, iy) != (0, 0) {
            s.total = Total { x: s.total.x.wrapping_add(ix), y: s.total.y.wrapping_add(iy) };
            s.unsent = true;
        }
    }

    /// Queues an input event. Events arrive exactly once, in order, and in the
    /// right place relative to movement.
    pub fn send(&mut self, bytes: &[u8]) -> Result<(), SendError> {
        if bytes.len() > MAX_EVENT {
            return Err(SendError::TooLarge);
        }
        let s = self.session.as_mut().ok_or(SendError::NotConnected)?;
        if s.events.len() >= MAX_QUEUED {
            return Err(SendError::QueueFull);
        }
        s.events.push_back(QueuedEvent { at: s.total, bytes: bytes.to_vec() });
        s.unsent = true;
        Ok(())
    }

    /// Ends the connection, telling the peer if it can still be reached.
    pub fn close(&mut self) {
        if let Some(mut s) = self.session.take() {
            // Nothing will confirm this, so send it more than once. If every
            // copy is lost the peer still times out.
            for _ in 0..3 {
                let p = s.packet(&mut self.plain, 0, FLAG_CLOSE);
                self.outbox.push_back(p);
            }
        }
        if let Role::Initiator(c) = &mut self.role {
            *c = None;
        }
    }

    pub fn poll_event(&mut self) -> Option<Event> {
        self.inbox.pop_front()
    }

    /// Takes in a datagram. Returns true only if it came from the paired peer,
    /// so callers know when it is safe to trust the address it came from.
    pub fn handle(&mut self, now: Micros, datagram: &[u8]) -> bool {
        if datagram.len() < SHORT_HEADER || datagram.len() > MAX_DATAGRAM {
            return false;
        }
        let id = u32::from_le_bytes(datagram[1..5].try_into().expect("four bytes"));
        match datagram[0] {
            KIND_HELLO => self.handle_hello(now, id, datagram),
            KIND_REPLY => self.handle_reply(now, id, &datagram[SHORT_HEADER..]),
            KIND_DATA => self.handle_data(now, id, datagram),
            _ => false,
        }
    }

    fn handle_hello(&mut self, now: Micros, id: u32, datagram: &[u8]) -> bool {
        let Role::Responder(pending) = &self.role else { return false };
        // A repeat means our reply was lost: send the same one again.
        if let Some(p) = pending.iter().find(|p| p.id == id) {
            if p.hello != datagram {
                return false;
            }
            self.outbox.push_back(p.reply.clone());
            return true;
        }
        let mut noise = self.builder().build_responder().expect("valid Noise parameters");
        let mut inner = [0; MAX_DATAGRAM];
        match noise.read_message(&datagram[SHORT_HEADER..], &mut inner) {
            Ok(4) if inner[..4] == id.to_le_bytes() => {}
            _ => return false,
        }
        let mut reply = vec![0; MAX_DATAGRAM];
        short_header(&mut reply, KIND_REPLY, id);
        let Ok(n) = noise.write_message(&[], &mut reply[SHORT_HEADER..]) else { return false };
        reply.truncate(SHORT_HEADER + n);
        let Ok(keys) = noise.into_stateless_transport_mode() else { return false };
        self.outbox.push_back(reply.clone());
        let Role::Responder(pending) = &mut self.role else { unreachable!() };
        pending.retain(|p| now.saturating_sub(p.since) < HANDSHAKE_GIVE_UP);
        if pending.len() >= MAX_PENDING {
            pending.remove(0);
        }
        // The live session is left alone: a recorded hello could be replayed,
        // but only the real peer can go on to send a valid data packet.
        pending.push(Pending { id, hello: datagram.to_vec(), reply, keys, since: now });
        true
    }

    fn handle_reply(&mut self, now: Micros, id: u32, body: &[u8]) -> bool {
        let Role::Initiator(slot) = &mut self.role else { return false };
        let Some(c) = slot.as_mut().filter(|c| c.id == id) else { return false };
        if c.noise.read_message(body, &mut [0; MAX_DATAGRAM]).is_err() {
            return false;
        }
        let c = slot.take().expect("checked above");
        let Ok(keys) = c.noise.into_stateless_transport_mode() else { return false };
        let mut s = Session::new(id, keys, now);
        s.owes_ack = true; // Speak first: this is what proves we are live.
        self.session = Some(s);
        self.inbox.push_back(Event::Connected);
        true
    }

    fn handle_data(&mut self, now: Micros, id: u32, datagram: &[u8]) -> bool {
        if datagram.len() < DATA_HEADER + TAG {
            return false;
        }
        let number = u64::from_le_bytes(datagram[SHORT_HEADER..DATA_HEADER].try_into().expect("eight bytes"));
        if number == u64::MAX {
            return false; // Reserved by Noise, and would overflow the counter.
        }
        let body = &datagram[DATA_HEADER..];
        let mut buffer = [0; MAX_DATAGRAM];

        if let Some(s) = self.session.as_mut().filter(|s| s.id == id) {
            // Older packets hold nothing new, and this also stops replays.
            if number < s.next_expected {
                return false;
            }
            let Ok(n) = s.keys.read_message(number, body, &mut buffer) else { return false };
            let Some(data) = packet::decode(&buffer[..n]) else { return false };
            if let Some(reason) = s.receive(now, number, data, &mut self.inbox) {
                self.session = None;
                self.inbox.push_back(Event::Closed(reason));
            }
            return true;
        }

        let Role::Responder(pending) = &mut self.role else { return false };
        let Some(i) = pending.iter().position(|p| p.id == id) else { return false };
        let Ok(n) = pending[i].keys.read_message(number, body, &mut buffer) else { return false };
        let Some(data) = packet::decode(&buffer[..n]) else { return false };
        let p = pending.remove(i);
        if self.session.take().is_some() {
            self.inbox.push_back(Event::Closed(CloseReason::ByPeer));
        }
        let mut s = Session::new(id, p.keys, now);
        self.inbox.push_back(Event::Connected);
        if let Some(reason) = s.receive(now, number, data, &mut self.inbox) {
            self.inbox.push_back(Event::Closed(reason));
        } else {
            self.session = Some(s);
        }
        true
    }

    /// The next datagram to send now, if any. Call until it returns `None`
    /// after every other call and whenever `next_timeout` passes.
    pub fn poll_transmit(&mut self, now: Micros) -> Option<Vec<u8>> {
        if let Some(p) = self.outbox.pop_front() {
            return Some(p);
        }
        if let Role::Initiator(slot) = &mut self.role {
            if let Some(c) = slot {
                if now.saturating_sub(c.started) >= HANDSHAKE_GIVE_UP {
                    *slot = None;
                    self.inbox.push_back(Event::Closed(CloseReason::HandshakeTimedOut));
                } else if now >= c.next_send {
                    c.next_send = now + c.interval;
                    c.interval = (c.interval * 2).min(500_000);
                    return Some(c.hello.clone());
                }
            }
        }
        let s = self.session.as_mut()?;
        if now >= s.last_heard + DEAD_AFTER {
            self.session = None;
            self.inbox.push_back(Event::Closed(CloseReason::TimedOut));
            return None;
        }
        s.due(now).then(|| s.packet(&mut self.plain, now, 0))
    }

    /// When `poll_transmit` next needs calling even if nothing else happens.
    pub fn next_timeout(&self) -> Option<Micros> {
        let connecting = match &self.role {
            Role::Initiator(Some(c)) => Some(c.next_send.min(c.started + HANDSHAKE_GIVE_UP)),
            _ => None,
        };
        let session = self.session.as_ref().map(|s| s.next_timeout());
        connecting.into_iter().chain(session).min()
    }
}

impl Session {
    fn new(id: u32, keys: StatelessTransportState, now: Micros) -> Self {
        Self {
            id,
            keys,
            next_packet: 0,
            total: Total::default(),
            remainder: (0.0, 0.0),
            events: VecDeque::new(),
            first_event: 0,
            unsent: false,
            awaiting: None,
            owes_ack: false,
            last_send: now,
            resend: FIRST_RESEND,
            backoff: 0,
            rtt: None,
            timing: VecDeque::new(),
            next_expected: 0,
            applied: Total::default(),
            next_event: 0,
            last_heard: now,
        }
    }

    fn resend_after(&self) -> Micros {
        (self.resend << self.backoff.min(5)).min(MAX_RESEND)
    }

    fn due(&self, now: Micros) -> bool {
        self.unsent || self.owes_ack || now >= self.next_send()
    }

    fn next_send(&self) -> Micros {
        self.last_send + if self.awaiting.is_some() { self.resend_after() } else { KEEPALIVE }
    }

    fn next_timeout(&self) -> Micros {
        if self.unsent || self.owes_ack {
            return 0;
        }
        self.next_send().min(self.last_heard + DEAD_AFTER)
    }

    fn packet(&mut self, plain: &mut Vec<u8>, now: Micros, flags: u8) -> Vec<u8> {
        let outstanding = self.unsent || self.awaiting.is_some();
        let resending = !self.unsent && !self.owes_ack && self.awaiting.is_some();
        let head = Data {
            flags: flags | if outstanding { FLAG_WANTS_ACK } else { 0 },
            ack_packet: self.next_expected,
            ack_event: self.next_event,
            first_event: self.first_event,
            events: Vec::new(),
            total: self.total,
        };
        let number = self.next_packet;
        self.next_packet += 1;
        let sent = packet::encode(plain, MAX_DATAGRAM - DATA_HEADER - TAG, &head, self.events.iter());
        if self.unsent {
            // If the events did not all fit, confirming this packet frees room
            // for the rest, which `receive` then marks as unsent.
            self.unsent = false;
            self.awaiting = Some(number);
        }
        debug_assert!(sent > 0 || self.events.is_empty());
        if outstanding {
            self.timing.push_back((number, now));
            if self.timing.len() > 64 {
                self.timing.pop_front();
            }
        }
        if resending {
            self.backoff += 1;
        }
        self.owes_ack = false;
        self.last_send = now;

        let mut out = vec![0; DATA_HEADER + plain.len() + TAG];
        short_header(&mut out, KIND_DATA, self.id);
        out[SHORT_HEADER..DATA_HEADER].copy_from_slice(&number.to_le_bytes());
        let n = self.keys.write_message(number, plain, &mut out[DATA_HEADER..]).expect("buffer is large enough");
        out.truncate(DATA_HEADER + n);
        out
    }

    fn receive(&mut self, now: Micros, number: u64, data: Data, inbox: &mut VecDeque<Event>) -> Option<CloseReason> {
        self.next_expected = number + 1;
        self.last_heard = now;
        self.owes_ack |= data.flags & FLAG_WANTS_ACK != 0;
        self.confirm(now, data.ack_packet, data.ack_event);

        // Skip events already applied. A gap cannot happen with an honest peer;
        // if it does, ignore the contents rather than act on half of them.
        let skip = self.next_event.wrapping_sub(data.first_event) as usize;
        if skip <= data.events.len() {
            for e in data.events.into_iter().skip(skip) {
                self.advance(e.at, inbox);
                inbox.push_back(Event::Input(e.bytes));
                self.next_event = self.next_event.wrapping_add(1);
            }
            self.advance(data.total, inbox);
        }
        (data.flags & FLAG_CLOSE != 0).then_some(CloseReason::ByPeer)
    }

    fn advance(&mut self, to: Total, inbox: &mut VecDeque<Event>) {
        let (dx, dy) = (to.x.wrapping_sub(self.applied.x), to.y.wrapping_sub(self.applied.y));
        if (dx, dy) != (0, 0) {
            self.applied = to;
            inbox.push_back(Event::Motion { dx: dx as f64 / UNITS, dy: dy as f64 / UNITS });
        }
    }

    fn confirm(&mut self, now: Micros, ack_packet: u64, ack_event: u32) {
        if ack_packet > self.next_packet {
            return; // Claims to have seen packets never sent.
        }
        let newly = ack_event.wrapping_sub(self.first_event) as usize;
        let mut progress = false;
        if newly > 0 && newly <= self.events.len() {
            self.events.drain(..newly);
            self.first_event = ack_event;
            progress = true;
        }
        if self.awaiting.is_some_and(|n| n < ack_packet) {
            self.awaiting = None;
            progress = true;
            if !self.events.is_empty() {
                self.unsent = true; // Some did not fit last time.
            }
        }
        if let Some(&(_, at)) = self.timing.iter().find(|(n, _)| n + 1 == ack_packet) {
            let sample = now.saturating_sub(at);
            let rtt = self.rtt.map_or(sample, |r| (r * 7 + sample) / 8);
            self.rtt = Some(rtt);
            self.resend = (rtt + rtt / 4 + 2_000).clamp(MIN_RESEND, MAX_RESEND);
        }
        while self.timing.front().is_some_and(|(n, _)| *n < ack_packet) {
            self.timing.pop_front();
        }
        if progress {
            self.backoff = 0;
        }
    }
}

fn short_header(out: &mut [u8], kind: u8, id: u32) {
    out[0] = kind;
    out[1..SHORT_HEADER].copy_from_slice(&id.to_le_bytes());
}

fn random_id() -> u32 {
    let mut b = [0; 4];
    getrandom::getrandom(&mut b).expect("the system can provide random numbers");
    u32::from_le_bytes(b)
}
