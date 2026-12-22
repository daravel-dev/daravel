### Fixed

- WebSockets: the ping timer (`pingInterval`, `REVERB_APP_ACTIVITY_TIMEOUT`) ends when the server closes the socket. After a client was refused in the middle of a session, for example because the coordinator was over capacity or the tables of `REVERB_SCALING_ENABLED` were missing, it ran on for up to two intervals and held the process that long after SIGTERM, until the stop limit ended it with a log line that named the application.
