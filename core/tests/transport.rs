mod common;
use common::*;
use onetrackpad_core::{CloseReason, Endpoint, Event, SendError, MAX_EVENT};
use proptest::prelude::*;

const LAN: Link = Link { delay: 4_000, jitter: 0, loss: 0.0, duplicate: 0.0, corrupt: 0.0 };

#[test]
fn connects_and_delivers() {
    let mut n = Net::connected(LAN, 1);
    n.ends[0].motion(3.0, -1.5);
    n.ends[0].send(b"click").unwrap();
    n.ends[0].motion(10.0, 0.0);
    n.ends[1].send(b"status").unwrap();
    n.run_until(n.now + 50_000);
    let events: Vec<_> = n.log[1].iter().map(|e| e.1.clone()).collect();
    assert_eq!(
        events,
        [Event::Motion { dx: 3.0, dy: -1.5 }, Event::Input(b"click".to_vec()), Event::Motion { dx: 10.0, dy: 0.0 }],
        "the click lands where it was made, not where the pointer ended up"
    );
    assert_eq!(n.inputs(0), [b"status".to_vec()]);
}

#[test]
fn wrong_code_never_connects() {
    let mut n = Net::with(Endpoint::connect(b"WRONG", 0), Endpoint::listen(SECRET), LAN, 1);
    n.run_until(6_000_000);
    assert_eq!(n.log[0].iter().map(|e| &e.1).collect::<Vec<_>>(), [&Event::Closed(CloseReason::HandshakeTimedOut)]);
    assert!(n.log[1].is_empty() && n.recorded[1].is_empty(), "the listener stays silent to strangers");
}

#[test]
fn slow_movement_is_not_rounded_away() {
    let mut n = Net::connected(LAN, 1);
    for _ in 0..1000 {
        n.ends[0].motion(0.01, -0.01);
        n.run_until(n.now + 8_000);
    }
    n.run_until(n.now + 50_000);
    let (x, y) = n.motion_total(1);
    assert!((x - 10.0).abs() < 0.1 && (y + 10.0).abs() < 0.1, "{x} {y}");
}

#[test]
fn lost_final_packet_is_repaired_quickly() {
    let mut n = Net::connected(LAN, 1);
    n.run_until(n.now + 10_000);
    n.link.loss = 1.0;
    let start = n.now;
    n.ends[0].motion(5.0, 0.0);
    n.pump();
    n.link.loss = 0.0;
    n.run_until(start + 60_000);
    assert_eq!(n.motion_total(1), (5.0, 0.0));
    let lag = n.log[1].last().unwrap().0 - start;
    assert!(lag < 40_000, "took {lag} us");
}

#[test]
fn recorded_traffic_cannot_be_replayed() {
    let mut n = Net::connected(LAN, 1);
    for _ in 0..5 {
        n.ends[0].motion(20.0, 0.0);
        n.run_until(n.now + 8_000);
    }
    n.ends[0].send(b"rm -rf").unwrap();
    n.run_until(n.now + 100_000);
    n.log = [vec![], vec![]];
    for p in n.recorded[0].clone() {
        n.inject(1, p, n.now);
    }
    n.run_until(n.now + 100_000);
    assert!(n.log[1].is_empty(), "live session: {:?}", n.log[1]);
    assert!(n.ends[0].is_connected() && n.ends[1].is_connected(), "and it is not knocked over");

    // The same recording played at a fresh listener that knows the code.
    let mut fresh = Endpoint::listen(SECRET);
    for p in &n.recorded[0] {
        fresh.handle(0, p);
        while fresh.poll_transmit(0).is_some() {}
    }
    assert!(!fresh.is_connected() && fresh.poll_event().is_none());
}

#[test]
fn late_packets_never_pull_the_pointer_back() {
    let mut n = Net::connected(Link { jitter: 40_000, duplicate: 0.2, ..LAN }, 5);
    for _ in 0..500 {
        n.ends[0].motion(1.0, 0.0);
        n.run_until(n.now + 8_000);
    }
    n.run_until(n.now + 200_000);
    assert_eq!(n.motion_total(1), (500.0, 0.0));
    for (at, e) in &n.log[1] {
        assert!(matches!(e, Event::Motion { dx, .. } if *dx > 0.0), "{e:?} at {at}");
    }
}

