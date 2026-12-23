### Fixed

- The database queue runs a job registered under a name with a `\` or an `@` (`App\Jobs\Send`), as the guide says of every registered name. It was taken for a job of Laravel and skipped for good.
