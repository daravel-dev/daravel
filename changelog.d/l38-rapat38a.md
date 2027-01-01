### Fixed

- A hook of `RemoteCoordinatorChannel` (`onCallTimeout`, `onShortCircuit`) may call the channel it belongs to. One that did so as several calls timed out together ended its isolate, and left calls without an end.