#[test]
fn nothing_readable_on_the_wire() {
    let mut n = Net::connected(LAN, 1);
    n.ends[0].send(b"hunter2-hunter2").unwrap();
    n.run_until(n.now + 50_000);
    assert_eq!(n.inputs(1).len(), 1);
    for p in n.recorded.iter().flatten() {
        assert!(!p.windows(7).any(|w| w == b"hunter2"));
        assert!(!p.windows(8).any(|w| w == &SECRET[..8]));
    }
}

#[test]
fn damaged_reply_does_not_break_the_handshake() {
    let mut a = Endpoint::connect(SECRET, 0);
    let mut b = Endpoint::listen(SECRET);
    assert!(b.handle(0, &a.poll_transmit(0).unwrap()));
    let reply = b.poll_transmit(0).unwrap();
    for i in 0..reply.len() {
        let mut bad = reply.clone();
        bad[i] ^= 0x40;
        assert!(!a.handle(0, &bad), "byte {i}");
    }
    assert!(a.handle(0, &reply) && a.is_connected());
    assert!(b.handle(0, &a.poll_transmit(0).unwrap()) && b.is_connected());
}

#[test]
fn closing_and_vanishing() {
    let mut n = Net::connected(LAN, 1);
    n.ends[0].close();
    n.run_until(n.now + 20_000);
    assert_eq!(n.log[1].last().unwrap().1, Event::Closed(CloseReason::ByPeer));

    let mut n = Net::connected(LAN, 2);
    n.link.loss = 1.0;
    let gone = n.now;
    n.run_until(gone + 3_000_000);
    for log in &n.log {
        let (at, e) = log.last().unwrap();
        assert_eq!(*e, Event::Closed(CloseReason::TimedOut));
        assert!(*at - gone < 1_600_000);
    }
}

#[test]
fn idle_connection_stays_up_and_quiet() {
    let mut n = Net::connected(LAN, 1);
    n.recorded = [vec![], vec![]];
    n.run_until(n.now + 60_000_000);
    assert!(n.ends[0].is_connected() && n.ends[1].is_connected());
    let packets = n.recorded[0].len() + n.recorded[1].len();
    assert!(packets < 600, "{packets} packets in an idle minute");
}

#[test]
fn a_new_connection_replaces_the_old_one() {
    let mut n = Net::connected(LAN, 1);
    n.ends[0] = Endpoint::connect(SECRET, n.now);
    n.run_until(n.now + 100_000);
    assert_eq!(
        n.log[1].iter().map(|e| &e.1).collect::<Vec<_>>(),
        [&Event::Closed(CloseReason::ByPeer), &Event::Connected]
    );
    n.ends[0].send(b"hi").unwrap();
    n.run_until(n.now + 50_000);
    assert_eq!(n.inputs(1), [b"hi".to_vec()]);
}

#[test]
fn large_backlog_arrives_whole() {
    let mut n = Net::connected(Link { loss: 0.3, jitter: 5_000, ..LAN }, 9);
    let sent: Vec<Vec<u8>> = (0..500u32).map(|i| [vec![7; 200], i.to_le_bytes().to_vec()].concat()).collect();
    for e in &sent {
        n.ends[0].motion(1.0, 0.0);
        n.ends[0].send(e).unwrap();
    }
    n.ends[0].motion(1.0, 0.0);
    n.run_until(n.now + 20_000_000);
    assert_eq!(n.inputs(1), sent);
    assert_eq!(n.motion_total(1), (501.0, 0.0));
    assert_eq!(n.ends[0].send(&[0; MAX_EVENT + 1]), Err(SendError::TooLarge));
}

/// The point of the whole design: what the pointer feels like on a bad link.
#[test]
fn loss_does_not_freeze_the_pointer() {
    for (loss, worst_allowed) in [(0.0, 5.0), (0.01, 30.0), (0.02, 40.0), (0.05, 50.0)] {
        let mut n = Net::connected(Link { loss, ..LAN }, 42);
        let start = n.now + 10_000;
        let count = 60 * 120;
        for i in 0..count {
            n.run_until(start + i * 8_333);
            n.ends[0].motion(1.0, 0.0);
            n.pump();
        }
        n.run_until(n.now + 500_000);
        // Movement i has been felt once the running total reaches i + 1.
        let (mut lags, mut total) = (Vec::new(), 0.0);
        for (at, e) in &n.log[1] {
            if let Event::Motion { dx, .. } = e {
                total += dx;
                while (lags.len() as f64) < total {
                    lags.push((at - (start + lags.len() as u64 * 8_333)) as f64 / 1000.0);
                }
            }
        }
        assert_eq!(lags.len() as u64, count);
        lags.sort_by(f64::total_cmp);
        let p = |q: f64| lags[((lags.len() as f64 * q) as usize).min(lags.len() - 1)];
        println!(
            "simulated {:.0}% loss: p50 {:.1}  p99 {:.1}  p99.9 {:.1}  max {:.1} ms",
            loss * 100.0,
            p(0.5),
            p(0.99),
            p(0.999),
            p(1.0)
        );
        assert!(p(1.0) <= worst_allowed, "{loss}: {} ms", p(1.0));
    }
}

