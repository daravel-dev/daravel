//! Request heads and chunked bodies: no panic, spans inside the input, and
//! the same body whatever way the bytes are cut.
#![no_main]
use daravel_native::http1::{Chunked, head, head_end};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|b: &[u8]| {
    let Some((&cut, b)) = b.split_first() else { return };
    if let Ok(Some(end)) = head_end(b, 0) {
        assert!(end <= b.len());
        if let Ok(h) = head(&b[..end], 100) {
            assert!(h.len <= end && h.headers.len() <= 100);
            assert!(!h.method.is_empty() && h.method.end <= end && h.target.end <= end);
            for (name, value) in &h.headers {
                assert!(name.end <= value.start && value.end <= end);
                // What Dart writes into a log or a header again.
                assert!(!b[value.clone()].iter().any(|c| matches!(c, b'\r' | b'\n' | 0)));
            }
        }
    }
    let whole = body(b, b.len().max(1));
    let parts = body(b, cut as usize + 1);
    assert_eq!(whole, parts);
});

fn body(b: &[u8], step: usize) -> Result<(Vec<u8>, bool), u16> {
    let (mut c, mut out, mut kept) = (Chunked::default(), Vec::new(), Vec::new());
    for part in b.chunks(step) {
        kept.extend_from_slice(part);
        let (n, done) = c.feed(&kept, &mut out)?;
        assert!(n <= kept.len() && out.len() <= b.len());
        kept.drain(..n);
        if done {
            return Ok((out, true));
        }
    }
    Ok((out, false))
}
