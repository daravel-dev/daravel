### Fixed

- A hook of `RemoteCoordinatorChannel` (`onCallTimeout`, `onShortCircuit`) may call the channel it belongs to. One that did so as several calls timed out together ended its isolate, and left calls without an end.
- `JsonApiResource`: a `resolver:` whose resources each lead on to another, made anew, ends where `?include=` does (`JsonApiResource.maxRelationshipDepth`, 5 by default). Such a request did not end.
- `JsonApiResource`: `included` holds a resource once, also where one relation names it through a many-to-many relation and another does not. It was there twice with the same content; where the two differ, both stay.
- `daravel_native`: a connection that the log opens as it is told of a failure of the core stays, and so does a server that begins as a client socket hears of its end. They were taken for lost with those that the failed core had, and that server listened again on a port it had already.
