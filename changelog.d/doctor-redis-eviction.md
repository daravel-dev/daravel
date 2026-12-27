### Added

- `dartisan doctor` warns when a Redis that holds the default queue, the sessions or the locks has a memory limit and a `maxmemory-policy` other than `noeviction`: once it is full it deletes jobs, sessions and locks without a word (the `volatile-*` policies no jobs, whose keys do not expire). With `--production` it is a note, so that a deployment that worked does not stop at it. It asks with `INFO memory`; a Redis that does not answer that is noted as well.
- `AdvisingHealthCheck`: a health check that also tells `dartisan doctor` what to change about the service it checks.

### Upgrade notes

- `package:daravel` has a new public name, `AdvisingHealthCheck`.
