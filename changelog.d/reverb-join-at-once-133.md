### Fixed

- Presence channels with `REVERB_SCALING_ENABLED`: a user whose first two connections (two tabs, two devices) join at the same moment is announced with `member_added`. Each saw the other and took itself for the second one, so the clients on the channel were told of neither.
