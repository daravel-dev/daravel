impl Queue {
    /// Who waits, by token.
    pub fn tokens(&self) -> Vec<usize> {
        let mut all: Vec<_> = self.within.keys().copied().collect();
        all.sort();
        all
    }
    /// The order in which they come, without the numbers of the places.
    pub fn look(&self, to: &mut impl std::hash::Hasher) {
        use std::hash::Hash;
        for lane in &self.lanes {
            let all: Vec<_> = lane.iter().map(|(t, place)| (*t, self.within.get(t) == Some(place))).collect();
            all.hash(to);
        }
        (self.tokens(), self.next).hash(to);
    }
}

impl Batch {
    pub fn look(&self, to: &mut impl std::hash::Hasher) {
        use std::hash::Hash;
        self.b[self.taken..].hash(to);
    }
}

impl Out {
    pub fn look(&self) -> &[u8] {
        &self.b[self.sent..]
    }
}
