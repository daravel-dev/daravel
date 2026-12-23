//! The plain columns of a row as JSON, from their bytes: a pure function over
//! a result as the Dart drivers keep it (`ResultBuffer`: one buffer, two
//! offsets for each cell) and a plan that Dart made once for a model and a
//! statement. It stops at the first column that Dart has to write: one with
//! an accessor or a cast that is none of [forms], a value that does not have
//! the form the plan says, or one there is no room for.
//!
//! The plan, little endian, one entry for each column of the result:
//!
//! ```text
//! u8 form, u8 0, u16 n, n bytes written before the value (`,"text":`)
//! ```
use crate::wire::Reader;

/// What a column is and how it is written; `CellKind` in Dart has the rest.
pub mod forms {
    /// Not shown: nothing is written.
    pub const HIDDEN: u8 = 0;
    /// Dart writes it.
    pub const DART: u8 = 1;
    pub const TEXT: u8 = 2;
    /// Digits as they are: integers of MySQL's text protocol.
    pub const DIGITS: u8 = 3;
    pub const INT8: u8 = 4;
    pub const UINT8: u8 = 5;
    pub const INT16_BE: u8 = 6;
    pub const INT16_LE: u8 = 7;
    pub const UINT16_LE: u8 = 8;
    pub const INT32_BE: u8 = 9;
    pub const INT32_LE: u8 = 10;
    pub const UINT32_LE: u8 = 11;
    pub const INT64_BE: u8 = 12;
    pub const INT64_LE: u8 = 13;
    /// A date as `Y-m-d\TH:i:s.u\Z`, from its text (`Y-m-d`, or with
    /// ` H:i:s` and a fraction), from PostgreSQL's days or microseconds
    /// since 2000, or from MySQL's binary form.
    pub const DATE_TEXT: u8 = 14;
    pub const DATE_PG_DAYS: u8 = 15;
    pub const DATE_PG_MICROS: u8 = 16;
    pub const DATE_MYSQL: u8 = 17;
}

/// Writes the columns of a row from `from` on behind `at` bytes of `out`.
/// `cells` are the two offsets of each column of this row; a negative start
/// is NULL. Gives the column it stopped at (their number when all are
/// written) and the length of `out` then: a column is written whole, with
/// its key, or not at all.
pub fn columns(plan: &[u8], bytes: &[u8], cells: &[i32], from: usize, out: &mut [u8], at: usize) -> (usize, usize) {
    let mut out = To { b: out, at };
    let mut r = Reader::new(plan);
    let mut i = 0;
    while r.left() > 0 {
        let start = out.at;
        let done = (|| {
            let [form, _, n, m]: [u8; 4] = r.take(4)?.try_into().ok()?;
            let key = r.take(u16::from_le_bytes([n, m]) as usize)?;
            if i < from || form == forms::HIDDEN {
                return Some(());
            }
            if form == forms::DART {
                return None;
            }
            let (s, e) = (*cells.get(2 * i)?, *cells.get(2 * i + 1)?);
            out.put(key)?;
            if s < 0 {
                return out.put(b"null");
            }
            value(form, bytes.get(s as usize..usize::try_from(e).ok()?)?, &mut out)
        })();
        if done.is_none() {
            out.at = start;
            break;
        }
        i += 1;
    }
    (i, out.at)
}

/// A buffer that says when it is full.
struct To<'a> {
    b: &'a mut [u8],
    at: usize,
}

impl To<'_> {
    fn put(&mut self, b: &[u8]) -> Option<()> {
        let end = self.at.checked_add(b.len())?;
        self.b.get_mut(self.at..end)?.copy_from_slice(b);
        self.at = end;
        Some(())
    }
}

