### Fixed

- `queue:work` refuses a `--memory`, `--tries`, `--timeout`, `--sleep`, `--max-jobs`, `--max-time` or `--backoff` that is no whole number (`--memory=128M`, `--sleep=0.5`), as the other commands do: it says which one and ends with exit code 64 before it takes a job. All but `--backoff` were passed over without a word, and the worker ran without that limit. An empty one (`--memory=$UNSET`) still counts as none.
