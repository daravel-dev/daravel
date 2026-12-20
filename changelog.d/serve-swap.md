### Added

- `SIGHUP` to a server of `APP_PROCESSES` above 1 swaps its processes for a new generation without a refused request (part of #447). The new generation starts from what is now at the path the server was started from (a symlink moved to a new release starts that release), on the other bank of ports (`APP_PORT + N` to `APP_PORT + 2N - 1`, then back), and takes over once each of its processes answers `/up/ready` with `200`; the old generation then drains as on `SIGTERM`. A new process that exits, or is not ready within `ServeOptions.readyTimeout`, rolls the swap back: the new generation is killed and the old one serves on. A `SIGHUP` during a swap is refused. The printed `upstream` block lists both banks; the proxy should check `/up/ready` (Caddy's `health_uri`, HAProxy's `option httpchk`). Not on Windows.
- `ProcessSupervisor.swap()` returns a `SwapOutcome`: `Swapped` (the generation and how long it took) or `SwapRolledBack` (why). `ProcessSupervisor` takes `readinessPath`, `nextExecutable` and `onSwap`, and has `generation` and `allPorts`; each child gets `DARAVEL_PROCESS_GENERATION`.

### Changed

- The `upstream` block `ProcessSupervisor` prints lists `2N` addresses, the two banks of ports, where it listed `N`. `ports` is still the serving generation's.

### Upgrade notes

- With `APP_PROCESSES=N`, keep the ports `APP_PORT + N` to `APP_PORT + 2N - 1` free as well, and list them in the proxy: a swap starts the new processes there. Until the first `SIGHUP` nothing listens on them, and a proxy that tries the next server on a refused connection (nginx's default) is not affected.
- `SIGHUP` no longer ends a server of `APP_PROCESSES` above 1; it starts a swap. Send `SIGTERM` to stop it.
- `SwapOutcome`, `Swapped` and `SwapRolledBack` are new public names of `package:daravel/daravel.dart`: a file that imports one of them and another library with one of those names has to hide one of the two.
