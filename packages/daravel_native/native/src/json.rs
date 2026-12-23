//! Rows straight to JSON: a pure function over the row form of [crate::rows]
//! and a plan that Dart made once per model and statement. Columns without a
//! cast, accessor or hook are written from their bytes; for the others Dart
//! hands over finished JSON in a buffer of its own ([RAW]).
//!
//! The plan, little endian, is a list of steps:
//!
//! ```text
//! cell     u8 1, u8 source, u8 form, u8 0, u32 column, u32 n, n bytes
//!          written before the value (`{"id":`, `,"text":`)
//! literal  u8 2, 0, 0, 0, u32 n, n bytes
//! related  u8 3, u8 0, u8 links, u8 0, u32 n, n bytes written before the
//!          value, u32 m, m bytes of steps for the row the link names;
//!          `null` when it is -1
//! ```
use crate::wire::Reader;

pub const TEXT: u8 = 0;
/// Digits as they are: integers of MySQL's text protocol.
pub const DIGITS: u8 = 1;
pub const INT64_LE: u8 = 2;
pub const INT64_BE: u8 = 3;
pub const INT32_LE: u8 = 4;
pub const INT32_BE: u8 = 5;
/// `Y-m-d H:i:s[.u]` as Laravel's ISO-8601 with six decimals and a Z.
pub const DATETIME_TEXT: u8 = 6;
/// MySQL's binary date and time.
pub const DATETIME_MYSQL: u8 = 7;
/// PostgreSQL's microseconds since 2000.
pub const TIMESTAMP_BE: u8 = 8;
/// JSON that Dart wrote.
pub const RAW: u8 = 9;

pub struct Source<'a> {
    pub bytes: &'a [u8],
    pub cells: &'a [i32],
    pub cols: usize,
}

impl<'a> Source<'a> {
    /// The bytes of a cell; `Some(None)` is NULL.
    fn cell(&self, row: usize, col: usize) -> Option<Option<&'a [u8]>> {
        if col >= self.cols {
            return None;
        }
        let i = row.checked_mul(self.cols)?.checked_add(col)?.checked_mul(2)?;
        let s = *self.cells.get(i)?;
        let e = *self.cells.get(i + 1)?;
        if s < 0 {
            return Some(None);
        }
        Some(Some(self.bytes.get(s as usize..usize::try_from(e).ok()?)?))
    }
}

/// Writes rows `from..to` of source 0, a comma between them. `None` when the
/// plan and the rows do not fit each other, or a value does not have the
/// form the plan says: Dart then writes the page itself.
pub fn rows(
    plan: &[u8],
    sources: &[Source],
    links: &[&[i32]],
    from: usize,
    to: usize,
    out: &mut Vec<u8>,
) -> Option<()> {
    for row in from..to {
        if row > from {
            out.push(b',');
        }
        steps(plan, sources, links, row, out, 0)?;
    }
    Some(())
}

fn steps(plan: &[u8], sources: &[Source], links: &[&[i32]], row: usize, out: &mut Vec<u8>, depth: u8) -> Option<()> {
    if depth > 8 {
        return None;
    }
    let mut r = Reader::new(plan);
    while r.left() > 0 {
        let h: [u8; 4] = r.take(4)?.try_into().ok()?;
        match h[0] {
            1 => {
                let col = r.u32()? as usize;
                let n = r.u32()? as usize;
                out.extend_from_slice(r.take(n)?);
                // Any source: what Dart prepared has a row for each row.
                value(h[2], sources.get(h[1] as usize)?.cell(row, col)?, out)?;
            }
            2 => {
                let n = r.u32()? as usize;
                out.extend_from_slice(r.take(n)?);
            }
            3 => {
                let n = r.u32()? as usize;
                out.extend_from_slice(r.take(n)?);
                let m = r.u32()? as usize;
                let inner = r.take(m)?;
                match *links.get(h[2] as usize)?.get(row)? {
                    ..0 => out.extend_from_slice(b"null"),
                    to => steps(inner, sources, links, to as usize, out, depth + 1)?,
                }
            }
            _ => return None,
        }
    }
    Some(())
}

