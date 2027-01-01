### Fixed

- `queue:work` refuses a `--memory`, `--tries`, `--timeout`, `--sleep`, `--max-jobs`, `--max-time` or `--backoff` that is no number: it says which one and ends with exit code 64 before it takes a job. All but `--backoff` were passed over without a word, and the worker ran without that limit. An empty one (`--memory=$UNSET`) still counts as none.
- `queue:work` takes a fraction of a second for `--sleep` and `--max-time`, as Laravel's does: `--sleep=0.5` waited 3 seconds.
- `queue:work --max-jobs=0`, `--max-time=0` and `--memory=0` are no limit, as in Laravel, where the first two are the default. The worker ended after one job at most.
- On Windows a whole path works in a SQLite URL: `sqlite:///D:/data/app.sqlite`, in `DB_URL` and for `db:transfer`. The file was looked for as `/D:/data/app.sqlite`, and the command ended with a stack trace.
- `db:table --limit`, `redis:keys-audit --limit` and the `--interval`, `--checkpoint-pages`, `--snapshot-hours` and `--retain` of `db:replicate` refuse what is no number, name it and end with exit code 64. `db:table` showed no row, the audit took 20, and `db:replicate` ended with a stack trace (with `--once` it passed the interval over).
- A route that asks for the size of a Redis queue while Redis is away is answered `503` with `Retry-After`, like every other command. It was a `500`.
- `db:replicate --retain=0`, and `SqliteReplicator(retain: 0)`, deleted every generation of the replica, the one being written too: nothing was left to restore. The command refuses a number below 1 now, and the replicator never deletes the current generation.

### Upgrade notes

- Breaking: a `queue:work` with a number that is none (`--memory=128M`, `--max-time=1h`, `--sleep=-1`) does not start any more. It ran without that limit before, and nobody was told. Look at the unit files, the Supervisor configuration and the schedule, and write the digits alone: `--memory=128` (megabytes), `--max-time=3600` (seconds). `--sleep` and `--max-time` take a fraction too, `--sleep=0.5`.
- Breaking: `db:backup --keep=14d`, a number that is none, still makes the backup, and then says what is wrong and ends with exit code 64; none of the old backups is deleted. It ended with 0 before, and the backups piled up without a word. Write `--keep=14`, also in the schedule.
