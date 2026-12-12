use onetrackpad_core::{Input, MAX_EVENT};
use proptest::prelude::*;

fn inputs() -> impl Strategy<Value = Input> {
    let f = -1e9..1e9f64;
    prop_oneof![
        (any::<u32>(), 0u8..4, 0.0..=1.0f64).prop_map(|(session, edge, fraction)| Input::Enter {
            session,
            edge,
            fraction
        }),
        any::<u32>().prop_map(|session| Input::Release { session }),
        (any::<u32>(), 0.0..=1.0f64).prop_map(|(session, fraction)| Input::Leave { session, fraction }),
        (0u8..32, any::<bool>(), any::<u64>()).prop_map(|(number, down, flags)| Input::Button { number, down, flags }),
        (any::<[i32; 2]>(), [f.clone(), f.clone()], [f.clone(), f], any::<bool>(), 0u8..255, 0u8..255, any::<u64>())
            .prop_map(|(line, fixed, point, continuous, phase, momentum, flags)| Input::Scroll {
                line,
                fixed,
                point,
                continuous,
                phase,
                momentum,
                flags
            }),
        (0u16..256, any::<bool>(), any::<bool>(), any::<u64>()).prop_map(|(code, down, repeat, flags)| Input::Key {
            code,
            down,
            repeat,
            flags
        }),
        (0u16..256, any::<u64>()).prop_map(|(code, flags)| Input::Modifiers { code, flags }),
        (any::<u16>(), any::<bool>()).prop_map(|(version, ready)| Input::Status { version, ready }),
    ]
}

proptest! {
    #[test]
    fn round_trips(i in inputs()) {
        let bytes = i.encode();
        prop_assert!(bytes.len() <= MAX_EVENT);
        prop_assert_eq!(Input::decode(&bytes), Some(i));
        prop_assert_eq!(Input::decode(&bytes[..bytes.len() - 1]), None);
        prop_assert_eq!(Input::decode(&[&bytes[..], &[0]].concat()), None);
    }

    #[test]
    fn decoding_never_panics(bytes in prop::collection::vec(any::<u8>(), 0..256)) {
        let _ = Input::decode(&bytes);
    }
}

#[test]
fn out_of_range_values_are_refused() {
    for bad in [
        Input::Enter { session: 1, edge: 4, fraction: 0.5 },
        Input::Enter { session: 1, edge: 0, fraction: f64::NAN },
        Input::Leave { session: 1, fraction: 1.5 },
        Input::Button { number: 32, down: true, flags: 0 },
        Input::Key { code: 256, down: true, repeat: false, flags: 0 },
    ] {
        assert_eq!(Input::decode(&bad.encode()), None, "{bad:?}");
    }
}
