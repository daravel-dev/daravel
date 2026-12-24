impl Https {
    pub fn look(&self, now: Instant, to: &mut impl std::hash::Hasher) {
        use std::hash::Hash;
        let decoder = |d: &Decoder| match d {
            Decoder::Length(n) => *n,
            Decoder::Chunks(_) => unreachable!("the model sends no chunks"),
        };
        (&self.free, self.open, self.accepting, self.draining, self.next_id, self.upgraded, self.more).hash(to);
        for c in &self.list {
            let Some(c) = c else {
                0u8.hash(to);
                continue;
            };
            match &c.rx {
                Rx::Head(b, n) => (1u8, b, n).hash(to),
                Rx::Collect(all, d) => (2u8, &all.head, &all.body, decoder(d)).hash(to),
                Rx::Stream(d, n) => (3u8, decoder(d), n).hash(to),
                Rx::Busy(ahead) => (4u8, ahead).hash(to),
                Rx::Closing => 5u8.hash(to),
            }
            let flags = [c.keep_alive, c.http10, c.unread, c.tell, c.expects, c.served, c.ended, c.sends, c.refused];
            // What is over is over, however long.
            let left = [c.deadline, if c.out.is_empty() { now } else { c.stall }].map(|t| t.0.saturating_sub(now.0));
            (c.sock.0, c.tx as u8, c.id, c.out.look(), flags, left, c.end as u8).hash(to);
        }
    }

    pub fn holds(&self, id: u64) -> bool {
        self.list.iter().flatten().any(|c| c.id == id)
    }

    /// Whether something waits to be sent on this socket, if it is here.
    pub fn waits_to_send(&self, sock: u32) -> Option<bool> {
        self.list.iter().flatten().find(|c| c.sock.0 == sock).map(|c| !c.out.is_empty())
    }

    /// Whether what comes on this socket is, or goes on with, a request that
    /// Dart gets. Not while the last answer ends the connection, nor behind
    /// it, where a stop serves nothing more.
    pub fn listens_to(&self, sock: u32) -> bool {
        let is_it = |c: &&Conn| c.sock.0 == sock;
        self.list.iter().flatten().find(is_it).is_some_and(|c| c.id != 0 || matches!(c.rx, Rx::Head(..)))
    }

    /// Whether a stop reads this socket: nothing of a request is here yet.
    pub fn is_between(&self, sock: u32) -> bool {
        (0..self.list.len()).any(|k| self.between(k) && self.list[k].as_ref().is_some_and(|c| c.sock.0 == sock))
    }

    /// Each slot is used or free, once; the tokens of those in use.
    pub fn check(&self) -> Result<Vec<usize>, String> {
        let used: Vec<usize> = (0..self.list.len()).filter(|k| self.list[*k].is_some()).collect();
        let mut all = [&used[..], &self.free].concat();
        all.sort();
        if all != (0..self.list.len()).collect::<Vec<_>>() || used.len() != self.open {
            return Err(format!("slots of HTTP: {used:?} used, {:?} free, {} open", self.free, self.open));
        }
        Ok(used.iter().map(|k| Self::token(*k).0).collect())
    }
}
