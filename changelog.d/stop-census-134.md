### Added

- The server ends every stop with one line that says what became of each connection that was open when the stop began, or came after that: answered, refused, idle, never used, gone, upgraded, or lost, and where (`dropped_waiting`, `dropped_unread`, `dropped_handling`, `write_failed`, `unresolved`). It is a `warning` when something was lost, and `info` otherwise. Until now a stop could lose hundreds of requests and said at most that its time was over. Under a supervisor it is one line for all workers, which names those that were killed or crashed before they could report; a worker that is restarted alone has a line of its own. On the native engine the line says `unknown` for what the library does not tell; Daravel's own core tells everything from its version 0.2.0 on. [Deployment](docs/guide/deployment.md#what-became-of-every-connection) explains each word and what to do about it.
- `ServerEngine.stopCensus` has the same numbers as a `StopCensus` once the server has stopped, for an application or a test that runs the server itself.

### Upgrade notes

- New public names: `StopCensus`, `ServerEngine.stopCensus`, `WorkerDrained.census` and, experimental as the rest of that interface, `ServerTransportCounted`, which a `ServerTransport` may implement on its listener to tell its connections, or what became of each. Nothing has to be changed for them.
- A log filter or an alert that counts lines at `warning` sees one more for each stop that lost a connection. A connection that a browser or a proxy had opened ahead and never used is no loss (`never_used`), unless the stop was forced, out of time or without a `drainGrace`: then nobody looked whether a request waits on it (`dropped_unread`).
