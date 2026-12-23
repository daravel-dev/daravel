//! What a PostgreSQL server sends, from the first message on.
#![no_main]
#[path = "../check.rs"]
mod check;
use daravel_native::postgres::{Login, Session};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|b: &[u8]| {
    let Some((&cut, b)) = b.split_first() else { return };
    let named = cut & 1 == 1;
    assert_eq!(run(b, b.len().max(1), named), run(b, cut as usize + 1, named));
});

fn run(b: &[u8], step: usize, named: bool) -> String {
    let login = Login { user: "u".into(), password: "p".into(), database: "d".into(), nonce: "n".into() };
    let mut s = Session::new(login, named);
    let (mut kept, mut ev, mut out, mut said, mut asked) = (Vec::new(), Vec::new(), String::new(), Vec::new(), false);
    for part in b.chunks(step) {
        kept.extend_from_slice(part);
        while let Some(h) = kept.get(..5) {
            let n = 1usize.saturating_add(u32::from_be_bytes([h[1], h[2], h[3], h[4]]) as usize);
            if kept.len() < n && n <= 1 << 20 {
                break;
            }
            match s.feed(&kept[..n.clamp(5, kept.len())], &mut ev) {
                Ok(n) => drop(kept.drain(..n)),
                Err(e) => return format!("{out}{:?}", e.message),
            }
            check::events(&ev, &mut out);
            ev.clear();
            if s.is_ready() && !asked {
                asked = true;
                s.query(7, b"select 1", 0, &[], &mut said).unwrap();
                s.query(8, b"select $1", 1, &[1, 1, 0, 0, 0, 0, 0, 0, 0], &mut said).unwrap();
            }
            if kept.len() >= 5 && n > 1 << 20 {
                return out;
            }
        }
    }
    out
}