fn value(form: u8, cell: Option<&[u8]>, out: &mut Vec<u8>) -> Option<()> {
    let Some(b) = cell else {
        out.extend_from_slice(b"null");
        return Some(());
    };
    match form {
        TEXT => return string(b, out),
        DIGITS => {
            let digits = b.strip_prefix(b"-").unwrap_or(b);
            if digits.is_empty() || !digits.iter().all(u8::is_ascii_digit) {
                return None;
            }
            out.extend_from_slice(b);
        }
        INT64_LE => int(i64::from_le_bytes(b.try_into().ok()?), out),
        INT64_BE => int(i64::from_be_bytes(b.try_into().ok()?), out),
        INT32_LE => int(i32::from_le_bytes(b.try_into().ok()?) as i64, out),
        INT32_BE => int(i32::from_be_bytes(b.try_into().ok()?) as i64, out),
        DATETIME_TEXT => {
            // The zero date and anything else that is no date is Dart's.
            let shape = |(c, t): (&u8, &u8)| if *t == b'0' { c.is_ascii_digit() } else { c == t };
            if b.len() < 19 || b[..4] == *b"0000" || !b.iter().zip(b"0000-00-00 00:00:00").all(shape) {
                return None;
            }
            let frac = if b.len() == 19 { &b""[..] } else { b[19..].strip_prefix(b".")? };
            if frac.len() > 6 || !frac.iter().all(u8::is_ascii_digit) {
                return None;
            }
            out.push(b'"');
            out.extend_from_slice(&b[..10]);
            out.push(b'T');
            out.extend_from_slice(&b[11..19]);
            let mut f = *b".000000Z\"";
            f[1..1 + frac.len()].copy_from_slice(frac);
            out.extend_from_slice(&f);
        }
        DATETIME_MYSQL => {
            let (&[y, z, mo, d], rest) = b.split_first_chunk::<4>()?;
            let (h, mi, s, us) = match rest {
                [] => (0, 0, 0, 0),
                [h, m, s] => (*h, *m, *s, 0),
                [h, m, s, u @ ..] => (*h, *m, *s, u32::from_le_bytes(u.try_into().ok()?)),
                _ => return None,
            };
            let y = u16::from_le_bytes([y, z]) as u32;
            if y == 0
                || y > 9999
                || !(1..=12).contains(&mo)
                || !(1..=31).contains(&d)
                || h > 23
                || mi > 59
                || s > 59
                || us > 999_999
            {
                return None;
            }
            iso(y, mo as u32, d as u32, h as u32, mi as u32, s as u32, us, out);
        }
        TIMESTAMP_BE => {
            let us = i64::from_be_bytes(b.try_into().ok()?);
            // Infinity and years outside 1..9999 are Dart's.
            if !(-63_082_281_600_000_000..252_455_616_000_000_000).contains(&us) {
                return None;
            }
            let (days, rest) = (us.div_euclid(86_400_000_000), us.rem_euclid(86_400_000_000) as u64);
            // Days since 0000-03-01 (Hinnant's civil_from_days).
            let z = days + 730_425;
            let era = z.div_euclid(146_097);
            let doe = z.rem_euclid(146_097);
            let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
            let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
            let mp = (5 * doy + 2) / 153;
            let d = doy - (153 * mp + 2) / 5 + 1;
            let mo = if mp < 10 { mp + 3 } else { mp - 9 };
            let y = yoe + era * 400 + (mo <= 2) as i64;
            let s = rest / 1_000_000;
            iso(
                y as u32,
                mo as u32,
                d as u32,
                (s / 3600) as u32,
                (s / 60 % 60) as u32,
                (s % 60) as u32,
                (rest % 1_000_000) as u32,
                out,
            );
        }
        RAW => out.extend_from_slice(b),
        _ => return None,
    }
    Some(())
}

#[allow(clippy::too_many_arguments)]
fn iso(y: u32, mo: u32, d: u32, h: u32, mi: u32, s: u32, us: u32, out: &mut Vec<u8>) {
    let mut t = *b"\"0000-00-00T00:00:00.000000Z\"";
    let mut put = |at: usize, n: usize, mut v: u32| {
        for i in (at..at + n).rev() {
            t[i] = b'0' + (v % 10) as u8;
            v /= 10;
        }
    };
    put(1, 4, y);
    put(6, 2, mo);
    put(9, 2, d);
    put(12, 2, h);
    put(15, 2, mi);
    put(18, 2, s);
    put(21, 6, us);
    out.extend_from_slice(&t);
}

