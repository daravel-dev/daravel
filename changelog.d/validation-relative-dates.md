### Added

- The date rules `after`, `after_or_equal`, `before`, `before_or_equal` and `date_equals` read a relative date as their parameter, as Laravel's `strtotime` reads the common ones: `now`, `today`, `midnight`, `tomorrow` and `yesterday` (the last four at midnight), `noon` (12:00), offsets of seconds to years such as `+1 day`, `-2 weeks`, `+3 hours` and `1 month ago`, and keywords with offsets (`today +1 week`, `tomorrow noon`); an offset moves the wall clock, as in PHP, so on a day the clocks change `+3 hours` from 00:30 is 03:30. It is counted from `Clock.now()` when the rule runs, so `freezeTime()` and `travel()` apply, in the local time zone of the process, the zone `DateTime.tryParse` gives a date without an offset (`APP_TIMEZONE` does not change it). As in Laravel 12.x and 13.x `compareDates`, the parameter is read as a date first and as a field only when it is not one, and a message shows a relative date as written (`after today`). (#706)
- When the parameter of one of these rules is neither a date Daravel reads nor a field in the input and looks like a date `strtotime` may read (`next monday`, `Friday 25 December 2026`, `+1 weak`), the rule fails as before and a warning is logged once per parameter, for at most 256 parameters per isolate. The warning shows only the rule parameter, its first 100 characters with its control characters escaped, so it cannot add a log line; the parameter holds input only if the rule was built from input, which the validation guide advises against. (#706)

### Upgrade notes

- `after:today`, `after_or_equal:today`, `before:tomorrow`, `after:+1 week` and the other relative dates now compare with the current date, where every value failed before; a rule that relied on that failure passes values now. (#706)
- A field named `now`, `today`, `midnight`, `noon`, `tomorrow` or `yesterday`, or named like a relative date (`+1 day`, `today noon`), is no longer read by a date rule that names it: the parameter is the relative date, as in Laravel. (#706)
- A date rule whose parameter looks like a date Daravel does not read and is not a field in the input now logs a warning (on the container's `Logger`, or on stderr without one) the first time it runs; the rule fails as before. No new public name. (#706)

### Fixed

- `after:today`, `after_or_equal:today`, `before:tomorrow` and the other date rules with a relative date failed every value, although `Rules.after` and `DateCompareRule.dateOrField` documented `'today'`: the parameter was read as a field that did not exist. (#706)