fn value(form: u8, b: &[u8], out: &mut To) -> Option<()> {
    let number = match form {
        forms::TEXT => return string(b, out),
        forms::DIGITS => {
            // As Dart reads them: no more than 18, and none in front that a
            // number does not write.
            let digits = b.strip_prefix(b"-").unwrap_or(b);
            if digits.is_empty()
                || digits.len() > 18
                || digits[0] == b'0' && b.len() > 1
                || !digits.iter().all(u8::is_ascii_digit)
            {
                return None;
            }
            return out.put(b);
        }
        forms::INT8 => i8::from_le_bytes(b.try_into().ok()?) as i64,
        forms::UINT8 => u8::from_le_bytes(b.try_into().ok()?) as i64,
        forms::INT16_BE => i16::from_be_bytes(b.try_into().ok()?) as i64,
        forms::INT16_LE => i16::from_le_bytes(b.try_into().ok()?) as i64,
        forms::UINT16_LE => u16::from_le_bytes(b.try_into().ok()?) as i64,
        forms::INT32_BE => i32::from_be_bytes(b.try_into().ok()?) as i64,
        forms::INT32_LE => i32::from_le_bytes(b.try_into().ok()?) as i64,
        forms::UINT32_LE => u32::from_le_bytes(b.try_into().ok()?) as i64,
        forms::INT64_BE => i64::from_be_bytes(b.try_into().ok()?),
        forms::INT64_LE => i64::from_le_bytes(b.try_into().ok()?),
        _ => return date(form, b, out),
    };
    int(number, out)
}

fn date(form: u8, b: &[u8], out: &mut To) -> Option<()> {
    match form {
        forms::DATE_TEXT => {
            // Anything else a date can look like is Dart's.
            let shape = |(c, t): (&u8, &u8)| if *t == b'0' { c.is_ascii_digit() } else { c == t };
            if (b.len() != 10 && b.len() < 19) || !b.iter().zip(b"0000-00-00 00:00:00").all(shape) {
                return None;
            }
            let two = |i: usize| (b[i] - b'0') as u32 * 10 + (b[i + 1] - b'0') as u32;
            let (h, mi, s) = if b.len() > 10 { (two(11), two(14), two(17)) } else { (0, 0, 0) };
            let mut us = 0;
            if b.len() > 19 {
                let frac = b[19..].strip_prefix(b".")?;
                if frac.is_empty() || frac.len() > 6 || !frac.iter().all(u8::is_ascii_digit) {
                    return None;
                }
                us = (0..6).fold(0, |v, i| v * 10 + frac.get(i).map_or(0, |c| (c - b'0') as u32));
            }
            iso([two(0) * 100 + two(2), two(5), two(8), h, mi, s, us], out)
        }
        forms::DATE_MYSQL => {
            let (&[y, z, mo, d], rest) = b.split_first_chunk::<4>()?;
            let (h, mi, s, us) = match rest {
                [] => (0, 0, 0, 0),
                [h, m, s] => (*h, *m, *s, 0),
                [h, m, s, u @ ..] => (*h, *m, *s, u32::from_le_bytes(u.try_into().ok()?)),
                _ => return None,
            };
            let y = u16::from_le_bytes([y, z]) as u32;
            iso([y, mo as u32, d as u32, h as u32, mi as u32, s as u32, us], out)
        }
        forms::DATE_PG_DAYS => pg(i32::from_be_bytes(b.try_into().ok()?) as i64, 0, out),
        forms::DATE_PG_MICROS => {
            let us = i64::from_be_bytes(b.try_into().ok()?);
            const DAY: i64 = 86_400_000_000;
            pg(us.div_euclid(DAY), us.rem_euclid(DAY) as u64, out)
        }
        _ => None,
    }
}

/// `days` since 2000-01-01 and `us` of the day.
fn pg(days: i64, us: u64, out: &mut To) -> Option<()> {
    // Infinity and years outside 1..9999 are Dart's.
    if !(-730_119..=2_921_939).contains(&days) {
        return None;
    }
    // Days since 0000-03-01 (Hinnant's civil_from_days).
    let z = days + 730_425;
    let era = z / 146_097;
    let doe = z % 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let mo = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + (mo <= 2) as i64;
    let s = (us / 1_000_000) as u32;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    iso([y as u32, mo as u32, d, s / 3600, s / 60 % 60, s % 60, (us % 1_000_000) as u32], out)
}

