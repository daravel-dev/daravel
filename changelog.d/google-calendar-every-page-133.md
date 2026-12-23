### Fixed

- Google: `GoogleCalendar.list` gives every event of the period, page after page, as the guide says; it stopped at 250 without a word. `max:` limits it when given.

### Upgrade notes

- Breaking: `GoogleCalendar.list` without `max:` has no limit of 250 events any more. A call without `from:` and `to:` reads the whole calendar: give it a period, or `max: 250` for what it returned before.
