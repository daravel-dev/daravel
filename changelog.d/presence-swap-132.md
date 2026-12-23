### Fixed

- Presence channels with `REVERB_SCALING_ENABLED`: the members of a server that stops, or that a `SIGHUP` swap or a rolling restart replaces, leave with it. Redis or the database closed before most of its WebSockets had, so with the default settings most members stayed: the log said `could not leave`, the list held them for 30 more seconds, and clients on the other servers were never sent `member_removed`. The server now waits for its connections first, within the shutdown timeout, and no longer once Redis or the database fails.
- Without scaling, a rolling restart of the worker isolates no longer logs `could not leave ...: Coordinator channel closed`, and the members of an isolate are announced as each leaves, not when the isolate has ended.