/// Writes year, month, day, hour, minute, second and microsecond, when they
/// are a moment of the calendar.
fn iso([y, mo, d, h, mi, s, us]: [u32; 7], out: &mut To) -> Option<()> {
    let days = match mo {
        2 if y % 4 == 0 && (y % 100 != 0 || y % 400 == 0) => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    };
    // The year 0 of a database is Dart's.
    let is_date = (1..=9999).contains(&y) && (1..=12).contains(&mo) && (1..=days).contains(&d);
    if !is_date || h > 23 || mi > 59 || s > 59 || us > 999_999 {
        return None;
    }
    let mut t = *b"\"0000-00-00T00:00:00.000000Z\"";
    let mut put = |at: usize, v: u32| {
        t[at] = b'0' + (v / 10) as u8;
        t[at + 1] = b'0' + (v % 10) as u8;
    };
    put(1, y / 100);
    put(3, y % 100);
    put(6, mo);
    put(9, d);
    put(12, h);
    put(15, mi);
    put(18, s);
    put(21, us / 10_000);
    put(23, us / 100 % 100);
    put(25, us % 100);
    out.put(&t)
}

fn int(v: i64, out: &mut To) -> Option<()> {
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
    out.put(&t[at..])
}

/// Whether JSON writes a byte of a string otherwise than as it is.
fn is_escaped(c: u8) -> bool {
    c < 0x20 || c == b'"' || c == b'\\'
}

