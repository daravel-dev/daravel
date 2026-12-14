### Added

- `daravel_test`: `isLaravelLengthAwarePaginator(laravelCompat:)` checks a `paginate()` body as the given Laravel major (8 to 13) writes it; another number is an `ArgumentError`. Without it the matcher reads the active application's `COMPAT_LARAVEL_VERSION` when it matches, and Laravel 12 outside an application. (#695)

### Upgrade notes

- New public name in `package:daravel_test/conformance.dart`: the `laravelCompat` parameter of `isLaravelLengthAwarePaginator`. (#695)
- `isLaravelLengthAwarePaginator()` now checks more of a body: each link's keys and their order, which link is `active`, the `...` separators, the URLs of the previous and next links against `prev_page_url` and `next_page_url`, the URLs of the links to page 1, the last page and the pages before and after the current one against `first_page_url`, `last_page_url`, `prev_page_url` and `next_page_url`, a URL of its own for each page link, `from`, `to` and `last_page` against `total`, `per_page`, `current_page` and the rows, and whether `prev_page_url` and `next_page_url` are set. A body that the framework's paginator wrote and that matched before still matches; one built or changed by hand that passed before may not. As before, it expects Laravel's default window of three pages on each side of the current one, so the body of a paginator built with another `onEachSide` does not match. A failure now says what is wrong and which Laravel version was checked. (#695)

### Fixed

- `daravel_test`: `isLaravelLengthAwarePaginator()` follows `COMPAT_LARAVEL_VERSION`, as the paginator does. It required Laravel 12's `page` on the first and last links, so a correct Laravel 8 to 11 body, whose links are `{url, label, active}`, did not match unless it had a single page; it now requires `page` on every link but a separator for Laravel 12 and 13 only. (#695)
