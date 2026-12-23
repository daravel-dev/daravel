### Fixed

- An `Http` request whose `timeout` runs out just as its connection opens is not sent. It was sent, although the caller already had the `ConnectionException` of the timeout.
