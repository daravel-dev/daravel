### Fixed

- `HTTP_MAX_IN_FLIGHT` on the native engine no longer refuses requests of one batch that would not have been in flight at the same time. With a limit of 32 the 33rd that had been read at once got a `503`, also where each of them only asked SQLite and was done within that turn of the event loop. Those beyond the limit wait for the next turn now, in the order they came. They are refused if as many are in flight then, or if they have waited too long by `HTTP_MAX_QUEUE_DELAY`. A health probe that was read with them does not count against them.
