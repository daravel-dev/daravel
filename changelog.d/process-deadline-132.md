### Fixed

- `Process.run`: `timeout` covers the whole command. A command that did not read its `input`, or left a process behind that held its output open, kept the call waiting for ever. Output that is not UTF-8 no longer fails the call or ends in an unhandled error: such bytes become `�` (U+FFFD), and `Process.pipe` hands them to the next command unchanged. An error thrown by `onOutput` ends the command and is thrown by the call.

### Upgrade notes

- Breaking: `Process.run`, `pipe` and `pool` return one second after the command has ended and its output gone silent, also when a process it left in the background holds the output open; what that process writes later is not read, and its next write fails. Send its output to a file, or let the command wait for it. A `timeout` that was too short for reading all of the output now ends the call.
