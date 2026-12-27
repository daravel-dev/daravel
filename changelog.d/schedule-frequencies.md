### Added

- The scheduler has every frequency of Laravel's: `everyThreeMinutes()`, `everyFourMinutes()`, `everyOddHour()`, `everyThreeHours()`, `everyFourHours()`, `everySixHours()`, `twiceDailyAt()`, `twiceMonthly()`, `daysOfMonth()`, `lastDayOfMonth()`, `quarterlyOn()`, `yearlyOn()`, `days()`, `tuesdays()`, `wednesdays()`, `thursdays()` and `saturdays()`; `everyTwoHours()` takes a minute. `lastDayOfMonth()` uses the cron day `L`, the last day of each month, which `cronExpression()` now takes as well.
