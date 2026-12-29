### Fixed

- `Response.sse`: a client cut off for being slow holds nothing any more. The events queued for it are dropped at once, where they stayed until it took them: it gets the rest of the event it is taking, then `retry: 1000`. On `dart:io` its connection is closed when it takes nothing for a second more (30 seconds where the system does not tell which bytes arrived, which only Linux does); one that reads slowly but steadily gets that event whole.

### Upgrade notes

- `Response.sse`: a client that was cut off for being slow and reads on no longer gets the events that waited for it before `retry: 1000`. Where none may be missed, send an `id` with each event and resume from `Last-Event-ID` when it reconnects.
