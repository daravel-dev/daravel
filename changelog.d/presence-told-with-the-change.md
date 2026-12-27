### Changed

- `package:daravel_redis`: that a user joined or left a presence channel is now published by the script that changes the list of members, in one step, and no more by the server after it. Each server's clients hear of the changes in the order they were made, also when a server loses Redis or dies right after one. That a user left reaches the clients of the user's own server through Redis too, while its connection to it is there. Channels with `REVERB_APP_MAX_PRESENCE_MEMBERS` tell who joined as before, and servers of 1.34 work beside those of this version.

### Fixed

- Presence channels on several servers with Redis: when a user left on one server and joined on another within the same moment, clients could hear `member_removed` last and show a list without somebody who was there.
