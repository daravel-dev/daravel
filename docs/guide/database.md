# Database

`DB_CONNECTION` selects SQLite (`sqlite`, the default), PostgreSQL (`pgsql`),
MySQL (`mysql`) or MariaDB (`mariadb`). MySQL and MariaDB come from
`package:daravel_mysql`, which new projects register in `bootstrap/app.dart`:

```dart
Application.configure(basePath: '.')
    .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
    .withDatabaseDriver('mariadb', MySqlDriver.fromConfig)
```

SQLite and PostgreSQL are built in for now. See [Drivers and
connections](#drivers-and-connections) for the driver packages and for
using several databases at once.

On MySQL, results read as in Laravel: `TINYINT(1)` and `BIT` as the number they
hold, `DECIMAL` and `JSON` as strings, dates as `Y-m-d H:i:s` with as many
digits of the second as their column has. Only a `FLOAT` of single precision
differs, in a query with a binding: it reads as the number it holds,
`1.100000023841858` for `1.1`, which PHP rounds to six digits. With that number
`cursorPaginate` and `db:transfer` lose nothing; take a `DOUBLE` or a
`DECIMAL` for one that is shown.

An expression over a `BIT` (`MAX(flags)`, `COALESCE(flags, other)`) reads as
its number too, though the servers send many of these in digits and still call
them a `BIT`. Where the digits could be bits as well, nothing tells them apart:
a number of one digit from a `BIT` of 6 to 8 bits, one of two digits from 14 to
16 bits, and so on. There, MySQL's `COALESCE`, `IFNULL`, `GREATEST`, `LEAST`
and `ANY_VALUE` read 5 as 53, and MariaDB's `UNION ALL` and window functions 53
as 5. Add zero to have a number from the server: `COALESCE(flags, other) + 0`,
`MAX(flags + 0)`. On MySQL do so for every `IF` and `CASE` over a `BIT`, which
make a text of its bits.

A `BIGINT UNSIGNED` or a `BIT(64)` from 2^63 up fits no `int` and reads as a
`BigInt`. In JSON it is text, `"18446744073709551615"`, as in Laravel, where PHP
holds it as a string. In a binding any `BigInt` that a `BIGINT` holds, signed or
not, is a number, as an `int` is. Bind `'$number'` where text is meant:

- to compare it with a column of text or a JSON path (`where('data->ref', ...)`),
  since MySQL rounds a text and a number to compare them;
- to store it as a text under a JSON path, `update({'data->ref': '$number'})`;
- for a whole JSON column on MySQL, which refuses a number;
- for the name of an `ENUM` or `SET` member: a number is the place of a member in
  an `ENUM`, and the bits of the members in a `SET`.

The session time zone is UTC
unless `DB_TIMEZONE` is set (until 1.28.0 it was the server's): see
[Session time zone](#session-time-zone) for what that means for `TIMESTAMP`
columns, for a Laravel application on the same database and for an upgrade.
MySQL 8.4 and MariaDB 11 run in CI on every commit.
Every query is built by a grammar with bound values; identifiers are quoted.
The driver speaks the wire protocol through mysql_dart 4.0.1, which
`daravel_mysql` carries in its own code since 1.29.0 instead of depending
on `package:mysql_dart`: see [Query errors](#query-errors) for the
exception classes this changes.

Laravel sets `sql_mode` on each MySQL connection from the connection's
`'strict'` key (`true` in its default `config/database.php`). Daravel
leaves the server's mode unless told otherwise: `DB_STRICT=true` sets the
strict modes Laravel sets, `DB_STRICT=false` sets `NO_ENGINE_SUBSTITUTION`
as Laravel does with `'strict' => false` (an `INSERT` without a value for
a `NOT NULL` column then stores `''` or `0` instead of failing), and
`DB_SQL_MODES` sets an explicit list. Match the Laravel application that
shares the database. `DB_ISOLATION_LEVEL` sets the transaction isolation
level.

Any other statement a session needs, what Laravel puts in
`'options' => [PDO::MYSQL_ATTR_INIT_COMMAND => ...]`, goes in
`DB_INIT_COMMANDS`: statements separated by `;`, run in order on every
connection the pool opens, after the session time zone, the lock wait,
the isolation level and `sql_mode`:

```dotenv
DB_INIT_COMMANDS="SET SESSION group_concat_max_len = 1000000; SET SESSION sql_safe_updates = 1"
```

A connection added with `withDatabaseConnection` takes them in its
options as a list, `options: {'init_commands': ['SET ...', 'SET ...']}`,
where a statement may hold a `;`; `DB_URL` takes them URL-encoded, as
`?init_commands=`. A `time_zone` or `innodb_lock_wait_timeout` they set
wins over the driver's (see [Session time zone](#session-time-zone) and
[Statement timeouts](#statement-timeouts-on-mysql-and-mariadb)). In the
default `server` mode the statement timeout of `DB_QUERY_TIMEOUT`
(`max_execution_time` on MySQL, `max_statement_time` on MariaDB) is set
after them and replaces theirs: set it with `DB_QUERY_TIMEOUT`. In code,
`MySqlDriver(initCommands: [...], onConnectionOpen: ...)` does the same,
`onConnectionOpen` last. The connection `onConnectionOpen` gets is the
client's own `MySQLConnection`, which is not exported: leave the
callback's parameter without a type (`(connection) async { ... }`).

The settings Daravel puts on a connection (`sql_mode`, isolation level,
statement and lock timeouts, `search_path`) are set when the pool opens it,
and again after a reset, the same for every request that borrows it. What
becomes of a `SET` an application runs itself depends on the client:

- **MySQL and MariaDB**: it stays on that pooled connection, which the pool
  does not reset: the next request that borrows it gets the value.
- **PostgreSQL**: the pool resets the connection (`DISCARD ALL`, then the
  settings above) before somebody else gets it, when a statement may have
  left something in the session: a `SET`, a `LISTEN`, a `PREPARE`, a
  temporary table, or an advisory lock of the session. The client of Daravel,
  which is the default, does that after a `CALL` too, and after a `CALL` or a
  `DO` that failed.
- **PostgreSQL with `DB_PGSQL_CLIENT=package`**: the same, but not after a
  `CALL`: what a procedure sets, or locks, stays on the connection.

No client sees what a function sets that a `SELECT` calls. So do not count on
either: scope a setting to a transaction (`SET LOCAL` on PostgreSQL inside
`DB.transaction`), or, on MySQL, set it on every connection with
`DB_INIT_COMMANDS` or `onConnectionOpen`.

MySQL and MariaDB have no `SET LOCAL` that ends with the transaction, and a
rollback does not take a `SET` back. For what decides which writes the
server checks (`foreign_key_checks`, `unique_checks`,
`check_constraint_checks`, `sql_mode`) the driver does it: when a
`DB.transaction` sets one, its connection is closed at the end, whether it
commits, fails, times out or is cancelled, and the next query gets another
one with the usual settings. A `USE` of another database in a
`DB.transaction` ends with it in the same way. A setting changed inside a
stored procedure or by `PREPARE` and `EXECUTE` is not seen: put it back
yourself.

```dart
await DB.transaction(() async {
  await DB.statement('SET FOREIGN_KEY_CHECKS = 0');
  await DB.table('categories').insert(rows); // Parents may come later.
});
```

The server does not check afterwards what was written meanwhile, and a
`SET` outside `DB.transaction` stays on its connection as before, but for
`time_zone` (see [Session time zone](#session-time-zone)).

A `USE` outside `DB.transaction` holds for that one connection of the pool
only, and can be gone at any time: the next query may get another connection,
and the pool closes one that is old, was lost, or on which a `SET` or a script
named `time_zone`, if only to read it or in a comment. Another request may get
it as well. Do not build on it: name the database in the query (`other.table`),
or configure a connection for it.

### Session time zone

Daravel writes and reads every date as UTC. MySQL and MariaDB convert a
`TIMESTAMP` from the session time zone to UTC when they store it and back
when they read it; a `DATETIME` is kept as written. So that a `TIMESTAMP`
holds the instant Daravel wrote, every connection sets its session time zone
to `+00:00`, whatever the server's own zone is. `DB_TIMEZONE` asks for
another one: an offset (`+07:00`), a zone the server knows by name
(`Asia/Jakarta`), or `SYSTEM` for the zone of the server's host (which is
not the server's `default-time-zone` when that is set).

In a session that is not at UTC, each `TIMESTAMP` Daravel writes is stored
off by the session's offset: seven hours before the real instant at
UTC+07:00. Daravel reads its own rows back unchanged, so nothing looks wrong
until something else reads them: a client in another session time zone, a
report, a server moved to another zone. A `TIMESTAMP` the server fills
itself (`CURRENT_TIMESTAMP`) holds the real instant, and Daravel reads it
shifted by the offset.

A query that sets `time_zone` itself does so for its `DB.transaction`, or for
its `DB.unprepared` script. Its connection is closed after that instead of
going back to the pool, so no other request gets the zone. Outside both, such
a `SET` has no effect on the queries that follow, and the log says so once.

`dartisan doctor` shows a session that is not at UTC as a notice, whatever
`DB_TIMEZONE` is. The driver writes a warning to standard error, once when
its pool opens, for a session that is not at UTC although `DB_TIMEZONE` is
not set: an `initCommands` entry that sets `time_zone` runs after the
driver's own setting and wins. Both read the offset of that moment: in a
zone with daylight saving time a session can be at UTC in winter and an hour
off in summer.

A Laravel application that shares the database stores the same `TIMESTAMP`
instants as Daravel when its connection's `'timezone'` matches its
`app.timezone`: `'timezone' => '+00:00'` for the default `UTC`. Without that
key Laravel's session follows the server. On a server at UTC that is the
same thing. On a server in another zone, a Laravel application with
`app.timezone` at `UTC` stores each `TIMESTAMP` off by the server's offset,
where Daravel stores the real instant: the two then read each other's
`created_at`, and the `expires_at` of a shared access token, shifted by that
offset. Give the Laravel connection the `'timezone'` key, or set
`DB_TIMEZONE` here to the zone its session has (what `SELECT
@@session.time_zone` answers it) until it has one. With `app.timezone` at the
server's zone Laravel stores the real instant as well. A `DATETIME` holds
what each application wrote, so the two agree on it only when `app.timezone`
is `UTC`.

**Upgrading from 1.27 or older.** Until 1.28.0 the session followed the
server when `DB_TIMEZONE` was not set. With `DB_TIMEZONE` set, or on a
server whose zone is UTC, nothing changes. On a server in another zone
(often `SYSTEM`, the host's clock zone; the 1.27 driver warns about it when
its pool opens, and `dartisan doctor` shows it) the `TIMESTAMP` values
written so far are stored off by its offset. From 1.28.0 new values hold the
real instant and the old ones read back shifted, unless you choose first:

- Keep the session as it was: set `DB_TIMEZONE` to what
  `SELECT @@session.time_zone` answers the application's database user on a
  connection that sets no time zone itself (`SYSTEM`, an offset or a zone
  name). Nothing moves, and the rows stay off by the offset.
- Or correct the rows and take the new default.

Correcting them is a data migration to plan table by table, with every
application that writes to the database stopped, after a backup and a trial
on a copy, before the application starts on 1.28.0. The conversion itself,
for the `TIMESTAMP` columns the application wrote:

```sql
SET time_zone = '+00:00';
UPDATE orders
SET created_at = CONVERT_TZ(created_at, '+00:00', '+07:00'),
    updated_at = CONVERT_TZ(updated_at, '+00:00', '+07:00');
```

The last argument is the time zone the session had: its offset, or, for a
zone with daylight saving time, its name (`'Europe/Berlin'`), because the
shift then differs by season; dates in the hour such a zone skips in spring
cannot be restored exactly. Before running it on a table:

- `CONVERT_TZ` answers `NULL` for a zone name until the server's time zone
  tables are loaded, and for a zero date (`0000-00-00 00:00:00`). The
  `UPDATE` would store that `NULL` in a nullable column; in a `NOT NULL`
  column it fails, stores a zero date or stores the time of the correction,
  as the server is set up. `SELECT COUNT(*) FROM orders WHERE created_at IS
  NOT NULL AND CONVERT_TZ(created_at, '+00:00', '+07:00') IS NULL` must
  answer `0`, for every column to correct.
- The statement shifts every value it converts. Values that hold the real
  instant already must not be converted: those the server filled
  (`CURRENT_TIMESTAMP`, a column default), and those written by an
  application whose session matched its dates (a Laravel application with
  `app.timezone` at the server's zone). Where one row holds both kinds,
  convert each column in a statement of its own, with its own `WHERE`.
- A column declared `ON UPDATE CURRENT_TIMESTAMP`, a `TIMESTAMP` or a
  `DATETIME`, that a statement does not set is overwritten with the time of
  the correction: set it to itself in every statement
  (`synced_at = synced_at`). Read `SHOW CREATE TABLE` for every table: the
  first `TIMESTAMP` column of a table created while
  `explicit_defaults_for_timestamp` was off is such a column without having
  been declared so, and stays one after the server is upgraded.

A `DATETIME` the application wrote was never shifted and is not corrected.
A `DATETIME` the server fills (`DEFAULT CURRENT_TIMESTAMP`, `NOW()`) holds
the session's local time: after the change its new values are UTC and the
old ones are not, so the old ones are converted the other way,
`CONVERT_TZ(col, '+07:00', '+00:00')`; in a zone with daylight saving time,
the hour repeated in autumn cannot be told apart.

### Sharing a database with a non-UTC Laravel app

A Laravel application whose `app.timezone` is not `UTC` (say
`Asia/Makassar`, eight hours east) writes every date as the wall clock of
that zone. What a column then holds depends on its type:

| Column | What it holds | In Daravel |
| :-- | :-- | :-- |
| `TIMESTAMP` (MySQL, MariaDB), `timestamptz` (PostgreSQL) | An instant: the server converts it from and to the session time zone. | `Cast.dateTime`. Laravel stores the real instant when its connection's `'timezone'` matches its `app.timezone` ([Session time zone](#session-time-zone)). |
| `DATETIME`, `DATE` (MySQL, MariaDB, SQLite), `timestamp`, `date` (PostgreSQL) | The text as written, without a zone: the wall clock of `app.timezone`. | `Cast.dateTimeIn('Asia/Makassar')`, `Cast.dateIn('Asia/Makassar')`. |
| `TIME` | A time of day, without a date. | A string: without a date, no offset applies. |

`Cast.dateTimeIn(zone)` writes a `DateTime` as `Y-m-d H:i:s` on the wall
clock of the IANA zone, with its daylight saving time, and reads text
without a zone in that zone: the attribute is the instant, in UTC, as with
`Cast.dateTime`. `Cast.dateIn(zone)` writes the date of the zone and reads a
date as the instant its day starts there (`2026-01-15` in `Asia/Makassar` is
`2026-01-14T16:00:00Z`). An unknown zone name throws when the model
definition is built.

```dart
static final ModelDefinition<Booking> definition = ModelDefinition<Booking>(
  table: 'bookings',
  factory: Booking.new,
  casts: {
    'starts_at': Cast.dateTimeIn('Asia/Makassar'), // DATETIME
    'day': Cast.dateIn('Asia/Makassar'), // DATE
    'paid_at': Cast.dateTime, // TIMESTAMP
    'created_at': Cast.dateTime,
    'updated_at': Cast.dateTime,
  },
);
```

Laravel's `timestamps()` makes `TIMESTAMP` columns on MySQL and MariaDB,
but `timestamp without time zone` on PostgreSQL and `datetime` on SQLite,
which hold no zone. Where `created_at`,
`updated_at` or `deleted_at` hold no zone, cast them with
`Cast.dateTimeIn` as well: saving a model, `increment`, a query's `update`,
`delete` (soft) and `restore` then stamp them on the zone's wall clock.

A time the zone shows twice, in the hour the clocks go back, is read as PHP
and Carbon read it: the offset in effect at that wall-clock time taken as
UTC, which is the first occurrence west of UTC (`01:30` in New York on
1 November 2026 is `01:30 EDT`) and the second at or east of it (`02:30` in
Berlin on 25 October 2026 is `02:30 CET`). A time the clocks skip moves
forward by the gap, as in PHP: `02:30` in New York on 8 March 2026 is
`03:30 EDT`, and that is what a string with it is stored as. In the hour
the clocks repeat, two instants have the same wall clock: written to a
column without a zone, one of them reads back as the other. West of UTC
the second reads back as the first, an hour early; at or east of UTC the
first reads back as the second, an hour late (in Berlin, `00:30Z` on
25 October 2026 is written as `02:30` and reads back as `01:30Z`). That is
so for any application that stores the wall clock.

The zone data Daravel uses (`package:timezone`) ends in 2037. After that a
zone with daylight saving time stays on its standard time, where PHP goes
on with the zone's rule: a summer date after 2037 (in New York, Berlin,
Sydney) is written and read an hour off from what the Laravel application
writes and reads. A zone without daylight saving time, such as
`Asia/Makassar`, is not affected. A `DateTime` whose wall clock in the zone
falls outside the years 1 to 9999 throws when it is written, and such text
reads as `null`.

What does not change:

- The session time zone stays UTC, so `TIMESTAMP` columns keep holding
  instants.
- A `DateTime` bound to a query (`where`, `insert`, `ModelQuery.update`,
  raw SQL) is still sent in UTC, and casts do not apply there. To compare
  with or write a wall-clock column, bind what the cast writes:
  `where('starts_at', '>=', Cast.dateTimeIn('Asia/Makassar').set(from))`,
  and for `whereDate`, `Cast.dateIn('Asia/Makassar').set(day)`. The
  shortcuts that compare with the current time (`wherePast`, `whereToday`,
  `whereBeforeToday` and the others) use now and today in UTC, which is not
  the zone's date for part of each day: compare with the cast's value
  instead (`where('starts_at', '<', cast.set(Clock.now()))`).
- `Model.toJson` still writes the instant (`2026-01-15T01:00:00.000000Z`).
  To write the wall clock, as a Laravel `datetime:Y-m-d H:i:s` cast does in
  that application, give the cast a PHP `date()` format:
  `Cast.dateTimeIn('Asia/Makassar', format: 'Y-m-d H:i:s')` writes
  `2026-01-15 09:00:00`, and the zone tokens (`e`, `T`, `P`, `c`) describe
  the zone (`Asia/Makassar`, `WITA`, `+08:00`).
- `Cast.dateTime` and `Cast.date` stay in UTC. There is no connection-wide
  zone: a cast cannot tell a `DATETIME` from a `TIMESTAMP`, and the
  `created_at` of a Daravel model is usually a `TIMESTAMP` cast with
  `Cast.dateTime`, which must stay an instant.

`dartisan model:sync` gives a column cast with `Cast.dateTimeIn` or
`Cast.dateIn` a `DateTime` accessor, and leaves the `casts:` map as it is
written.

PostgreSQL's `infinity` and `-infinity`, in a `date`, `timestamp` or
`timestamptz`, are not dates a `DateTime` can hold. A row gives them as text,
`'infinity'`, as PDO does, also inside an array beside its `DateTime`s. The
same holds for a date past September 275760, where `DateTime` ends
(`'5874897-01-01'`). A date cast throws a `FormatException` for them, as Carbon
does in Laravel, and so does `toJson` of that model. For a column that holds
them, leave the cast out, or say what they mean to the application:

```dart
// Never ends: null.
'ends_at': Cast.custom<Object>(
  get: (raw) => raw == 'infinity' ? null : Cast.dateTime.get(raw),
  set: Cast.dateTime.set,
),
```

A `daterange`, `tsrange` or `tstzrange` with such a bound is the text of the
whole range (`'[2024-01-01,infinity)'`), which can be written back as it is. Any
other, also an open one (`[2024-01-01,)`), is a `DateRange` or `DateTimeRange`
of `package:postgres`.

## Drivers and connections

Each database client is a package. MySQL and MariaDB already work this way.
For SQLite (`daravel_sqlite`) and PostgreSQL (`daravel_postgres`), the
packages re-export the drivers that are still built in, so adding one
changes nothing today. In a later 1.x minor release, `package:daravel`
stops depending on any database client, and the drivers live only in these
packages; that release says so in its upgrade notes. A project that already
depends on its driver package then upgrades without changes, and no longer
builds or ships the clients it does not use.

`dartisan db:install` adds a driver package, registers it and documents its
settings:

```bash
dart run bin/dartisan.dart db:install pgsql     # or sqlite, mysql, mariadb
```

| It changes | With |
| :-- | :-- |
| `pubspec.yaml` | `daravel_postgres: ^<version>` (then `dart pub get`; `--no-get` skips it) |
| `bootstrap/app.dart` | the import and `.withPostgres()` (or `.withSqlite()`) after `Application.configure(...)`; MySQL and MariaDB go in `bootstrap/database.dart` when the project has that file |
| `.env.example` | a commented block with the driver's `DB_*` keys; for PostgreSQL also a note that `DB_POOL_SIZE` unset is sized for the isolates when `APP_ISOLATES` is `auto` or unset, and 10 for each with a number ([Operations](operations.md#database-connections)) |

Running it again changes nothing.

### SQLite or PostgreSQL

SQLite is for development, tests and deployments with one isolate.
PostgreSQL (or MySQL and MariaDB) is for production with `APP_ISOLATES`
greater than 1.

SQLite works with several isolates: every isolate opens the same file in
WAL mode and waits up to 5 seconds (`busy_timeout`) for another isolate's
write lock. But SQLite calls are synchronous, so while a worker waits for
that lock its whole event loop waits too, and so does every request on
that worker. Writes are serialized across the server: `DB.transaction`
begins with `BEGIN IMMEDIATE`, taking the write lock up front, so a
transaction that reads and then writes is never refused because another
isolate wrote in between, and a lock still busy after the wait throws an
error that `attempts:` retries. Within one isolate, a query outside a
transaction waits for that transaction to end, also at most 5 seconds
(`busy_timeout` in the connection's options, in milliseconds, changes both
waits). `serve` logs a
warning when it starts several isolates on a SQLite file, and
`dartisan doctor` notes it; see [Operations](operations.md) for sizing
PostgreSQL connections.

### Switching the default database

The models, queries and migrations do not depend on the driver. To move an
application from SQLite to PostgreSQL:

1. `dartisan db:install pgsql`.
2. In `.env`: `DB_CONNECTION=pgsql` and `DB_HOST`, `DB_PORT`, `DB_DATABASE`,
   `DB_USERNAME`, `DB_PASSWORD`.
3. `dartisan migrate`, or copy the existing data across with `db:transfer`
   (below), which migrates the new database first.

Since 1.29 a `pgsql` (and its aliases `postgres`, `postgresql`), `mysql`
or `mariadb` connection whose database is `:memory:` is refused when it
opens: a `ConfigException` names the connection, and the driver (also one
registered with `withDatabaseDriver`) is not made, so no server is
contacted. `:memory:` is SQLite's, and the database `testEnv()` sets for
tests ([Testing](testing.md#a-test-application)); a `DB_CONNECTION=pgsql`
that keeps it would otherwise reach the server `.env` names.

### Database URLs

`DB_URL` sets a database with one value, as in Laravel 12, so a `.env` that
uses it works for both frameworks:

```dotenv
DB_CONNECTION=pgsql
DB_URL=postgres://app:secret@db.internal:5432/shop?sslmode=require
```

It is merged the way Laravel's `ConfigurationUrlParser` merges it, and
Daravel's tests compare the result with Laravel's own:

- The scheme sets the driver: `postgres` and `postgresql` mean `pgsql`,
  `mysql2` means `mysql`, and `sqlite3` means `sqlite`.
- The host, port, user, password and database the URL contains replace the
  `DB_*` values. Parts it leaves out keep them (`DB_PORT`, `DB_DATABASE`,
  ...). A user without a password (`app@db`) keeps `DB_PASSWORD`, as in
  Laravel; `app:@db` sets an empty one. User and password are URL-decoded,
  so write `@` as `%40`. A malformed URL stops the boot with an error that
  shows it with the password masked.
- The query string adds options (`sslmode`, `charset`, `timezone`, ...);
  `true`, `false`, `null` and numbers are read as such.

As in Laravel, `DB_URL` applies to every built-in connection, and
`DB_CONNECTION` picks which one is used.

### A database on the same machine

A database server on the machine of the application is reached over its Unix
socket with less work than over TCP at `127.0.0.1`: no packets are made and
taken apart. What the database and Daravel do stays the same. Requests with one
to three short statements took the application 5 to 10 % less CPU in our
measurements, on PostgreSQL and on MySQL. With requests that insert one row each
(one isolate with a pool of 20, 64 requests at once, two cores for the database,
its data on a disk) the socket gave 8 % more requests a second on PostgreSQL 16
and on MySQL 8.4, and 10 % more on MariaDB 11.8. That is one machine, and no
promise for yours. [When a pool of 20 pays](operations.md#when-a-pool-of-20-pays)
is a question of its own.

```dotenv
# PostgreSQL: the directory of the socket, or the file in it
DB_HOST=/var/run/postgresql

# MySQL and MariaDB: the file, as in Laravel. It wins over DB_HOST.
DB_SOCKET=/var/run/mysqld/mysqld.sock
```

`dartisan doctor` names the setting when it finds such a server reached over
TCP. What to know before you change it:

- **The login may be another one.** PostgreSQL has lines of their own for the
  socket in `pg_hba.conf` (`local`), often `peer`: the role is then the system
  user that runs the application, without a password. For MySQL the connection
  comes from `localhost`, so it needs the account `'app'@'localhost'` and not
  `'app'@'127.0.0.1'`.
- **The user of the application needs access** to the file and its directory. An
  error of the connection names the path.
- **No TLS.** Nothing leaves the machine. Take `DB_SSLMODE` out: PostgreSQL
  has no TLS on a socket and the connection would fail. MySQL and MariaDB
  would encrypt, but check no certificate, not with `verify-full` either.
- **`DB_URL`** with a host wins over `DB_HOST`. Leave the host out of it
  (`postgres://app:secret@/shop`), or use the settings of their own. For MySQL,
  `?unix_socket=/path` does what `DB_SOCKET` does, and either wins over the host
  of the URL: a `DB_SOCKET` that is left over in `.env` takes the connection
  there.
- **In containers** the socket is a file in the container of the database. The
  application needs it through a volume that both mount.

On Linux [Daravel's own core](deployment.md#daravels-own-core) carries these
connections too; elsewhere `dart:io` does.

### TLS to the database server

`DB_SSLMODE` (or `?sslmode=` in `DB_URL`) sets TLS for PostgreSQL and
MySQL/MariaDB, with libpq's names:

| `DB_SSLMODE` | PostgreSQL | MySQL and MariaDB |
| :-- | :-- | :-- |
| `disable` (MySQL: `DISABLED`) | no TLS | no TLS |
| `require` (MySQL: `REQUIRED`, `PREFERRED`) | TLS, certificate not checked | TLS, certificate not checked, unless a CA is given |
| `verify-full`, `verify-ca` (MySQL: `VERIFY_IDENTITY`, `VERIFY_CA`) | TLS, certificate and host name checked (`verify-ca` too, with a warning) | TLS, certificate and host name checked |
| unset | no TLS; with a CA, as `verify-full` | no TLS; with a CA, as `verify-full` |
| `prefer`, `allow` | no TLS, with a warning when the first connection opens | as `require` |
| another value | refused, naming the six modes (`required` used to mean no TLS): at boot for the default connection, at first use for another | in `DB_SSLMODE`, starting with `verify`: as `verify-full`; otherwise as `require`; both with a warning. In `DB_URL`: refused |

The mode is read in any case, with `-` or `_` (`REQUIRE`, `verify_full`).
Only `DB_SSLMODE` falls back with a warning on MySQL: an `sslmode` in
`DB_URL` that is not one of `disable`, `disabled`, `allow`, `prefer`,
`preferred`, `require`, `required`, `verify-ca`, `verify-full`,
`verifyfull` or `verify-identity` is refused at boot, for every driver.

`require` encrypts the traffic but does not stop an active attacker: anyone
between the application and the server can present a certificate of their
own and read the password and the data. Use `verify-full` in production.

PostgreSQL takes the CA that signed the server certificate from
`DB_SSLROOTCERT` (`?sslrootcert=` in `DB_URL`), and a client certificate
from `DB_SSLCERT` with its key in `DB_SSLKEY`, the names Laravel's
`PostgresConnector` passes to libpq; a file that cannot be read fails the
connection with an error that names the setting. A CA without `DB_SSLMODE`
means the server is verified (`verify-full`); until 1.31 the connection
then stayed without TLS. `require` with `DB_SSLROOTCERT` is refused: libpq
checks the chain for that pair (as `verify-ca`), and this driver cannot check it without the
host name. Use `verify-full` to check the certificate, or remove
`DB_SSLROOTCERT` to encrypt without checking.

MySQL and MariaDB take the CA that signed the server certificate from
`DB_SSLROOTCERT`, or from `MYSQL_ATTR_SSL_CA`, the name of Laravel's
`config/database.php`, so a shared `.env` works for both. As PDO MySQL does,
a CA without `DB_SSLMODE` means the server is verified. `verify-ca` is
checked as strictly as `verify-full`: the TLS layer of Dart reports a wrong
chain and a wrong host name the same way, so the host cannot be skipped.

```dotenv
DB_CONNECTION=mysql
DB_HOST=db.internal
DB_SSLMODE=verify-full
DB_SSLROOTCERT=/etc/ssl/db-ca.pem
```

A server in Docker or on the same host often uses the certificate MySQL or
MariaDB generates on first start, which no CA signed: `require` connects to
it, `verify-full` refuses it before the password is sent.

#### MySQL without TLS: the server's public key

Without TLS, MySQL 8's default `caching_sha2_password` sends the password
encrypted to the server's RSA public key whenever the account's password
is not in the server's cache yet: the first login after a restart, after
`FLUSH PRIVILEGES` or after a password change. By default the driver asks
the server for that key, as the `mysql` client's
`--get-server-public-key` does. An active attacker on the network can hand
over a key of their own and read the password. On a network you do not
trust, use TLS, or pin the key:

```dotenv
DB_CONNECTION=mysql
DB_SSLMODE=disable
# The server's public_key.pem (in its data directory, or
# SHOW STATUS LIKE 'Caching_sha2_password_rsa_public_key').
DB_MYSQL_SERVER_PUBLIC_KEY=/etc/mysql/server-public-key.pem
```

| Setting | `DB_URL` | Meaning |
| :-- | :-- | :-- |
| `DB_MYSQL_SERVER_PUBLIC_KEY` | `?server_public_key=` | a PEM file with the server's RSA public key (`BEGIN PUBLIC KEY` or `BEGIN RSA PUBLIC KEY`), as PDO's `MYSQL_ATTR_SERVER_PUBLIC_KEY` and the `mysql` client's `--server-public-key-path`. The key is then never asked of the server |
| `DB_MYSQL_PUBLIC_KEY_RETRIEVAL` | `?public_key_retrieval=` | `false` never asks the server for its key; `true` allows it. Unset: allowed unless a key is pinned, as before |

Only the first key block of the file is used, without the text around
it. A file that cannot be read or holds no RSA public key the client can
encrypt with (an odd modulus of 1024 to 16384 bits, an odd exponent from
3, strict DER), and a retrieval value that is not a boolean, are reported
at boot for the default connection (`dartisan doctor` too), and when
another connection is first used. The key covers `caching_sha2_password`
only: the driver does not implement `sha256_password`, and refuses a
switch to it or to `mysql_clear_password`. A pinned key does not stop a
server, or someone posing as one, from switching the login to
`mysql_native_password`, which sends a hash of the password that can be
attacked offline: TLS with `verify-full` is the full protection. Over TLS the password goes through TLS and the
key is not used. With retrieval off and no key, a login that needs the full
password fails with `Auth plugin caching_sha2_password requires TLS, a
pinned serverPublicKey, or allowPublicKeyRetrieval: true`. MariaDB does
not use `caching_sha2_password`, so both settings change nothing there.

A `DB_URL` that names MySQL makes every `DB_*` connection a MySQL one,
the default `sqlite` too when `DB_CONNECTION` is not set: each then starts
from the MySQL connection's settings, the key, the retrieval and
`MYSQL_ATTR_SSL_CA` included (and a PostgreSQL URL from PostgreSQL's,
whose CA is `DB_SSLROOTCERT` only). In `DB_URL`, `sslmode`, `sslrootcert`,
`sslcert`, `sslkey`, `server_public_key` and `public_key_retrieval` are
taken as written (`00123` and `null` are file names or values, not
numbers or none), and an empty one is refused rather than read as unset;
`sslmode` must be a mode (`disable`, `allow`, `prefer`, `require`,
`verify-ca`, `verify-full`, `verifyfull`, or MySQL's `disabled`,
`preferred`, `required`, `verify-identity`), so `?sslmode=null` or a typo
is refused instead of weakening `DB_SSLMODE=verify-full`, where the env
value would only warn; `sslcert` and `sslkey`, a client certificate, are
PostgreSQL's: MySQL and MariaDB read none, so there they are ignored; `public_key_retrieval` is read as
`DB_MYSQL_PUBLIC_KEY_RETRIEVAL` is (`null` or `0x1` is refused).
`ConnectionConfig.withUrl` called directly refuses a URL that turns a
PostgreSQL connection into MySQL or back, since its TLS and key settings
are its own driver's: apply the URL to the connection of the driver it
names, as `DB_URL` is. A key given to `MySqlDriver(serverPublicKey: ...)` directly
meets the same rules, its key block alone is kept, and the client itself
refuses a modulus under 1024 bits.

### Several databases at once

The `DB_*` keys configure one database. Add others with their own settings
in `bootstrap/app.dart`, for example from a URL in Laravel's `DB_URL`
form:

```dart
Application.configure(basePath: basePath ?? Directory.current.path)
    .withDatabaseConnection(
      'legacy',
      (env) => ConnectionConfig.fromUrl(env.string('LEGACY_DB_URL')),
    )
```

```dotenv
LEGACY_DB_URL=mysql://shop:secret@10.0.0.5:3306/shop
```

`ConnectionConfig.fromUrl` reads `pgsql://`, `mysql://`, `mariadb://` and
`sqlite:` URLs, and the query string sets `sslmode`, `pool`, `charset` and
`timezone`. A `sqlite:` URL has none: a `?` belongs to the name of the file.
A connection whose driver is MySQL or MariaDB still needs that driver
registered (`db:install mysql`).

Queries and models pick a connection by name:

```dart
final orders = await DB.table('orders', connection: 'legacy').get();

final class LegacyOrder extends Model {
  static final ModelDefinition<LegacyOrder> definition =
      ModelDefinition<LegacyOrder>(
        table: 'orders',
        connection: 'legacy',
        factory: LegacyOrder.new,
      );
  @override
  ModelDefinition<LegacyOrder> get modelDefinition => LegacyOrder.definition;
}
```

Transactions are per connection, as in Laravel. Queries on another
connection inside `DB.transaction(...)` do not join it, so they commit even
when it rolls back. `DB.transaction(..., connection: 'legacy')` starts a
transaction of its own on that connection. Inside it, the default connection
still knows its own transaction: queries on it are part of the outer one,
`DB.transaction` on it is a savepoint there, and `DB.inTransaction` is true.

```dart
await DB.transaction(() async {
  final order = await Order.create({'total': 100});
  await DB.transaction(() async {
    await DB.table('orders', connection: 'legacy').insert({'id': order.id});
    // Part of the outer transaction, as a query on the default connection.
    await order.update({'exported': true});
  }, connection: 'legacy');
});
```

Two databases do not commit together, so mind the order:

- The inner transaction commits when its body ends. The outer one can still
  roll back after that, with everything done on its connection.
- `attempts:` retries a transaction, not a savepoint. When the inner
  transaction is retried, its body runs again, and what the failed attempt
  wrote on the outer connection stays. Write there after the inner one has
  returned. A transaction is retried only for an error of its own connection:
  a deadlock on the outer one goes on to the outer transaction, and for a
  deadlock on the inner one the inner transaction needs `attempts:` itself.
- A savepoint on the outer connection ends with the inner body that opened it.
  When that body is given up (its `timeout:` passed, or it was cancelled),
  fails, or returns without `await`ing the savepoint, the savepoint rolls back
  and the outer transaction goes on without it. Whatever the body still asks of
  the outer connection then throws: a `TransactionTimeoutException`, an
  `OperationCancelledException` or a `StateError`. A body that was given up
  gets that error from every connection, except in
  `CancellationToken.uncancellable`: what runs there still reaches a connection
  without a transaction, so a lock taken there is given back.
- When the outer transaction ends first (its `timeout:` passed, or its body
  did not `await` the inner one), the inner one goes on and commits or rolls
  back by itself. Whatever names the outer connection there throws the same
  errors, and so does a savepoint on it that the inner body is waiting for.
- A query on the outer connection that the inner body called and did not
  `await` is finished, and the outer transaction waits for it. If it fails,
  the outer one rolls back, while the inner one may have committed.
- Give branches that run at once (`Future.wait`) the same order of
  connections. With SQLite or a pool of one, two that begin in opposite order
  each wait for the connection the other holds.

### Comparing the migrations with a database

`dartisan schema:diff` runs the application's migrations in an empty
scratch database and compares the result with a live one, table by table
and column by column. It reports:

- tables and columns that the migrations create and the database lacks,
  or the other way around;
- per column, differences in type, nullability, default (an expression
  against a literal included), generation, auto increment and, on MySQL
  and MariaDB, `ON UPDATE CURRENT_TIMESTAMP` (Laravel's
  `useCurrentOnUpdate()`). The SQL
  keywords of a default (`CURRENT_TIMESTAMP`, `NULL`) match in any case;
  a literal string is compared as the database stores it, so `'true'`
  and `'TRUE'` differ. A migration gives a column its `ON UPDATE` with
  [`useCurrentOnUpdate()`](#column-modifiers-that-depend-on-the-database);
- per table, since 1.37.0, primary keys, unique keys, indexes, foreign keys
  and checks that only one side has, by what they are and not by their name:
  `UNIQUE (email)`, `FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE
  CASCADE`. One that is different on the two sides is on two lines. The
  condition of a partial index and the expression of a functional one count,
  and on MySQL and MariaDB the length of a prefix. SQLite keeps such an index
  as it was written, and so it is compared: `WHERE` and `where`, or `sku` and
  `"sku"`, are a difference there. An `enum` of PostgreSQL is a check, as in
  Laravel.

What it does not compare, and says so in its output and its help: the names of
keys and indexes, whether a unique key of PostgreSQL is a constraint or an
index alone (`ON CONFLICT ON CONSTRAINT` needs the constraint), character sets
and collations, comments, views, triggers, functions, types and domains made
with `CREATE`, sequences ([below](#postgresql-sequences-at-a-cutover)), rights,
and the storage of a table (engine, partitions); on SQLite, checks, whether a
foreign key is deferred (`DEFERRABLE INITIALLY DEFERRED`) and what a key does
on a conflict (`UNIQUE ON CONFLICT IGNORE`). Look at those yourself (`SHOW
CREATE TABLE` on MySQL and MariaDB, `pg_dump --schema-only` on PostgreSQL).
Triggers above all: a database that Laravel and Daravel share keeps them, one
that the migrations build has none.

Some differences are expected with a database that Laravel 12 made: its
`json()` is `json` on PostgreSQL, where a migration here makes `jsonb`; its
`cache` tables have `expiration` as an `integer` when it made them before
12.55, as those of Daravel before 1.37 do, where the migration of the
framework makes a `bigint` now; and it leaves a generated column nullable
on SQLite, MySQL and MariaDB.

It exits 0 when the database matches, 1 on any difference, and 2 when it
could not run (an application that does not boot, a connection that
fails, a migration that throws, a refused scratch database, a temporary
database it could not drop, a PostgreSQL role that sees only some
columns of a table it compares, since `information_schema` lists only
the columns granted: grant it `SELECT` on the whole table), so a CI step
can gate a cutover to a database that Laravel built:

```bash
dart run bin/dartisan.dart schema:diff --connection=mysql://app:secret@db.internal:3306/laravel
dart run bin/dartisan.dart schema:diff --tables=users --tables=orders
```

```
+-------+---------------+--------------------------+------------+-------------------------------+
| Table | Column        | Difference               | Migrations | Database                      |
+-------+---------------+--------------------------+------------+-------------------------------+
| users | ts_created_at | default                  | NULL       | unix_timestamp() (expression) |
| users | legacy_flag   | column not in migrations |            | tinyint(1)                    |
+-------+---------------+--------------------------+------------+-------------------------------+
2 difference(s).
```

- **`--connection`** is the database compared, by connection name or URL.
  It defaults to the default connection. The command only reads it. A
  SQLite file is opened read-only, so SQLite never writes to the database
  file (a read-only connection neither rolls back a journal nor
  checkpoints the write-ahead log; on a database in WAL mode it may make
  or update the `-wal` and `-shm` files through which its readers
  coordinate). SQLite's online backup copies its pages within one read
  transaction, a consistent snapshot under SQLite's own locks, the
  write-ahead log and a linked file included, into a temporary directory
  that only its owner reads. A page copy needs none of the application's
  collations or functions. The
  command reads the snapshot and removes it at the end, also on Ctrl-C or
  `SIGTERM`; when it cannot be removed, the command exits 2 and names the
  directory. A database that stays locked by a writer for more than 5
  seconds, or that a read-only connection cannot read (a journal left by
  a crashed process), exits 2, as does a snapshot that fails (a full
  disk). The copy takes 25,600 pages at a time (100 MB of SQLite's usual
  ones): Ctrl-C ends it between two steps, and so does a lock that lets
  nothing be copied for 5 seconds (since 1.37.0). While it goes on it may
  take as long as it needs, and unless the database is in WAL mode its
  writers wait for it. A file that does not exist is refused (exit 2), not made. The application boots first, as for every `dartisan`
  command, so what its providers do at boot (a query on the default
  connection) has happened before the command starts; the promise covers
  what `schema:diff` does.
- **`--scratch`** is where the migrations run, by connection name or URL.
  It must have no table: the command refuses one that has any, or that is
  the database compared (by host and name, and then by what the servers
  say they are, so that two host names of one server do not pass), or
  that is SQLite in memory (`:memory:`, where
  each connection has a database of its own). A SQLite scratch database
  is a new file the command makes, and removes at the end: a path where
  something exists (a file, a link, a `-wal`, `-journal` or `-shm` file)
  is refused, and the file is created only where nothing is, so that it
  cannot be the database compared under another name. Its directory is
  resolved before the file is made, and the command uses and removes
  that file by the path it resolved to, also when a link on the way to
  it changes during the run; a file it cannot remove is named, and the
  command exits 2. On MySQL and
  MariaDB the database a connection is in is compared to its name as the
  server compares names (`lower_case_table_names`). It runs the
  migrations there and drops every table again afterwards, also when a
  migration throws. On PostgreSQL, MySQL and MariaDB, the connection is
  checked to be in its own database (`current_database()`, `DATABASE()`)
  before the check that it is empty, before the migrations and before it
  is emptied; one that is in another database (an `init_commands`
  `USE`) is refused. What the servers say they are is read on both
  sides, level by level, each with the database's name: on PostgreSQL
  `system_identifier` (from `pg_control_system()`) and the server's start
  time; on MySQL `@@server_uuid` and `@@hostname` with `@@port` (the
  server's port, not the connection's; MariaDB has no `@@server_uuid`).
  Agreeing at any level both sides read means the same database. A level
  a server refuses for want of a right or a name is skipped; when the two
  sides share no level, the command refuses too (exit 2) and names what
  it could not read.
- **The migrations run in an application of their own**, booted with the
  scratch database as its only connection. A migration that writes
  through `DB`, pushes a job on the `database` queue or fires an event
  whose listener writes, writes into the scratch database, never into the
  database compared. A migration that names another connection
  (`DB.connection('mysql')`) fails, and the command exits 2. The tables of
  Horizon, the activity log, the sessions, broadcasting and Pulse, which are
  made on the connection of their setting (`HORIZON_STORE_CONNECTION`), are made in
  the scratch database too. When the default connection is compared and the
  setting names another one, a table it lacks is no difference: a line names
  the table and its connection, and what to run to compare it there
  (`--connection=<that connection> --tables=<table>`). With any other
  `--connection`, a URL above all, a table it lacks is always a difference,
  also when the setting puts it elsewhere: the command cannot tell what that
  database is for. The line says then where the setting puts it. A setting
  that names the default connection is as none.
- **Without `--scratch`**, the migrations run in a temporary database on
  the compared database's server: `<database>_schema_diff_<suffix>`,
  dropped at the end, also on Ctrl-C or `SIGTERM` (the command then
  exits 130 or 143). For SQLite it is a temporary file. Its connection
  has the options of the compared database's connection, except
  `init_commands`, whose `USE` would lead it back there, and on
  PostgreSQL a `search_path` of `public`, where its tables are. That needs the
  right to create a database. Without it, pass an empty one with
  `--scratch`. On PostgreSQL the sessions still open on it are ended
  first, so the drop does not wait for them. A temporary database that
  could not be dropped (a user with the right to create but not to drop)
  is named, and the command exits 2, whatever the comparison found.
- **The scratch database must be the same kind as the one compared.**
  Both are PostgreSQL, both MySQL, or both MariaDB: column types differ
  between them on their own. A scratch database of another driver is
  refused before any connection. MySQL and MariaDB are told apart by what
  the server reports (`VERSION()`), not by the URL: a `mysql://` and a
  `mariadb://` URL to one MariaDB are the same kind.
- **`APP_ENV=production` needs `--force`**, as `migrate:fresh` and
  `db:transfer` do, since the command creates and drops a database. Pass
  it for a CI check against a production-like server.
- **`--tables`** limits the comparison, repeated per table. The
  `migrations` ledger is never compared.
- **On SQLite, types compare without case and length**: a table Laravel
  built says `varchar`, the same one built by Daravel `VARCHAR(255)`, and
  SQLite takes no notice of the length (only `tinyint(1)`, a boolean to
  `model:sync`, is not `tinyint`). A primary key that looks like the rowid and
  is not (`INTEGER(8) PRIMARY KEY`, `INTEGER PRIMARY KEY DESC`, a table
  `WITHOUT ROWID`), so that SQLite does not number the rows itself, is told as
  a key of its own: `PRIMARY KEY (id) (not the rowid)`. The keywords of a
  default
  (`current_timestamp` and `CURRENT_TIMESTAMP`) match in any case too; a
  quoted string keeps its case. A default is compared as its value and whether
  it is an expression, not as the text shown. SQLite reports a default as
  the `CREATE TABLE` has it, so a literal is compared as the value that the
  column takes from it (since 1.37.0): `draft` and `'draft'`, `0x10` and
  `16`, no default and `NULL` are the same, and so are Laravel's `'0'` and
  a migration's `0` in an integer column.
- **A string is shown in quotes** where the database reports it without
  them (MySQL), so `none` is no default and `'none'` is that string.

The type is compared as `Schema.getColumns` reports it, but on PostgreSQL
(since 1.37.0) as `format_type` writes it, with its length:
`character varying(100)` is not `character varying(255)`, nor `text[]`
`integer[]`. With `APP_ENV=production`, `mcp:serve` does not open the
command (it creates a database); run it in a terminal.

### Copying data between databases

`dartisan db:transfer` copies an application's data to another database,
for example from the SQLite file used in development to PostgreSQL:

```bash
dart run bin/dartisan.dart db:transfer --from=sqlite --to=pgsql://app:secret@db.internal:5432/app
dart run bin/dartisan.dart db:transfer --from=sqlite --to=pgsql --dry-run   # counts, changes nothing
```

`--from` and `--to` take a connection name (`sqlite`, `pgsql`, a
`withDatabaseConnection` name) or a URL. The `DB_*` keys configure every
built-in connection at once, so a URL is how one `.env` reaches two
databases.

- **Schema.** The target is migrated with the application's migrations
  first (`--no-migrate` when it already is). Each database gets its own
  column types rather than a translation of the source's DDL. The tables that
  a setting puts on another connection (`ACTIVITY_LOGGER_DB_CONNECTION`) are
  made on the target too, and nothing on that connection. Tables that
  no migration creates are listed and skipped, and the `migrations` ledger
  is never copied.
- **Order and atomicity.** Tables are copied parents first, following the
  target's foreign keys, in one transaction on the target. A failure
  leaves the target as it was. On PostgreSQL, foreign keys are deferred
  during the copy and checked once at the end, so rows that reference
  later rows (a category whose parent comes after it) or tables that
  reference each other copy too. Their definitions are restored before
  the commit.
- **Values.** `0`/`1` become booleans on PostgreSQL, and a text that it takes
  for one (`on`, `no`); any other is refused. A JSON document, a time,
  an interval or a range of PostgreSQL arrives as the text that PostgreSQL
  shows, with all its digits. Dates become Laravel's `Y-m-d H:i:s` on SQLite
  and MySQL, with the fraction of the second that the column keeps (since
  1.35.0): six digits in a `DATETIME(6)`, none in a plain `DATETIME`. The other
  digits are cut, not rounded, on PostgreSQL too (since 1.38.0).
- **What the target cannot hold.** A value that the target refuses ends the
  copy, and the target stays as it was. Where a database would change one and
  say nothing, the command does (since 1.38.0):

  | Target | Value | What happens |
  | :-- | :-- | :-- |
  | SQLite | a number of more than about 15 digits in a `decimal()` column | the nearest one is written, and a note counts them |
  | SQLite | `NaN` of PostgreSQL | `NULL`, and a note counts them |
  | any | a date of MySQL without a month or a day (`0000-00-00`) | `NULL`, as Daravel reads it, and a note counts them |
  | MySQL | `1.5` for a whole number, an infinity | refused |
  | PostgreSQL | a text with U+0000 | refused |

  These are not told: digits behind the point that a `decimal(8, 2)` does not
  have are rounded by PostgreSQL and MySQL, and a column of single precision
  keeps about 7 digits; a `date` column takes the day alone; `-0.0` is `0.0` on
  SQLite; `jsonb()` and the JSON of MySQL put keys in another order and keep the
  last of two with one name, and MySQL holds a number in JSON as a double.
- **Generated columns.** The target computes its own generated columns,
  and the copy writes nothing into them; when the source's column of that
  name is a plain one, a note says it was not copied. A generated column
  of the source is read like any other, so its values reach a plain column
  of the target.
- **Ids.** Rows keep their primary keys, and the next row gets the id that it
  would have had in the source: one that was given to a row that is gone now is
  not given again (since 1.38.0), where the source remembers it, as SQLite does
  for `AUTOINCREMENT` (`id()`) and PostgreSQL for a role that may read the
  sequence. On MySQL that takes an `ALTER TABLE ... AUTO_INCREMENT`, which no
  transaction gives back: where the last rows of the source are deleted ones it
  runs before the first row, so a copy that fails later leaves the tables empty
  with the higher number, and it runs after the copy where the number has to come
  down. It waits until nobody reads the table in a transaction. A note says where
  it could not be run. PostgreSQL sequences (of
  `serial` and identity columns) continue after the highest copied id, so
  the next insert does not collide; on an empty table at the sequence's
  own start (`START WITH 1000`), and a descending sequence below the
  lowest id. Ids before the sequence's range (an explicit id below its
  `MINVALUE`) leave it at its start too. The sequences move with
  `ALTER SEQUENCE ... RESTART`, which a failed transfer rolls back with
  the rows; the role of `--to` must own them
  ([below](#postgresql-sequences-at-a-cutover)). Ids that reach the end of a
  sequence (its `MAXVALUE`), also one whose row is gone, leave it no next id: the
  transfer stops and changes nothing. One thing a failed transfer does not give back: the numbers
  that a `serial` or identity column took for the copied rows because the
  source has no such column. PostgreSQL never takes a number back, so the next
  row gets a higher one.
- **Safety.** A target table that already has rows stops the transfer
  unless `--truncate` replaces them. With `APP_ENV=production` it needs
  `--force`. Rows are read in chunks of `--chunk` (500), each behind the
  last primary key of the one before it, also when the key has several
  columns (since 1.35.0). A table without a primary key is read by offsets,
  and each chunk takes longer than the last; so is one whose key has a column
  that SQLite lets be `NULL`, or that is not a whole number, a text or a UUID
  on another database. `--tables=users,posts` limits the copy.
  `--truncate` stops when it would delete or change rows of a table that is
  not copied, through a foreign key with `ON DELETE CASCADE`, `SET NULL` or
  `SET DEFAULT` (since 1.37.0): copy that table too, or empty it yourself. Others
  can write to the tables of the target only after the copy has ended; on MySQL
  and MariaDB, which have no such lock, a row that came meanwhile ends the copy
  with an error (since 1.38.0), and nothing is copied. A source and a target that are one database are refused,
  also by another path of the SQLite file or as `localhost` and `127.0.0.1`; two host names of one
  server, or its socket and its port, are not known as one.
- **A source in use.** All tables are read in one transaction, as they were
  when the copy began (since 1.38.0), as `pg_dump` and `mysqldump
  --single-transaction` do: no row arrives without the one it refers to, and the
  application goes on writing meanwhile. What it writes after the start is not in
  the target. For a cutover stop it first: `dartisan down` stops requests, queue
  workers and scheduled tasks, but not what is running already. On MySQL and
  MariaDB this holds for tables of InnoDB; one of MyISAM is read as it is at
  that moment.

  A copy that takes long costs the source something until it ends. PostgreSQL
  cannot clear away rows that were changed or deleted since, so busy tables
  grow; MySQL keeps the old versions of the rows, and SQLite its `-wal` file,
  which grows by what is written. (A SQLite file is in WAL mode from the first
  time that Daravel opens it. Where it cannot be, as on some network drives,
  whoever writes to it waits until the copy has ended, or fails with
  `database is locked`; the command says so.) On PostgreSQL a migration or a
  `TRUNCATE` of a table that is copied waits for the end of the copy, and
  every query of that table waits behind it. So it is on MySQL once the table
  was read; before that it goes through and ends the copy with an error. Do
  not migrate the source meanwhile. A source connection that is lost ends the
  copy, and the rows of the target stay as they were; an
  `idle_in_transaction_session_timeout` of PostgreSQL has to be longer than
  one chunk takes to write.

### PostgreSQL sequences at a cutover

A `serial` or identity column takes its numbers from a sequence, a thing of
its own beside the table, with a position, an owner and rights. What a cutover
must do with it depends on where the rows are:

- **The same database**, Laravel and Daravel side by side or one after the
  other: nothing to move. Both take the next number from the same sequence. If
  Daravel connects as another role than Laravel, that role needs rights beside
  those on the tables: `USAGE` on the sequence of a `serial` column, which
  Laravel's `id()` makes (an insert fails without it with "permission denied
  for sequence"); an identity column needs none.

  ```sql
  GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO app;
  -- and for the tables that role laravel makes later:
  ALTER DEFAULT PRIVILEGES FOR ROLE laravel IN SCHEMA public
    GRANT USAGE, SELECT ON SEQUENCES TO app;
  ```

- **Copied with `db:transfer`**: it moves each sequence behind the highest
  id that was copied or given in the source. That is `ALTER SEQUENCE ... RESTART`, for which PostgreSQL asks
  for the owner of the sequence; `UPDATE` on it, enough for `setval`, is not
  enough here ("must be owner of sequence", and nothing is copied). Run the
  transfer as the role that owns the tables, or as a member of it
  (`GRANT laravel TO app`). The sequence of a `serial` or identity column
  always has the owner of its table: `ALTER TABLE users OWNER TO app` takes it
  along, and `ALTER SEQUENCE` alone cannot change it.
- **Copied by other means** (`COPY`, `INSERT ... SELECT`, logical
  replication): the rows arrive with their ids and the sequence stays where it
  was, so the first inserts collide with them. Move each one after the last
  row has come and before the first insert, which needs `UPDATE` on the
  sequence:

  ```sql
  SELECT setval(pg_get_serial_sequence('users', 'id'), max(id)) FROM users;
  ```

  On an empty table that changes nothing. For a sequence that counts down
  (`INCREMENT BY -1`) it is `min(id)`. Where every copied id is below the
  minimum of the sequence (0 or less, as a rule), `setval` refuses it ("value
  0 is out of bounds"): leave the sequence where it is, its numbers are free.
- **A sequence that no column owns** (`DEFAULT nextval('users_seq')` written by
  hand, in an older schema) is not found by `pg_get_serial_sequence`, and
  `db:transfer` leaves it where it is. Give it to its column first:
  `ALTER SEQUENCE users_seq OWNED BY users.id`.

`schema:diff` tells whether a column counts, and shows the name of its
sequence where the default differs, but not where the sequence stands or whose
it is. Look at that before the cutover:

```sql
SELECT sequencename, sequenceowner, last_value FROM pg_sequences;
```

### Statement timeouts on MySQL and MariaDB

`DB_QUERY_TIMEOUT` (30 s) bounds each statement, except a script run with
`DB.unprepared` on PostgreSQL: only the timeout of the job or request that
runs it, or a `SET statement_timeout` in the script, ends that one. On
MySQL and MariaDB the server enforces it: each pooled connection sets it
once, with no second connection to the server. A statement the timeout
stops fails with `StatementTimeoutException` (as the `previous` of the
`QueryException`)
and is never retried. In `server` mode with a timeout of 1.5 s or more,
the default among them, a wait for a row lock ends before that, with
error 1205, which is retried (see below).

| `statement_timeout_mode` | How | Notes |
| :-- | :-- | :-- |
| `server` (default) | MySQL 5.7.8+ `max_execution_time`, MariaDB 10.1+ `max_statement_time` | MySQL bounds only `SELECT`; a backstop 5 s later closes a connection that still has not answered, and the pool opens another |
| `client` | `KILL QUERY` through a second connection, as before | For a database user that may not `SET SESSION` these variables; the driver also falls back to it, with one warning, when the server refuses |

MariaDB (measured on 11.8) stops some statements without an error: one that it
still plans at that moment is answered as if it had found nothing, with no rows,
a count of 0, or an `UPDATE` of 0 rows. The `CALL` of a procedure with such a
statement says that all is well. It happens mostly when the server has stood
still for `DB_QUERY_TIMEOUT`: a virtual machine that was paused, a disk that did
not answer. So in `server` mode Daravel asks MariaDB how many statements it has
stopped, behind each one that took that long or nearly so, and throws the
`StatementTimeoutException` that the server did not give. The question is a
statement too: `FOUND_ROWS()`, `ROW_COUNT()` and `SHOW WARNINGS` right after such
a slow one answer for the question. A `CALL` that fails so may have done its
work, as with an error of the server itself. A script run with `DB.unprepared` is
believed. Where that cannot be known (a proxy may refuse the question, or ask
another connection), a read, an `UPDATE` or a `DELETE` that took that long and
found nothing has timed out.

In `client` mode, and when a job or a request is out of time, an `UPDATE` or a
`DELETE` on MariaDB that says after its time that it changed nothing has timed
out too, and a `CALL` that says that it is done is believed. Nothing tells of a
statement that ended so because of somebody else's `KILL QUERY`, or of a shorter
limit that the application sets itself (`SET STATEMENT max_statement_time`).

Inside a transaction the backstop holds where the server answers, or stops the
statement, within that time: at a `SELECT`, where a nested transaction sets its
savepoint or releases it, and in both modes at the start of the transaction and
at its `COMMIT`. A connection that says nothing to one of these is gone (a host
that vanished, a firewall that forgot it), and the server rolls back what was
open. A `COMMIT` without an answer is an
[`UnknownCommitException`](#when-nobody-knows-whether-it-committed). What may
be at work for longer is waited for: a write (MariaDB stops one in time, but
answers when it is undone), a `CALL`, an `ALTER TABLE`, a script of
`DB.unprepared`, and in both modes the rollback of a nested transaction, which
takes the time of what it undoes. Any other text that does not begin with
`SELECT` is waited for too: a `SHOW`, a `WITH`, which can be a write, and a
`SELECT` behind a comment. So is a `SELECT` with a time of its own, by
`/*+ MAX_EXECUTION_TIME(600000) */` or by a `SET SESSION` earlier in the
transaction, and any `SELECT` after a `CALL` or a script, which may have set that
time. A `SET SESSION` outside the transaction does not count, one in
`onConnectionOpen` for example. Where a `COMMIT` can take longer than
`DB_QUERY_TIMEOUT` and five seconds, behind a backup that holds
`FLUSH TABLES WITH READ LOCK` for one, raise that timeout.

In a transaction, give that hint also to a `SELECT` of a stored function that
writes, when it can take longer than that. MySQL does not stop such a `SELECT`,
MariaDB answers when what it wrote is undone, and its text does not show what it
is: the connection would be closed at it, and the transaction lost.

The timeout of the job or request a statement belongs to works in both modes,
inside a transaction too: `KILL QUERY` through a second connection stops the
statement ([Operations](operations.md#requests-past-their-timeout)). Each
connection also sets `innodb_lock_wait_timeout` (the server's default is
50 s), so a statement waiting for a row lock, a write or a locking read (`lockForUpdate`,
`sharedLock`), fails with error 1205, which `transaction(attempts:)`
retries after rolling the whole attempt back, as Laravel retries "Lock
wait timeout exceeded". In `server` mode the lock wait is
`DB_QUERY_TIMEOUT` less half a second, rounded down (29 s for 30 s, 1 s
for 2 s), so it ends before the statement timeout, which on MariaDB bounds
every statement and on MySQL every `SELECT`, locking reads included.

The lock wait cannot be shorter than 1 s, so for a `DB_QUERY_TIMEOUT`
below 1.5 s it is the timeout rounded up plus one second (2 s for 1 s)
instead, and the statement timeout ends the wait of each statement it
bounds, not retried: every statement on MariaDB (error 1969), a `SELECT`
on MySQL (error 3024). A write on MySQL, which `max_execution_time` does
not bound, waits that longer lock wait and fails with 1205. In `client`
mode, and when the driver falls back to it, the lock wait is
`DB_QUERY_TIMEOUT` rounded up.

On MySQL a write that runs long without waiting for a lock is bounded by
nothing in `server` mode; use `client` for that. An `initCommands` entry
that sets its own `innodb_lock_wait_timeout` wins (after a fallback to
`client`, only a `SET` whose first assignment sets it for the session,
such as `SET SESSION innodb_lock_wait_timeout = 7`). Set the mode in the
connection options (`statement_timeout_mode`) or with
`MySqlDriver(statementTimeoutMode:)`.

### Prepared statements on MySQL and MariaDB

A query with bindings runs as a server-side prepared statement, and each
pooled connection keeps the statements it prepared, so the next query with
the same SQL text runs without being prepared again. It keeps up to
`DB_STATEMENT_CACHE_SIZE` of them (32 by default; `statement_cache_size`
in a connection's options, or `?statement_cache_size=` in `DB_URL`).
Past that many, the least recently used one is closed, and its SQL is
prepared again when it comes back. The value must be a whole number of at
least 1: anything else stops the boot for the default connection, and
fails another connection when it is first used.

A hot path that uses more distinct statements than that on one connection
prepares them again and again, one round trip each. A larger cache saves
those prepares, but the server holds every statement a connection keeps,
and its `max_prepared_stmt_count` (16,382 by default on MySQL and MariaDB)
counts the statements of every connection of every process and instance.
The connections that can be open at once (see
[Operations](operations.md#database-connections)) times
`DB_STATEMENT_CACHE_SIZE` must stay below it: 80 connections × 256 =
20,480 is already over 16,382, and the server then refuses new prepares
with error 1461. The default stays at 32, so upgrading changes nothing.
New projects have `# DB_STATEMENT_CACHE_SIZE=128` in `.env.example`, which
stays under the default limit up to 127 connections.

Two safeguards:

- **A warning at start.** A pool's first connection reads
  `max_prepared_stmt_count` once. When `DB_POOL_SIZE` ×
  `DB_STATEMENT_CACHE_SIZE` of that pool alone is more than a quarter of
  it, the driver warns once (through `onWarning`, standard error by
  default) with the numbers. Nothing is said when the variable cannot be
  read.
- **A retry at the limit.** When the server refuses a prepare with error
  1461, the connection closes the least recently used half of the
  statements it keeps and prepares once more. A second refusal reaches the
  query as a `QueryException`.

A prepared statement belongs to the database it was prepared in, so after
`USE` (with `DB.unprepared`) each is prepared again. The connection goes back
to the pool with the database that `USE` chose, and the next request that
gets it reads there: choose the first one again before the work ends, or give
each database a connection of its own in the configuration.

The server also reads the text of a statement by the `sql_mode` it was prepared
under (`PIPES_AS_CONCAT`, `ANSI_QUOTES`). After a `SET` of `sql_mode` with
`DB.unprepared` or `DB.statement`, each is prepared again.

MySQL gives a parameter the type of the column it is compared with when it
prepares the statement, and holds on to it when another process changes the
column. A kept statement is prepared again after a minute at most, so this lasts
**up to a minute after a migration that makes a number or a date column a text or
a `BIT`** (`DECIMAL` to `VARCHAR`): until then `code <= ?` still compares numbers,
without an error, and a `DELETE` can take a row that it should leave. In the same
way `? / price`, a parameter divided by a `DECIMAL`, is rounded to four decimals
after any change of the table. Where a minute of that does harm, stop the
application and its workers for such a migration. A wider number or a `DATE` made
a `DATETIME` is safe otherwise, and MariaDB does not have this.

To see what prepares cost, read the server's counters twice under
traffic, a minute apart:

```sql
SHOW GLOBAL STATUS WHERE Variable_name IN
  ('Com_stmt_prepare', 'Com_stmt_execute', 'Prepared_stmt_count');
```

The `Com_stmt_prepare` delta over the `Com_stmt_execute` delta is the
share of executions that needed a fresh prepare, and `Prepared_stmt_count`
is what the server holds now, against `max_prepared_stmt_count`. With
`/metrics` on, each pool counts the same per connection name:
`db_statement_prepares_total` (every prepare it sent),
`db_statement_cache_misses_total` (queries whose statement was not kept)
and `db_statement_cache_evictions_total` (statements closed to make room),
with a `connection` label (`{connection="mysql"}`). Each kept statement in
use is missed once a minute, for its age. A higher steady rate of misses while `Prepared_stmt_count` stays well below the limit says a
larger cache would help. `MySqlDriver(statementCacheSize:, metrics:)` sets
both when you build the driver yourself.

### Statements a transaction leaves behind on MySQL and MariaDB

A transaction, nested or not, whose body returns with statements still
running, for want of an `await`, is whole all the same, as on every database
([Querying](#querying)): success has everything, failure has nothing. The
statements run in their order before `COMMIT` or `RELEASE SAVEPOINT`. If one
of them fails (a duplicate key, say, or a value that cannot be sent, such as a
map with a `NaN` in it), the ones behind it are not sent, that level is rolled
back, and it throws the error. When the body throws, the ones that still wait
are not sent either. A statement that commits by itself (`ALTER TABLE`,
`TRUNCATE`) does so here too: a rollback after it leaves what came before it.

MySQL goes on after most errors, and so does the transaction as long as its
body runs. An error that the body waited for and caught does not count, and
one that comes while the body still waits for something else reaches only who
waits for its statement: the rest is committed. So `await` each one.

### The PostgreSQL client

Queries and transactions reach PostgreSQL through a client that is part of
Daravel. It sends a whole query in one write and reads the reply in one
pass, which costs about half the CPU of `package:postgres`, the client of
1.32 and before. Values, errors (`ServerException` and its subclasses) and
the rules of the pool are the same. `package:postgres` still serves
`LISTEN` and the migration lock.

`DB_PGSQL_CLIENT=package` goes back to `package:postgres` for everything
(`client` in a connection's options). Use it to compare when you find a
difference, and please report it. It is not meant to stay: it lacks some of the
time limits of Daravel's client. When a connection stops answering at the
`BEGIN` of a transaction, it waits for that without end, and `DB_QUERY_TIMEOUT`
does not help.

A connection prepares a statement by name once it has run a few times, and
the server then neither parses nor describes it again. Each connection
keeps up to `DB_STATEMENT_CACHE_SIZE` of them (100 by default); past that
many the least recently used one is closed. One more can be Daravel's own, for
[plain writes](#what-a-connection-keeps). `0` keeps none: every query is
then parsed as it comes, as before 1.33. You need not think of these cases:

- **PgBouncer and other poolers.** The next query may reach another
  server process, so nothing is kept there. Daravel finds out by itself: the
  process that answers is not the one the connection was opened with.
- **A migration that changes a table while the application runs.** The
  first query that meets the change is prepared again and answered. Inside a
  transaction that is impossible, so a `*` query (most ORM queries have
  one) is not run by name there. When a column changes its *type*, a
  transaction that reads it by name, or compares it with a value of the old
  type, can still fail once in each isolate, with `0A000` or an error of
  class `42`; the next one works. Those that run at the same moment can each
  fail once. The values you write are stored as the
  column is now ([below](#what-a-connection-keeps)).
- **`DISCARD ALL`, `DEALLOCATE ALL`.** The connection prepares again.
- **A temporary table, or any `CREATE`, `ALTER` or `DROP` of the application.** A
  kept statement reads the table that its name stands for now, as a new one
  would, also after a rollback.
- **A date written as a word** in the SQL, such as `at >= 'today'` or `'now'`. The
  server reads it when it prepares the statement, so such a statement is never
  kept. (`now()` and `CURRENT_DATE` are read at each run.)
- **Another `search_path`, role or time zone.** The schema of another tenant may
  have other types. So the rest of a transaction runs nothing by name after
  `SET LOCAL search_path`, `SET LOCAL ROLE`, `SET LOCAL TIME ZONE`, a
  `set_config` of one of these, a `DO` block, a `CALL`, or a `SELECT` with a
  function that Daravel does not know, such as `SELECT use_tenant('a')`. A
  setting that has nothing to do with names (`SET LOCAL statement_timeout`,
  `set_config('app.tenant_id', …)`) changes nothing. Not seen is a trigger, or
  a function inside an `UPDATE` or behind a view, that changes the
  `search_path`: set `DB_STATEMENT_CACHE_SIZE=0` when you have one.

#### What a connection keeps

PostgreSQL decides on the type of each parameter when it prepares a statement,
and holds on to it. A text sent for an `integer` column that a migration has made
a `varchar` since would lose its leading zero on the way. So a statement runs by
name only with values that the type gives on as they came, also when the column
has become wider since:

| Column | By name with |
|---|---|
| `bigint`, `integer`, `smallint`, `numeric` | an `int` |
| `text`, `varchar` | a `String`, an `int` |
| `json` | a `String` |
| `boolean` | a `bool` |
| `timestamp`, `timestamptz` | a `DateTime`, or a text such as `2026-01-02 15:30:00` |
| `date` | a text such as `2026-01-02` |
| `uuid` | a text in small letters, with its dashes |

Every other pair is parsed each time, as before 1.33: a text for a number (`'5'`,
`'9.99'`), a `double`, a `DateTime` for a `date`, a text with an offset for a
timestamp, `jsonb`, `char(n)`, `time`, `bytea`, an enum of PostgreSQL, an array.
That costs the server time, not correctness. One value of such a kind is enough
for the whole statement; `null` fits everywhere. So give an id as an `int`.

A statement of your own that names one parameter twice is parsed each time too:
in `CASE WHEN price > $1 THEN $1 / 2 END` the type of the column decides how the
division is done. The query builder never writes one, and each `?` or `:name`
of `DB.select` is a parameter of its own.

Some changes made by another process while the application runs give no error,
and a kept statement does not see them. It is prepared again after a minute at
most, so this lasts **up to a minute after a migration that**

- makes a column narrower or gives it another kind of type: `timestamp` to
  `date`, `numeric` to `integer`, `json` to `jsonb` or `text`, `text` to
  `jsonb`, `citext` or an array. A kept statement compares and calculates with
  the old type: `at < $1` on a column that is a `date` by now still sees the time
  of day of the `DateTime`, so a `DELETE` can remove a day too many.
- creates a table in a schema that comes earlier in the `search_path` than one
  with a table of the same name. A kept statement reads the later one,
  and writes to it: the rows of an `INSERT` are missing in the new table.

A kept statement that a transaction has run already is not prepared again before
that transaction ends: a longer one goes on as it began.

Where a minute of that does harm, stop the application and its workers for such
a migration, or run them with `DB_STATEMENT_CACHE_SIZE=0` until it is done.

By itself PostgreSQL goes over to one plan for all values (a *generic plan*)
once a kept statement has run five times, and with a value that is rare in
its table such a plan can take a hundred times as long. So a connection that
keeps statements sets `plan_cache_mode` to `force_custom_plan` for its
session (PostgreSQL 12 and later): each run is planned for the values at
hand, as without kept statements. A `plan_cache_mode` that you set for the
role or the database stays.

A plain write is the exception: its values say nothing about how to run it, and
to plan it costs the server about as much as to run it. So it goes with
`plan_cache_mode` set to `auto`, the default of PostgreSQL, for that write alone;
the setting ends with it, also when it fails. This holds outside a transaction,
as the query builder and the models write them, for

- an `INSERT` of values, of one row or several, without `ON CONFLICT`,
- an `UPDATE` or a `DELETE` whose only condition is the primary key with one
  value. That it is the primary key, the server is asked once for each statement.
  A table that others inherit from (`INHERITS`) is left out, for its key does not
  hold in those.

What the write sets off runs under `auto` as well: the check of a foreign key,
and the queries of a trigger. After five runs PostgreSQL decides by its estimate
whether one plan for all values will do for them. When a trigger of yours needs
a plan for each value, give its function the setting:
`ALTER FUNCTION my_trigger() SET plan_cache_mode = force_custom_plan`. A function
that reads the setting and puts it back with `set_config(..., false)` leaves the
whole session at `auto`; this clause does not, nor does `SET LOCAL`. The log of
the server and `pg_stat_statements` show the `set_config` in front of each such
write.

A driver transaction whose body returns with statements still running is
whole: success has everything, failure has nothing. Those statements run in
their order before `COMMIT`; if one of them fails, the ones behind it are not
sent, all is rolled back and the transaction throws. One error is told only to
who waits for its statement, so `await` each: that of a statement which fails
before it is sent (a value PostgreSQL has no type for, a deadline that passes
in the queue) while the body is still running. `DB_PGSQL_CLIENT=package` tells
no such error to the transaction, and commits the rest. (`DB.transaction`
refuses a query that comes too late, see [Querying](#querying).)

`BEGIN` and `SAVEPOINT` go to the server with the first statement after
them, and `RELEASE SAVEPOINT` with the next one, so they cost no round trip of
their own. `DB.transaction` still takes its connection at the start: a server
that cannot be reached is an error before the body runs. What you may notice:

- `now()` and `CURRENT_TIMESTAMP` are the time of the first statement, not of
  the call of `DB.transaction`.
- A transaction without a statement sends nothing. Its events are fired and its
  `afterCommit` callbacks run as always.
- A transaction that waits before its first statement is not idle for the
  server yet, so `idle_in_transaction_session_timeout` counts from there.
- Should the server refuse one of the three, the statement it went with throws
  that error. Nothing more of the transaction is sent, all of it is rolled back,
  and the outermost `DB.transaction` throws even when a body caught the error.

An isolation level (`SET TRANSACTION ISOLATION LEVEL …`), `SET LOCAL` and an
advisory lock work as the first statement, as before.

### Short reads that share a connection

When every connection of the pool is taken, a query waits until one is free.
With `DB_PGSQL_SHARED_READS=8` a short read does not wait for that: up to eight
of them use one connection. Those that come while the server is at work go out
together in one write, and each still gets its own answer or its own error.

With the [native engine](deployment.md#native-http-engine-experimental)
(`DARAVEL_ENGINE=native`) `8` is the default, in every process with that
setting, queue workers too. A number of your own wins, and `0` gives each query
a connection to itself. That also holds for a connection you make yourself with
`ConnectionConfig.fromUrl`, unless its URL has a number of its own
(`?shared_reads=0`). With `dart:io` it is off until you set a number.
`dartisan doctor` says which it is for the default connection. It saves CPU and time only when many short
reads come at once:

| Your application | `DB_PGSQL_SHARED_READS=8` |
|---|---|
| More requests at once than the pool has connections (above some 16 in each isolate with a pool of 10), most of them short reads | gains. In our test with 64 requests at once, an isolate used 19 to 25 % less CPU, the median answer came 22 to 26 % sooner, and it served 24 to 32 % more requests; the slowest 1 % came no sooner, and for a page of 50 later (after 24 ms instead of 18). With 256 at once it was 13 to 20 % less CPU |
| As many requests as connections, or a few more | stays the same: a free connection is always taken first |
| Writes, transactions, long reports, large results | stay the same: they get a connection alone, as always |
| `DB_PGSQL_CLIENT=package` | stays the same: nothing is shared |

Only a query that looks harmless shares: a single plain `SELECT` outside a
transaction, without `FOR UPDATE` or `FOR SHARE`, `WITH` or a comment, and with
no call but of well-known functions of PostgreSQL such as `count` or `lower`. It
must also have been short: a query runs alone the first time, and again for a
second after it took long (over 100 ms, or twice over 10 ms) or gave more than
64 KB. All others run as if the setting were off. What the query builder makes
of a plain read is understood; SQL written by hand is often not, such as an alias
without `AS`, `CAST(a AS int)` (write `a::int`) or `date '2026-01-01'`, and then
it runs alone. Row-level security with
`set_config` is safe: a connection with a changed setting is never shared.

Daravel reads only the text of the query. It does not see a function behind a
view, an operator, a cast or `row.function`, nor that `lower(id)` is one of your
own when you have made a `lower(integer)` beside the one of PostgreSQL. Set
`DB_PGSQL_SHARED_READS=0` when your queries reach a function of your own in one
of these ways that writes, takes a lock or changes a setting (a `VOLATILE` one).
The policies of row-level security are not in the text either: set it to `0` as
well when one of them calls such a function, for a read that is run once more
calls it once more.

What it costs is that a connection in trouble has more than one read on it:

| What happens, with 64 readers | Off | `8` |
|---|---|---|
| The server ends a connection (`pg_terminate_backend`, a restart, a failover that shuts down cleanly), 125 times | 82 reads failed | 15 reads failed |
| One connection freezes or is cut without a goodbye (the network, a crash of the server, a pooler that closes it) | 1 read fails | up to 8 reads fail |

In the first case PostgreSQL says goodbye, and that tells which reads it had
not begun to execute (it may have planned them). Those run once more, on a
connection of their own and within the time they had;
`db_pool_reads_sent_again_total` counts them. In the second case
nothing tells whether a read has run, and a `SELECT` can write without showing it
(through a view that calls a function, say). So Daravel does not send it again,
and you get the error. With the setting off, no read is ever sent again.

Two more things to know:

- A read that was short before can be slow this time, for another value or
  behind a lock. After 50 ms, when statements on another connection end in less
  than half the time it has taken, it is cancelled. Those sent behind it get
  their answers, what was not sent goes elsewhere, and the slow one runs once
  more: on the same connection, after them and alone, in the time it has left.
  Several slow ones on one connection run one after the other. On a server that
  is slow for everybody none is cancelled, and beyond a first 20 never more than
  one in fifty. PostgreSQL undoes what a cancelled query did. The
  slow read comes that much later, its log says
  `canceling statement due to user request`, and
  `db_pool_reads_sent_again_total` counts it.
- A read that passes its deadline is cancelled on the server only when it is
  alone. Otherwise its caller gets the error at the deadline, the answer is
  dropped, and the server finishes the query.

A transaction does not wait longer because of it: as soon as one waits, a
connection takes no new reads (another one as well, when a read on the first
hangs on a lock) until the transaction has had it.

MySQL and MariaDB have a setting of their own, which works differently:
[Short reads in one write on MySQL and MariaDB](#short-reads-in-one-write-on-mysql-and-mariadb).

### Short reads in one write on MySQL and MariaDB

With `DB_MYSQL_SHARED_READS=8`, short reads that wait for a connection go out
together: the read that gets one takes up to seven others along, in one write.
Their results are given out when all the answers are there. As on PostgreSQL,
`8` is the default with `DARAVEL_ENGINE=native`, a number of your own wins, and
with `dart:io` it is off. It helps only when more short reads come at once than
the pool has connections. While a connection is free, nothing changes. In our test with 64
requests at once, a pool of 10 and MySQL 8.4, an isolate used 27 to 31 % less
CPU for one record with its author and served 37 to 48 % more requests, and 12
to 15 % less for a page of 50 with 13 to 18 % more. The slowest 1 % came no
sooner, and for the page up to 2 ms later.

As on PostgreSQL, only a single plain `SELECT` outside a transaction shares,
without `FOR UPDATE`, `WITH` or a comment, with no call but of well-known
functions, and only when it was short before: here a query runs alone when the
server needs more than half a millisecond for it. It must have bindings too,
and its statement must already be prepared on that connection: an application
with more distinct statements than `DB_STATEMENT_CACHE_SIZE` gains less. All
others run as if the setting were off. Daravel does not see a function behind a
view: set `DB_MYSQL_SHARED_READS=0` when your queries reach one of your own that
writes, takes a lock or changes a setting.

What it costs:

- A connection that is lost fails every read on it, up to eight instead of
  one, and Daravel sends none of them again: MySQL does not say what it had
  begun. So does a restart or a failover of the server.
- A migration that changes the columns of a table on a live server can fail
  the reads that are on their way, once for each connection and up to eight
  each time. The connection is closed, and the next read opens another.
- A short read waits for the slowest one that was sent with it. After 50 ms,
  when statements elsewhere end in less than half the time that one has taken,
  Daravel stops it with `KILL QUERY`, which undoes it (not in a MyISAM table),
  and it runs once more: on the same connection, after the others and alone.
  When a MariaDB does not say which read it stopped, every one that was answered
  after the `KILL` runs once more, since it can end a read that it still plans
  with an empty result, or a count of 0, instead of an error. So does a read that
  `DB_QUERY_TIMEOUT` ended that way, if there is time left. As on PostgreSQL, few
  reads are stopped, and none on a server that is slow for everybody.
  `db_pool_reads_sent_again_total` counts it.
- A database server that has no CPU to spare can get slower with it. In one
  test of an application on a server with two busy cores, beside five queries
  of 2 ms at a time, the slowest 5 % of the short reads came after 13 to 15 ms
  instead of 6, and 12 % fewer were served. In a later one, of the driver alone
  under the same load, the slowest 5 % came at most 7 % later, and 13 to 60 %
  more were served. Measure it with yours, and set `0` if it loses. With cores
  to spare the slowest 5 % came no later than without the setting.
- A read that passes its deadline is stopped on the server only when it is
  alone. Otherwise its caller gets the error at the deadline, and the server
  finishes the query.

It needs MySQL or MariaDB itself at the other end:

| Between Daravel and the database | `DB_MYSQL_SHARED_READS` |
|---|---|
| ProxySQL, MaxScale | refused: they do not answer several commands in one write in order |
| Amazon Aurora | refused: not tried |
| Amazon RDS Proxy | not tried; set `DB_MYSQL_SHARED_READS=0` |

Daravel checks this on each new connection. If the first one does not pass and
you have set a number, the connection fails with a `ConfigException` that names
the reason. If a later one does not, after a failover for example, a warning is
logged and each query has a connection to itself from then on; no query fails
for the check. The default of
the native engine gives way without an error or a warning; ProxySQL notes one
`Unexpected packet from client` in its log for each pool that opens.

### How PostgreSQL may ask for the password

The server chooses how the client logs in, so whoever answers in its place
chooses too. Daravel therefore sends the password in clear text only over
TLS, to a loopback address (`localhost`, `127.0.0.1`, `::1`) or through a
Unix socket. Elsewhere the connection ends with an error that names the two
ways out: TLS, or `DB_REQUIRE_AUTH=password` for a network you trust.

That keeps the password from somebody who listens on the network.
`DB_SSLMODE=require` does not keep it from somebody who sits between you and
the server and answers in its place: it encrypts without checking the
certificate, so a false server can ask for the password in clear text and gets
it. `DB_SSLMODE=verify-full` protects against that, and so does
`DB_REQUIRE_AUTH=scram-sha-256` for the password alone.

`DB_REQUIRE_AUTH` (or `?require_auth=` in `DB_URL`) names the logins you
accept, separated by commas, as `require_auth` of libpq does:

```ini
DB_REQUIRE_AUTH=scram-sha-256
```

| Name | The server |
|---|---|
| `scram-sha-256` | proves that it knows the password too, and is not sent it. The default of PostgreSQL since 14 |
| `md5` | gets a digest, proves nothing, and whoever reads the digest can try passwords against it fast. PostgreSQL itself advises against it |
| `password` | gets the password itself |
| `none` | asks for nothing (`trust`, or a client certificate) |

Anything else ends the connection before the password is used. Unset, `md5`
is still accepted, so name `scram-sha-256` wherever your server has it. None
of this hides the queries and their rows; TLS does.

The rules hold for every connection to PostgreSQL, those of `LISTEN` and
the migration lock too. `DB_PGSQL_CLIENT=package` has none of them: it
answers whatever it is asked, and does not start together with
`DB_REQUIRE_AUTH`.

## Migrations

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#migration -->
```dart
final class CreatePostsTable extends Migration {
  const CreatePostsTable();

  @override
  String get name => '2026_01_01_000000_create_posts_table';

  @override
  Future<void> up(SchemaBuilder schema) => schema.create('posts', (table) {
    table.id();
    table.string('title');
    table.text('body').nullable();
    table.boolean('published').defaultTo(false);
    table.timestamps();
  });

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('posts');
}
```
<!-- /include -->

Migrations are listed in `bootstrap/migrations.dart` and recorded in
Laravel's `migrations` table (`id`, `migration`, `batch`), so a Laravel app
and a Daravel app can share one ledger. Commands: `migrate`,
`migrate:status`, `migrate:rollback`, `migrate:reset`, `migrate:fresh`,
`db:seed`. Each migration runs in a transaction with its `migrations`
row, unless it overrides `bool get withinTransaction` with false
(Laravel's `$withinTransaction`).

`migrate:rollback` takes back the last batch, with `--step=N` the last N
migrations, and `migrate:reset` all of them. `--step` begins with the last batch
and goes by name within it, as in Laravel. A table goes with its rows then, also
`users`. Two things stay:

- **A recorded migration that is not in `withMigrations()`**, such as one of a
  Laravel application on the same database. The command names it on stderr
  (`Migration not found`) and goes on with the next.
- **A table that may be Laravel's**: `personal_access_tokens`, `features`,
  `cache`, `cache_locks`, `jobs`, `job_batches`, `failed_jobs`, `notifications`,
  `sessions`, `activity_log` and `media`. It goes only when it is empty and
  `migrations` holds no other migration that makes it by its name, such as Laravel's
  `..._create_jobs_table`: Laravel would not make it again. Otherwise stderr
  has the statement that drops it. `sessions` stays in a project of `dartisan
  new` too, whose `create_users_table` has the name of the one that makes it in
  Laravel. The next `migrate` keeps such a table.

`Schema.drop` and `dropIfExists` are refused on PostgreSQL while a view or a foreign key
of another table needs the table, as in Laravel. A rollback that meets one changes
nothing, unless its migration runs outside a transaction (`withinTransaction => false`):
what it did before stays done then. Drop that first, or write `DROP TABLE ... CASCADE`
yourself.

`migrate:fresh` drops every table, those of a Laravel application in the same database
too. On PostgreSQL it drops all or none, and what needs them (views) with them; a table
named `spatial_ref_sys`, which is PostGIS's, stays.

On PostgreSQL and SQLite a migration that fails leaves nothing behind. MySQL
and MariaDB commit at every `CREATE`, `ALTER`, `DROP` and `TRUNCATE`, and no
transaction is open after it. A migration that fails later keeps the table and
is not recorded, so the next `migrate` stops at a table that exists: undo that
by hand, and put one change of the schema in a migration. The rows it wrote
after the statement stay too, up to its next `DB.transaction`: that one opens
the transaction again, and a failure takes back everything from there on. So
write the rows that belong to a new table in a `DB.transaction`. A migration
that only changes data rolls back as a whole there too, where Laravel, which
opens no transaction for a migration on MySQL, keeps the first half.

A `DB.transaction` that comes after one of these still fails with
`SAVEPOINT ... does not exist` (1305), on MySQL and MariaDB: a script of
`DB.unprepared`, a `CALL`, a `LOCK TABLES` or `FLUSH`, a `COMMIT` or `ROLLBACK`
of your own, a `SET autocommit`, or a `CREATE`, `ALTER` or `DROP` that failed
and whose error you caught; on MySQL also a `CREATE` or `DROP` of a trigger, a
procedure, a function or an event. The error comes wherever Daravel cannot tell
that such a statement, and nothing else, ended the transaction. For a
script, a procedure or a trigger, give the migration
`bool get withinTransaction => false`.

Outside a migration, a body of `DB.transaction` that sends `COMMIT` or
`ROLLBACK` as SQL, also in a script, has ended its transaction on MySQL,
MariaDB and PostgreSQL. Its next statement fails and is not sent, unless it is
`START TRANSACTION` or `BEGIN` on MySQL and MariaDB. On PostgreSQL only the
same script can begin another (`COMMIT; BEGIN`), and without one the
`DB.transaction` fails too. Return from the body to commit, and throw to roll
back ([Ending a transaction with SQL](#ending-a-transaction-with-sql)).

Only one process at a time migrates a database. `migrate`,
`migrate:rollback`, `migrate:reset` and `migrate:fresh` hold a lock of the
database from beginning to end, so when two releases start at once, or every
container runs `migrate` as it starts, the second waits and then finds
nothing to migrate. It waits up to `DB_MIGRATION_LOCK_TIMEOUT` seconds (60);
then the command fails with exit code 1 and has changed nothing. Give it more
than your longest migration takes, `0` to fail at once, or `off` for no lock.
In code the lock is in `Migrator`; `migrator.locked(...)` keeps it between
several steps. Seeding (`--seed`) runs after the lock is released.

| Database | The lock |
| --- | --- |
| PostgreSQL | An advisory lock (`pg_try_advisory_xact_lock`) in a transaction that stays open, idle, on a connection of its own, one key per schema |
| MySQL, MariaDB | `GET_LOCK` on a connection of its own, one name per database |
| SQLite | An exclusive lock on an empty file beside the database, `database.sqlite-migrate`, which stays there; an in-memory database needs none |

- On PostgreSQL applications or tenants that share a database, each with its
  own schema (`DB_SEARCH_PATH`), migrate at the same time. The schema is the
  one the `migrations` table is created in, the first of the search path that
  exists.
- On SQLite every user that migrates has to be able to write
  `database.sqlite-migrate` and its directory. A run that may not is refused
  and names the file: a file that `root` left behind is the usual case.
- The lock's connection comes on top of `DB_POOL_SIZE`: a migration works with
  a pool of one, and the server has to accept one connection more.
- A process that is killed leaves no lock behind: the lock ends with its
  connection. The server may still be running the last statement of the killed
  process, though; look before you start a long `CREATE INDEX` again.
- A host that vanishes (power, network) closes no connection. PostgreSQL,
  MySQL and MariaDB end the lock after five minutes in which they heard
  nothing; a live process answers for itself every 30 seconds. A migration
  that computes for five minutes without awaiting anything is silent too:
  the command then stops before the next migration.
- When the lock's connection breaks during a migration, that migration
  finishes and the command stops before the next one. Another release that
  gets the lock meanwhile waits until the migration has finished, for
  `DB_MIGRATION_LOCK_TIMEOUT` seconds at most, then leaves it out and prints
  `Skipped:` with its name. This does not cover a migration whose
  `withinTransaction` is false: the other release can start it a second time,
  so write it in a way that bears that (`IF NOT EXISTS`).
- PgBouncer in transaction mode is safe, because the lock belongs to a
  transaction and not to a session; its `idle_transaction_timeout`, when set,
  has to be longer than your migrations. Its pool needs two server
  connections for each release that migrates, one for the lock and one for the
  migrations, and one more for each that waits: ten tenants with a schema of
  their own that migrate at once need twenty. With a single one `migrate`
  fails within 10 seconds (in session mode after `DB_MIGRATION_LOCK_TIMEOUT`)
  and has changed nothing: raise `default_pool_size`, migrate past PgBouncer, or
  set `DB_MIGRATION_LOCK_TIMEOUT=off`. In statement mode no transaction works,
  the lock's included: migrate past PgBouncer.
- `GET_LOCK` is known to one server only: migrate through one node of a
  Galera cluster. A cluster that refuses it (`pxc_strict_mode=ENFORCING`)
  needs `off`. Migrate against the primary, never a read replica: a replica
  has locks of its own.

Laravel's `migrate --isolated` is opt-in, covers `migrate` only, keeps its
lock in the cache (which the servers must share) for an hour at most, and
the second command ends at once, with success, while the first still works.

On SQLite, a change `ALTER TABLE` cannot make (`change()`, a new unique
column or foreign key, ...) rebuilds the table: Daravel copies the rows
aside, drops the table, creates it again and copies the rows back. With
foreign keys on, dropping a table runs the `ON DELETE` actions of the
tables that reference it, so the rebuild turns foreign keys off around
itself, as SQLite's ALTER TABLE page describes, and keeps the result
only when `PRAGMA foreign_key_check` reports no new violation. SQLite
cannot turn foreign keys off inside a transaction. There, a rebuild of a
table that another table references with `ON DELETE CASCADE`, `SET NULL`
or `SET DEFAULT`, while that table has rows with a key, fails with a
`StateError` and changes nothing. Give such a migration
`bool get withinTransaction => false` so that it runs outside a
transaction. A test of `refreshDatabase` from `daravel_test` (`db.test`)
runs inside a transaction as well: one that rebuilds a parent table
whose children have rows with an `ON DELETE` action now gets the
`StateError`, where it used to pass while those rows were lost. Delete
the child rows first, or write that test with `test` and
`migrateFresh()` (Laravel's `DatabaseMigrations`), which wraps no
transaction.

A rebuild changes what the migration names and keeps the rest of the table
as it was written, where Laravel keeps the columns, the primary key, the
foreign keys and the columns of the indexes:

- Indexes are created again from their own SQL, with their `WHERE`,
  expressions, `DESC` and `COLLATE`; triggers too. Views stay.
- `CHECK` (the values of an `enumeration` too), `COLLATE`, `UNIQUE`,
  composite primary keys, foreign keys with their actions, `STRICT` and
  `WITHOUT ROWID` stay, and so do rowids and the `AUTOINCREMENT` counter.
- `change()` states the type, `nullable()`, the default and
  `autoIncrement` of a column again, as in Laravel. Its primary key,
  `UNIQUE`, foreign key, collation and `CHECK`s stay; only the list of an
  `enumeration` is replaced. Daravel knows its own by the type
  (`VARCHAR(255)`) and the form, `CHECK ("status" IN ('a', 'b'))` without a
  name. When that list goes and none takes its place, `migrate` says so. A
  list you write yourself is safe with a name:
  `CONSTRAINT known_status CHECK (...)`.
- `renameColumn` renames the column in indexes, triggers, views and the
  foreign keys of other tables. In a rebuild it needs SQLite 3.25.
- `dropColumn` drops the indexes, `UNIQUE`s and foreign keys that have the
  column. When an index reads it in its `WHERE` or in an expression, or a
  trigger or a view reads it, the change fails with a `StateError` that
  names the object and changes nothing: drop that object first (an index
  also in the same change), and create it again afterwards. A column of a
  composite primary key cannot be dropped.

When a rebuild fails, for example on a row the new table refuses, the
table is as it was before. Virtual tables cannot be rebuilt.

On PostgreSQL the values of an `enumeration` are a `CHECK` of the table.
`enumeration(...).change()` replaces it, which fails with `23514` when a row
has a value the new list leaves out, and `change()` to another type drops
it. Daravel knows its constraint by the column (`VARCHAR(255)`), the
automatic name (`<table>_<column>_check`) and the content, no more than a
list of values. `renameColumn` and `schema.rename` rename it with the column
or the table. A constraint under another name stays, and has to be dropped or
changed in the migration, and so does the check of a table or column that was
renamed before 1.37: it keeps the name it was made with. A
list of your own on a `string` column that you added without a name
(`ADD CHECK (kind IN ('x', 'y'))`) looks the same as Daravel's and is dropped
by a `change()` of that column. To keep it, give it another name in a new
migration dated before the change
(`ALTER TABLE posts RENAME CONSTRAINT posts_kind_check TO posts_kind_known`),
or add it again in a new one after a change that has run. Editing a migration
that production has run helps new databases only. When a list goes and none
takes its place, or a second list of the column goes with the one that is
replaced, `migrate` prints the constraint and the statement that puts it back. More in [Upgrading](upgrading.md#postgresql).

A migration that runs while the application serves requests: on PostgreSQL a
new or dropped column does not disturb the statements its connections keep
([The PostgreSQL client](#the-postgresql-client)). A column that changes its
type can fail one transaction in each isolate; no value is stored wrongly. When
that must not happen,
add a column of the new type, fill it, let the application use it, and drop
the old one in a later deploy; or run with `DB_STATEMENT_CACHE_SIZE=0` during
the change.

### Types that depend on the database

As in Laravel, the same line of a migration makes another type here and
there:

| Migration | PostgreSQL | MySQL | MariaDB | SQLite |
| --- | --- | --- | --- | --- |
| `table.float('ratio')` | `FLOAT(53)`: a double | `FLOAT(53)`: a double | `FLOAT(53)`: a double | `FLOAT`: a double |
| `table.float('ratio', precision: 24)` | Single precision, about seven digits | Single precision | Single precision | `FLOAT`: a double |
| `table.uuid('id')`, `foreignUuid`, `uuidMorphs` | `UUID` | `CHAR(36)` | `UUID` from 10.7 with the `mariadb` driver, else `CHAR(36)` | `VARCHAR(36)` |
| `table.date('day').useCurrent()` | `DEFAULT CURRENT_DATE` | `DEFAULT (CURDATE())`, from 8.0.13 | `DEFAULT (CURDATE())` | `DEFAULT CURRENT_DATE` |

A `UUID` column refuses a text that is no UUID and gives one written in
capitals back in small letters. On MariaDB it takes no foreign key to a
`CHAR(36)` id: for a table made with the `mysql` driver, or before Daravel
1.35, write the column as that id is:

```dart
await schema.create('orders', (table) {
  table.id();
  table.char('user_id', length: 36);
  table.foreign(['user_id']).references('id').on('users');
});
```

### Column modifiers that depend on the database

As in Laravel, a database that does not have a modifier ignores it without
a word:

| Migration | MySQL, MariaDB | PostgreSQL | SQLite |
| --- | --- | --- | --- |
| `table.timestamp('seen_at').useCurrentOnUpdate()` | `ON UPDATE CURRENT_TIMESTAMP` | Ignored | Ignored |
| `table.string('code').charset('latin1')` | `CHARACTER SET latin1` | Ignored | Ignored |
| `table.string('code').collation('utf8mb4_bin')` | `COLLATE utf8mb4_bin` | `COLLATE "..."`, with a collation of its own: `C`, `en-x-icu` | `COLLATE "..."`: `NOCASE`, `RTRIM` |
| `table.charset('latin1')`, `table.collation('latin1_bin')`, of the table in `create` | `DEFAULT CHARACTER SET latin1 COLLATE latin1_bin` | Ignored | Ignored |

`useCurrentOnUpdate()` has the server set a `timestamp` or `dateTime`
column to the current time when an update changes its row and gives it no
value, with the column's precision
(`timestamp('seen_at', precision: 3)` gives
`ON UPDATE CURRENT_TIMESTAMP(3)`). It works with `useCurrent()`, with
another default and without one. A column of another type ignores it. On
PostgreSQL and SQLite the column keeps its old time: set it in the
application there, as a model does with its `updated_at`.

`change()` states the whole column again on MySQL and MariaDB, so a column
that is changed without `useCurrentOnUpdate()` loses it, as in Laravel.

Each database has collations of its own under its own names, so a migration
that runs on more than one asks `schema.grammar.dialect` which to name. A table
without `charset()` and `collation()` is `utf8mb4` with
`utf8mb4_unicode_ci` on MySQL and MariaDB. With only one of the two, the
server adds the other that belongs to it, where Laravel adds the one of the
connection, which the server may refuse. A name takes letters, digits and
`_`, and on PostgreSQL `.`, `-`, `@` and a space too; any other is an
`ArgumentError` before anything runs, on a database that uses the name: one
that ignores it does not look at it.

A `change()` that does not name them again gives the column the character
set and collation of the table on MySQL and MariaDB, and the default
collation on PostgreSQL, as in Laravel. On SQLite the column keeps its
collation, where Laravel drops it: name `BINARY`, the default there, to be
rid of it.

### Generated columns

`virtualAs` and `storedAs` make a column generated, as in Laravel: the
database computes it from an expression, and refuses a value for it.

```dart
await schema.table('conversations', (table) {
  table
      .tinyInteger('active_flag')
      .nullable()
      .virtualAs("CASE WHEN status IN ('open', 'pending') THEN 1 END");
  table.unique(['tenant_id', 'contact_id', 'active_flag']);
});
```

| Database | `virtualAs` | `storedAs` |
| --- | --- | --- |
| MySQL, MariaDB | `GENERATED ALWAYS AS (...) VIRTUAL` | `GENERATED ALWAYS AS (...) STORED` |
| PostgreSQL | Refused with an `UnsupportedError`, as Laravel has no virtual column there (PostgreSQL has them from version 18 only) | `GENERATED ALWAYS AS (...) STORED` |
| SQLite | `GENERATED ALWAYS AS (...) VIRTUAL` | `GENERATED ALWAYS AS (...) STORED` |

- The expression is SQL written into the statement as it is. Write it in
  SQL that every database the migration runs on reads (MySQL's
  `char_length` is `length` on SQLite), and never build it from input.
- A generated column takes no default: `defaultTo`, `defaultRaw` and
  `useCurrent` with it give an `ArgumentError`. So does an
  auto-increment key: `id().storedAs(...)`.
- MariaDB refuses `NULL` and `NOT NULL` on a generated column. On MySQL
  and MariaDB a nullable one gets no null clause, as Laravel writes it.
  One that is not nullable is `NOT NULL` on MySQL, and Daravel refuses it
  on MariaDB with an `UnsupportedError`: give it `nullable()`.
- In `Schema.table`, SQLite adds a virtual column with `ALTER TABLE` and
  rebuilds the table for a stored one, which `ALTER TABLE` cannot add to
  a table with rows. With `change()`, MySQL and MariaDB write `MODIFY`,
  SQLite rebuilds the table and computes the column again, and PostgreSQL
  refuses it with an `UnsupportedError`: drop the column and add it
  again.
- `ModelDefinition(generated: [...])` names a model's generated columns:
  saves leave them out of the insert and the update, and mass assignment
  ignores them, so `create(other.toMap())` works. The model still reads
  them. `dartisan model:sync` writes the list of the table into the model
  as `generatedColumns`, and warns until the definition passes
  `generated: User.generatedColumns`. It also gives a generated column a
  getter only and leaves it out of `createWith` and `fillWith`. See
  [Generated columns](orm.md#generated-columns). Without the list, a map
  that carries a generated column writes it, and the database refuses the
  write (MariaDB without a strict `sql_mode` ignores it with a warning).
- `dartisan db:table` names a generated column in its `Key` column
  (`virtual generated` or `stored generated`).

### Expression defaults

`defaultTo(value)` writes a value as a SQL literal. `defaultRaw(expression)`,
Laravel's `->default(DB::raw(...))`, writes SQL as given: never build it from
input. An expression is rarely spelled the same on every database, so
`defaultRaw` takes one per database as well. `sqlite:`, `postgres:`,
`mysql:` (MySQL, and MariaDB unless `mariadb:` is given) and `mariadb:`
replace the first argument on theirs:

```dart
table.integer('ts_created_at').nullable().defaultRaw(
  'unix_timestamp()',
  sqlite: "CAST(strftime('%s', 'now') AS INTEGER)",
  postgres: 'extract(epoch from now())::integer',
);
```

This is how a migration reproduces a default that a Laravel-owned table
already has. Here it is `DEFAULT unix_timestamp()` on MariaDB, and it
still builds the SQLite database of the tests. Without the default,
the database Daravel builds fills the column with `NULL` where the
Laravel-owned one fills in the time, and a row Daravel inserts differs.

SQLite and MySQL (from 8.0.13) take an expression default only in
parentheses, so Daravel adds them on those two when the expression needs
them. That gives `DEFAULT (unix_timestamp())` on MySQL and `DEFAULT
(CAST(...))` on SQLite. A literal (`0`, `'draft'`, `NULL`) and an
expression already in parentheses are written as given. So, on SQLite, is
a bare word such as `CURRENT_DATE`, and a double-quoted string (`"abc"`)
that an older schema reads back. On MySQL the bare words written as given
are `NULL`, `TRUE`, `FALSE` and the current time, with a precision and `ON
UPDATE` (`CURRENT_TIMESTAMP(6) ON UPDATE CURRENT_TIMESTAMP(6)`, `NOW()`,
`LOCALTIME`). `CURRENT_DATE` and `CURRENT_TIME` get parentheses there, as
MySQL requires. PostgreSQL and MariaDB get every expression as given. A SQLite table that
is rebuilt for a change keeps an expression default in parentheses too.
`PRAGMA table_info` reports the default without them, and before this
release the rebuilt table failed to create.

To check that the migrations match a live database, run `dartisan
schema:diff` ([Comparing the migrations with a
database](#comparing-the-migrations-with-a-database)). It compares what
`Schema.getColumns` reports (below). `defaultValue` is the default as each
database writes it back, for example `unix_timestamp()` on MariaDB,
`extract(epoch from now())::integer` on PostgreSQL, and the expression
without its outer parentheses on SQLite. `defaultIsExpression` tells such
an expression from a literal default.

### Reading the schema

`Schema.hasTable`, `Schema.hasColumn` and `Schema.getColumns` (and
`hasColumns` on a `SchemaBuilder`) read a table as the database reports
it. `getColumns` gives one `ColumnInfo` per column: `name`, `type`,
`nullable`, `defaultValue`, `defaultIsExpression`, `autoIncrement`,
`primary`, `generation` and `onUpdate`.

`defaultIsExpression` is true for a default the database evaluates for each
row (`unix_timestamp()`, `CURRENT_TIMESTAMP`, `nextval(...)`), as
`defaultRaw` writes one. It is false for a literal (`'draft'`, `0`,
`NULL`), as `defaultTo` writes one, and for no default. MySQL marks an
expression `DEFAULT_GENERATED` in `information_schema.columns`. MariaDB,
PostgreSQL and SQLite quote a literal string, where an expression stays
bare. A `mysql` connection to a MariaDB server reads it as MariaDB's.

`generation` is the `generation` key of Laravel's `Schema::getColumns()`.
For a generated column it is a `ColumnGeneration` with its `type`
(`ColumnGenerationType.virtual` or `ColumnGenerationType.stored`) and its
`expression` as the database writes it. For any other column it is null.

`onUpdate` is what MySQL or MariaDB sets the column to when an update changes
its row and gives it no value: `CURRENT_TIMESTAMP`, or `CURRENT_TIMESTAMP(6)`
with a precision, on both in the same spelling. For any other column, and on
PostgreSQL and SQLite, it is null.

| Database | Where the generation comes from |
| --- | --- |
| MySQL, MariaDB | `information_schema.columns`: `GENERATION_EXPRESSION`, and `EXTRA` for virtual or stored. MySQL writes the expression with backticks (``lower(`a`)``), and MariaDB writes `lower()` as `lcase()`. An `EXTRA` that names neither `VIRTUAL GENERATED` nor `STORED GENERATED` gives virtual; Laravel gives a null `type` there. |
| PostgreSQL | `information_schema.columns` (`is_generated`, `generation_expression`), and `pg_attribute.attgenerated` for virtual or stored. Virtual generated columns exist from PostgreSQL 18. |
| SQLite | `PRAGMA table_xinfo` (`hidden` 2 is virtual, 3 is stored), and the expression from the table's `CREATE TABLE` statement, as Laravel reads it. |

On SQLite, these calls list generated columns since 1.29.0. Before, they
read `PRAGMA table_info`, which leaves generated columns out, so
`hasColumn` answered false for one. The hidden columns of a virtual table,
such as `rank` of an fts5 table, stay out. Laravel lists them. A SQLite
library older than 3.26 has no `table_xinfo`; there Daravel reads
`table_info`, and there is no generated column to miss, since SQLite has
them from 3.31. Daravel states no minimum SQLite version.

When Daravel rebuilds a SQLite table for a change, a generated column
keeps its definition, and SQLite computes it again in the new table. The
rows are copied without it. A column renamed in the same change is renamed
in the expressions too, as `ALTER TABLE ... RENAME COLUMN` does. Dropping
a column that an expression uses fails, as `ALTER TABLE ... DROP COLUMN`
does: drop the generated column in the same change, or first. A generated
column changed with `change()` and no `virtualAs` or `storedAs` becomes a
plain column and keeps the values it had. When Daravel cannot read the
expression of a generated column from the `CREATE TABLE` statement, the
rebuild throws a `StateError` before it writes anything, since the rebuilt
table would lose the column.

## Models

Models are "hybrid active records": an attribute bag plus a static
`ModelDefinition` that replaces Laravel's magic properties.

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#model -->
```dart
final class Post extends Model {
  static final ModelDefinition<Post> definition = ModelDefinition<Post>(
    table: 'posts',
    factory: Post.new,
    fillable: ['title', 'body', 'published'],
    casts: {'published': Cast.boolean},
    attributes: {'published': false},
    scopes: {
      'published': (query, args) => query.where(Post.cols.published.eq(true)),
    },
  );

  @override
  ModelDefinition<Post> get modelDefinition => Post.definition;

  // <dartisan:statics>
  static ModelQuery<Post> query() => definition.query();
  static Future<Post?> find(Object id) => query().find(id);
  static Future<Post> findOrFail(Object id) => query().findOrFail(id);
  static Future<Post> create(Map<String, Object?> attributes) =>
      query().create(attributes);
  static Future<ModelCollection<Post>> all() => query().get();
  static ModelQuery<Post> where(
    Object column, [
    Object? operatorOrValue = QueryBuilder.absent,
    Object? value = QueryBuilder.absent,
  ]) => query().where(column, operatorOrValue, value);
  // </dartisan:statics>

  // <dartisan:accessors>
  /// The columns of `posts`, for typed queries: `Post.cols.id`.
  static const cols = (
    id: ModelColumn<Post, int>('id'),
    title: ModelColumn<Post, String>('title'),
    body: ModelColumn<Post, String?>('body'),
    published: ModelColumn<Post, bool>('published'),
  );
  int get id => getAttr('id');
  String get title => getAttr('title');
  bool get published => getAttr('published');
  // </dartisan:accessors>
}
```
<!-- /include -->

`attributes:` is Laravel's `$attributes`: a new post starts unpublished,
because the database's default is not read back after an insert (see
[Attributes](orm.md#attributes)). `dartisan make:model` writes the class
with its `<dartisan:statics>` block (`Post.findOrFail`, `Post.create`,
...), and `dartisan model:sync` writes the typed members from the table:
the `cols` record of typed columns (`where(Post.cols.published.eq(true))`
is `where('published', true)` with the column name and the value's type
checked by the compiler), getters, setters and `createWith`, between
`<dartisan:accessors>` markers. The example shows part of that region:
`cols` without the timestamp columns, and three of the getters. Relations
(`HasOne`,
`HasMany`, `BelongsTo`, `BelongsToMany`, `HasManyThrough` and the
[polymorphic ones](orm.md#polymorphic-relations)) are declared in
`relations:` and eager loaded with `with_([...])` (`with` is a reserved
word in Dart). Soft deletes, observers, model events, global scopes,
`withCount` and (nested) `whereHas` work as in Eloquent.

`ModelDefinition.morphClass` is the Laravel class name of the model
(`App\Models\Post` by default). It is stored in polymorphic columns such as
`personal_access_tokens.tokenable_type`, unless `Relation.morphMap` gives
the model an alias, and used in
`No query results for model [App\Models\Post] 1`.

### Syncing models

`dartisan model:sync` rewrites the generated regions of each model from its
table. It does not compile the application: it reads the models from their
sources and the tables through a connection the environment configures
(`.env`, `DB_*`), with the drivers of `bootstrap/database.dart`
(`databaseDrivers`; new projects have it). So generated code the
application no longer accepts, say an accessor whose type changed, is
repaired by syncing again.

- `--check` writes nothing and exits 1 when a model is out of date (CI).
- A model whose table does not exist cannot be synced: the run says so,
  writes the others and exits 1, so run `dartisan migrate` first, in CI too.
  It reads the default connection; a model with a `connection:` of its own
  is skipped when its table is not there, and that is no failure.
- A generated column (`ColumnInfo.generation`) gets a getter and a `cols`
  entry, but no setter and no `createWith`, `makeWith`, `fillWith` or
  `updateWith` parameter: the database computes it and refuses a value
  for it. A `NOT NULL` one also gets a warning: a model made with
  `create()` or `createWith()` does not see its value, so the getter
  throws until `refresh()`.
- `--boot` reads the schema through the application instead (it must
  compile), for a connection the application configures in code.
- `--reset-regions` empties the generated `accessors` and `relation-path`
  regions (never `statics`), with `--dry-run` to see which first.
- A project without `bootstrap/database.dart` still syncs: `sqlite` and
  `pgsql` are built in, and `daravel_mysql` is used when `pubspec.yaml`
  depends on it.

Without a global `dartisan`, `dart run dartisan_cli:dartisan model:sync`
does the same from the project directory; `dart run bin/dartisan.dart
model:sync` compiles the application first.

### Typed ids (opt-in)

A Daravel-only option: with `dartisan model:sync --typed-ids`, a model
gets an [extension type](https://dart.dev/language/extension-types) for its
primary key, so a wrong-typed id is caught at compile time:
`Post.find(user.id)` does not compile once `find` takes a `PostId`.
A model opts in once and stays opted in. The flag writes the id in a
`// <dartisan:ids>` region in the model file, and later runs of
`model:sync` keep it there without the flag. You can therefore try it on
a few models first:

```bash
dart run bin/dartisan.dart model:sync --typed-ids                     # every model
dart run bin/dartisan.dart model:sync Attempt AttemptItem --typed-ids  # these two
dart run bin/dartisan.dart model:sync                                 # keeps both
```

The region sits at the end of the model file (from the `model.id` stub,
see `stub:publish`). The flag also types the primary key getter and
retypes the generated `find` and `findOrFail` in the `<dartisan:statics>`
region. Statics you wrote yourself keep their types. A key that is
neither an integer nor text gets a warning and no typed id.

A foreign key gets the typed id of the model it references, read from the
table's foreign key constraints (`Schema.getForeignKeys`). With
`assessment_id` constrained to `assessments`,
`Assessment.find(session.assessmentId)` compiles without a cast, and
`Assessment.find(session.userId)` does not. This applies to the getter,
the setter, `cols` (`Session.cols.assessmentId.eq(...)` takes an
`AssessmentId`), `createWith` and `updateWith`. If the model is in
another file, `model:sync` adds one import of that file when nothing in
the file brings the type in yet (an import of the model, or of
`models.dart`). It prints the import it adds, and never removes or
reorders yours. A foreign key stays `int` when:
- the referenced model has no typed id (`model:sync` says so);
- no model in `lib/app/models` maps the referenced table (one summary
  line), or two models map it (a warning);
- the key is composite, or references a column other than the primary
  key;
- the model casts the column itself (`casts:` wins);
- the database driver does not report foreign keys.

A polymorphic key (`commentable_id` with `commentable_type`) has no
constraint, so it stays untyped.

To opt a model out, delete its `<dartisan:ids>` region and any `idType:`
you gave its `ModelDefinition`, then run `model:sync`: its key, its
`find`/`findOrFail` and the foreign keys to it return to `int`/`Object`.

```dart
// <dartisan:statics>
static Future<Post?> find(PostId id) => query().find(id);
static Future<Post> findOrFail(PostId id) => query().findOrFail(id);
// </dartisan:statics>

// <dartisan:accessors>
PostId get id => getAttr('id');
// </dartisan:accessors>

// <dartisan:ids>
extension type const PostId(int value) implements int {
  static PostId parse(String raw) => PostId(int.parse(raw));
}
// </dartisan:ids>
```

An extension type is erased at runtime: a `PostId` is an `int` in JSON, in
SQL bindings and in the tables shared with Laravel, and it costs nothing.
Because `PostId` implements `int`, `int n = post.id` still compiles; the
other way round needs `PostId(5)`, also for literals. `TypedId<Post>` is a
generic variant for code that works across models.

Route parameters read a typed id with `request.param<PostId>('post')`,
which parses it as its representation (`int`) and answers 404 for a word.
For stricter checks, pass a parser, or register one per parameter name in
`bootstrap/ids.dart`:

```dart
// bootstrap/ids.dart
void registerIds(IdParsers ids) {
  ids.register<PostId>('post', PostId.parse);
}

// bootstrap/app.dart
.withIds(registerIds)

// a handler
final post = await Post.findOrFail(request.param<PostId>('post'));
final same = request.param<PostId>('post', parse: PostId.parse);
```

The registry is keyed by the parameter name because extension types are
erased: at runtime `PostId` and `UserId` are both `int`, so
`param<PostId>` cannot pick a parser from its type. A `FormatException` or
`ArgumentError` from a parser answers 404. Route model binding
(`router.bindModel`) parses through `ModelDefinition(idType: ...)` when
you set it, for example `idType: IdType.integer(PostId.new)` or
`IdType.string(...)` for UUIDs and ULIDs. Typed ids check types only:
input that ends up in SQL is still guarded by bindings and the
`no_sql_string_interpolation` lint.

## Querying

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#query -->
```dart
await Post.create({'title': 'Hello', 'published': true});
await DB.table('posts').insert({'title': 'Draft'});

final published = await Post.where(Post.cols.published.eq(true))
    .orderByDesc(Post.cols.id)
    .get();
final titles = await DB.table('posts').orderBy('id').pluck('title');
final count = await Post.query().scope('published').count();

await DB.transaction(() async {
  final post = await Post.findOrFail(1);
  await post.update({'title': 'Hello, Daravel'});
});
```
<!-- /include -->

A query runs as it is when you call it, and a subquery counts as it is when you
give it to another query: what you add to either builder afterwards is for its
next use.

A subquery is a `QueryBuilder` or a model's query, as in Laravel: `whereIn`,
`whereExists` and their relatives, `selectSub`, `fromSub`, `joinSub`, `union`
and the value of a `where` take both. A model's query keeps its global scopes
there, so soft deleted rows are not in the subquery unless it asks for them
with `withTrashed()`:

```dart
final posts = await Post.query()
    .whereIn('user_id', User.query().where('active', true).select(['id']))
    .get();
```

All of a query runs on one connection. A subquery from a connection to another
database is therefore an `ArgumentError`, also the one that `whereHas` and
`withCount` make for a model with a `connection` of its own: it would read a
table of that name in the wrong database. Read the values first
(`final ids = await reports.pluck('id')`) and give those to `whereIn`.

- Two connections to one database (the same server, another user) are fine.
- On MySQL and MariaDB another database of the same server is fine once every
  table of the subquery is named with it (`reporting.reports`), and on
  PostgreSQL another `search_path` once every table is named with its schema (a
  connection without one counts as `public`).
- Two names of one server count as two, also those of a primary and its
  replica: write the subquery on the connection of the query.

Laravel writes the name of the other database before the first table by
itself, and does not look whether it is on the same server.

`pluck()` on a model's query gives the values as the database holds them, where
Laravel applies the model's casts. `(await Post.query().get()).pluck('meta')`
gives them cast.

MySQL and MariaDB compare a text column with a number as numbers:
`where('code', 5)` finds `'05'` and `'5 boxes'` too, and reads every row, for no
index serves it. Write `where('code', '5')`. PostgreSQL and SQLite compare the
text.

Transactions follow the zone: nested calls become savepoints, and
after-commit callbacks (`DB.afterCommit(callback)`, used by queued jobs and
`Event.dispatchAfterCommit`) run only when the outer transaction commits, and
at once outside a transaction. `DB.afterRollback(callback)` is the other way
round: it undoes work outside the database when its level rolls back. Both
follow the transaction they are called in, on whatever connection it is
(`DB.transaction(..., connection: 'legacy')`). In a transaction inside one on
another connection, that is the inner one, as in Laravel. The work then runs
inside the outer one: with the `database` queue on the outer connection, workers
see the job once the outer transaction commits, and its rollback takes the job
away again, although the inner one has committed. A unique job then gives its
lock back. When the outer one is over by then, because its `timeout:` passed,
the work runs outside it and the job is queued. When a savepoint of the outer
one could not roll back (a deadlock on MySQL, a full disk on SQLite), that one
can only roll back, but its body goes on: the work then runs once it has ended.

`DB.transactionLevel()` says how many levels are open (Laravel's
`DB::transactionLevel()`: 0 outside, 1 in a transaction, one more per
savepoint). As in Laravel, it counts the transaction `refreshDatabase` runs
each test in, and so does `DB.inTransaction`.
`DB.applicationTransactionLevel()` and `DB.inApplicationTransaction` leave
that transaction out: 0 and false in a test body, as in production. Code
that must own its transaction, and not become a savepoint of a caller's
(where `attempts:` does not retry), can guard on them and be tested both
ways:

```dart
if (DB.inApplicationTransaction) {
  throw StateError('reserve must not run inside a transaction');
}
```

Dart can run several things at once inside one transaction, which PHP
cannot, so three rules keep it safe:

- Nested transactions started together (`Future.wait([DB.transaction(...),
  DB.transaction(...)])`) run one after the other, because savepoints on a
  connection form a stack. A failed callback normally rolls back only
  its own work. If the rollback to its savepoint fails, or PostgreSQL
  refuses to create the savepoint, the enclosing level also fails.
  Even if you catch the error and return normally, that level attempts
  rollback, runs its rollback callbacks, skips `afterCommit` and throws
  a `StateError`.
- A query that runs after its transaction has finished (a missing `await`)
  throws a `StateError` instead of running outside the transaction.
  `await` every query inside `DB.transaction`; `dartisan lint`
  (`unawaited_in_db_transaction`) points out the ones that are not,
  including `unawaited(...)` and `.ignore()`.
  Queries the body has started and not awaited when it returns still belong
  to it, with the queries that follow directly from them: the transaction,
  nested or not, waits for them and keeps all of them. If one of them fails
  after the body has returned, that level rolls back and `DB.transaction`
  throws the error of the query. An error the body awaited and caught does
  not count, nor does one that comes while the body still runs. New queries
  that still come after ten seconds are refused, and the level rolls back.
  A nested `DB.transaction` still open when the body around it returns
  rolls that body back too: `DB.transaction` throws a `StateError` naming
  the open savepoint, runs the rollback callbacks and sends no job, because
  the nested work has no outcome yet.
- The callbacks of a nested transaction (`DB.afterRollback`, and
  `afterCommit` in a `refreshDatabase` test) run before the next nested
  transaction of the same level starts. So do not wait in a callback for
  that one, or for a query called after it: each waits for the other, until
  the `timeout:` of the transaction around both or for ever. Do such work
  after both have returned. Other queries of the level do not wait for
  callbacks, only for transactions the callbacks have open. `await` a
  transaction that a callback starts, and do not wait in it for work of the
  transaction around it: once it has run no query for ten seconds while work
  outside the callback waits for it, it rolls back with a `StateError`.

A transaction holds its connection until it ends, so a body waiting on a
slow external call can empty the pool. `DB.transaction(fn, timeout:
10.seconds)` gives up a body still running after that time: its
work rolls back, the connection goes back to the pool, and the call throws
`TransactionTimeoutException` (never retried), as does any later query of
that body, including a nested `DB.transaction` (its savepoints end with the
level that timed out, so they never write into the transaction around it or
outside one). A query already waiting inside the database (on a row lock,
say) ends only when the database lets it go, so pair this with the
database's own lock timeout. A body that kept the isolate busy past the
time is rolled back when it ends. SQLite runs one transaction at a time on its
connection: there the timeout, and the cancel of the request or job, also end
the wait for those before it.

Query builders are mutable, as Laravel's are: each `where…` or `orderBy…`
call on `DB.table(...)`, `Model.query()` or `Model.where(...)` changes the
builder and returns that same builder, so a call whose result is discarded
still applies. To branch one base query into two, call `clone()` on a
`DB.table(...)` builder first. A model query has no `clone()`; start each
branch from its own `Model.query()`.

<!-- include: packages/daravel/test/docs/database_examples_test.dart#mutable-builder -->
```dart
final query = DB.table('posts').where('user_id', 1);
query.whereNotIn('title', ['Hello']); // result unused, still applies
final drafts = await query.pluck('title'); // ['Ana draft']

// clone() branches one base query without changing it.
final base = DB.table('posts').where('user_id', 1).orderBy('id');
final hello = await base.clone().where('title', 'Hello').pluck('title');
final all = await base.pluck('title'); // ['Hello', 'Ana draft']
```
<!-- /include -->

### Nested conditions

`whereNested(callback)` puts conditions in parentheses, as Laravel's
`whereNested`; `whereNested(callback, 'or')` joins the group with `OR`. A
group without a condition adds nothing. `where(closure)` and
`orWhere(closure)` build the same group, as in Laravel.

<!-- include: packages/daravel/test/docs/database_examples_test.dart#nested-where -->
```dart
// WHERE published = ? AND (user_id = ? OR title = ?)
final drafts = await Post.query()
    .where(Post.cols.published.eq(false))
    .whereNested((q) => q.where('user_id', 2).orWhere('title', 'Hello'))
    .get();
// The same group through where: its closure needs the parameter type.
final same = await Post.query()
    .where(Post.cols.published.eq(false))
    .where(
      (QueryBuilder q) => q.where('user_id', 2).orWhere('title', 'Hello'),
    )
    .get();

// value<T> takes T from a declared type or a type argument.
final String? title = await DB.table('posts').where('id', 1).value('title');
final other = await DB.table('posts').where('id', 2).value<String>('title');
```
<!-- /include -->

Under `strict-inference` (on in the `analysis_options.yaml` that
`dartisan new` writes), two calls need a type the analyzer can see:

- `where((q) => ...)` is reported as `inference_failure_on_untyped_parameter`:
  `where` takes its first argument as an `Object`, so the closure's
  parameter has no type to come from. Write `whereNested((q) => ...)`, or
  `where((QueryBuilder q) => ...)`.
- `final title = await query.value('title');` is reported as
  `inference_failure_on_function_invocation`: nothing gives the `T` of
  `value<T>`. Declare the variable's type
  (`final String? title = await query.value('title');`) or pass it
  (`query.value<String>('title')`).

A closure that builds a query cannot be `async`: it runs at once and nothing
waits for it, so a condition added after its first `await` would be missing.
Such a closure is refused with an `ArgumentError` before the query runs, in
the groups, `when`, `unless`, `tap`, joins, scopes, `whereHas`, `withCount`
and `Schema.create`/`table`; in an eager load before the query of the
relation, when the parents have been read. Get the value before the query:

```dart
final ids = await DB.table('members').where('team_id', 7).pluck('id');
final posts = await Post.query()
    .whereNested((q) => q.whereIn('user_id', ids).orWhere('public', true))
    .get();
```

### OR conditions

These `or…` forms join their condition with `OR`, as in Laravel, on
`DB.table(...)` and on model queries: `orWhere`, `orWhereIn`,
`orWhereNotIn`, `orWhereNull`, `orWhereNotNull`, `orWhereBetween`,
`orWhereNotBetween`, `orWhereColumn`, `orWhereLike`, `orWhereNotLike`,
`orWhereDate`, `orWhereYear`, `orWhereMonth`, `orWhereDay`,
`orWhereJsonContains`, `orWhereJsonLength`, `orWhereAny`, `orWhereAll`,
`orWhereNone`, `orWhereNot`, `orWhereExists`, `orWhereNotExists`,
`orWhereRaw`, `orHaving` and `orHavingRaw`. `DB.table(...)` also has
`orWhereVectorDistanceLessThan`; model queries also have `orHas`,
`orDoesntHave`, `orWhereHas` and `orWhereDoesntHave`. On a model query the
global scopes and soft deletes are added after the conditions, which are
put in parentheses when they hold an `OR`: `where(a).orWhereNull(b)` reads
`(a OR b IS NULL) AND deleted_at IS NULL`.

`whereAny([], ...)`, over no columns, matches no row, as `whereIn` of an empty
list does; Laravel leaves the condition out. `orWhereAny([], ...)` behind
another condition adds no row and is left out. `whereAll([], ...)` and
`whereNone([], ...)` hold for every row.

<!-- include: packages/daravel/test/docs/database_examples_test.dart#or-conditions -->
```dart
final authors = [2];
// WHERE published = ? OR user_id IN (?)
final mine = await Post.query()
    .where(Post.cols.published.eq(true))
    .orWhereIn('user_id', authors)
    .get();
// The same condition, with the typed column, through orWhere.
final same = await Post.query()
    .where(Post.cols.published.eq(true))
    .orWhere(Post.cols.userId.inValues(authors))
    .get();
```
<!-- /include -->

### Selling the last one once

Two buyers who read `stock` at the same moment both see 1, so a check in
Dart before the update sells the product twice. Put the condition into the
`UPDATE`: the database checks and subtracts in one step, one buyer after the
other.

<!-- include: packages/daravel/test/docs/database_examples_test.dart#conditional-decrement -->
```dart
Future<Order> placeOrder(User user, Product product, int quantity) =>
    DB.transaction(() async {
      final changed = await Product.query()
          .where(Product.cols.id.eq(product.id))
          .where(Product.cols.stock.gte(quantity))
          .decrement(Product.cols.stock, quantity);
      abortIf(changed == 0, 409, 'Not enough in stock.');

      return Order.create({
        'user_id': user.id,
        'total': product.price * quantity,
      });
    });
```
<!-- /include -->

`increment` and `decrement` on a query return the number of rows they
changed, as in Laravel: here 1 when the stock was enough, and 0 when it was
not (or the product is gone). `abortIf` throws, so the transaction rolls
back and no order is written. Three more things to know:

- Validate that `quantity` is at least 1 (`Rules.required().integer().min(1)`):
  a negative one passes the condition and adds stock.
- `product.decrement('stock')` on a model has no such condition.
- `product.stock` still holds the value read before; `await
  product.refresh()` reads the new one.

### Updating or deleting some of the rows

`update`, `increment`, `decrement` and `delete` on a query write the rows of
its own table that `get()` would return: a `limit` with its order, an
`offset` and the joins count, on `DB.table(...)`, on model queries (soft
deletes, `restore` and `forceDelete` too) and on relation queries.

<!-- include: packages/daravel/test/docs/database_examples_test.dart#some-of-the-rows -->
```dart
// The oldest draft, and no other.
final deleted = await Post.query()
    .where(Post.cols.published.eq(false))
    .orderBy(Post.cols.id)
    .limit(1)
    .delete();
// The posts of one author, found through another table.
final published = await Post.query()
    .join('users', 'users.id', '=', 'posts.user_id')
    .where(User.cols.email.eq('budi@example.com'))
    .update({'published': true});
```
<!-- /include -->

| Database | With a limit | With a join |
| :-- | :-- | :-- |
| MySQL, MariaDB | `DELETE ... ORDER BY ... LIMIT` | `DELETE posts FROM posts INNER JOIN ...` |
| SQLite | the rows by their `_rowid_`, from a subquery | the same |
| PostgreSQL | the rows by `tableoid` and `ctid`, from a subquery that locks them | the same |

What the statement cannot honour throws an `UnsupportedError`, and nothing is
written:

- `groupBy`, `having`, `union`, `fromSub`, `distinct` with a limit or an
  offset, and `lockForUpdate` or `sharedLock` with a join;
- a limit or an offset with an order by the number of a selected column
  (`orderByRaw('1')`), or by a selected alias beside an aggregate;
- over a join, a value for a column of another table
  (`update({'users.name': 'x'})`): only the query's own table is written;
- on MySQL and MariaDB, `offset`, a limit with a join, and a limit with an
  order by a selected alias (`withCount`);
- on PostgreSQL, `rightJoin`.

Read the keys first in these cases (`pluck('id')`), and write the rows with
`whereIn('id', keys)`. A SQLite table made `WITHOUT ROWID` has no `_rowid_`: a
limit or a join on it is a `QueryException` that names that column. An order
without a limit or an offset is left out, and the selected columns are only
read when the order names one.

Workers that claim rows with `where(...).limit(10).update(...)` at the same
time take different rows. PostgreSQL needs two statements for a write with a
limit, an offset or a join, in one transaction: the first locks the rows, the
second writes them. Inside `DB.transaction` they run in a savepoint, and still
count as one query when the body does not await them. The lock
needs `SELECT` on the table and `UPDATE` on at least one of its columns, for a
`delete` too: a role that may only delete gets a `QueryException` (`permission
denied`). With row level security, a limited `delete` passes over the rows that
no policy lets the role update, without an error.

A SQLite table with columns of its own named `_rowid_`, `rowid` and `oid`, all
three, hides the address of its rows: a limit or a join on it is an
`UnsupportedError`.

Two things the query builder cannot see. A PostgreSQL foreign table over a
partitioned remote table has the same address for rows of different
partitions. And a selected function that returns several rows (`unnest`) does
not count: a limit counts the rows of the table. Write by key in these cases
too.

`insert`, `insertOrIgnore`, `insertGetId` and `upsert` write the rows you give
them. A condition of the query has no say in it, so a query with a `where`,
`join`, `having`, `limit`, `offset`, `union` or `fromSub` is refused with an
`UnsupportedError`, where Laravel leaves the condition out. Put the value into
the row, or use `update()`:

```dart
await DB.table('items').upsert({'shop_id': 1, 'sku': 'a', 'stock': 3}, ['shop_id', 'sku']);
await DB.table('items').where('shop_id', 1).where('id', 7).update({'stock': 3});
```

MySQL and MariaDB ignore the second argument of `upsert`, as in Laravel: a row
that breaks any unique index of the table updates the row it meets there. With
unique indexes on `sku` and on `barcode`, an `upsert(..., ['sku'])` of a new
`sku` with a `barcode` in use changes the other product and adds none.
PostgreSQL and SQLite refuse it with a `QueryException`. Where a table has a
second unique index, look the row up first and use `insert()` or `update()`.

`truncate()` empties its table. One that a foreign key refers to is refused on
PostgreSQL, MySQL and MariaDB. On PostgreSQL `truncate(cascade: true)` empties
the tables that refer to it as well, with every row in them, whatever
`ON DELETE` says; Laravel does so without being asked. A table that inherits
from it, or is a partition of it, is emptied with it either way.

## Matching a pattern

`whereLike(column, pattern)` keeps the rows whose column matches a `LIKE`
pattern (`%` for any text, `_` for one character) and ignores letter case,
as far as the database folds it:

| Database | SQL | Letters whose case is ignored |
| :-- | :-- | :-- |
| PostgreSQL | `LOWER(column::text) LIKE LOWER(?)`, with the pattern as given | those the database's `LOWER()` folds |
| MySQL, MariaDB | `LOWER(column) LIKE`, with the pattern in lower case | those the database's `LOWER()` folds |
| SQLite | `LIKE`, with the pattern as given | only `A` to `Z` |

A column that is no text, such as a number, a date or a `uuid`, is compared
as its text on each of them, by `where('id', 'like', '12%')` too, which takes
case as the database's `LIKE` does.

On SQLite this is what Laravel 12 and 13 write. SQLite's built-in `LIKE`
folds only ASCII letters, so `É` and `é` are different letters there: of
the rows `'Élan'` and `'élan'`, `whereLike('name', '%LAN')` finds both,
`'Élan'` and `'Él%'` find only `'Élan'`, and `'élan'` finds only `'élan'`.
A value always matches a pattern equal to itself. Daravel does not fold
other letters on SQLite: a search there that must ignore case outside
ASCII needs a column that the application keeps in lower case, searched
with a pattern it lowers too. A connection that sets
`PRAGMA case_sensitive_like = ON` makes this form compare ASCII case too. Up to Daravel 1.28, SQLite compared `LOWER(column)`
with the pattern lowered in Dart, and `LOWER()` there leaves `É` as it is,
so a value with a capital outside ASCII never matched itself.
PostgreSQL lowers the pattern with the same `LOWER()` as the column
(Laravel 12 and 13 write `"column"::text ilike ?` there), so both sides
fold the same letters, and an index on `LOWER(column)` serves the search
as it did before. With a libc locale (the default provider), `LOWER()`
follows the character classification (`LC_CTYPE`), not the sort order
(`LC_COLLATE`): where `LC_CTYPE` is `C` (or `POSIX`) it folds only `A` to
`Z`, so `É` and `é` are then different letters, as on SQLite, and a value
still matches a pattern equal to itself. An ICU locale folds by ICU's rules
whatever `LC_CTYPE` says. Up to Daravel 1.28 the
pattern was lowered in Dart, so there a value with a capital outside ASCII
did not match itself. A column with a collation of its own is lowered
under that collation, while the pattern is lowered under the database's:
on a `COLLATE "C"` column of a database that folds `É`,
`whereLike('name', 'Élan')` still misses the row `'Élan'`. Give the
pattern the column's collation in raw SQL there:
`whereRaw('LOWER("name") LIKE LOWER(? COLLATE "C")', ['Élan'])`.

`whereNotLike` keeps the other rows whose column is not `NULL`: a `NULL`
column matches neither form (nor `GLOB`). `orWhereLike` and
`orWhereNotLike` join with `OR`, on `DB.table(...)` and on model queries,
as in Laravel.

```dart
// Names that start with ana, Ana, ANA...
await DB.table('users').whereLike('name', 'ana%').get();
// Only names that start with Ana.
await DB.table('users').whereLike('name', 'Ana%', caseSensitive: true).get();
await DB.table('users').whereNotLike('email', '%@example.test').get();
```

`caseSensitive: true` compares letter case, in the SQL Laravel 12 writes
for each database:

| Database | SQL | Pattern |
| :-- | :-- | :-- |
| PostgreSQL | `LIKE` | as given |
| MySQL, MariaDB | `LIKE BINARY` | as given; compared byte by byte, so `_` is one byte and `é` is two |
| SQLite | `GLOB` | `%` becomes `*`, `_` becomes `?`, and `*` and `?` match only themselves |

On SQLite only those four characters change, as in Laravel's
`prepareWhereLikeBinding`: a backslash escapes nothing (`\%` becomes `\*`,
a backslash then any text), and `[` starts a `GLOB` character class.
MySQL 8.4 answers with a deprecation warning (1287) for the `BINARY`
operator; the query still runs. Up to Daravel 1.28, `caseSensitive: true`
wrote a plain `LIKE`, which ignores case on SQLite and in MySQL's and
MariaDB's default collations.

## Column names from input

Values go into bindings; column names go into the SQL text, quoted by the
grammar, which rejects characters that do not belong in a name. A column
name that comes from a request (a `sort` parameter) still picks any
existing column, so check it against the columns you allow:

```dart
final sort = switch (request.query['sort']) {
  'name' => 'name',
  'created_at' => 'created_at',
  _ => 'id',
};
await DB.table('users').orderBy(sort).get();
```

`SqlIdentifier` marks a name that was checked where it was made: plain
names joined by dots (`email`, `users.id`), anything else throws an
`ArgumentError`. It is a `String`, so every column parameter accepts it, and
the SQL is the same as for the string:

```dart
// Throws an ArgumentError for 'id; DROP ...'.
final column = SqlIdentifier(Config.get<String>('reports.sort'));
await DB.table('users').orderBy(column).get();
```

The opt-in lint `prefer_sql_identifier` (see the `daravel_lints` README)
reports column arguments that are neither a literal, a `const`, a choice
between literals, a typed column nor a `SqlIdentifier`. A typed column's
name (`Post.cols.userId.name`, for `whereIn`, `whereNull` and the other
methods that take a `String`) is accepted as the column is. `DB.raw(...)`
and the `*Raw` methods insert their SQL as written; `RawExpression.sql` is
a `SqlFragment`, a `String` that only the framework makes. Neither type is
a guarantee against injection: values belong in bindings, which
`no_sql_string_interpolation` checks.

`DB.raw(...)` can also stand where a condition or a write takes a value, with
bindings of its own:

```dart
await DB.table('users').whereBetween('votes', 1, DB.raw('? * 2', [limit])).get();
await DB.table('users').whereMonth('born_at', DB.raw('MONTH(CURRENT_DATE)')).get();
await DB.table('users').update({'meta->votes': DB.raw('votes + 1')});
```

So can the value of `having` and `whereJsonLength` and one of `whereIn`. Of a
JSON path and in `whereJsonContains` PostgreSQL takes a `jsonb`:
`DB.raw('to_jsonb(votes + 1)')`.

## JSON columns

`->` reads and writes inside a JSON column, on every driver:

```dart
await DB.table('users').where('meta->lang', 'id').get();
await DB.table('users').orderBy('meta->lang').get();
await DB.table('users').whereJsonContains('meta->roles', 'admin').get();
await DB.table('users').where('id', 1).update({
  'meta->lang': 'en',
  'meta->flags': [1, 2],
});
```

A path holds plain keys and indexes (`items[0]->id`); anything else is an error,
as an invalid column is. An update keeps the other keys and the JSON type of the
value, also on a `NULL` column. A nested path needs its parent on PostgreSQL and
MySQL, as in Laravel; SQLite creates it.

`whereJsonContains` takes a value, a list whose every element must be there
(`['admin', 'editor']`), or a map that must be part of the object
(`{'address': {'city': 'Bandung'}}`), on SQLite too. A row whose column or path
is `NULL` matches neither it nor its negation (`not: true`).

Without a cast, a JSON column of PostgreSQL reads as the map or list it holds,
and a client gets it so; on SQLite, MySQL and MariaDB it is the text, as it is
in Laravel on every database. `Cast.json` on the model makes it a map or list
everywhere. A `DOUBLE` of PostgreSQL is a number here, and in Laravel a text
(`"1.5"`) before PHP 8.4.

A whole column takes a `Map` as JSON on every driver, in `insert`, `update`,
`upsert` and bindings, so the same line stores the same thing on SQLite in
tests and on MySQL in production:

```dart
await DB.table('widgets').insert({'name': 'a', 'meta': {'k': 1}});
```

A `List` is a JSON array on SQLite, MySQL and MariaDB. PostgreSQL has array
columns, so a `List` there is an array: give a JSON column `jsonEncode(list)`
or a model with `Cast.json`. Bytes go in as a `Uint8List` on every driver.
Laravel's builder binds neither (PDO takes no arrays), so Laravel code passes
`json_encode(...)` or uses a cast; both store the same here.

## Binary columns

A binary column holds bytes and reads as a `Uint8List`, as Laravel's PDO returns
it: `binary()` (`BLOB`, `BYTEA`), and on MySQL and MariaDB also `BINARY(n)` and
`VARBINARY(n)`, such as a UUID kept in 16 bytes. Bind bytes as a `Uint8List`: it
is a `BLOB` or `BYTEA` on every driver. On PostgreSQL that holds anywhere in a
query, also where no column tells the server the type, as in `length(?)`.

```dart
final id = Uint8List.fromList(uuidBytes);
await DB.table('devices').insert({'uuid': id});
final row = await DB.table('devices').where('uuid', id).first();
final bytes = row!['uuid']! as Uint8List;
```

Expressions in MySQL's binary character set read as bytes too
(`UUID_TO_BIN()`, `UNHEX()`, `CAST(... AS BINARY)`); select text instead with
`BIN_TO_UUID(uuid)`, `HEX(uuid)` or `CAST(col AS CHAR)`.

Only a `Uint8List` is bytes. A plain `List<int>` is a list: on MySQL and MariaDB
it is sent as JSON text, as other lists are. On PostgreSQL it is an array, as an
`int[]` column or `= ANY(?)` needs; bound to a `bytea` column, it is stored as
the text `{1,2,200}`. Copy bytes from a list with `Uint8List.fromList` first.

## Tables without a sequence

Older schemas often have no auto-increment, and Laravel code writes `MAX(id) + 1`.
Two requests doing that at once read the same maximum. `LegacyKey` makes each wait
for the one before it:

```dart
final id = await LegacyKey.insert('kandidat', {'nama': nama});

await DB.transaction(() async {
  final id = await LegacyKey.next('kandidat');
  await DB.table('kandidat').insert({'id': id, 'nama': nama});
  await DB.table('kandidat_log').insert({'kandidat_id': id});
});
```

`next` throws outside a transaction, because the key is only held until the
transaction ends. Laravel code on the same table takes no lock, so `insert` tries
again when a key is taken; only `insert` does that, and a `next` of yours fails with
`UniqueConstraintViolationException`. On MySQL and MariaDB, writers at once can
deadlock. `insert` retries that on its own, but inside your transaction the whole
transaction is lost, so give it `attempts:`.

When the database makes the key, `insertGetId(row, idColumn: 'code')` returns it.
On PostgreSQL and SQLite that is what the row holds in `idColumn`, a text key or a
default included; on MySQL and MariaDB it is always the last `AUTO_INCREMENT`.
A table without that column refuses the insert. SQLite tables whose
`INTEGER PRIMARY KEY` has another name are the exception: they return that key.

## Vector columns

On PostgreSQL with [pgvector](https://github.com/pgvector/pgvector) and on MariaDB
11.7 or newer, a column can hold an embedding, and queries can sort by cosine
distance. The names and the SQL are Laravel's. `ensureVectorExtensionExists` is
for PostgreSQL, and MariaDB needs the `mariadb` driver, not `mysql`.

```dart
await Schema.ensureVectorExtensionExists();

await Schema.create('documents', (table) {
  table.id();
  table.vector('embedding', dimensions: 1536);
  table.vectorIndex('embedding'); // HNSW, cosine
  table.tsvector('search').nullable(); // PostgreSQL only
});

final nearest = await Document.query()
    .whereVectorSimilarTo('embedding', queryVector, minSimilarity: 0.7)
    .limit(10)
    .get();
```

`whereVectorSimilarTo` keeps rows at least that alike, nearest first; pass
`order: false` to keep your own order. `whereVectorDistanceLessThan`,
`orderByVectorDistance` and `selectVectorDistance` are the parts of it. `Cast.vector`
reads the column as a `List<double>`.

A plain `SELECT *` reads the column too. On MariaDB the row then holds the vector's
bytes (little-endian float32), which `Cast.vector` reads; without the cast,
`selectVector` gives the vector as text there (`[0.9,0.1,0]`), rounded to six
significant digits:

```dart
final row = await DB.table('documents')
    .selectVector('embedding')
    .where('id', id)
    .first();
```

SQLite stores these columns as text and leaves the index out, so a migration still
runs in tests, but distance queries throw there. On MySQL, `vector` adds the column
only: indexes and distance queries are not supported.

## One statement per call, and scripts

`DB.select`, `DB.statement` and `DB.insertGetId` run exactly one statement,
with or without bindings, on every driver. SQL holding a second statement
(`SELECT 1; DROP TABLE users`) is refused with a `QueryException` and
nothing runs, so a value that slipped into the SQL text cannot add a
statement of its own. A trailing `;` or comment is fine. `DB.insertGetId` gives
`null` when its SQL writes no row (`INSERT OR IGNORE`).

A script of several statements, or a statement the server cannot prepare,
goes through `DB.unprepared`, as Laravel's `DB::unprepared`:

```dart
await DB.unprepared('''
  CREATE TABLE audit (id integer primary key, note text);
  CREATE INDEX audit_note ON audit (note);
''');
```

Nothing is bound in `DB.unprepared`, so never put input in its SQL;
`dartisan lint` flags interpolation there as everywhere else.

A transaction that a script or a procedure (`CALL`) starts must end in the
same call; `DB.transaction` is the way to spread one over several. Outside
`DB.transaction`, on PostgreSQL, MySQL and MariaDB, the call that leaves one
open fails, and the transaction is rolled back: its connection is closed
instead of going back to the pool. On MySQL and MariaDB a query that only
turns autocommit off succeeds, but its connection is closed too, and the log
says so once. On a connection that opens with autocommit off, as
`init_commands` can ask, each call outside `DB.transaction` is a transaction
of its own: a `COMMIT` follows a call that succeeds, and what a call wrote that
fails is rolled back. A connection where a query has turned autocommit on is
closed after it. SQLite has one connection, where the transaction stays open
for the queries that follow, those of other requests too, unless the script that
began it fails: then it is rolled back.

The placeholders of raw SQL with bindings (`?`, `:name`) are found by a
scan that knows quotes but not MySQL's backslash escape (`'it\'s'`) or
comments: in such SQL, write no literal with `\'` and no `:name` inside a
comment, and pass values as bindings.

On PostgreSQL `?` is also an operator of `jsonb`. Write it `??` in raw SQL, as
with PDO in Laravel; `??|` and `??&` are `?|` and `?&`:

```dart
await DB.table('users').whereRaw("meta ?? 'admin' AND id = ?", [42]).get();
```

- MySQL and MariaDB check each new statement text sent without bindings
  with a prepare, closed at once, and remember the texts a connection
  checked (256 per connection, up to 4 096 characters each). A repeated
  text costs nothing extra; a text seen for the first time on a connection
  costs one more round trip, so pass values as bindings rather than in the
  text. A `SET`, `CALL` or `EXECUTE` (and MariaDB's compound statements
  outside a routine: `BEGIN NOT ATOMIC`, `IF`, `CASE`, `WHILE`, `LOOP`,
  `REPEAT`, `FOR`) makes the connection check its texts again, since
  `sql_mode` and the character set change how text splits; so does a
  statement the prepared protocol does not take (1295), other than
  transaction control, savepoints, table locks and the like. A trigger or stored function that
  changes `sql_mode` is not noticed: keep such changes out of them.
- PostgreSQL already refused a second statement (`42601`).
- SQLite refuses it too. Laravel on SQLite runs the first statement of
  such SQL and drops the rest without an error; Daravel refuses instead.

## Query errors

A query the database refuses throws `QueryException`, with `sql`,
`bindings`, `connectionName` and the driver's own error in `previous`. A
row refused by a unique index or primary key throws its subclass
`UniqueConstraintViolationException` (SQLite, PostgreSQL `23505`,
MySQL/MariaDB `1062`), as in Laravel, and like Laravel it is a 500 unless
caught. The `unique` rule answers 422 before the insert; this exception
covers two requests that both pass that check:

<!-- include: packages/daravel/test/docs/database_examples_test.dart#unique-violation -->
```dart
try {
  await User.create({'email': email, 'name': name});
} on UniqueConstraintViolationException {
  throw ValidationException.withMessages({
    'email': 'The email has already been taken.',
  });
}
```
<!-- /include -->

`createOrFirst(attributes, values)` creates the row or, when another
request created it first, returns that one; `firstOrCreate` and
`updateOrCreate` go through it, as in Laravel 12. Inside a transaction the
insert runs in a savepoint, so a refused insert does not abort the
transaction (PostgreSQL would otherwise). A `created` or `saved` observer
belongs to the create, as in Laravel: when its own insert breaks a unique
index, outside a transaction the new row stays and is returned as one that was
there, and inside one the savepoint takes the row away and the exception is
thrown.

Unlike Laravel's, the message keeps the `?` placeholders and only the first
line of the driver's error, so binding values (a password hash, an email)
stay out of logs; the database's own words may still name a conflicting
value (MySQL's `Duplicate entry`, PostgreSQL's detail).

On MySQL and MariaDB, the `previous` of an error the server sent is a
`MySQLServerException`, with the server's number in `errorCode`; errors
the wire client raises itself are `MySQLClientException`s
(`MySQLProtocolException` for a reply it cannot read). These classes are
exported by `package:daravel_mysql`. Until 1.28 they were the classes of
`package:mysql_dart`. Since 1.29.0 the client is part of `daravel_mysql`,
so a check written against mysql_dart's class, with
`import 'package:mysql_dart/exception.dart'`, no longer matches: import
the class from `package:daravel_mysql/daravel_mysql.dart` instead.

<!-- include: packages/daravel_mysql/test/guide_examples_test.dart#mysql-error-code -->
```dart
try {
  await DB.table('orders').insert(row);
} on QueryException catch (e) {
  if (e.previous case MySQLServerException(errorCode: 1452)) {
    throw ValidationException.withMessages({
      'customer_id': 'The selected customer id is invalid.',
    });
  }
  rethrow;
}
```
<!-- /include -->

## When the server is gone

A database server that cannot be reached is an outage, not a bug of the
application. A query, or the start of a transaction, then throws
`DatabaseUnreachableException`, a `QueryException` with the driver's error in
`previous`:

| Server | What counts |
|---|---|
| every one | a refused, reset or lost connection, no route to the host, a login that did not end within `DB_CONNECT_TIMEOUT` |
| PostgreSQL | `57P01`, `57P02`, `57P03` (it stops, crashed, starts); PgBouncer that loses its server, or ends a query for its `query_timeout`, while a statement runs |
| MySQL, MariaDB | 1053 (it stops), 1927, 3169 and 4031 (the session was ended), and a lost connection, which the C client numbers 2006 and 2013 |
| SQLite | nothing: it has no server. A busy or locked database is another transaction (`attempts:`), and a file that does not open is a mistake |

A server that is there and has no connection left is not gone: a pool that has
others waits for these, and one that has none throws a
[`PoolExhaustedException`](operations.md#database-connections),
which is a `503` too.

A call that waits for a connection of the pool while the server is gone hears
the same after `DB_CONNECT_TIMEOUT`, not that the pool is full (with
`DB_PGSQL_CLIENT=package` it still does). Windows takes about two seconds to
refuse a connection to a port where nothing listens, so an outage shows later
there than on Linux.

A host that loses its power or its network closes no connection, and a firewall
may forget one that is idle. So the operating system watches them (TCP
keep-alive): after 30 seconds without a word it asks the other side for a sign
of life, three times, ten seconds apart, and what was sent and not received
within a minute it gives up (Windows sooner). About a minute after the server
has gone, everything that waits on the connection hears it, also a write on
MySQL that no timeout bounds. It is the system over there that answers, not the
server, so a long statement is not cut. (On Linux a server that is there but
for a minute takes nothing of what Daravel still has to send it is given up as
well.) Redis' connections are watched in the same way. Not so: the connections
of `DB_PGSQL_CLIENT=package`, of `LISTEN` and of the lock of `migrate`, and all
those without TLS where Daravel's own native core serves
(`DARAVEL_ENGINE=native`). They have the timings of the system, two hours on
Linux.

A request that does not catch it is answered `503` with `Retry-After` and
`{"message": "Service Unavailable"}`, as for a full pool or a Redis that is
down, and the log gets one line a second for each connection, with the number of
the others as `suppressed`. While it lasts, the stack trace is in it once a
minute.

A mistake of the configuration stays a `500` with the server's own words in the
log, for no wait repairs it: a wrong password, an unknown database, a user
without rights, a host name that does not exist. A host name that stops
resolving after the application was connected counts as gone: a stopped container
takes its name with it.

- **After a `503` nothing of the failed statement, or of its transaction, is
  saved; a write whose connection was lost after it was sent outside a
  transaction, or a `COMMIT` without an answer, may have happened and is a `500`
  without `Retry-After`.** The first throws `UnknownWriteException` and the
  `COMMIT` of `DB.transaction` an
  [`UnknownCommitException`](#when-nobody-knows-whether-it-committed): look
  whether the write is there before you repeat it.
- **What the request had saved before that**, in another statement or
  transaction, stays saved after the `503`, and a request that comes again writes
  it again. Keep the writes of a request in one transaction, or make the route
  [`.idempotent()`](routing.md#safe-retries).
- **A transaction that ended before its own `COMMIT`** is a `500` when it is
  lost later: the application sent a `COMMIT` itself, or, on MySQL and MariaDB,
  a statement that commits (`CREATE`, `ALTER`, `TRUNCATE`). So it is when that
  statement got no answer. A few are a `500` although nothing was saved, for
  nobody can tell: on MySQL and MariaDB after a `CALL` or `EXECUTE`, after a
  script that cannot be read for certain, with `autocommit` off, and behind a
  proxy that does not pass on whether a transaction is open.
- **Something saved on another connection inside a transaction**, by a single
  write there, by a script or a procedure (also one that failed on its way), or
  by a transaction of its own that committed, is not rolled back with it. An
  outage of the transaction around it is then a `500`. So it is
  after a write there that ran out of time (`DB_QUERY_TIMEOUT`) when the server
  did not say that it stopped it.
  Writes to the tables of the `database` cache do not count.
- **A view that calls a function that writes** is not seen: a `SELECT` from it
  outside a transaction is taken for one that only reads, and its lost
  connection is a `503`. A `SELECT` that calls such a function itself counts as
  a write.
- **An outage after the commit** is a `500` too, for the rows are saved: in
  `DB.afterCommit`, a job that is queued then, or saving the database session of a
  request other than a `GET`.
- **A job** that meets it fails its attempt like with any other error. A worker
  that cannot fetch a job waits and counts nothing. It waits after such a job
  as well ([Background](background.md#attempts-timeouts-and-retry_after)).

`on QueryException` catches it too. Name it first to do something else, such as
show what a cache still holds. A driver of your own implements
`UnreachableErrors` to say which of its errors mean this.

## Ending a transaction with SQL

Return from the body of `DB.transaction` to commit, and throw to roll back. To
roll back without an error for the caller, throw an exception of your own and
catch it around the transaction:

```dart
try {
  await DB.transaction(() async {
    // ...
    if (isDryRun) throw const DryRun();
  });
} on DryRun {
  // Rolled back.
}
```

A body that sends `COMMIT` or `ROLLBACK` (`ABORT` on PostgreSQL) as SQL, also in a
script of `DB.unprepared`, has ended the transaction itself. Then

- `attempts:` does not run it again, whatever error comes after,
- the last end counts. After a `COMMIT`, `DB.transaction` reports success, and
  the `DB.afterCommit` callbacks run. After a `ROLLBACK`, it throws a `StateError`
  that names the statement, and the `DB.afterRollback` callbacks run, for what is
  gone is not to be taken for saved. A `COMMIT` with nothing open saves nothing:
  `ROLLBACK; COMMIT` counts as the `ROLLBACK`. So does `COMMIT; ROLLBACK`,
  although its `COMMIT` has saved,
- a `ROLLBACK` takes the callbacks registered before it along, whatever comes
  after: of `ROLLBACK; BEGIN; ...; COMMIT` the call is a success, but for what was
  registered before the script the `DB.afterRollback` callbacks run, and the
  `DB.afterCommit` callbacks do not.

On MySQL and MariaDB a `CREATE`, `ALTER`, `DROP`, `TRUNCATE` and the like has saved
what came before it, so a `ROLLBACK` behind it finds nothing to take back and is
that error although the work is saved.

The same error comes after a `COMMIT` that PostgreSQL answered with `ROLLBACK`,
since a statement before it had failed, and where nobody can say how the
transaction ended: when a procedure of MySQL or MariaDB ended it, or a block of
MariaDB (`BEGIN NOT ATOMIC ... END`) with a `ROLLBACK` in it.

When a script fails on its way and the body catches the error, what counts is how
far the script came. Only SQLite and `DB_PGSQL_CLIENT=package` do not tell that. So
there, when the script has a `ROLLBACK` and a `BEGIN`, the error also comes when the
`ROLLBACK` was not reached.

**The `StateError` and the `DB.afterRollback` callbacks do not say that nothing was
saved.** What an earlier `COMMIT` saved stays, and so does what the script did
after its `ROLLBACK`, and a write on another connection. Only what is written in a
transaction that the body began itself and left open (`ROLLBACK AND CHAIN`,
`ROLLBACK; BEGIN`) is rolled back with the error. Look at the data before
you do the work again. The same holds on PostgreSQL and SQLite when a statement
fails after the body's own `COMMIT`: the call ends with that error, also when the
body caught it. Nor does success say that all is there: of
`ROLLBACK; BEGIN; ...; COMMIT` only the second part is.

A `ROLLBACK TO` a savepoint of your own ends nothing, but takes the savepoints set
after it along. When a `DB.transaction` was begun in between, that one fails. In a
`DB.transaction` inside another, a `COMMIT` or `ROLLBACK` as SQL ends the outer one
too, so both fail.

Four things are not seen or not refused:

- A procedure that ends the transaction and begins another looks as if it had
  done nothing. So does `ROLLBACK AND CHAIN` in the text that `EXECUTE` runs on
  MySQL and MariaDB. The body may then be told success, and be run again.
- What a body writes after its own `COMMIT` or `ROLLBACK`, without a `BEGIN` in
  between, is saved at once with `DB_PGSQL_CLIENT=package` and on SQLite. It
  stays there when the body throws and when `DB.transaction` does. Daravel's
  PostgreSQL client and the driver for MySQL and MariaDB refuse such a write.
- A migration may end its transaction and goes on ([above](#migrations)). It is
  recorded, also when its `ROLLBACK` took rows away. The same holds for a
  `DB.transaction` on another connection that it opens.
- In a test that runs in a transaction, every `DB.transaction` of the application is
  a savepoint. One that sends `COMMIT` or `ROLLBACK` fails there, with another
  error than on the server.

## Retrying transactions

```dart
await DB.transaction(() async {
  // ...
}, attempts: 5);
```

Deadlocks and serialization failures (and SQLite's busy and locked
errors) run the whole callback again. When an exception implements
`TransactionFailure`, Daravel checks its `cause` for these errors. Between
attempts it waits a random 2 to 250 ms, holding no connection, so isolates that
collided do not collide again. A frozen test clock retries at once.

The callback does not run again when its work may be there already: after a
`COMMIT` or `ROLLBACK` in it, or on MySQL and MariaDB a change of the schema; after a write
or a `COMMIT` in it whose answer was lost, on any connection, also when the
callback caught that error; and when the error is one of work after a commit.
A `CALL` does not count, so a procedure that commits must not be in a
transaction with `attempts:`. Neither does a write on another connection that
was confirmed: it is done once for each attempt.

Load the models you change inside the callback. A rollback undoes the rows, not
the objects: a model loaded outside counts as saved after the first attempt, so
in the second its `save()` finds nothing to write and the transaction commits
without the change, while `n = n + 1` is counted twice.

On MySQL and MariaDB, a deadlock (also error 1206, a full lock table, and error
1020 on MariaDB 11.6 or newer, for a row changed since the transaction first
read) undoes the whole transaction, so
catch it around `DB.transaction`, not inside: after it, every later statement
in the body fails, and so does the commit. A lock wait timeout (1205) undoes
only its statement, unless the server runs with `innodb_rollback_on_timeout`:
then it is as with a deadlock. Behind a proxy that does not pass on whether a
transaction is open, Daravel cannot know that the server has undone it, and what
a body that caught the 1205 writes after it can be saved without the rest: with
that setting, and such a proxy, catch it around `DB.transaction` too.

### When nobody knows whether it committed

A connection can be lost after `COMMIT` was sent and before the server has
answered. The database then has the whole transaction or nothing of it, and the
application cannot tell which. On PostgreSQL, MySQL and MariaDB,
`DB.transaction` throws an `UnknownCommitException` for that. It is also an
error of the class that the driver has for a lost connection, so what catches
those catches it too.

```dart
try {
  await DB.transaction(() => placeOrder(number));
} on UnknownCommitException {
  // There: it is committed. Not there: perhaps not yet.
  if (!await DB.table('orders').where('number', number).exists()) {
    rethrow;
  }
}
```

Look for a row that the transaction wrote, under a key of your own, and then
decide. A row that is there is final: the transaction is committed. One that is
missing is not: the server may still be at that `COMMIT`, waiting for a replica
for example, and until it has ended that connection the row can still appear.
So undo nothing because the row is missing. Look again later, or put a unique
index on the key and do the work again: the repeat then does it, or fails with a
`UniqueConstraintViolationException` because it is done.

- `attempts:` does not run the body again: its work may be there already. For
  the same reason, give work that is repeated from outside (a job with `tries`,
  a client that sends its request again) such a key too.
- A route with [`.idempotent()`](routing.md#safe-retries) does not run its
  handler again for the same `Idempotency-Key`. A repeat gets a `409` that says
  to find out first, or what the handler answered when the transaction was its
  own.
- `afterCommit` callbacks do not run. A mail about an order that does not exist
  is worse than one that is missing, and you can send it once you know.
- `afterRollback` callbacks run. They give back what the transaction held
  outside the database, such as the lock of a unique job, which would otherwise
  stay until it expires. Do not delete there what belongs to a row (a file):
  the callback is not told why it runs, and the row may appear yet. Do it where
  you catch the error, and not for this one. The media library keeps the files
  and names them in the log.
- Listeners get `DbTransactionRolledBack` (`TransactionRolledBack`), so that
  each beginning has an end. Its `error` is the `UnknownCommitException`.

A server that refuses the `COMMIT` (a deferred constraint, a serialization
failure) has rolled back, and one that has confirmed it has committed, even
when the connection ends right after that. A single write outside a
transaction whose connection is lost is just as uncertain: it throws an
`UnknownWriteException`, and a route with `.idempotent()` does not run its
handler again for it either.

## Transactions left open

A connection whose owner stopped in the middle of a transaction stays open
on the server, idle inside it, and keeps its row locks: the server only
rolls back when the connection closes. Killing an isolate does not close its
sockets while the process lives, so a worker isolate killed during a
transaction blocks every later write to the rows it touched.

`DB_IDLE_TRANSACTION_TIMEOUT` (seconds, unset by default) tells the server
to end such a session, on every connection of the pool: PostgreSQL's
`idle_in_transaction_session_timeout` and MariaDB's `idle_transaction_timeout`
(10.3+). MySQL has no such setting and ignores it (`dartisan doctor` says
so). Set it above the longest pause your own code makes inside a transaction,
since the server cuts a legitimate one that idles longer.

A supervisor that kills isolates itself can end their sessions at once
instead: `DB.manager.openSessions()` lists the sessions of the open
connections, which the worker reports beforehand, and a driver implementing
`SessionTerminatingDriver` (PostgreSQL, MySQL and MariaDB) ends one with
`terminateSession(id)` (`pg_terminate_backend`, `KILL CONNECTION`) from a
connection of its own. `daravel_horizon` does both.

An id is ended only while it still names the session reported, since the
server gives a number again once its session is gone:

- PostgreSQL: each connection adds a tag to its `application_name`
  (`daravel #1f2e3d4c5b6a`, after `applicationName`), kept for the life of
  the connection (a session reset sets it again), and an id holds the
  backend pid, the backend's start and that name, as read back right after
  the tag was set: a connection whose backend is read back under another
  name (a transaction pooler handed the read to another backend) is not
  listed, and never ended. One statement ends the
  backend only when all three still match. A backend that started then but
  carries another name now serves another client, as behind a pooler such
  as PgBouncer: nothing of that connection is ended, then or later, and the
  supervisor logs one warning saying so. That statement itself tells that
  the name changed, so no second statement can hold the warning back.
- MySQL and MariaDB: an id holds the connection id, the server's identity
  (`@@server_uuid`, MariaDB's `@@server_uid`), the connection's tag and
  the user as the process list shows it (a user named
  `service@tenant` is compared whole). Each connection sends its tag as the
  connection attribute `daravel_tag`. The checks and `KILL CONNECTION` run
  on one connection, held from the first check to the `KILL`, and the
  server's identity is read on it right before the `KILL`: a connection of
  that user holds the id, it carries the tag, and the server is the same.
  The tag can be checked only where the server shows connection attributes
  to the account (`performance_schema`, on by default in MySQL, off in
  MariaDB): elsewhere the id is `-` in place of the tag, and such a
  session is never killed, since after a restart the same id, user and
  server can name another client's connection; the driver warns that it
  left the session because its ownership could not be proven. On MariaDB,
  turn `performance_schema` on (and let the account read it) for killed
  workers' sessions to be ended. The `KILL` is sent as text, with no
  prepare, and `proceed` is asked once more as it is written; each check
  and the `KILL` waits at most the statement timeout (`DB_QUERY_TIMEOUT`)
  and 5 seconds more, after which the connection is closed rather than
  interrupted from another one.

So does the server's supervisor (`APP_ISOLATES` above 1). Each HTTP worker
reports its sessions about once a second. When the supervisor kills a
worker (it was not ready within the ready timeout, or its drain in a rolling
restart or at the stop ran past `SHUTDOWN_TIMEOUT`) or a worker crashes, the
main isolate asks the server to end those sessions from a connection of its
own, opened then from the application's configuration: one connection per
database, the sessions ended one after another, also across workers killed
at once, so plan one connection more than the workers use. A connection
that does not answer within 5 seconds leaves the other sessions of its
database, and the next ending of that connection waits up to 10 seconds
more for it: an answer then, a reassignment included, is still taken
into account; past that nothing more is ended on that connection, with a
warning. The supervisor's `done` (and its stop) completes once they are
over; an ending still running then is told to end nothing, and waited for
5 seconds more. A MySQL or MariaDB ending asks for that right as its
`KILL` is written; a PostgreSQL one is asked before its statement goes to
the client, which may send it a moment later, after `done`. That statement checks the
killed worker's own backend as it reads it (its pid, its start and its
tag must all match), so a backend started since is not ended; only a pid
reused in the instant between that read and the signal, a race
PostgreSQL itself leaves open, could be.
When serving ends, nothing more is ended, and the connections are
closed once the endings under way are done (10 seconds at most). A worker
reports once more when it stops, after its connections closed, so what
closed at its drain is not ended; a PostgreSQL `LISTEN` connection is
reported until its subscription is cancelled. A connection opened less than
a report before the kill is not known, and a SQLite file's lock is released
only by a restart of the process (the supervisor logs a warning naming the
connection), so `DB_IDLE_TRANSACTION_TIMEOUT` stays useful as a safety
net. A `Supervisor` you build yourself does this when
given `terminateSession`; pass its `proceed` on, so that an ending still
running when the supervisor stops ends nothing:

```dart
Supervisor(
  factory,
  options,
  terminateSession: (connection, id, proceed) =>
      db.terminateSession(connection, id, proceed: proceed),
);
```

Without it, it logs a warning.

The embedded workers (`SERVER_EMBED_QUEUE`, `SERVER_EMBED_SCHEDULER`,
`withEmbeddedWorker`) report their sessions too, since 1.37.0: the server ends
those of one that it kills at the stop, that crashes, or that ends without
having closed them, also with one HTTP isolate. An `EmbeddedWorkers` you build
yourself takes the same `terminateSession`; its `stop()` waits for the endings,
past its timeout for up to 20 seconds when the database does not answer. What
such a worker opens while its application is released at the end is known only
once that release is over.

All of this is about the connections of the application's own `DatabaseManager`,
the one behind `DB`. A worker that makes another one (`DatabaseManager(config)`,
`db.forConnection(...)`) reports nothing of it: its sessions stay until the
process exits.

`DB_TERMINATE_ORPHANED_SESSIONS=false` turns this off (`true` by default).
Set it when a pooler stands between the application and the database and
may hand a server session to another client between two statements:
ProxySQL, MaxScale, or PgBouncer in transaction or statement mode. A
session id names a server session, not the application's client, so behind
such a pooler a killed worker's id can name a session that serves another
client by then. PgBouncer in session mode keeps a server session for one
client and is safe.

A PostgreSQL server may refuse one of the two statements that identify a
session (`set_config('application_name', ...)` and a read of its own row in
`pg_stat_activity`), for example to a role that may not execute
`set_config`. The connection is used all the same, and a line on standard
error, once per SQLSTATE for a connection name in each isolate (five at
most), says that such a session is not known: nothing ends it after a crash or a kill, since nothing proves
which session it is. Give the role the privilege, or rely on
`DB_IDLE_TRANSACTION_TIMEOUT`.

## Listening to queries

`DB.listen((QueryExecuted query) { ... })` is called after every query of
the builder, the ORM, raw SQL and migrations, with its SQL, bindings,
duration and connection. `query.poolWait` is the time it waited for a
connection, apart from `query.time`: a high value means the pool is too small,
not that the database is slow. It is zero inside a transaction, which holds its
connection, and on SQLite; `query.poolWaitMeasured` is true only when a pooled
driver measured it. For example, to log slow queries:

```dart
DB.listen((query) {
  if (query.time > 100.milliseconds) {
    Log.warning('Slow query', {
      'sql': query.sql,
      'ms': query.time.inMilliseconds,
    });
  }
});
```

Without listeners, queries are neither timed nor reported. Register
listeners once, in a service provider's `boot`: each runs for every query of
the isolate. `DB.listen`, `DB.listenTransactions` and
`DB.whenQueryingForLongerThan` return a function that removes the listener.
What a `DB.listen` listener throws comes out of the query as it is, not as a
`QueryException`, as in Laravel, although the database has done its work by then:
catch inside the listener what must not fail an `INSERT` that is already written.

When every pooled connection stays busy for `DB_CONNECT_TIMEOUT`, a query or
transaction throws `PoolExhaustedException` (a `QueryException`) on
PostgreSQL, MySQL and MariaDB: the pool is too small for the load, or
transactions hold their connections too long, not a slow query. A request
that does not catch it is answered as [load
shedding](deployment.md#load-shedding) answers, `503` with `Retry-After` and
`{"message": "Service Unavailable"}` (with `APP_DEBUG=true`, the error page),
and the log gets one line a second at most, which counts the others
(`suppressed`). A client that retries a `503`
by itself may repeat what the request did before the query that found no
connection, as it may after any `5xx`: keep such writes in one transaction,
which gets its connection first. In a job or a command it is an error like
any other. Work that is cancelled while it waits (a request past its timeout
with `HTTP_CANCEL_ON_TIMEOUT=enforce`, a job past its own) leaves the queue at
once with an `OperationCancelledException`, and the next one moves up.

For a time budget rather than single slow queries, Laravel's
`whenQueryingForLongerThan` adds up the queries of each request, job or
command and calls the handler once when the total passes the threshold:

```dart
DB.whenQueryingForLongerThan(500.milliseconds, (query) {
  Log.warning('Request spent over 500 ms in queries', {
    'total_ms': DB.totalQueryDuration.inMilliseconds,
  });
});
```

`DB.withQueryCount` runs a callback and returns its result with the queries
it ran, which turns an N+1 into a failing test:

<!-- include: packages/daravel/test/docs/database_examples_test.dart#query-count -->
```dart
final (users, count, queries) = await DB.withQueryCount(
  () => User.query().with_([User.rels.posts]).get(),
);
expect(count, 2); // users, then every post in one query
```
<!-- /include -->

`DB.listenTransactions` sees transactions begin and end. `poolWait` is how long
one waited for a connection, which tells a small pool from a slow database, and
`depth` is above 1 for savepoints.

```dart
DB.listenTransactions((event) {
  if (event is DbTransactionBeginning && event.depth == 1) {
    metrics.record(event.poolWait);
  }
});
```

The application also sends them as the events `TransactionBeginning`,
`TransactionCommitted` and `TransactionRolledBack`, for `Event.listen`. A failing
listener does not touch the transaction; its error is logged as a warning. The
callback of `DB.listenTransactions` runs in line: one that throws at the
beginning rolls that transaction or savepoint back, and one that throws after
the commit lets `DB.transaction` throw, with the rows committed.

A listener that writes does so after the end of the outermost transaction
(`depth` 1). An event with a higher `depth` comes while the transaction around
it is still open and does not wait for an async listener: if the listener has a
`DB.transaction` open when the body returns, that body rolls back, as for any
[nested transaction left open](#querying).

## Dates in queries

`whereDate`, `whereYear`, `whereMonth` and `whereDay` compare a part of a
date column. Laravel 11's shortcuts compare with the current time, read from
`Clock` (so `freezeTime()` applies), and take a column or a list:

| Method | Condition |
| :-- | :-- |
| `wherePast` / `whereNowOrPast` | before / at or before now |
| `whereFuture` / `whereNowOrFuture` | after / at or after now |
| `whereToday` | the date is today |
| `whereBeforeToday` / `whereTodayOrBefore` | the date is before / at most today |
| `whereAfterToday` / `whereTodayOrAfter` | the date is after / at least today |

Each has an `orWhere…` form, on `DB.table(...)` and on model queries.

A `DateTime` bound to a query (in `where`, `insert`, `update` or raw SQL) is
sent in UTC, and so is each one in a list for a PostgreSQL array. In a `date`
column that is the day in UTC: on a machine east of UTC,
`DateTime(2024, 1, 2)` is January 1st, so write a day as
`DateTime.utc(2024, 1, 2)`. A PostgreSQL text column stores ISO 8601,
`2024-07-01T17:30:00.000Z`.

On SQLite and MySQL a `DateTime` is written as Laravel's
`Grammar::getDateFormat()` writes it, `Y-m-d H:i:s` without fractions of a
second, which is also what model casts and timestamps store: SQLite compares
dates as text, so one format keeps `where('ends_at', '>=', now)` right.
Daravel 1.26 and earlier bound ISO 8601 on SQLite
(`2026-11-05T17:40:36.052371Z`), which sorts after any value of the same day.
Such values still read back as dates; to make them compare correctly, rewrite
them once per column:

```sql
UPDATE attempts SET submitted_at = strftime('%Y-%m-%d %H:%M:%S', submitted_at)
WHERE submitted_at LIKE '____-__-__T%';
```

### Fractions of a second

Date columns keep whole seconds unless asked, as in Laravel. `precision:`
on `dateTime`, `timestamp` and `time`, and on `timestamps`, keeps up to six
digits of a second. `softDeletes` takes it after the column name,
`softDeletes('deleted_at', 3)`, since Dart has no named parameter after an
optional positional one.

```dart
await schema.create('jobs', (table) {
  table.id();
  table.timestamp('next_run_at', precision: 3).nullable();
  table.timestamps(precision: 3);
});
```

| Database | `precision: 3` | With `useCurrent()` |
| --- | --- | --- |
| PostgreSQL | `TIMESTAMP(3) WITHOUT TIME ZONE`, `TIME(3) WITHOUT TIME ZONE` | `DEFAULT CURRENT_TIMESTAMP` |
| MySQL, MariaDB | `DATETIME(3)`, `TIMESTAMP(3)`, `TIME(3)` | `DEFAULT CURRENT_TIMESTAMP(3)`: the default must have the column's precision |
| SQLite | Ignored: `DATETIME` and `TIME` hold the text written | `DEFAULT CURRENT_TIMESTAMP` |

The default stays `precision: 0`: `TIMESTAMP(0) WITHOUT TIME ZONE` on
PostgreSQL, `TIMESTAMP` on MySQL. `precision: null` leaves the database's
own default, 6 digits on PostgreSQL and 0 on MySQL. A precision outside 0
to 6 is an `ArgumentError`.

A model writes its dates in whole seconds. `dateFormat` (Laravel's
`$dateFormat`), a PHP `date()` format, changes that:

```dart
static final ModelDefinition<Job> definition = ModelDefinition<Job>(
  table: 'jobs',
  factory: Job.new,
  dateFormat: 'Y-m-d H:i:s.v', // .u for microseconds
  casts: {'next_run_at': Cast.dateTime},
);
```

- It applies to the attributes cast with `Cast.dateTime`,
  `Cast.dateTimeFormat` and `Cast.dateTimeIn` (on the wall clock of the
  zone), and to the timestamps the model and its queries write: saving,
  `touch`, `increment`, a query's `update` and soft deletes. The pivot
  timestamps of `belongsToMany` stay in whole seconds.
- A timestamp the model does not cast is written in the format and stays
  a `DateTime` on the model, as without `dateFormat`.
- Reads take any fraction already.
- Without `dateFormat` nothing changes, so a Laravel app that shares the
  database keeps reading the format it writes.
- The drivers bind a `DateTime` in whole seconds on MySQL, MariaDB and
  SQLite, as above, and whole on PostgreSQL. To write a fraction through
  the query builder on the first three, bind the text:
  `formatPhpDate(value, 'Y-m-d H:i:s.v')`.

`Schema.getColumns` reports the precision in `type`: `datetime(3)` on
MySQL and MariaDB. On PostgreSQL, a time or timestamp column's `type` is
`format_type` as Laravel reads it, `timestamp(3) without time zone`, where
it was `timestamp without time zone` before 1.30.0; other types keep
`data_type`. `dartisan db:table` shows it, and `dartisan model:sync` warns
about a column that keeps a fraction while the model's `dateFormat` writes
none (on PostgreSQL a time or timestamp without a precision keeps 6
digits), and about a `time(p)` column, which no date cast writes.

## Pagination

`paginate()`, `simplePaginate()` and `cursorPaginate()` read the page (or
cursor) and the absolute path from the current request, like Laravel, and
serialize to Laravel's exact JSON: the same keys in the same order, `links`
with Laravel's sliding window and `page` numbers, `current_page_url` for
simple pagination, and cursors encoded like Laravel's `Cursor::encode()` so
a cursor issued by either framework works in the other. Use
`withQueryString()` or `appends({...})` to keep extra query parameters.

`paginate()` runs `COUNT(*)` for the total only when it has to. It reads
the first page before it counts, and a first page that is not full (an
empty one too) is every row there is, so its count is left out. Later pages
are counted first, and so is a query with `groupBy`, `having`, `distinct`,
a union, raw SQL in the selection or the order, or a row lock. Laravel
always counts first; the JSON is the same. A test that expects an exact
number of queries (`DB.withQueryCount`) sees one less for such a first page.

The total is the number of rows the query returns over all pages. For
`groupBy` it is the number of groups, for `having` what it keeps, and for
`distinct` or a union the rows that are left: these are counted as
`SELECT COUNT(*) FROM (<the query>)`. MySQL and MariaDB refuse such a
subquery when it selects two columns of one name (`posts.id` and
`users.id`, or, with `distinct()` or a union, `*` over a join): select the columns, with an alias for one
of the two. Raw SQL that changes the number of rows is
not seen, so write `distinct()`, not `selectRaw('DISTINCT kind')`. With
`lockForUpdate()` or `sharedLock()` PostgreSQL locks the rows of the page
only; MySQL and MariaDB lock every row they count, as in Laravel.

`count()` and the other aggregates read a union, or a query with `having`,
the same way: `sum('total')` adds up the `total` column of its rows, and
its `limit` holds. Raw SQL (`sum(DB.raw('n * 2'))`) reads those rows too.
Over a join without a `select()` a column name, `sum('item_id')` or
`sum(DB.raw('item_id'))`, may be one of any table, and must be in only one of
them; other raw SQL finds the columns of the query's own table alone, so select
what is summed. `distinct().count()` is the number of distinct rows.
Laravel ignores the `distinct()` there and in the total of `paginate()`.
A `limit()` or `offset()` of any other query is left out of an aggregate;
Laravel sends it along, so `offset(5).count()` is `0` there.
After `groupBy()` alone, `count()` is the count of the first group, as in
Laravel, but without the `orderBy()` that Laravel keeps in it; the number of
groups is `(await query.get()).length`, or the total of a page.

For a read endpoint that serves raw columns, return
`DB.table('users').orderBy('id').paginateJson(columns: ['id', 'name'])`.
This returns a JSON response with the same data and links as a matching
`select(...).paginate()`. It replaces the selection on a copy of the query
and keeps the filters. Choose the allowed columns in application code.
Never pass the request's field list through directly. Use model pagination
when the response depends on hidden attributes, casts or a custom `toJson()`.

Supply at least one plain column name. Table qualifiers are allowed.
Wildcards, aliases, expressions and unions are rejected. SQLite can encode
the selected values without building a map for each row. Transactions,
duplicate result labels and other drivers use the usual row maps, with the
same bytes: a test under `refreshDatabase` runs inside a transaction, so it
reads through the maps.

The keys follow `COMPAT_LARAVEL_VERSION`
([Laravel coexistence](laravel-coexistence.md#older-laravel-versions)), as
each Laravel major writes them; a resource's `meta` follows with them:

| Key | Paginator | Written from |
| :-- | :-- | :-- |
| `page` in each of `links` | `paginate()` | Laravel 12 (12.23.0) |
| `current_page_url` | `simplePaginate()` | Laravel 12 (12.15.0) |
| `next_cursor`, `prev_cursor` | `cursorPaginate()` | Laravel 9 (9.1.0) |

A `?page=` is read from the query string by the rule Laravel's paginator
applies to its input: a whole number written in digits, without a leading
zero, with an optional sign and spaces around it. Anything else (`010`,
`0x10`, `1e2`), a missing value and a number below 1 read as page 1, and a
page beyond the last one is an empty page with the metadata of the request.
A `page:` of 0 passed in code reads the request's, and `perPage:` is read
as at least 1 and at most `Pagination.maxPerPage`; the paginator's
`per_page` is the size used. In a Laravel application the middleware may
change the value before the paginator reads it (the default one trims it),
and the page may come from the body; Daravel reads the query string only.

`cursorPaginate()` needs each ordered column in the rows under its own
name, or a page that holds rows is a `StateError`. A walk by
`next_cursor` visits every row only when the ordered columns together are
unique and hold no `NULL` (`orderBy('id')`): rows that hold `NULL` in an
ordered column are left out where the database sorts `NULL` after the
values (descending on SQLite, MySQL and MariaDB, ascending on PostgreSQL),
and the walk ends.

`cursorPaginate()` and `chunkById()` add their bound (`id > ?`, the cursor
conditions) after the query's conditions, and put those in parentheses
first when they are joined by `orWhere` (or another `or*` method):
`(a OR b) AND id > ?`, so every page continues after the previous one.
Laravel 12 adds the bound after them as they are, and a walk by cursor can
then get the same page again and again; Laravel 13.50 puts them in
parentheses for `cursorPaginate()` too. An `OR` written inside raw SQL
(`whereRaw`) cannot be seen: write it in parentheses, or the walk can repeat
pages.

`chunkById()` reads the value to go on from in the last row of each page. A
query that does not select the column, or a last row with `NULL` in it, is a
`StateError` once the callback has had that page, also when it was the only
one, as in Laravel: `The chunkById operation was aborted because the [id]
column is not present in the query result.` When the column has another name in
the rows, say which: `select(['posts.id as post_id'])` with
`chunkById(100, fn, column: 'posts.id', alias: 'post_id')`.

`chunk()`, `chunkById()` and `lazy()` keep to the `limit()` and `offset()` of
their query, over all pages together, and refuse a size below 1. An `offset()`
with `cursorPaginate()` counts for the first page only. Over a join, select the
column that `cursorPaginate()` orders by, and a column of the same name in
another table under an alias (`authors.id as author_id`). Where the selection
names the other one, it is a `CursorOrderError`. With `*` only the database
knows whose column it is: pages whose numbers do not go on are refused, but
where the first ordered value that differs is a text or a date, a client can
be led in a circle.

A `?cursor=` that is not one of the query is read as no cursor, so the
first page: one that is not base64 of a JSON object with
`_pointsToNextItems`, one without a value for a column the query orders by,
and one with a list or a map as such a value. A cursor whose value is of
another type than its column gives the first page where the database
refuses the value (PostgreSQL; this costs a second statement and is logged
as a warning), and the page of the database's own comparison where it
compares across types (SQLite, and MySQL for most types).

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `DB::statement($sql)` | `await DB.statement(sql)` | `DB.statement` |  |
| `DB_URL=postgres://user:pass@host/db (ConfigurationUrlParser)` | `DB_URL, ConnectionConfig.withUrl(url)` | `ConnectionConfig.withUrl` | Merged like Laravel 12: URL parts replace DB_* values, the rest stay. |
| `DB::transaction($fn, attempts: 5)` | `DB.transaction(fn, attempts: 5), with jitter between retries` | `DatabaseManager.retryDelay` |  |
| `->whereToday('starts_at') / wherePast / whereFuture / whereBeforeToday` | `.whereToday('starts_at') / wherePast / whereFuture / whereBeforeToday` | `QueryBuilder.whereToday` | Against Clock.now(). |
| `whereNone(['a', 'b'], 'like', '%x%')` | `whereNone(['a', 'b'], 'like', '%x%')` | `QueryBuilder.whereNone` |  |
| `where('meta->lang', 'id') / update(['meta->lang' => 'en'])` | `where('meta->lang', 'id') / update({'meta->lang': 'en'})` | `QueryGrammar.jsonSelector` |  |
| `->insertGetId($values)` | `await DB.table(t).insertGetId(values)` | `QueryBuilder.insertGetId` |  |
| `->upsert($values, $uniqueBy)` | `.upsert(values, uniqueBy)` | `QueryBuilder.upsert` |  |
| `->chunkById(100, fn)` | `.chunkById(100, (rows) async {...})` | `QueryBuilder.chunkById` |  |
| `->selectSub($query, 'alias')` | `.selectSub(query, 'alias')` | `QueryBuilder.selectSub` |  |
| `->toSql() / toRawSql()` | `.toSql() / .toRawSql()` | `QueryBuilder.toRawSql` |  |
| `Schema::table / dropIfExists / hasTable / hasColumn` | `schema.table / dropIfExists / hasTable / hasColumn` | `SchemaBuilder.hasColumn` |  |
| `$table->id() / string() / foreignId()->constrained()` | `table.id() / string() / foreignId().constrained()` | `Blueprint.foreignId` |  |
| `$table->morphs('taggable') / nullableMorphs / uuidMorphs / ulidMorphs` | `table.morphs('taggable') / nullableMorphs / uuidMorphs / ulidMorphs` | `Blueprint.nullableMorphs` |  |
| `$table->timestamps() / softDeletes() / rememberToken()` | `table.timestamps() / softDeletes() / rememberToken()` | `Blueprint.softDeletes` |  |
