### Fixed

- A hook of `RemoteCoordinatorChannel` (`onCallTimeout`, `onShortCircuit`) may call the channel it belongs to. One that did so as several calls timed out together ended its isolate, and left calls without an end.
- `JsonApiResource`: a `resolver:` whose resources each lead on to another, made anew, ends where `?include=` does (`JsonApiResource.maxRelationshipDepth`, 5 by default). Such a request did not end.
- `JsonApiResource`: `included` holds a resource once, also where one relation names it through a many-to-many relation and another does not. It was there twice with the same content; where the two differ, both stay.
- `daravel_native`: a failure that its core recovers from is counted once, also when the log opens a connection as it is told. That one call could count four failures, which end the process; a connection or a server that began meanwhile was taken for lost with the others.
