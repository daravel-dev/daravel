### Fixed

- `daravel_medialibrary`: the queued conversions of an upload wait for the transaction its media row is in, and for no other. An upload inside a transaction on another connection (`DB.transaction(..., connection: 'legacy')`) that rolls back keeps its row and files, so its conversions are made too.