fn int(v: i64, out: &mut Vec<u8>) {
    let mut t = [0u8; 20];
    let mut at = 20;
    let mut n = v.unsigned_abs();
    loop {
        at -= 1;
        t[at] = b'0' + (n % 10) as u8;
        n /= 10;
        if n == 0 {
            break;
        }
    }
    if v < 0 {
        at -= 1;
        t[at] = b'-';
    }
    out.extend_from_slice(&t[at..]);
}

/// The escapes of `dart:convert`: `\"`, `\\`, `\b \t \n \f \r`, `\u00xx`.
/// Text that is not UTF-8 is Dart's (it replaces the broken bytes).
fn string(b: &[u8], out: &mut Vec<u8>) -> Option<()> {
    if !b.is_ascii() {
        std::str::from_utf8(b).ok()?;
    }
    out.push(b'"');
    let mut from = 0;
    for (i, c) in b.iter().enumerate() {
        if *c >= 0x20 && *c != b'"' && *c != b'\\' {
            continue;
        }
        out.extend_from_slice(&b[from..i]);
        from = i + 1;
        out.push(b'\\');
        match *c {
            b'"' | b'\\' => out.push(*c),
            8 => out.push(b'b'),
            9 => out.push(b't'),
            10 => out.push(b'n'),
            12 => out.push(b'f'),
            13 => out.push(b'r'),
            c => {
                out.extend_from_slice(b"u00");
                out.push(b"0123456789abcdef"[(c >> 4) as usize]);
                out.push(b"0123456789abcdef"[(c & 15) as usize]);
            }
        }
    }
    out.extend_from_slice(&b[from..]);
    out.push(b'"');
    Some(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn one(form: u8, b: &[u8]) -> Option<String> {
        let mut out = Vec::new();
        value(form, Some(b), &mut out)?;
        Some(String::from_utf8(out).unwrap())
    }

    #[test]
    fn values() {
        assert_eq!(one(TEXT, b"a\"\\\n\x01\xc3\xa9").unwrap(), "\"a\\\"\\\\\\n\\u0001\u{e9}\"");
        assert_eq!(one(TEXT, b"\xff"), None);
        assert_eq!(one(INT64_BE, &i64::MIN.to_be_bytes()).unwrap(), "-9223372036854775808");
        assert_eq!(one(DIGITS, b"-12").unwrap(), "-12");
        assert_eq!(one(DIGITS, b"1e5"), None);
        assert_eq!(one(DATETIME_TEXT, b"2026-01-02 03:04:05.12").unwrap(), "\"2026-01-02T03:04:05.120000Z\"");
        assert_eq!(one(DATETIME_TEXT, b"0000-00-00 00:00:00"), None);
        assert_eq!(one(DATETIME_MYSQL, &[0xea, 7, 1, 2]).unwrap(), "\"2026-01-02T00:00:00.000000Z\"");
        assert_eq!(one(TIMESTAMP_BE, &0i64.to_be_bytes()).unwrap(), "\"2000-01-01T00:00:00.000000Z\"");
        // 2024-02-29 23:59:59.000001 and the day before 2000.
        assert_eq!(
            one(TIMESTAMP_BE, &762_566_399_000_001i64.to_be_bytes()).unwrap(),
            "\"2024-02-29T23:59:59.000001Z\""
        );
        assert_eq!(one(TIMESTAMP_BE, &(-1i64).to_be_bytes()).unwrap(), "\"1999-12-31T23:59:59.999999Z\"");
        assert_eq!(one(TIMESTAMP_BE, &i64::MAX.to_be_bytes()), None);
        assert_eq!(
            one(TIMESTAMP_BE, &(-63_082_281_600_000_000i64).to_be_bytes()).unwrap(),
            "\"0001-01-01T00:00:00.000000Z\""
        );
    }
}
