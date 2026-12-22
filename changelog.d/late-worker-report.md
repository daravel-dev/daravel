### Fixed

- A worker that crashed while the coordinator was behind no longer comes back after it was forgotten: a call of it that was put off was served afterwards, so `/metrics` and the Pulse dashboard went on showing its last numbers until the next worker of that name reported, and a presence channel kept a member who had left. Such a call is dropped now: one to a `WorkerAwareService`, your own too, with the worker's name in its argument `worker` (#993).
