use daravel_native::rows::{Event, Rows};

/// What Dart relies on: a full table of cells, each inside the bytes.
pub fn rows(r: &Rows) {
    assert_eq!(r.cells.len(), 2 * r.rows as usize * r.cols as usize);
    for c in r.cells.chunks_exact(2) {
        if c[0] != -1 {
            assert!(0 <= c[0] && c[0] <= c[1] && c[1] as usize <= r.bytes.len());
        }
    }
}

/// The events as text, to compare two ways of cutting the same bytes.
pub fn events(ev: &[Event], out: &mut String) {
    use std::fmt::Write;
    for e in ev {
        let _ = match e {
            Event::Send(b) => write!(out, "send {b:?};"),
            Event::Ready => write!(out, "ready;"),
            Event::Prepared { slot, id } => write!(out, "prepared {slot} {id};"),
            Event::Done { tag, outcome: Ok(r) } => {
                rows(r);
                write!(out, "{tag}: {:?} {:?} {};", r.cells, r.bytes, r.affected)
            }
            Event::Done { tag, outcome: Err(e) } => write!(out, "{tag}: {} {:?};", e.code, e.message),
        };
    }
}
