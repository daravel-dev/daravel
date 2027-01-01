### Fixed

- A hook of `RemoteCoordinatorChannel` (`onCallTimeout`, `onShortCircuit`) may call the channel it belongs to. One that did so as several calls timed out together ended its isolate, and left calls without an end.
- `JsonApiResource`: a `resolver:` whose resources each lead on to another, made anew, ends where `?include=` does (`JsonApiResource.maxRelationshipDepth`, 5 by default). Such a request did not end.