#[derive(Clone, Debug)]
enum Step {
    Move(i16, i16),
    Press(Vec<u8>),
    Wait(u32),
}

fn steps() -> impl Strategy<Value = Vec<Step>> {
    prop::collection::vec(
        prop_oneof![
            4 => (any::<i16>(), any::<i16>()).prop_map(|(x, y)| Step::Move(x / 64, y / 64)),
            2 => prop::collection::vec(any::<u8>(), 1..60).prop_map(Step::Press),
            3 => (0u32..20_000).prop_map(Step::Wait),
        ],
        1..80,
    )
}

proptest! {
    #![proptest_config(ProptestConfig { cases: 400, ..ProptestConfig::default() })]

    /// Whatever the network does, both directions end up with every event once,
    /// in order, each at exactly the pointer position where it happened.
    #[test]
    fn survives_any_network(
        a in steps(), b in steps(), seed in any::<u64>(),
        loss in 0.0f64..0.4, duplicate in 0.0f64..0.3, corrupt in 0.0f64..0.1, jitter in 0u64..30_000,
    ) {
        let mut n = Net::connected(LAN, seed);
        n.link = Link { delay: 4_000, jitter, loss, duplicate, corrupt };
        let mut expected = [vec![], vec![]];
        let mut at = [(0i64, 0i64); 2];
        for i in 0..a.len().max(b.len()) {
            for (end, steps) in [&a, &b].into_iter().enumerate() {
                match steps.get(i) {
                    Some(Step::Move(x, y)) => {
                        n.ends[end].motion(*x as f64, *y as f64);
                        at[end] = (at[end].0 + *x as i64, at[end].1 + *y as i64);
                    }
                    Some(Step::Press(p)) => {
                        n.ends[end].send(p).unwrap();
                        expected[end].push((at[end], p.clone()));
                    }
                    Some(Step::Wait(t)) => n.run_until(n.now + *t as u64),
                    None => {}
                }
                n.pump();
            }
        }
        // Let the network recover so everything can be confirmed.
        n.link = LAN;
        n.run_until(n.now + 1_200_000);
        for end in 0..2 {
            let mut p = (0.0, 0.0);
            let mut got = vec![];
            for (_, e) in &n.log[1 - end] {
                match e {
                    Event::Motion { dx, dy } => p = (p.0 + dx, p.1 + dy),
                    Event::Input(b) => got.push(((p.0 as i64, p.1 as i64), b.clone())),
                    other => prop_assert!(false, "unexpected {other:?}"),
                }
            }
            prop_assert_eq!(&got, &expected[end]);
            prop_assert_eq!((p.0 as i64, p.1 as i64), at[end]);
        }
    }

    #[test]
    fn junk_is_ignored(junk in prop::collection::vec(prop::collection::vec(any::<u8>(), 0..1300), 1..40)) {
        let mut n = Net::connected(LAN, 3);
        let mut waiting = Endpoint::listen(SECRET);
        for mut j in junk {
            waiting.handle(0, &j);
            // Also aim it at the live connection, past the first checks.
            if j.len() > 5 {
                let real = n.recorded[0].last().unwrap()[..5].to_vec();
                j[..5].copy_from_slice(&real);
            }
            n.ends[1].handle(n.now, &j);
        }
        prop_assert!(waiting.poll_event().is_none() && waiting.poll_transmit(0).is_none());
        n.ends[0].send(b"still here").unwrap();
        n.run_until(n.now + 100_000);
        prop_assert_eq!(n.inputs(1), vec![b"still here".to_vec()]);
        prop_assert_eq!(n.log[1].len(), 1);
    }

    /// The parser behind the encryption, fed arbitrary bytes directly.
    #[test]
    fn parser_never_panics(bytes in prop::collection::vec(any::<u8>(), 0..1300)) {
        let _ = onetrackpad_core::packet::decode(&bytes);
    }
}
