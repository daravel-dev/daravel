//! What Dart writes for the core: from our own code, but a wrong length must
//! be an error and not a read beyond the buffer. Connects are left out: the
//! fuzzer would find addresses; and the record that panics.
#![no_main]
use daravel_native::core::{Core, PANIC};
use libfuzzer_sys::fuzz_target;
use std::time::Duration;

fuzz_target!(|b: &[u8]| {
    let mut at = 0;
    while let Some(head) = b.get(at..at + 8) {
        let word = |i: usize| u32::from_le_bytes([head[i], head[i + 1], head[i + 2], head[i + 3]]);
        if matches!(word(0), 5 | PANIC) {
            return;
        }
        at += (word(4) as usize).max(8);
    }
    let mut core = Core::new().unwrap();
    let mut to = vec![0; 1 << 12];
    core.turn(b, &mut to, Duration::ZERO);
});
