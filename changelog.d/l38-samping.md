### Changed

- JSON:API: with `?include=` of a many-to-many relation, `included` holds an object once when it is the same for several parents, and again only where its content differs (pivot data in `meta` or `attributes`), as Laravel 13.50 writes it. It was repeated for every parent.
- JSON:API: a relation that was loaded only because `?include=` asked for it is no attribute of a resource whose `toArray` is the JSON of its model (`resource.toJson()`), as in Laravel 13.50: the relation is hidden on that model. One that the route loaded itself still shows.
- JSON:API: the `resolver` of a `JsonApiRelationship` may give a `JsonApiResource` or a `JsonApiCollection`; both were written as `null`. The relation of the same name is loaded before the resolver runs, and so is what `?include=` asks for below it, as in Laravel. The resolver of each resource is asked once for a response.

### Upgrade notes

- `dartisan migrate:rollback` and `migrate:reset` pass over a recorded migration that is not in `withMigrations()`, one of a Laravel application's say, and name it on stderr, as Laravel does (`Migration not found`). They stopped there with an error, part of the way through.
- JSON:API: a client that counted on one entry in `included` for each parent of a many-to-many relation finds the shared objects once; the `relationships` of each parent name them as before.
- New name in `package:daravel/daravel.dart`: `ForeignJobException`, thrown by `QueueManager.retryFailed` for a failed job of Laravel's on a connection that is not a `jobs` table; before, the job was pushed to a queue that Laravel does not work.
- `dartisan migrate:rollback` and `migrate:reset` leave `cache`, `cache_locks`, `jobs`, `job_batches` and `failed_jobs` in place while they have rows, as they already do with `notifications`, and also empty ones when the table `migrations` holds another migration that makes them (Laravel's `..._create_jobs_table`): Laravel would not make them again. They print the statement that drops the table. The same holds for `notifications`, `sessions`, `activity_log` and `media`. `migrate:fresh` still drops all.

### Fixed

- `queue:retry` (and Horizon's retry) of a job of a Laravel application that shares `failed_jobs` pushes the job back as Laravel wrote it. It was read as a job of Daravel's and written again: `maxTries` and `timeout` of a job without them became 1 and 60, and Laravel's log context, `createdAt` and every other member it has of its own was lost. Its attempts and, from Laravel 12 on, its retry window start again, as with `php artisan queue:retry`; the length of the window goes with the job as `daravel:retryWindow`. It is told from `createdAt`, so for a job that Laravel itself has retried before it is longer by the time between.
- `queue:retry all` goes past a failed job whose queue connection this application does not have (one of Laravel's on SQS, say), which ended the whole run; it stays in `failed_jobs` and is reported.
- A job without data runs after `php artisan queue:retry`, which stores its empty `data` as `[]`: it ended in `failed_jobs` again as a payload that does not decode.
- A notification that Laravel stored with an empty array (`[]` in `data`) is read as one without data; `user.notifications()` threw for every notification of that user. A list with items has their numbers as names (`data['0']`).
- The migrations `CreateCacheTable` and `CreateJobsTable` make only the tables that are missing. On the database of a Laravel 10 application or older, whose own migrations of `jobs`, `failed_jobs` and `cache` have other names, `dartisan migrate` stopped at a table that exists.
- A change of roles or permissions made through `daravel_permission` drops the list that spatie/laravel-permission keeps in the cache for 24 hours, when the Laravel application uses the same cache store and `CACHE_PREFIX`, and Spatie's own `permission.cache.key`. When the store refuses that, it is tried again until it is done, and the other Daravel servers learn of the change all the same. Until then Laravel did not know a permission created here, and went by the permissions a role had before.
