//! C interface, declared in `include/onetrackpad.h`.
//!
//! Every function must be called from one thread at a time per endpoint.

use crate::{CloseReason, Endpoint, Event, MAX_DATAGRAM, MAX_EVENT};
use std::slice;

#[repr(C)]
pub struct OtEvent {
    /// 1 connected, 2 motion, 3 input, 4 closed
    pub kind: u8,
    /// For closed: 1 could not connect, 2 timed out, 3 closed by the other side
    pub reason: u8,
    pub len: u16,
    pub dx: f64,
    pub dy: f64,
    pub data: [u8; MAX_EVENT + 1],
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

/// # Safety
/// `e` must be live and `data` must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn ot_send(e: *mut Endpoint, data: *const u8, len: usize) -> bool {
    len > 0 && (*e).send(slice::from_raw_parts(data, len)).is_ok()
}

/// # Safety
/// `e` must be live.
#[no_mangle]
pub unsafe extern "C" fn ot_close(e: *mut Endpoint) {
    (*e).close();
}

/// # Safety
/// `e` must be live and `out` must be writable.
#[no_mangle]
pub unsafe extern "C" fn ot_poll_event(e: *mut Endpoint, out: *mut OtEvent) -> bool {
    let Some(event) = (*e).poll_event() else { return false };
    let mut o = OtEvent { kind: 0, reason: 0, len: 0, dx: 0.0, dy: 0.0, data: [0; MAX_EVENT + 1] };
    match event {
        Event::Connected => o.kind = 1,
        Event::Motion { dx, dy } => (o.kind, o.dx, o.dy) = (2, dx, dy),
        Event::Input(b) => {
            o.kind = 3;
            o.len = b.len() as u16;
            o.data[..b.len()].copy_from_slice(&b);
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
    true
}
