//! Daravel's own native core: one event loop per isolate for HTTP/1.1 and
//! for the plain sockets of clients written in Dart, and a writer of JSON
//! from rows. Private to `package:daravel_native`; the ABI may change with
//! every release.
pub mod batch;
pub mod core;
pub mod ffi;
pub mod http;
pub mod http1;
pub mod json;
pub mod listener;
pub mod local;
pub mod pipe;
mod sync;
pub mod wire;

/// The scenes of the two threads and the system they run on; see
/// VERIFYING.md.
#[cfg(all(loom, test))]
#[path = "../loom/mod.rs"]
mod idle;
