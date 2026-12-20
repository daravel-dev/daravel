### Added

- `REVERB_APP_MAX_PRESENCE_MEMBERS` (`BroadcastConfig.maxPresenceMembers`, 100 as Pusher Channels, `0` for no limit): a presence channel holds at most that many users. A new user past it is refused with `pusher:error` `4300` "Presence channel is full (at most N members)" and counted as `presence_limit` in `reverb_rejected_total`; the connection stays open, nobody hears of the refused user, and another connection of a member always joins (#152). The coordinator, the database (`DatabaseChannelState`) and Redis (`RedisChannelState`) channel states refuse it the same way; across several servers it is not a lock, so two users joining at once may both get the last place.

### Upgrade notes

- Breaking: a presence channel now holds at most 100 users by default, as on Pusher Channels (Laravel Reverb has no limit): the 101st user gets `pusher:error` `4300` instead of joining. An application with larger presence channels sets `REVERB_APP_MAX_PRESENCE_MEMBERS` to its size, or to `0` for no limit.
