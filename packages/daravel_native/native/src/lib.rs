//! Daravel's native core (prototype, 1.33): HTTP/1.1, MySQL and PostgreSQL
//! on one event loop per isolate, on the isolate's own thread.
//!
//! `unsafe` is allowed in [ffi] alone. The parsers ([http1], [mysql],
//! [postgres], [json]) are functions of bytes with no socket and no clock,
//! each with a fuzz target in `fuzz/`.
#![deny(unsafe_code)]

pub mod core;
#[allow(unsafe_code)]
pub mod ffi;
pub mod http1;
pub mod json;
pub mod mysql;
mod pipe;
pub mod postgres;
pub mod rows;
pub mod wire;
