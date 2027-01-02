# Strings, helpers and collections

Laravel's everyday utilities, with the same names and semantics where Dart
allows:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#support -->
```dart
Str.slug('Laravel & Dart: Hello!'); // laravel-dart-hello
Str.snake('emailVerifiedAt'); // email_verified_at
Str.plural('category'); // categories
Str.limit('The quick brown fox', 9); // The quick...
Str.mask('ana@example.com', '*', 3); // ana************

final rows = [
  {'id': 1, 'role': 'admin', 'total': 10},
  {'id': 2, 'role': 'editor', 'total': 5},
  {'id': 3, 'role': 'admin', 'total': 7},
];
rows.pluck('id'); // [1, 2, 3]
rows.groupBy((row) => row['role']); // {admin: [...], editor: [...]}
rows.sumBy((row) => row['total'] as int); // 22
rows.sortByDesc((row) => row['total'] as int).pluck('id'); // [1, 3, 2]

final rate = await retry(3, fetchRate);
final cached = await rescue(() => fetchRate(0), fallback: 1.0);
blank('  '); // true
dataGet({
  'user': {'name': 'Ana'},
}, 'user.name'); // Ana
```
<!-- /include -->

## `Str`

| Group | Methods |
| :-- | :-- |
| Case | `snake`, `kebab`, `camel`, `studly`, `title`, `headline`, `ucfirst`, `lcfirst`, `ucwords` |
| URLs | `slug` (accented Latin letters become ASCII, `@` becomes `at`), `ascii` |
| Slicing | `after`, `afterLast`, `before`, `beforeLast`, `between`, `limit`, `words`, `mask`, `squish`, `start`, `finish`, `replaceFirst`, `replaceLast`, `padBoth`, `padLeft`, `padRight`, `trimChars` |
| Predicates | `contains`, `containsAll`, `startsWith`, `endsWith` (a string or a list of needles), `isUuid`, `isUlid`, `isJson`, `isAscii`, `wordCount` |
| Generators | `random` (cryptographically secure), `uuid` (v4), `ulid` |
| Inflection | `plural(word, [count])`, `singular`, `pluralStudly`: English rules, common irregulars and uncountables; the case of the input is kept |

The same helpers chain on the string itself, like Laravel's `Str::of()`:

```dart
final slug = rawTitle.after(':').squish().slug();
final model = 'blog_posts'.singular().studly(); // BlogPost
final masked = email.mask('*', 3);
abortIf(request.header('x-tenant').isBlank, 400); // also on null
```

Methods that `String` already has (`contains`, `startsWith`, `padLeft`, …)
keep their Dart meaning; `Str.contains` and friends give Laravel's.
`replaceLast` and `padBoth` are only on `Str`.
`isBlank`, `isFilled`, `orEmpty` and `nullIfBlank` work on `String?`.

## Time

```dart
await Cache.remember('leaderboard', 10.minutes, Leaderboard.compute);
final expires = 7.days.fromNow; // Clock.now() + 7 days
post.createdAt.diffForHumans(); // 5 minutes ago
post.createdAt.diffForHumans(locale: 'id'); // 5 menit yang lalu
```

- `500.milliseconds`, `5.seconds`, `10.minutes`, `2.hours`, `7.days`,
  `2.weeks` are durations; `.fromNow` and `.ago` turn them into dates.
  They are getters, not constants: where Dart needs a constant (a default
  parameter value, a `const` constructor or collection, an annotation),
  write `const Duration(seconds: 5)`.
- On a `DateTime`: `isPast`, `isFuture`, `isToday`, `startOfDay`,
  `endOfDay` and `diffForHumans({other, locale})`.
- Calendar math as Carbon: `addMonths`/`subMonths` and `addYears`/`subYears`
  overflow (Jan 31 plus one month is Mar 3), the `…NoOverflow` forms stay in
  the target month (Feb 28); `startOfWeek` (Monday) / `endOfWeek`,
  `startOfMonth` / `endOfMonth`, `startOfYear` / `endOfYear` (ends at
  `.999999`), `daysInMonth`, `isWeekend`, `isWeekday`, `isSameDay`,
  `isSameMonth`, `isSameYear` and `isBetween(start, end, inclusive:)`.
- These stay in the date's own zone, as Carbon's:
  `Clock.nowIn('Asia/Jakarta').startOfDay` is midnight in Jakarta, whatever
  zone the server is in, and a report of "today" there runs from it to
  `endOfDay`. A time the clocks skip moves forward with them: on a day that
  begins at 01:00, `startOfDay` is 01:00.
