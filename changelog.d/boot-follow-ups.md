### Upgrade notes

- `SIGTERM` or `SIGINT` while a server still boots no longer ends the process at that moment: the provider that is booting finishes first, and what had booted is released, for up to `SHUTDOWN_TIMEOUT`. The exit code is 0, where it was that of the signal (143 in a shell). A second signal ends the process at once (#1037).
- A process of `APP_PROCESSES` that is started again after a crash has `SERVER_READY_TIMEOUT` (`30s`) to listen on its port, as it has at the start of the server: raise it when a boot takes longer on a busy machine (#1037).
- `await app.shutdown()` while the application serves takes as long as the release takes. A loop that a provider's `shutdown()` waits for must not await it: each would wait for the other (#1038).

### Fixed

- A stop asked for while a server boots releases what had booted: the providers' `shutdown()` and the `withShutdown` hooks did not run when `SIGTERM` came before the port was bound. With several isolates or processes the server also ended with an unhandled `StateError` and exit code 255; it ends with 0 now. A process of `APP_PROCESSES` whose supervisor dies while it boots stops too, also when its boot hangs (#1037).
- `Application.shutdown()` during the boot waits for the release as at any other time, also for a hook that needs more than ten seconds, and throws its first failure. It was held to the limits of a failed start, and the failure was only logged (#1040).
- `await app.shutdown()` in a callback that a provider registered in its `boot()` (its own `SIGTERM` listener, a timer) waits for the release also while a later provider boots. It returned at once, so an `exit(0)` after it released nothing (#1040).
- A swap (`SIGHUP`) that rolls back stops the processes of the new generation as `SIGTERM` does, where it killed them at once: one that was ready while another was not had requests from the proxy in progress, and they were cut off. `Swap rolled back` is logged once they have ended, and a line before it says at once that the generation is stopped and why (#1037).
- `SIGHUP` swaps the processes of `APP_PROCESSES` when the server's stdin is `/dev/null`, as systemd, `nohup` and `docker run` without `-t` or `-i` give it: it was taken for a terminal, so `systemctl reload` stopped the server instead (#1037).
- A process of `APP_PROCESSES` that is started again after a crash and hangs in its boot is killed after `SERVER_READY_TIMEOUT` and started once more, which counts as a crash. Nothing watched it, so its port stayed closed for good (#1037).
- `Swap rolled back` names what the readiness of a new process last answered (`last: answered 401`), where the last try, cut short by the end of the time, could hide it behind `TimeoutException after 0:00:00.000656: Future not completed` (#1037).
- `await app.shutdown()` on an application that serves waits until what it holds is released (the providers, the hooks, the database), and throws the first failure of that, as it does on one that does not serve. It returned once the requests had ended, while `serve()` went on with the release, so an `exit(0)` after it cut off the hooks. From inside a request it still returns before the release (#1038).
