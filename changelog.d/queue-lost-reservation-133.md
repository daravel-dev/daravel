### Fixed

- A worker extends the reservation of a job from the moment it takes it. Before, it began with the handler: a `JobProcessing` listener, or `WorkerOptions.failBeforeRun`, that took longer than `QUEUE_RETRY_AFTER` let a second worker run the job beside the first. Before the handler begins, the reservation is extended for no longer than the job's `timeout`, so a listener that never returns does not keep the job for ever.
- A worker whose job another worker has taken by the time the handler is to begin (the isolate was blocked meanwhile) does not run it. One that loses the job while it runs no longer gives back its unique lock, which let a third dispatch in beside the second worker, and no longer sends `JobProcessed`.

### Upgrade notes

- `JobProcessed` is not sent any more by a worker that lost its job to another one ("ran past retry_after" in its log); the worker that has the job sends it.
- New public names: `ReservationQueueDriver`, a queue driver that says what became of a reservation, and its `ReservationState`. A driver of your own that is an `OwnershipQueueDriver` keeps working: `owns` answering false is then taken as "another worker has it", and the unique lock stays.