- Everything reads `Clock`, so `freezeTime()` and `travel()` apply.
- `isToday` is Carbon's: a date is today when its day is today in its own
  zone, so a UTC date is compared with today in UTC, a `Clock.nowIn(zone)`
  time with today in that zone, and a local date with today in the
  process's zone; `diffForHumans` reads now (or `other:`) in the date's
  zone the same way. `today()` is midnight of the process-local date. A
  frozen clock counts by its instant, whatever zone it was frozen in: after
  `Clock.travelTo(Clock.nowIn('Asia/Tokyo'))`, `today()` is the same as
  after `Clock.travelTo` the same instant in UTC.
- `diffForHumans` is Carbon's: the largest whole calendar unit (`4 weeks
  ago`, then `1 month ago` from the same day of the previous month),
  `from now` for the future, `before`/`after` with `other:`, in English or
  Indonesian (`yang lalu`, `dari sekarang`).

## `Number`

Laravel's `Number`, with the same output as Laravel's intl formatting for
the `en` and `id` locales (`Number.useLocale('id')` sets the default for
the whole isolate, every request included: call it at boot, and pass
`locale:` for one call; `fileSize`, `abbreviate` and `forHumans` take none, as
in Laravel):

| Call | Result |
| :-- | :-- |
| `Number.format(1234567.891, precision: 2)` | `1,234,567.89` (`1.234.567,89` in `id`) |
| `Number.percentage(66.666, precision: 1)` | `66.7%` |
| `Number.currency(150000, code: 'IDR', locale: 'id')` | `Rp 150.000,00` |
| `Number.currency(150000, code: 'IDR')` | `IDR 150,000.00` |
| `Number.fileSize(5 * 1024 * 1024)` | `5 MB` |
| `Number.abbreviate(1230000, precision: 2)` | `1.23M` |
| `Number.forHumans(1500)` | `2 thousand` |
| `Number.ordinal(22)` | `22nd` (`ke-22` in `id`) |

Rounding is half to even, as ICU rounds (`Number.format(2.5, precision: 0)`
is `2`). Shortcuts: `5242880.toFileSize()`, `1500.abbreviate()`,
`150000.toCurrency(code: 'IDR')`, `22.ordinal()`.

## `DaravelUri`

Laravel's fluent `Uri`, under another name because `Uri` is `dart:core`'s. Each
method returns a new one, and the query is read and written as PHP does.

```dart
final url = DaravelUri.of('https://shop.test/orders?page=1')
    .withQuery({'status': 'open'})
    .withoutQuery('page')
    .withFragment('top');

return url.redirect();
```

A key with dots names a value inside another, in both: `withoutQuery('filter.status')`
takes `status` out of `filter[status]=open&filter[by]=me` and leaves `by`.

## Processes

`package:daravel/process.dart` runs other programs. It is a library of its own,
because its `Process` would collide with `dart:io`'s in any file that uses both.

```dart
import 'package:daravel/process.dart';

final result = await Process.run(['git', 'status']);
if (result.successful) Log.info(result.output);

