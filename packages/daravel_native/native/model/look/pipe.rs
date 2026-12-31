/// So much is heard of a peer that takes nothing more.
pub const ALLOWED: usize = PARTED;

impl Pipes {
    pub fn look(&self, now: Instant, to: &mut impl std::hash::Hasher) {
        use std::hash::Hash;
        self.adopted.hash(to);
        for p in &self.list {
            let Some(p) = p else {
                0u8.hash(to);
                continue;
            };
            let flags = [p.paused, p.deaf, p.unread, p.ended, p.shut, p.told, p.broken, p.parts, p.tell, p.adopted, p.local, p.watched, p.out.failed.is_some()];
            let state = match p.state {
                State::Connecting => 1u8,
                State::Open => 2,
                State::Closing => 3,
            };
            // The deadlines of one that is open are not looked at.
            let left = |t: Instant| if state == 2 { Duration::ZERO } else { t.0.saturating_sub(now.0) };
            (state, p.sock.0, p.id, p.out.look(), &p.ahead, p.late, flags, left(p.deadline), left(p.last)).hash(to);
        }
    }

    /// Each socket under its id, once; the tokens of those in use.
    pub fn check(&self) -> Result<Vec<usize>, String> {
        let used: Vec<usize> = (0..self.list.len()).filter(|k| self.list[*k].is_some()).collect();
        let of = |k: &usize| self.list[*k].as_ref().unwrap();
        let adopted = used.iter().filter(|k| of(k).adopted).count();
        if self.by_id.len() != used.len()
            || used.iter().any(|k| self.by_id.get(&of(k).id) != Some(k))
            || adopted != self.adopted
        {
            return Err(format!("sockets: {used:?} used, {:?} by id, {} adopted", self.by_id, self.adopted));
        }
        Ok(used.iter().map(|k| Self::token(*k).0).collect())
    }
}
