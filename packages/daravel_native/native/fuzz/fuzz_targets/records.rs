//! What Dart writes for the core (statements, answers): from our own code,
//! but a wrong length must be an error and not a read beyond the buffer.
#![no_main]
use daravel_native::core::Core;
use libfuzzer_sys::fuzz_target;
use std::time::Duration;

fuzz_target!(|b: &[u8]| {
    let mut core = Core::new().unwrap();
    let mut to = vec![0; 1 << 12];
    core.turn(b, &mut to, Duration::ZERO);
});