/// The escapes of `dart:convert`: `\"`, `\\`, `\b \t \n \f \r`, `\u00xx`.
/// Text that is not UTF-8 is Dart's (it replaces the broken bytes), and so
/// is one with a byte order mark, which its value is without.
fn string(b: &[u8], out: &mut To) -> Option<()> {
    if out.b.len() - out.at < b.len() + 2 {
        return None;
    }
    if !b.is_ascii() && (b.starts_with(b"\xef\xbb\xbf") || std::str::from_utf8(b).is_err()) {
        return None;
    }
    out.put(b"\"")?;
    let mut rest = b;
    while !rest.is_empty() {
        // Whole blocks first: the compiler tests one at a time.
        let blocks = rest.as_chunks::<16>().0.iter().take_while(|c| !c.iter().fold(false, |e, c| e | is_escaped(*c)));
        let mut n = 16 * blocks.count();
        n += rest[n..].iter().take_while(|c| !is_escaped(**c)).count();
        out.put(&rest[..n])?;
        let Some(c) = rest.get(n) else { break };
        rest = &rest[n + 1..];
        const HEX: &[u8; 16] = b"0123456789abcdef";
        match *c {
            b'"' | b'\\' => out.put(&[b'\\', *c])?,
            8 => out.put(b"\\b")?,
            9 => out.put(b"\\t")?,
            10 => out.put(b"\\n")?,
            12 => out.put(b"\\f")?,
            13 => out.put(b"\\r")?,
            c => out.put(&[b'\\', b'u', b'0', b'0', HEX[(c >> 4) as usize], HEX[(c & 15) as usize]])?,
        }
    }
    out.put(b"\"")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn one(form: u8, b: &[u8]) -> Option<String> {
        let mut to = [0; 256];
        let mut out = To { b: &mut to, at: 0 };
        value(form, b, &mut out)?;
        let n = out.at;
        Some(String::from_utf8(to[..n].to_vec()).unwrap())
    }

    #[test]
    fn values() {
        use forms::*;
        assert_eq!(one(TEXT, b"a\"\\\n\x01\xc3\xa9").unwrap(), "\"a\\\"\\\\\\n\\u0001\u{e9}\"");
        assert_eq!(one(TEXT, b"0123456789abcdef0123\t").unwrap(), "\"0123456789abcdef0123\\t\"");
        assert_eq!(one(TEXT, b"\xff"), None);
        assert_eq!(one(TEXT, b"\xef\xbb\xbfa"), None);
        assert_eq!(one(INT64_BE, &i64::MIN.to_be_bytes()).unwrap(), "-9223372036854775808");
        assert_eq!(one(INT64_BE, &[1]), None);
        assert_eq!(one(DIGITS, b"-12").unwrap(), "-12");
        for no in [&b"1e5"[..], b"012", b"-0", b"", b"-", b"1234567890123456789"] {
            assert_eq!(one(DIGITS, no), None);
        }
        assert_eq!(one(DATE_TEXT, b"2026-01-02 03:04:05.12").unwrap(), "\"2026-01-02T03:04:05.120000Z\"");
        assert_eq!(one(DATE_TEXT, b"2026-01-02").unwrap(), "\"2026-01-02T00:00:00.000000Z\"");
        for no in [&b"0000-00-00 00:00:00"[..], b"0000-01-01", b"2026-02-29", b"2026-01-02 03:04:05.", b"2026-01-02 0"]
        {
            assert_eq!(one(DATE_TEXT, no), None);
        }
        assert_eq!(one(DATE_MYSQL, &[0xea, 7, 1, 2]).unwrap(), "\"2026-01-02T00:00:00.000000Z\"");
        assert_eq!(one(DATE_MYSQL, &[0xea, 7, 2, 30]), None);
        assert_eq!(one(DATE_PG_DAYS, &0i32.to_be_bytes()).unwrap(), "\"2000-01-01T00:00:00.000000Z\"");
        // 2024-02-29 23:59:59.000001 and the day before 2000.
        assert_eq!(
            one(DATE_PG_MICROS, &762_566_399_000_001i64.to_be_bytes()).unwrap(),
            "\"2024-02-29T23:59:59.000001Z\""
        );
        assert_eq!(one(DATE_PG_MICROS, &(-1i64).to_be_bytes()).unwrap(), "\"1999-12-31T23:59:59.999999Z\"");
        assert_eq!(one(DATE_PG_MICROS, &i64::MAX.to_be_bytes()), None);
        assert_eq!(
            one(DATE_PG_MICROS, &(-63_082_281_600_000_000i64).to_be_bytes()).unwrap(),
            "\"0001-01-01T00:00:00.000000Z\""
        );
    }

    /// Every text of one byte and of two, in every room: what `dart:convert`
    /// writes, or nothing.
    #[test]
    #[cfg_attr(miri, ignore = "a million texts")]
    fn every_short_text() {
        let plain = |b: &[u8]| -> Option<String> {
            let mut s = String::from("\"");
            for c in std::str::from_utf8(b).ok()?.chars() {
                match c {
                    '"' => s += "\\\"",
                    '\\' => s += "\\\\",
                    '\u{8}' => s += "\\b",
                    '\t' => s += "\\t",
                    '\n' => s += "\\n",
                    '\u{c}' => s += "\\f",
                    '\r' => s += "\\r",
                    c if c < ' ' => s += &format!("\\u{:04x}", c as u32),
                    c => s.push(c),
                }
            }
            Some(s + "\"")
        };
        for n in 0..=0x1_00ffu32 {
            let b = if n < 0x100 { vec![n as u8] } else { ((n - 0x100) as u16).to_le_bytes().to_vec() };
            let want = plain(&b);
            for room in 0..=15 {
                let mut to = [0; 15];
                let mut out = To { b: &mut to[..room], at: 0 };
                let done = string(&b, &mut out).is_some();
                let end = out.at;
                let fits = want.as_ref().is_some_and(|w| w.len() <= room);
                assert_eq!(done, fits, "{b:?} {room}");
                assert!(!done || &to[..end] == want.as_ref().unwrap().as_bytes(), "{b:?}");
            }
        }
    }

    /// Every day there is, against a calendar that goes on day by day.
    #[test]
    #[cfg_attr(miri, ignore = "3.6 million days")]
    fn every_day_of_postgres() {
        let (mut y, mut mo, mut d) = (1u32, 1u32, 1u32);
        for days in -730_119..=2_921_939i32 {
            let mut b = [0; 29];
            pg(days as i64, 0, &mut To { b: &mut b, at: 0 }).unwrap();
            let two = |i: usize| (b[i] - b'0') as u32 * 10 + (b[i + 1] - b'0') as u32;
            assert_eq!((two(1) * 100 + two(3), two(6), two(9)), (y, mo, d), "{days}");
            let leap = y % 4 == 0 && y % 100 != 0 || y % 400 == 0;
            let long = [31, 28 + leap as u32, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][mo as usize - 1];
            (y, mo, d) = match (mo, d) {
                (12, 31) => (y + 1, 1, 1),
                _ if d == long => (y, mo + 1, 1),
                _ => (y, mo, d + 1),
            };
        }
        assert_eq!((y, mo, d), (10_000, 1, 1));
        for days in [i32::MIN, -730_120, 2_921_940, i32::MAX] {
            assert_eq!(one(forms::DATE_PG_DAYS, &days.to_be_bytes()), None);
        }
    }

    #[test]
    fn stops_where_dart_goes_on() {
        let plan = [
            &[forms::TEXT, 0, 1, 0, b'a'][..],
            &[forms::HIDDEN, 0, 1, 0, b'h'],
            &[forms::DART, 0, 1, 0, b'b'],
            &[forms::TEXT, 0, 1, 0, b'c'],
        ]
        .concat();
        let (bytes, cells) = (b"xy", [0, 1, 0, 1, 0, 1, -1, 0]);
        let mut out = [0; 16];
        assert_eq!(columns(&plan, bytes, &cells, 0, &mut out, 1), (2, 5));
        assert_eq!(&out[..5], b"\0a\"x\"");
        assert_eq!(columns(&plan, bytes, &cells, 3, &mut out, 5), (4, 10));
        assert_eq!(&out[5..10], b"cnull");
        // No room: nothing of that column.
        assert_eq!(columns(&plan, bytes, &cells, 3, &mut out[..9], 5), (3, 5));
        // Offsets that do not fit the bytes, and too few of them.
        assert_eq!(columns(&plan, bytes, &[0, 9], 0, &mut out, 0), (0, 0));
        assert_eq!(columns(&plan, bytes, &[1, 0], 0, &mut out, 0), (0, 0));
        assert_eq!(columns(&plan, bytes, &[], 0, &mut out, 0), (0, 0));
    }
}

