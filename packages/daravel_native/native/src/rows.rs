//! The result of one statement in the form the database and model lanes
//! agreed on: the cells back to back in one buffer, and a table of where
//! each starts and ends. Nothing per row, nothing per cell.

/// The largest result that is collected; offsets are 32 bits wide.
pub const MAX_RESULT: usize = 1 << 30;

#[derive(Default, Debug)]
pub struct Rows {
    /// One byte for the protocol (0 text, 1 MySQL binary, 2 PostgreSQL),
    /// then per column: u16 name length, name, and the type fields.
    pub defs: Vec<u8>,
    pub cols: u32,
    pub rows: u32,
    /// Start and end in `bytes` of each cell; a start of -1 is NULL.
    pub cells: Vec<i32>,
    pub bytes: Vec<u8>,
    pub affected: u64,
    pub insert_id: u64,
}

impl Rows {
    /// Room for `more` bytes, or an error for a result that is too large.
    pub fn room(&self, more: usize) -> Result<i32, String> {
        let at = self.bytes.len();
        if at + more > MAX_RESULT {
            return Err(format!("the result is larger than {MAX_RESULT} bytes"));
        }
        Ok(at as i32)
    }
    pub fn null(&mut self) {
        self.cells.extend_from_slice(&[-1, -1]);
    }
    pub fn cell(&mut self, start: i32, end: i32) {
        self.cells.extend_from_slice(&[start, end]);
    }
}

#[derive(Debug)]
pub struct DbError {
    /// The server's number (MySQL), 0 otherwise.
    pub code: u32,
    pub sqlstate: [u8; 5],
    pub message: Vec<u8>,
    /// Said by the server, not by this client.
    pub server: bool,
}

impl DbError {
    pub fn client(message: impl Into<String>) -> Self {
        DbError { code: 0, sqlstate: *b"00000", message: message.into().into_bytes(), server: false }
    }
}

pub type Outcome = Result<Rows, DbError>;

/// What reading a server's bytes led to.
#[derive(Debug)]
pub enum Event {
    /// Bytes to send (the login).
    Send(Vec<u8>),
    /// The login is done; statements may be sent.
    Ready,
    /// The statement in slot `slot` has the id `id` on the server.
    Prepared { slot: u64, id: u32 },
    /// The answer to the statement submitted as `tag`.
    Done { tag: u64, outcome: Outcome },
}
