### Fixed

- A hook `RemoteCoordinatorChannel.onShortCircuit` that throws keeps no refused call from its end, and the refusals after it are told too; the error goes where the errors of the other hooks go.
