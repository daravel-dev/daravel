### Fixed

- A hook `RemoteCoordinatorChannel.onShortCircuit` that throws keeps no refused call from its end, and the refusals after it are told too; the error goes where the errors of the other hooks go.
- A server with processes of its own (`APP_PROCESSES`, `SERVER_SWAP`) whose `storage` directory cannot be written as it starts looks for it again every minute, and can be asked with `serve:swap` once it is back. It had no report for as long as it ran.
