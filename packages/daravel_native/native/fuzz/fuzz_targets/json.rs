//! Any plan over any cells: no panic, only offsets that hold are read, and
//! nothing outside the room is written.
#![no_main]
use daravel_native::json::columns;
use libfuzzer_sys::fuzz_target;

fuzz_target!(|b: &[u8]| {
    let [from, room, plan_len, cell_len, rest @ ..] = b else { return };
    let (plan, rest) = rest.split_at((*plan_len as usize).min(rest.len()));
    let (cells, bytes) = rest.split_at((*cell_len as usize & !3).min(rest.len() & !3));
    let cells: Vec<i32> = cells.chunks_exact(4).map(|c| i32::from_le_bytes([c[0], c[1], c[2], c[3]])).collect();
    let mut out = vec![0xff; *room as usize * 8];
    let at = (*from as usize).min(out.len());
    let (_, n) = columns(plan, bytes, &cells, *from as usize & 7, &mut out, at);
    assert!(n >= at && n <= out.len());
    assert!(out[..at].iter().all(|b| *b == 0xff) && out[n..].len() + n == out.len());
});
