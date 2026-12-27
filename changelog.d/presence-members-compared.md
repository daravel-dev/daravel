### Added

- `REVERB_SCALING_RECONCILE` (`30s`; `0` for never, `BroadcastConfig.scalingReconcile`): how often a server compares the members of the presence channels it has clients on with what it told those clients.

### Upgrade notes

- With `REVERB_SCALING_ENABLED` each worker isolate now reads the members of the presence channels it has clients on every 30 seconds, one read for up to 100 channels with up to 10,000 members together (or one larger channel), spread over that time. `REVERB_SCALING_RECONCILE` sets another time, and `0` turns it off.
- A `ChannelState` of your own (`PusherServer(state:)`) with a relay is asked for a new operation, `members`: `{'channels': [...]}`, answered by channel with `{'members': {userId: userInfo}, 'silent': [userId, ...]}`, or with null when it cannot tell now. One that refuses it is told of once in the log, and its clients are told what they were told before.
- `ReconnectingRelay` is a new public name in `package:daravel/daravel.dart`: a `BroadcastRelay` whose connection can be lost, and that says so when it is back.

### Fixed

- Presence channels on several servers joined by `REVERB_SCALING_ENABLED`, through Redis or the database: a client whose list of members was wrong, because the message that somebody joined or left was lost or overtook another one, showed it until the next change or until it subscribed again. Each server now compares, twice a minute, the members of its presence channels with what it told its clients, and sends those who show something else the missing `member_added` or `member_removed`. A client that shows what is so gets nothing.
