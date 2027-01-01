### Fixed

- `daravel_horizon`: the dashboard says why a failed job cannot be retried (it is still in its queue, or it is Laravel's and needs `php artisan queue:retry`), and the button can be used again. It became `HTTP 409` and no more.
