//! Any plan over any cells: no panic, and only offsets that hold are read.
#![no_main]
use daravel_native::json::{Source, rows};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|b: &[u8]| {
    let [cols, plan_len, cell_len, rest @ ..] = b else { return };
    let (plan, rest) = rest.split_at((*plan_len as usize).min(rest.len()));
    let (cells, bytes) = rest.split_at((*cell_len as usize & !3).min(rest.len() & !3));
    let cells: Vec<i32> = cells.chunks_exact(4).map(|c| i32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect();
    let source = || Source { bytes, cells: &cells, cols: *cols as usize };
    let mut out = Vec::new();
    let _ = rows(plan, &[source(), source()], &[&cells], 0, 4, &mut out);
});
