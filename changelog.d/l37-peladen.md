### Changed

- `RollingRestart`: a round no longer drains the only worker that serves. While another one is being started again after a crash, it waits up to the ready timeout for that one to serve, and ends there, the last worker serving on, when it does not. A worker that hangs counts as one that serves: only one that has exited, is being replaced or was killed is known not to.
- The coordinator counts the calls it waits for (`Coordinator.maxQueue`, 10,000) for each service on its own, and refuses critical calls only at ten times as many, with an error that says so: a service of the application that hangs is refused by itself, where it took rate limits, locks and the cache of every worker down with it.

### Upgrade notes

- `APP_PROCESSES` and `SERVER_SWAP`: a `SIGHUP` (or `serve:swap`) before every process of a server that starts listens is refused with a warning. It was taken, and could end with both generations stopped. A deploy that starts the server and swaps it at once has to wait until it serves.
- `APP_PROCESSES` and `SERVER_SWAP`: a server whose port another program has does not start: it waits up to 10 seconds for the port (`SERVER_READY_TIMEOUT` when that is shorter), with a warning, and fails then. It said that it listened, and stopped with exit code 1 some seconds later. That is still so for a program that takes the port after this look, before the process listens.
- A swap: a new process whose readiness route answers with a redirect is not ready, as the guide says, whatever the page behind it answers. An own `/up/ready` that redirects has to answer `200` itself.
- `serve:swap` ends with 2, no longer with 0 or 1, when a process that is to serve no more (of the release before, or of one that was rolled back) still runs two seconds after it was killed, and says which one, also after a later swap that is rolled back.
- `serve:swap`: when another swap was over before it looked, a deploy no longer gets the outcome of that one, but 0 when its own release serves and 1 when another does, and 2 where it does not know its own release: run from source. It gets 1 too, no longer 0, when its own swap put another new release there, to which the symlink led by then.
- With one isolate (`APP_ISOLATES=1`) a call to an asynchronous service of the coordinator ends with a `CoordinatorTimeoutException` after its `timeout` (one second unless told otherwise), as with several isolates. It waited for as long as the service took. Give a call that needs longer a longer `timeout`. The services of the framework answer at once and are not concerned.
- `Broadcaster.subscribe` throws a `StateError` once the application has closed it, where it opened a port that kept the isolate alive.

### Fixed

- A swap asked for while the server started could stop the release it had just put in place: the first start went on waiting for the ports of the generation that was replaced, and stopped the server when its time was up.
- A swap whose new process cannot be told that it takes over (its stdin is closed) is rolled back, before the embedded workers of any new process have begun. It served, but its embedded workers (`SERVER_EMBED_*`) never started, with those of the release before stopped.
- A swap ends when the start of a new process hangs: after `SERVER_READY_TIMEOUT`, or at once when another new process exits. It never ended, and every later swap was refused. The next swap to those ports is refused only while that start is still pending. `SERVER_READY_TIMEOUT` counts from the start of the first new process.
- A swap that had to kill a process of the release before is over once that process has ended.
- A worker or process that does not end when it is killed (it stands in a native call, or waits for a disk) no longer holds up every later rolling restart or restart for memory: its end is waited for two more seconds.
- `Broadcast.pipe` that cannot listen to one of its channels leaves those before it. They stayed registered, and their messages piled up in memory.
- An error in `RemoteCoordinatorChannel.onCallDuration` or `onCallTimeout` is reported (on stderr when the channel was made in the root zone, where it would end the isolate), and the call ends all the same: its caller waited for ever.
