//! What a MySQL server sends, from the greeting on.
#![no_main]
#[path = "../check.rs"]
mod check;
use daravel_native::mysql::{Login, Session};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|b: &[u8]| {
    let Some((&cut, b)) = b.split_first() else { return };
    assert_eq!(run(b, b.len().max(1)), run(b, cut as usize + 1));
});

fn run(b: &[u8], step: usize) -> String {
    let mut s = Session::new(Login { user: "u".into(), password: "p".into(), database: "d".into() });
    let (mut kept, mut ev, mut out, mut said, mut asked) = (Vec::new(), Vec::new(), String::new(), Vec::new(), false);
    for part in b.chunks(step) {
        kept.extend_from_slice(part);
        // One packet at a time, so that the statements are asked at the
        // same place whatever way the bytes were cut.
        while let Some(h) = kept.get(..4) {
            let n = 4 + (h[0] as usize | (h[1] as usize) << 8 | (h[2] as usize) << 16);
            if kept.len() < n && n != 0xff_ffff + 4 {
                break;
            }
            match s.feed(&kept[..n.min(kept.len())], &mut ev) {
                Ok(n) => drop(kept.drain(..n)),
                Err(e) => return format!("{out}{:?}", e.message),
            }
            check::events(&ev, &mut out);
            ev.clear();
            if s.is_ready() && !asked {
                asked = true;
                s.query(7, b"select 1", &mut said).unwrap();
                s.prepare(8, b"select ?", &mut said).unwrap();
                s.execute(9, 1, 1, &[1, 1, 0, 0, 0, 0, 0, 0, 0], &mut said).unwrap();
            }
        }
    }
    out
}
