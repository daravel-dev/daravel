### Fixed

- `queue:clear` on Redis ends when a producer pushes faster than it deletes: it stops once more jobs are gone than there were when it began, and takes the reserved and delayed ones first. It went on for as long as every round found a thousand jobs.
