### Fixed

- `queue:work` refuses a `--memory`, `--tries`, `--timeout`, `--sleep`, `--max-jobs`, `--max-time` or `--backoff` that is no number: it says which one and ends with exit code 64 before it takes a job. All but `--backoff` were passed over without a word, and the worker ran without that limit. An empty one (`--memory=$UNSET`) still counts as none.
- `queue:work` takes a fraction of a second for `--sleep` and `--max-time`, as Laravel's does: `--sleep=0.5` waited 3 seconds.
- `queue:work --max-jobs=0`, `--max-time=0` and `--memory=0` are no limit, as in Laravel, where the first two are the default. The worker ended after one job at most.
- On Windows a whole path works in a SQLite URL: `sqlite:///D:/data/app.sqlite`, in `DB_URL` and for `db:transfer`. The file was looked for as `/D:/data/app.sqlite`, and the command ended with a stack trace.

### Upgrade notes

- Breaking: a `queue:work` with a number that is none (`--memory=128M`, `--max-time=1h`, `--sleep=-1`) does not start any more. It ran without that limit before, and nobody was told. Look at the unit files, the Supervisor configuration and the schedule, and write the digits alone: `--memory=128` (megabytes), `--max-time=3600` (seconds). `--sleep` and `--max-time` take a fraction too, `--sleep=0.5`.
