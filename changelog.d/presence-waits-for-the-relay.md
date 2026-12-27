### Added

- `ReconnectingRelay.away`, and `RedisSubscription.away` and `resumed` in `package:daravel_redis`: whether the connection that hears what other servers send is lost now, and an event each time it is back.

### Fixed

- A client that subscribed to a presence channel while its server had lost the connection to Redis that brings the messages of the other servers could get a list of members to which nothing was added of what happened before that connection was back. The subscription now waits until the server hears the others again, 5 seconds at most.
- A client that subscribed once more to a presence channel it was on could lose the `member_added` or `member_removed` that arrived while it waited for the new list of members: it was sent before the list, which did not have it yet. It comes after the list now, as for a first subscription.
