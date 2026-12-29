### Fixed

- `SseStateChannel`: a listener that publishes again on each event lets other work of the isolate run after 1,000 of them also when it began with the snapshot, or when its subscription is paused in between (`await for`). It kept the event loop to itself until it stopped publishing (issue #966).
- `SseStateChannel`: a subscriber that stops reading before it got the snapshot is held one frame per event name, the latest, as the guide says. It was held the snapshot and a later frame beside it (issue #966).
- `SseStateChannel`: the timer of a throttled change sends that change or a later one of the same period only. In a zone that hands timers on late, one that was already over could send the change waiting for the next period early (issue #966).
- `SseStateChannel`: when a publish that waited behind another one fails (a `changeKey` whose `==` throws), the error goes to the zone it was published in, so to the request or job it belongs to. It went to the zone of whoever published before it (issue #966).
- `SseStateChannel` in a zone whose `createTimer` throws: a publish with a change that has to wait for its throttle throws and changes nothing. It left the events before that one in the state without sending them. A channel that had to let the event loop turn there goes on, where it never delivered again (issue #966).
