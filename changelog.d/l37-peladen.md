### Upgrade notes

- `APP_PROCESSES` and `SERVER_SWAP`: a `SIGHUP` (or `serve:swap`) before every process of a server that starts listens is refused with a warning. It was taken, and could end with both generations stopped. A deploy that starts the server and swaps it at once has to wait until it serves.

### Fixed

- A swap asked for while the server started could stop the release it had just put in place: the first start went on waiting for the ports of the generation that was replaced, and stopped the server when its time was up.
