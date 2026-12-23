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
pub mod pipe;
pub mod wire;
