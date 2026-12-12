//! Input transport for OneTrackpad.
//!
//! Pointer movement and input events travel over UDP so that one lost packet
//! never holds up the ones behind it. The rule that makes this simple:
//!
//! > Every data packet carries the sender's full unconfirmed state.
//!
//! Movement is sent as a running total and events (clicks, keys, scrolling) are
//! repeated until confirmed, each tagged with the total at which it happened.
//! So any single packet brings the receiver up to date, in order, and older
//! packets can simply be thrown away. That also makes replay protection a
//! single comparison: packet numbers must only ever go up.
//!
//! The crate does no I/O and never reads a clock. Callers pass in datagrams and
//! the time, which lets the tests run the protocol through a simulated network.

pub mod endpoint;
pub mod ffi;
pub mod input;
pub mod packet;

pub use endpoint::{CloseReason, Endpoint, Event, Micros, SendError};
pub use input::Input;

/// Largest datagram ever produced. Fits any ordinary link without fragmenting.
pub const MAX_DATAGRAM: usize = 1200;
/// Largest single input event.
pub const MAX_EVENT: usize = 255;
