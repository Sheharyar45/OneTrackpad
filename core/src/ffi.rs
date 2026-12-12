//! C interface, declared in `include/onetrackpad.h`.
//!
//! Every function must be called from one thread at a time per endpoint.

use crate::{CloseReason, Endpoint, Event, Input, MAX_DATAGRAM};
use std::slice;

/// One input event, flattened. `kind` matches the first byte in `input.rs` and
/// says which of the other fields matter.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct OtInput {
    pub kind: u8,
    pub edge: u8,
    pub number: u8,
    pub phase: u8,
    pub momentum: u8,
    pub down: bool,
    pub repeat: bool,
    pub continuous: bool,
    pub ready: bool,
    pub code: u16,
    pub version: u16,
    pub session: u32,
    pub line_x: i32,
    pub line_y: i32,
    pub fixed_x: f64,
    pub fixed_y: f64,
    pub point_x: f64,
    pub point_y: f64,
    pub fraction: f64,
    pub flags: u64,
}

impl From<Input> for OtInput {
    fn from(input: Input) -> Self {
        let o = OtInput { kind: input.encode()[0], ..Default::default() };
        match input {
            Input::Enter { session, edge, fraction } => OtInput { session, edge, fraction, ..o },
            Input::Release { session } => OtInput { session, ..o },
            Input::Leave { session, fraction } => OtInput { session, fraction, ..o },
            Input::Button { number, down, flags } => OtInput { number, down, flags, ..o },
            Input::Scroll { line, fixed, point, continuous, phase, momentum, flags } => OtInput {
                line_x: line[0],
                line_y: line[1],
                fixed_x: fixed[0],
                fixed_y: fixed[1],
                point_x: point[0],
                point_y: point[1],
                continuous,
                phase,
                momentum,
                flags,
                ..o
            },
            Input::Key { code, down, repeat, flags } => OtInput { code, down, repeat, flags, ..o },
            Input::Modifiers { code, flags } => OtInput { code, flags, ..o },
            Input::Status { version, ready } => OtInput { version, ready, ..o },
        }
    }
}

impl OtInput {
    fn to_input(self) -> Option<Input> {
        let OtInput { session, edge, fraction, number, down, flags, continuous, phase, momentum, code, .. } = self;
        Some(match self.kind {
            1 => Input::Enter { session, edge, fraction },
            2 => Input::Release { session },
            3 => Input::Leave { session, fraction },
            4 => Input::Button { number, down, flags },
            5 => Input::Scroll {
                line: [self.line_x, self.line_y],
                fixed: [self.fixed_x, self.fixed_y],
                point: [self.point_x, self.point_y],
                continuous,
                phase,
                momentum,
                flags,
            },
            6 => Input::Key { code, down, repeat: self.repeat, flags },
            7 => Input::Modifiers { code, flags },
            8 => Input::Status { version: self.version, ready: self.ready },
            _ => return None,
        })
    }
}

#[repr(C)]
pub struct OtEvent {
    /// 1 connected, 2 motion, 3 input, 4 closed
    pub kind: u8,
    /// For closed: 1 could not connect, 2 timed out, 3 closed by the other side
    pub reason: u8,
    pub dx: f64,
    pub dy: f64,
    pub input: OtInput,
}

/// # Safety
/// `secret` must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn ot_connect(secret: *const u8, len: usize, now_us: u64) -> *mut Endpoint {
    Box::into_raw(Box::new(Endpoint::connect(slice::from_raw_parts(secret, len), now_us)))
}

/// # Safety
/// `secret` must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn ot_listen(secret: *const u8, len: usize) -> *mut Endpoint {
    Box::into_raw(Box::new(Endpoint::listen(slice::from_raw_parts(secret, len))))
}

/// # Safety
/// `e` must come from `ot_connect` or `ot_listen` and not be used again.
#[no_mangle]
pub unsafe extern "C" fn ot_free(e: *mut Endpoint) {
    if !e.is_null() {
        drop(Box::from_raw(e));
    }
}

/// # Safety
/// `e` must be live and `data` must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn ot_handle(e: *mut Endpoint, now_us: u64, data: *const u8, len: usize) -> bool {
    len > 0 && (*e).handle(now_us, slice::from_raw_parts(data, len))
}

/// Writes the next datagram to `out` and returns its length, or 0 if none.
///
/// # Safety
/// `e` must be live and `out` must have room for `OT_MAX_DATAGRAM` bytes.
#[no_mangle]
pub unsafe extern "C" fn ot_poll_transmit(e: *mut Endpoint, now_us: u64, out: *mut u8) -> usize {
    match (*e).poll_transmit(now_us) {
        Some(p) => {
            debug_assert!(p.len() <= MAX_DATAGRAM);
            std::ptr::copy_nonoverlapping(p.as_ptr(), out, p.len());
            p.len()
        }
        None => 0,
    }
}

/// # Safety
/// `e` must be live.
#[no_mangle]
pub unsafe extern "C" fn ot_next_timeout(e: *const Endpoint) -> u64 {
    (*e).next_timeout().unwrap_or(u64::MAX)
}

/// # Safety
/// `e` must be live.
#[no_mangle]
pub unsafe extern "C" fn ot_motion(e: *mut Endpoint, dx: f64, dy: f64) {
    (*e).motion(dx, dy);
}

/// Returns false if there is no connection or the event is not valid.
///
/// # Safety
/// `e` must be live and `input` must be readable.
#[no_mangle]
pub unsafe extern "C" fn ot_send(e: *mut Endpoint, input: *const OtInput) -> bool {
    let Some(bytes) = (*input).to_input().map(|i| i.encode()) else { return false };
    Input::decode(&bytes).is_some() && (*e).send(&bytes).is_ok()
}

/// Microseconds since the other side was last heard from, or 0 if not connected.
///
/// # Safety
/// `e` must be live.
#[no_mangle]
pub unsafe extern "C" fn ot_silence(e: *const Endpoint, now_us: u64) -> u64 {
    (*e).silence(now_us).unwrap_or(0)
}

/// Smoothed round trip in microseconds, or 0 if not known yet.
///
/// # Safety
/// `e` must be live.
#[no_mangle]
pub unsafe extern "C" fn ot_round_trip(e: *const Endpoint) -> u64 {
    (*e).round_trip().unwrap_or(0)
}

/// # Safety
/// `e` must be live.
#[no_mangle]
pub unsafe extern "C" fn ot_close(e: *mut Endpoint) {
    (*e).close();
}

/// Input that does not decode is skipped.
///
/// # Safety
/// `e` must be live and `out` must be writable.
#[no_mangle]
pub unsafe extern "C" fn ot_poll_event(e: *mut Endpoint, out: *mut OtEvent) -> bool {
    while let Some(event) = (*e).poll_event() {
        let mut o = OtEvent { kind: 0, reason: 0, dx: 0.0, dy: 0.0, input: OtInput::default() };
        match event {
            Event::Connected => o.kind = 1,
            Event::Motion { dx, dy } => (o.kind, o.dx, o.dy) = (2, dx, dy),
            Event::Input(b) => {
                let Some(input) = Input::decode(&b) else { continue };
                (o.kind, o.input) = (3, input.into());
            }
            Event::Closed(r) => {
                o.kind = 4;
                o.reason = match r {
                    CloseReason::HandshakeTimedOut => 1,
                    CloseReason::TimedOut => 2,
                    CloseReason::ByPeer => 3,
                };
            }
        }
        out.write(o);
        return true;
    }
    false
}
