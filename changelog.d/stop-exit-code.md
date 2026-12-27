### Changed

- `Application.serveWith` returns 1 when a worker isolate crashed while the server stopped, and with `APP_PROCESSES` when a process ended with an error of its own in the stop; it returned 0, although the log named the worker among `missing_workers`. A worker that is killed because `SHUTDOWN_TIMEOUT` is over does not count.
- On Linux `SIGHUP` stops a server as `SIGTERM` does: it answers what it has begun, releases what the providers opened and ends with 0. It ended the process at once. A server started under `nohup` goes on, and with `APP_PROCESSES` above 1 the signal is still the swap.

### Upgrade notes

- A `SIGHUP` sent to a server in a container, where it is process 1, had no effect before, since the system ignores a signal that such a process does not listen to; it stops the server now.
