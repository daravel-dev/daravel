### Changed

- An event published to a presence channel is read once in each isolate instead of once for each connection (#152): the Pusher server decoded its JSON, and copied it, for every member, to see whether it says that a member joined or left. The larger the event, the more CPU this saves.
