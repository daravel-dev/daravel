//! Checked reading of little-endian records. Every length that comes from
//! outside (Dart's submissions, a peer's bytes) goes through [Reader], which
//! answers `None` instead of reading past the end.

pub struct Reader<'a> {
    b: &'a [u8],
    pub at: usize,
}

impl<'a> Reader<'a> {
    pub fn new(b: &'a [u8]) -> Self {
        Reader { b, at: 0 }
    }
    pub fn left(&self) -> usize {
        self.b.len() - self.at
    }
    pub fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        let end = self.at.checked_add(n)?;
        let s = self.b.get(self.at..end)?;
        self.at = end;
        Some(s)
    }
    fn array<const N: usize>(&mut self) -> Option<[u8; N]> {
        self.take(N)?.try_into().ok()
    }
    pub fn u8(&mut self) -> Option<u8> {
        self.array::<1>().map(|a| a[0])
    }
    pub fn u16(&mut self) -> Option<u16> {
        self.array().map(u16::from_le_bytes)
    }
    pub fn u32(&mut self) -> Option<u32> {
        self.array().map(u32::from_le_bytes)
    }
    pub fn u64(&mut self) -> Option<u64> {
        self.array().map(u64::from_le_bytes)
    }
    pub fn be_u16(&mut self) -> Option<u16> {
        self.array().map(u16::from_be_bytes)
    }
    pub fn be_u32(&mut self) -> Option<u32> {
        self.array().map(u32::from_be_bytes)
    }
    /// The bytes up to a NUL, which is skipped.
    pub fn cstr(&mut self) -> Option<&'a [u8]> {
        let rest = self.b.get(self.at..)?;
        let n = memchr::memchr(0, rest)?;
        self.at += n + 1;
        Some(&rest[..n])
    }
    pub fn rest(&mut self) -> &'a [u8] {
        let s = &self.b[self.at..];
        self.at = self.b.len();
        s
    }
}

/// One parameter of a query as Dart sends it: a tag and a value.
pub enum Param<'a> {
    Null,
    Int(i64),
    Double(f64),
    Text(&'a [u8]),
    Bytes(&'a [u8]),
}

/// The next parameter of `r`; `None` when the record is broken.
pub fn param<'a>(r: &mut Reader<'a>) -> Option<Param<'a>> {
    Some(match r.u8()? {
        0 => Param::Null,
        1 => Param::Int(r.u64()? as i64),
        2 => Param::Double(f64::from_bits(r.u64()?)),
        3 => {
            let n = r.u32()? as usize;
            Param::Text(r.take(n)?)
        }
        4 => {
            let n = r.u32()? as usize;
            Param::Bytes(r.take(n)?)
        }
        _ => return None,
    })
}
