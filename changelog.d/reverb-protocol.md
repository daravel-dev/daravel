### Added

- Broadcasting: a client event (`client-*`, Echo's `whisper`) on a presence channel carries the `user_id` its sender joined with, as Laravel Reverb and Pusher send it.
- Broadcasting: `POST /apps/{id}/events` and `/batch_events` take `info` (`user_count,subscription_count`) and answer the counts of the channels, as Laravel Reverb does (`triggerBatch` and `trigger` of pusher-php-server with `['info' => ...]`). An `info` that is no text is a 422.
- Broadcasting: `GET /apps/{id}/channels?info=subscription_count` gives the number of connections on each channel; only `user_count` was known there.
- Broadcasting: `GET /apps/{id}/connections` answers how many connections are subscribed to a channel of the application, on every server, as Laravel Reverb does.
- Broadcasting: `POST /apps/{id}/users/{userId}/terminate_connections` closes the connections of a user who is on a presence channel, on every server (`terminateUserConnections` of pusher-php-server). As with Laravel Reverb the client connects again and has to be authorized again, so refuse the user first.

### Changed

- Broadcasting: a client event for a channel that the connection has not joined is answered with `pusher:error` `4009` "The client is not a member of the specified channel.", as by Laravel Reverb. It was dropped without a word.
