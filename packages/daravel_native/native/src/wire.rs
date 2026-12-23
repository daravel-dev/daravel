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
}

/// Run with `cargo kani`; the bound of each is the size of its array.
#[cfg(kani)]
mod proofs {
    use super::*;

    /// Any bytes, any place in them, any length asked for.
    #[kani::proof]
    fn a_read_stays_inside_and_moves_on_by_its_length() {
        let all: [u8; 12] = kani::any();
        let b = kani::slice::any_slice_of_array(&all);
        let at: usize = kani::any_where(|at| *at <= b.len());
        let n: usize = kani::any();
        let mut r = Reader { b, at };
        match r.take(n) {
            Some(s) => {
                assert!(n <= b.len() - at && s.len() == n && r.at == at + n);
                assert!(n == 0 || std::ptr::eq(s.as_ptr(), &b[at]));
            }
            None => assert!(n > b.len() - at && r.at == at),
        }
        assert!(r.left() == b.len() - r.at);
        kani::cover!(n > 0 && r.at == b.len());
        kani::cover!(n == usize::MAX);
    }

    /// Each number is what little endian says, or nothing was read.
    #[kani::proof]
    fn numbers_are_read_back() {
        let (a, b, c, d): (u8, u16, u32, u64) = kani::any();
        let mut all = [0; 15];
        all[0] = a;
        all[1..3].copy_from_slice(&b.to_le_bytes());
        all[3..7].copy_from_slice(&c.to_le_bytes());
        all[7..].copy_from_slice(&d.to_le_bytes());
        let len: usize = kani::any_where(|n| *n <= 15);
        let mut r = Reader::new(&all[..len]);
        let got = (|| Some((r.u8()?, r.u16()?, r.u32()?, r.u64()?)))();
        assert!(got == (len == 15).then_some((a, b, c, d)));
        assert!(r.at == [0, 1, 3, 7, 15].into_iter().rfind(|n| *n <= len).unwrap());
    }
}
