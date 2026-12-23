//! What [ffi] shares between its two threads, and what they wait on: that of
//! the system, or of Loom, which goes through the orders the two may run in
//! (VERIFYING.md). The code that uses it is the same.
//!
//! [ffi]: crate::ffi
#[cfg(not(all(loom, test)))]
mod real {
    pub use std::sync::atomic::{AtomicBool, Ordering};
    pub use std::sync::{Arc, Condvar, Mutex};
    pub use std::thread;
    pub use std::time::Instant;

    #[cfg(unix)]
    pub use ::libc;
    pub use mio::Waker;

    pub use crate::core::Core;
}
#[cfg(not(all(loom, test)))]
pub use real::*;

#[cfg(all(loom, test))]
pub use crate::idle::system::*;