/// Run with `cargo kani`; the bound of each is the size of its arrays.
#[cfg(kani)]
mod proofs {
    use super::*;

    /// Any bytes MySQL sends as a date, of any length up to 12, are that date
    /// or Dart's: no overflow, no figure above 9.
    #[kani::proof]
    fn any_date_of_mysql_is_a_date_or_nothing() {
        let all: [u8; 12] = kani::any();
        let len: usize = kani::any_where(|n| *n <= 12);
        let mut b = [0u8; 29];
        let mut out = To { b: &mut b, at: 0 };
        if date(forms::DATE_MYSQL, &all[..len], &mut out).is_some() {
            assert!(matches!(len, 4 | 7 | 11));
            let y = u16::from_le_bytes([all[0], all[1]]) as u32;
            let two = |i: usize| (b[i] - b'0') as u32 * 10 + (b[i + 1] - b'0') as u32;
            assert!(two(1) * 100 + two(3) == y && two(6) == all[2] as u32 && two(9) == all[3] as u32);
        }
    }

    /// The figures of any number up to 16 bits say that number, and those of
    /// any other fit where they are written.
    #[kani::proof]
    #[kani::unwind(21)]
    fn a_number_is_written_as_it_is() {
        let v: i16 = kani::any();
        let mut b = [0u8; 20];
        let mut out = To { b: &mut b, at: 0 };
        assert!(int(v as i64, &mut out).is_some());
        let len = out.at;
        let digits = b[..len].strip_prefix(b"-").unwrap_or(&b[..len]);
        assert!((digits.len() < len) == (v < 0) && (1..=5).contains(&digits.len()));
        assert!(digits.iter().all(u8::is_ascii_digit) && (digits[0] != b'0' || digits.len() == 1));
        let n = digits.iter().fold(0i32, |n, c| n * 10 + (c - b'0') as i32);
        assert!(if v < 0 { -n } else { n } == v as i32);
    }

    #[kani::proof]
    #[kani::unwind(21)]
    fn the_longest_number_fits() {
        let mut b = [0u8; 20];
        let mut out = To { b: &mut b, at: 0 };
        assert!(int(kani::any(), &mut out).is_some() && out.at <= 20);
    }
}
