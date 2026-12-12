//! The input events carried by the transport, and their byte layout.
//!
//! Decoding checks every field, so nothing out of range reaches the code that
//! replays input. Key codes and flags are currently the macOS ones.

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Input {
    /// The pointer arrives through `edge` (0 left, 1 right, 2 top, 3 bottom),
    /// `fraction` of the way along it.
    Enter {
        session: u32,
        edge: u8,
        fraction: f64,
    },
    /// The trackpad Mac takes control back.
    Release {
        session: u32,
    },
    /// The pointer left through the edge it came in by.
    Leave {
        session: u32,
        fraction: f64,
    },
    Button {
        number: u8,
        down: bool,
        flags: u64,
    },
    Scroll {
        line: [i32; 2],
        fixed: [f64; 2],
        point: [f64; 2],
        continuous: bool,
        phase: u8,
        momentum: u8,
        flags: u64,
    },
    Key {
        code: u16,
        down: bool,
        repeat: bool,
        flags: u64,
    },
    Modifiers {
        code: u16,
        flags: u64,
    },
    /// The controlled Mac's version, and whether it is allowed to replay input.
    Status {
        version: u16,
        ready: bool,
    },
}

impl Input {
    pub fn encode(&self) -> Vec<u8> {
        let mut o = Vec::with_capacity(64);
        match *self {
            Input::Enter { session, edge, fraction } => {
                o.push(1);
                o.extend(session.to_le_bytes());
                o.push(edge);
                o.extend(fraction.to_le_bytes());
            }
            Input::Release { session } => {
                o.push(2);
                o.extend(session.to_le_bytes());
            }
            Input::Leave { session, fraction } => {
                o.push(3);
                o.extend(session.to_le_bytes());
                o.extend(fraction.to_le_bytes());
            }
            Input::Button { number, down, flags } => {
                o.extend([4, number, down as u8]);
                o.extend(flags.to_le_bytes());
            }
            Input::Scroll { line, fixed, point, continuous, phase, momentum, flags } => {
                o.push(5);
                line.iter().for_each(|v| o.extend(v.to_le_bytes()));
                fixed.iter().chain(&point).for_each(|v| o.extend(v.to_le_bytes()));
                o.extend([continuous as u8, phase, momentum]);
                o.extend(flags.to_le_bytes());
            }
            Input::Key { code, down, repeat, flags } => {
                o.push(6);
                o.extend(code.to_le_bytes());
                o.extend([down as u8, repeat as u8]);
                o.extend(flags.to_le_bytes());
            }
            Input::Modifiers { code, flags } => {
                o.push(7);
                o.extend(code.to_le_bytes());
                o.extend(flags.to_le_bytes());
            }
            Input::Status { version, ready } => {
                o.push(8);
                o.extend(version.to_le_bytes());
                o.push(ready as u8);
            }
        }
        o
    }

    pub fn decode(bytes: &[u8]) -> Option<Input> {
        let (&kind, rest) = bytes.split_first()?;
        let mut r = Fields(rest);
        let input = match kind {
            1 => Input::Enter { session: r.u32()?, edge: r.below(4)?, fraction: r.fraction()? },
            2 => Input::Release { session: r.u32()? },
            3 => Input::Leave { session: r.u32()?, fraction: r.fraction()? },
            4 => Input::Button { number: r.below(32)?, down: r.bool()?, flags: r.u64()? },
            5 => Input::Scroll {
                line: [r.i32()?, r.i32()?],
                fixed: [r.finite()?, r.finite()?],
                point: [r.finite()?, r.finite()?],
                continuous: r.bool()?,
                phase: r.below(255)?,
                momentum: r.below(255)?,
                flags: r.u64()?,
            },
            6 => Input::Key { code: r.code()?, down: r.bool()?, repeat: r.bool()?, flags: r.u64()? },
            7 => Input::Modifiers { code: r.code()?, flags: r.u64()? },
            8 => Input::Status { version: r.u16()?, ready: r.bool()? },
            _ => return None,
        };
        r.0.is_empty().then_some(input)
    }
}

struct Fields<'a>(&'a [u8]);

impl Fields<'_> {
    fn array<const N: usize>(&mut self) -> Option<[u8; N]> {
        let head = self.0.get(..N)?.try_into().ok()?;
        self.0 = &self.0[N..];
        Some(head)
    }
    fn below(&mut self, limit: u8) -> Option<u8> {
        self.array::<1>().map(|b| b[0]).filter(|v| *v < limit)
    }
    fn bool(&mut self) -> Option<bool> {
        self.below(2).map(|v| v == 1)
    }
    fn u16(&mut self) -> Option<u16> {
        self.array().map(u16::from_le_bytes)
    }
    fn code(&mut self) -> Option<u16> {
        self.u16().filter(|c| *c < 256)
    }
    fn u32(&mut self) -> Option<u32> {
        self.array().map(u32::from_le_bytes)
    }
    fn i32(&mut self) -> Option<i32> {
        self.array().map(i32::from_le_bytes)
    }
    fn u64(&mut self) -> Option<u64> {
        self.array().map(u64::from_le_bytes)
    }
    fn finite(&mut self) -> Option<f64> {
        self.array().map(f64::from_le_bytes).filter(|v| v.is_finite())
    }
    fn fraction(&mut self) -> Option<f64> {
        self.finite().filter(|v| (0.0..=1.0).contains(v))
    }
}
