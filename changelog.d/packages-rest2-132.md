### Fixed

- `daravel_reverb_client`: an encrypted channel no longer goes deaf after a reconnect. When the authorization of the lost connection answered after the one of the new connection, and the key had changed in between, the old key replaced the new one, and every event was dropped with a `DecryptionError` until the next reconnect.
- `daravel_reverb_client`: `connect()` right after `disconnect()`, without waiting for its future, opens a new connection. It did nothing while the old WebSocket was closing, and the client ended `disconnected`; while the client was reconnecting, it opened a connection that the running `disconnect()` then reported as `disconnected` and left open.
- `daravel_s3`: reading a file that is not there no longer hangs when the server stops in the middle of its 404 answer. It is a `ConnectionException` after the client's `timeout`, as for every other body; one that is cut off was the `HttpException` of `dart:io`, and is a `ConnectionException` too.
- `daravel_s3`: a `readStream` that goes quiet for the client's `timeout` ends after its error, and its connection is closed. With a plain `listen`, which goes on after an error, `onDone` never came and the connection stayed open; `getBytes`, `await for` and a streamed response were not affected.
- `daravel_s3`: URLs of the S3 disk leave out user info of `AWS_ENDPOINT` (`http://user:password@host`): `url`, `temporaryUrl`, `temporaryUploadUrl` and `temporaryUploadForm`. With the bucket in the host name, the requests of such a disk went to a wrong host.
- `daravel_livekit`: `RoomServiceClient` with 40 or more `retries` waits its 5 seconds at most before each. Past that the doubled wait overflowed: calls were sent again without a pause, or ended with a `RangeError`.

### Upgrade notes

- `daravel_reverb_client`: `Echo.connectionState` is `disconnected` as soon as `disconnect()` is called, and `onConnectionStateChange` says so then; both waited for the WebSocket to close. The future of `disconnect()` still ends when it is closed.
- Breaking: `daravel_s3` does not use user info in `AWS_ENDPOINT`, and `S3Client.endpoint` has none. Requests are signed with the access key and never sent it; only the URLs the disk makes carried it. For a public URL that needs it, set `AWS_URL`, which is used as it is.
