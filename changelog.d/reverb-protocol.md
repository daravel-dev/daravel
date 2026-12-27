### Added

- Broadcasting: a client event (`client-*`, Echo's `whisper`) on a presence channel carries the `user_id` its sender joined with, as Laravel Reverb and Pusher send it.

### Changed

- Broadcasting: a client event for a channel that the connection has not joined is answered with `pusher:error` `4009` "The client is not a member of the specified channel.", as by Laravel Reverb. It was dropped without a word.