final count = await Process.pipe([
  ['git', 'log', '--oneline'],
  ['wc', '-l'],
]);
final results = await Process.pool(commands, concurrency: 4);
```

- `timeout` (60 seconds; `null` for none) is for all of a command: writing
  its `input`, the run, and reading its output. A command still running then
  is killed and a `ProcessTimedOutException` thrown. `pipe` and `pool` count
  it for each command.
- Output is text. Bytes that are not UTF-8 become `�` (U+FFFD); between the
  commands of a `pipe` they pass unchanged. Let a command with binary output
  write a file, or use `dart:io`.
- An error `onOutput` throws ends the command, and is the error of the call.
- A process the command leaves in the background does not hold the call up:
  one second after the command has ended and its output gone silent, or at the
  `timeout` when it does not, the output is closed. Send the output of such a process to a file.

`Process.fake` replaces commands inside its body, so a test runs nothing.

## Global helpers

| Helper | Notes |
| :-- | :-- |
| `abort`, `abortIf`, `abortUnless` | throw an `HttpException`; without a message the JSON message is empty, as in Laravel |
| `retry(times, (attempt) async {...}, delay:, backoff:, when:)` | retries until success, rethrows the last error |
| `rescue(() async {...}, fallback:, report:)` | returns `fallback` on error and logs it unless `report: false` |
| `once(key, () => ...)` | memoized per request, job or command scope; Dart needs the explicit key |
| `blank`, `filled` | `null`, whitespace-only strings and empty collections are blank; `0` and `false` are not |
| `tap`, `value`, `dataGet(target, 'a.b.0', fallback)` | `dataGet` reads maps, lists and models |
| `now()`, `today()` | read `Clock`, so `freezeTime()` and `travel()` apply |
| `env(key, [fallback])` | the loaded environment |

Laravel's `app()` is `App.make<T>()`: a global `app` would be shadowed by the
`app` variable that Daravel code and tests use everywhere. `route()` is
`router.url(name, params: {...})`, a path unless you add `absolute: true`. `config()` is
`Config.get<T>(key)` and `__()` is `trans(key)`. There is no `collect()`:
the [collection methods](#collections) work on every `Iterable` as it is.
There is no `Arr` either: `dataGet` covers `Arr::get` and `data_get`.
`dd()` and `dump()` are not provided.

## Collections

The collection helpers are extensions on any `Iterable` (lists, sets,
query results, model collections), so nothing needs converting:
`pluck` (dot paths), `keyBy`, `groupBy`, `chunk`, `unique([by])`, `sumBy`,
`avgBy`, `sortBy`, `sortByDesc` (stable) and `partition`. Of a model
collection, `pluck`, `keyBy` and `groupBy` take the name of an attribute. They complement
`package:collection` (`firstWhereOrNull`, `slices`, ...) rather than replace
it.

## Where Daravel differs from Laravel

Compared with Laravel 12.75.0; these are meant, or known limits:

- **Letters:** a change of case gives one letter for one (`ß` stays `ß`,
  Laravel writes `SS`; `Σ` at the end of a word is `σ`), and `Str.camel`,
  `Str.studly` and `Str.lcfirst` change the first letter of any script.
  `Str.ascii` and `Str.slug` know the accented letters of Western Europe only
  (Latin-1 and `œ`): `ł`, `ž` or `ẵ` stay in the one and drop out of the other, and a text in Greek or
  Cyrillic gives an empty slug.
- **Words:** `Str.wordCount` counts words of every script, and `Str.words`
  with a count below 1 keeps none. `Str.headline` keeps a word `0`.
- **Plurals:** `Str.plural` leaves a word that does not end in a letter of
  `a` to `z` as it is (`café`, `row2`), and `Str.singular` changes only what
  it knows as a plural.
- **Width:** `Str.limit` counts characters; Laravel counts a wide one (CJK)
  twice. A `padLeft` with an empty pad gives the text back, where PHP throws.
- **Signs:** `Str.squish` keeps a zero-width space, and a byte order mark
  (U+FEFF) counts as a space in `Str.snake`, `Str.camel` and their kind.
  `Str.isAscii` takes control characters.
- **Collections:** `unique` compares as Dart does, so `'1'` and `1` are two
  values; `groupBy` and `keyBy` keep `null` and `''` apart; an average is
  always a `double`.
- **`dataGet(target, '')`** gives the target itself: an empty path names
  nothing below it, in `pluck('')` too. Laravel looks for a key `''`, and
  takes `null` for the target itself.
- **`DaravelUri`:** a `+` in a query is a space, as in a form; characters a
  URI cannot hold are escaped, where Laravel throws; and `decode()` leaves
  the path as it is and keeps the fragment.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `now('Asia/Makassar')` | `Clock.nowIn('Asia/Makassar')` | `Clock.nowIn` |  |
| `Str::slug / snake / camel / studly / kebab / title / headline` | `Str.slug / snake / camel / studly / kebab / title / headline` | `Str.headline` |  |
| `Str::plural / singular / pluralStudly` | `Str.plural / singular / pluralStudly` | `Str.pluralStudly` | English rules with common irregulars. |
| `Str::random / uuid / ulid / isUuid / isJson` | `Str.random / uuid / ulid / isUuid / isJson` | `Str.ulid` |  |
| `Str::of($title)->after(':')->squish()->slug()` | `title.after(':').squish().slug()` | `DaravelString` | Str methods chain on the string itself. |
| `now()->addMinutes(10) / Carbon::now()->subDays(7)` | `10.minutes.fromNow / 7.days.ago` | `DaravelDuration` |  |
| `$date->diffForHumans() / isPast() / isToday() / startOfDay()` | `date.diffForHumans() / isPast / isToday / startOfDay` | `DaravelDateTime` | Carbon's units and wording, en and id. |
| `->sum / avg / sortBy / sortByDesc / partition` | `.sumBy / avgBy / sortBy / sortByDesc / partition` | `DaravelIterable.partition` |  |
