impl Core {
    /// All that the next step can depend on.
    pub fn look(&self, to: &mut impl std::hash::Hasher) {
        use std::hash::Hash;
        // `now` is set anew by each turn, but a deadline is reckoned from it.
        let now = Instant::now();
        self.http.look(now, to);
        self.pipes.look(now, to);
        self.batch.look(to);
        self.queue.look(to);
        now.0.saturating_sub(self.ticked.0).min(TICK).hash(to);
    }

    /// Whether the client of a request is there.
    pub fn holds(&self, id: u64) -> bool {
        self.http.holds(id)
    }

    pub fn waits_to_send(&self, sock: u32) -> Option<bool> {
        self.http.waits_to_send(sock)
    }

    pub fn listens_to(&self, sock: u32) -> bool {
        self.http.listens_to(sock)
    }

    pub fn is_between(&self, sock: u32) -> bool {
        self.http.is_between(sock)
    }

    /// Slots, and that only who is there waits in the queue.
    pub fn check(&self) -> Result<(), String> {
        let mut there = self.http.check()?;
        there.extend(self.pipes.check()?);
        match self.queue.tokens().iter().find(|t| !there.contains(t)) {
            Some(t) => Err(format!("token {t} waits in the queue, and nobody has it")),
            None => Ok(()),
        }
    }
}
