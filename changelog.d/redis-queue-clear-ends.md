### Fixed

- `queue:clear` on Redis ends when a producer pushes faster than it deletes. It goes on until the queue is empty, and ends as well when more jobs are gone than there were and the queue has not become shorter; it takes the delayed and the reserved ones first. It went on for as long as every round found a thousand jobs.
