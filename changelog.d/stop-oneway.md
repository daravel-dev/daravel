### Changed

- `dart:io`: of the connections a server takes in when it stops, it serves the oldest as long as it keeps up and for half of the time that is left at most. Once it had to refuse a request for `HTTP_MAX_QUEUE_DELAY`, or that half is over, or the refusals need all the time there is (reckoned from what it cost to accept the connections), all others get their `503` with `Retry-After` at once. It went on for three quarters of the time and refused who was left in portions, and served and refused by turns while it was behind. In a storm more get a `503` than before, and the stop ends sooner; a burst it can serve is served whole on a busier machine than before.

### Fixed

- `dart:io`: a stop on a machine under heavy load answers all of the thousands that had connected. The refusals waited for their turn in a line, and the last of it was reset when `SHUTDOWN_TIMEOUT` was over: with 30 busy processes for each core some hundred of 2,500 clients heard nothing. Where the time is too short even for the refusals, that still happens, and the stop ends in time.
- `dart:io`: `SHUTDOWN_TIMEOUT` ends a stop also while the requests that arrived leave no turn to its timer, whenever their connections were made. In a test with 300 open connections whose requests came during the stop, one of 600 ms took 3.3 seconds.
