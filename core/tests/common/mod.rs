//! A simulated network: deterministic loss, delay, reordering, duplication and
//! corruption, driven by a virtual clock.
#![allow(dead_code)]
use onetrackpad_core::{Endpoint, Event, Micros};
use std::collections::BTreeMap;

pub const SECRET: &[u8] = b"ABCDEFGHJKLMNPQR";

pub struct Rng(pub u64);
impl Rng {
    pub fn next(&mut self) -> u64 {
        // SplitMix64
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
    pub fn chance(&mut self, p: f64) -> bool {
        (self.next() >> 11) as f64 / ((1u64 << 53) as f64) < p
    }
    pub fn below(&mut self, n: u64) -> u64 {
        if n == 0 {
            0
        } else {
            self.next() % n
        }
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Link {
    pub delay: Micros,
    pub jitter: Micros,
    pub loss: f64,
    pub duplicate: f64,
    pub corrupt: f64,
}

pub struct Net {
    pub now: Micros,
    pub ends: [Endpoint; 2],
    pub link: Link,
    pub log: [Vec<(Micros, Event)>; 2],
    /// Every datagram sent, by sender, as an eavesdropper would record them.
    pub recorded: [Vec<Vec<u8>>; 2],
    rng: Rng,
    flight: BTreeMap<(Micros, u64), (usize, Vec<u8>)>,
    order: u64,
}

impl Net {
    pub fn new(link: Link, seed: u64) -> Self {
        Self::with(Endpoint::connect(SECRET, 0), Endpoint::listen(SECRET), link, seed)
    }

    pub fn with(a: Endpoint, b: Endpoint, link: Link, seed: u64) -> Self {
        let mut n = Net {
            now: 0,
            ends: [a, b],
            link,
            log: [vec![], vec![]],
            recorded: [vec![], vec![]],
            rng: Rng(seed),
            flight: BTreeMap::new(),
            order: 0,
        };
        n.pump();
        n
    }

    pub fn connected(link: Link, seed: u64) -> Self {
        let mut n = Self::new(link, seed);
        while !(n.ends[0].is_connected() && n.ends[1].is_connected()) {
            assert!(n.now < 5_000_000, "did not connect over {link:?}, seed {seed}");
            let t = n.now + 1_000;
            n.run_until(t);
        }
        n.log = [vec![], vec![]];
        n
    }

    pub fn inject(&mut self, to: usize, bytes: Vec<u8>, at: Micros) {
        self.order += 1;
        self.flight.insert((at, self.order), (to, bytes));
    }

    pub fn pump(&mut self) {
        for i in 0..2 {
            let mut sent = 0;
            while let Some(p) = self.ends[i].poll_transmit(self.now) {
                sent += 1;
                assert!(sent < 1000, "endpoint never stops sending");
                assert!(p.len() <= onetrackpad_core::MAX_DATAGRAM);
                self.recorded[i].push(p.clone());
                let copies = if self.rng.chance(self.link.duplicate) { 2 } else { 1 };
                for _ in 0..copies {
                    if self.rng.chance(self.link.loss) {
                        continue;
                    }
                    let mut p = p.clone();
                    if self.rng.chance(self.link.corrupt) {
                        let at = self.rng.below(p.len() as u64) as usize;
                        p[at] ^= 1 << self.rng.below(8);
                    }
                    let at = self.now + self.link.delay + self.rng.below(self.link.jitter + 1);
                    self.inject(1 - i, p, at);
                }
            }
            while let Some(e) = self.ends[i].poll_event() {
                self.log[i].push((self.now, e));
            }
        }
    }

    pub fn run_until(&mut self, end: Micros) {
        loop {
            self.pump();
            let arrival = self.flight.keys().next().map(|k| k.0);
            let timers = self.ends.iter().filter_map(|e| e.next_timeout()).map(|t| t.max(self.now));
            let Some(next) = arrival.into_iter().chain(timers).min().filter(|t| *t <= end) else { break };
            let stuck = next == self.now && arrival != Some(next);
            self.now = next;
            while let Some(entry) = self.flight.first_entry().filter(|e| e.key().0 <= self.now) {
                let (to, bytes) = entry.remove();
                self.ends[to].handle(self.now, &bytes);
                self.pump();
            }
            self.pump();
            if stuck {
                let still = self.ends.iter().filter_map(|e| e.next_timeout()).any(|t| t <= self.now);
                assert!(!still, "a timer is due but nothing happens");
            }
        }
        self.now = end;
    }

    pub fn motion_total(&self, end: usize) -> (f64, f64) {
        self.log[end].iter().fold((0.0, 0.0), |t, (_, e)| match e {
            Event::Motion { dx, dy } => (t.0 + dx, t.1 + dy),
            _ => t,
        })
    }

    pub fn inputs(&self, end: usize) -> Vec<Vec<u8>> {
        self.log[end].iter().filter_map(|(_, e)| if let Event::Input(b) = e { Some(b.clone()) } else { None }).collect()
    }
}
