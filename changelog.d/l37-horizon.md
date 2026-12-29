### Fixed

- Horizon: a job is no longer failed for the timeout of the job its worker ran before it. A master that was held up judged a worker by a report that was no longer true, killed it, and marked the job it had begun meanwhile (`failOnTimeout`, or the last try) to fail. It now reads every report that has arrived first, and a kill that still hits the next job makes that one available again at once.
