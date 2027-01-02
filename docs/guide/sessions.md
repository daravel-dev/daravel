# Sessions, cookies and CSRF

`daravel_session` gives web routes a session the way Laravel does: the
session id travels in an encrypted cookie, the attributes live in a file or
in Laravel's `sessions` table as PHP `serialize()` text or JSON, and
state-changing requests must carry the CSRF token. A Laravel application and a Daravel
application with the same `APP_KEY` and the same store share a visitor's
session, cookies and token.

```bash
dart pub add daravel_session
```

```dart
// bootstrap/app.dart
import 'package:daravel_session/daravel_session.dart';

Application createApp() =>
    Application.configure(basePath: basePath)
        .withSession()
        .withMigrations([...migrations, const CreateSessionsTable()])
        .withRouting(
          web: (router) {
            router.get('/cart', (request) => request.session.get('cart'));
          },
        )
        .create();
```

`withSession()` registers three middleware aliases and the `web` group that
runs them in Laravel's order:

| Alias | Middleware | Laravel |
| :-- | :-- | :-- |
| `encrypt_cookies` | `EncryptCookiesMiddleware` | `EncryptCookies` |
| `session` | `StartSessionMiddleware` | `StartSession` |
| `csrf` | `VerifyCsrfTokenMiddleware` | `VerifyCsrfToken` |

`withRouting(web:)` routes run the group, as Laravel's `routes/web.php`
runs its `web` group, unless they name it or its middleware themselves
(below): a session, the CSRF check on every method but `GET`,
`HEAD` and `OPTIONS`, and encrypted cookies. Other routes (`api:`, `then:`) name
it where they need a session: `router.group(routes, middleware: ['web'])`.
API routes with bearer tokens or JWTs do not need it, and do not pay for
it. `withRouting(web: ..., webMiddleware: const [])` keeps the web routes
out of it, and `webMiddleware: ['web', 'auth']` runs a list of your own
there instead.

Web routes that name the group or one of its entries themselves
(`middleware: ['web']`, or `['encrypt_cookies', 'session', 'csrf']`) are
not mounted in it: as before 1.29, each runs what it names, and boot logs a
notice ([Upgrading to 1.29](upgrading.md#upgrading-to-129) says what counts
as naming it). `csrf` needs a session: named without `session` before it, the route answers
`500`. With `webMiddleware: ['web']` they are,
and since 1.29 a route runs each middleware once, where it first comes: the
group comes first, so a middleware written before `'web'` in a group of
web routes runs after the session and the CSRF check (unless a middleware
priority orders them otherwise).

WebSocket routes (`router.ws`) under `web:` run the group too when the web
routes are mounted in it: the session
is read and saved before the upgrade, the `101` sets no cookie, and what
the socket handler puts in the session is not saved. A WebSocket route for
clients without a session belongs in `then:`, or leaves the group out with
`.withoutMiddleware(['web'])`.

With `webMiddleware: ['web']`, a request has one session, as in Laravel
(left to decide, a web route that names `session` keeps the web routes out
of the group, as does one that lists the `const StartSessionMiddleware()`
it registers; one with a distinct `StartSessionMiddleware(...)` of its own
does not): a `StartSessionMiddleware` of a web route's own (listed directly or under another alias) inside the
group's uses the session the group started and only calls the next layer,
so its own options, such as its GC `lottery`, do not apply. An
`EncryptCookiesMiddleware` of its own likewise leaves the cookies to the
group's, whose `except` counts. A `VerifyCsrfTokenMiddleware` of its own
runs after the group's, which checks first: its `except` no longer exempts
the route, which answers `419`. Exempt it with `withSession(csrfExcept:
[...])`, `.withoutMiddleware(['csrf'])` on the route, or `webMiddleware:`.

## Settings

| Variable | Default | Purpose |
| :-- | :-- | :-- |
| `SESSION_DRIVER` | `database` | `database` (the `sessions` table, as laravel/laravel 11 to 13), `file` (`storage/framework/sessions`), `redis` (with `withRedis()`, see [below](#redis-and-cache-drivers)), `cache` (any cache store) or `array` (tests). 1.18 defaulted to `file`: set `SESSION_DRIVER=file` to keep it |
| `SESSION_LIFETIME` | `120` | Minutes a session may stay idle |
| `SESSION_EXPIRE_ON_CLOSE` | `false` | Session cookie without an expiry |
| `SESSION_COOKIE` | `<app name>_session` | Cookie name, `Str::slug(APP_NAME, '_')` as Laravel derives it (`my_app_session`) |
| `SESSION_TABLE`, `SESSION_CONNECTION` | `sessions`, default | The `database` driver's table and connection; `SESSION_CONNECTION` is the Redis connection of the `redis` driver |
| `SESSION_STORE` | `CACHE_STORE` | The cache store of the `cache` driver, Laravel's `session.store` |
| `SESSION_PATH`, `SESSION_DOMAIN` | `/`, none | Cookie scope |
| `SESSION_SECURE_COOKIE`, `SESSION_HTTP_ONLY`, `SESSION_SAME_SITE` | `true` with an `https` `APP_URL`, else `false`; `true`; `lax` | Cookie flags; `SESSION_SAME_SITE=none` needs the secure flag, and under `APP_ENV=production` an `https` `APP_URL` with `SESSION_SECURE_COOKIE=false` logs a warning at boot (a failure of `doctor --production`) |
| `SESSION_ENCRYPT` | `false` | Store the payload encrypted with `Crypt`, as Laravel's `EncryptedStore` (`Crypt::encrypt(serialize($attributes))`) |
| `SESSION_PARTITIONED_COOKIE` | `false` | `Partitioned` (CHIPS) on the session and `XSRF-TOKEN` cookies, for an application embedded in another site |
| `SESSION_SERIALIZATION` | `php`, `json` with `COMPAT_LARAVEL_VERSION=13` | Format of new sessions, Laravel's `session.serialization` |

`null` in `SESSION_SECURE_COOKIE`, `SESSION_HTTP_ONLY` or `SESSION_DOMAIN`
means that it is not set, as in Laravel.

Without `SESSION_SECURE_COOKIE`, the session, `XSRF-TOKEN` and remember-me
cookies are Secure when `APP_URL` starts with `https://` (before 1.31 they were not). A
browser drops a Secure cookie that arrives over plain `http`, so a site that
is reached that way while `APP_URL` says `https` starts a new session on
every request, and its forms answer `419`: serve it over `https` only, or
set `SESSION_SECURE_COOKIE=false`. What counts is the scheme the browser
uses: behind a proxy that terminates TLS the browser is on `https`, and the
cookie works. Before 1.31 `dartisan install session` wrote
`SESSION_SECURE_COOKIE=false` to `.env`: remove that line where the site
runs on `https`.

Both formats are always read, and a stored session is written back in the
format it has, so Daravel never logs anyone out of a Laravel application
that shares the store. `SESSION_SERIALIZATION` decides for sessions Daravel
creates, and Laravel must be able to read those: only the laravel/laravel 13
skeleton sets `'serialization' => 'json'`, so an application upgraded to 13
may still be on `php`. `dartisan adopt` reads the value from the Laravel
project's `config/session.php`.

With several isolates or servers use `database` or `redis` (or the `file`
driver on one machine): the `array` driver is one isolate's memory.
`CreateSessionsTable` creates Laravel's table and does nothing when it exists
already. With the `database` driver it does so on `SESSION_CONNECTION`; the
`migrations` table stays on the default connection. A rollback drops the table
only when it is empty, on either connection. With rows it stays, since they may
be Laravel's, and the output, or the log for a connection of its own, has the
statement that drops it. An empty one stays as well while `migrations` holds a
`..._create_users_table`, as in a project of `dartisan new`
([what a rollback leaves](database.md#migrations)).
An application that ran the migration before it chose the connection has the
table on the default one and the migration recorded as run, so `migrate` has
nothing to do: a request then fails, and the log says that the table is
missing. Run `delete from migrations where migration =
'2026_10_29_000000_create_sessions_table'` on the default connection, then
`dartisan migrate`. The old table stays until you drop it.

As in Laravel, 2 requests in 100 sweep expired sessions. The `database`
driver's sweep is one `DELETE` in that request (so `refreshDatabase` rolls it
back with the test). A request whose session is inside a `DB.transaction`,
such as one that a middleware opens around every route, does not sweep and
leaves it to another: a sweep that failed would take the transaction with
it. Where all of them are, delete the rows with a `last_activity` older than
the lifetime in a scheduled task. The `file` driver's sweep
runs in the background instead, one at a time per isolate, in rounds of at
most 2,000 files or 250 ms, each resuming where the last one stopped, so a
directory of many sessions never holds the requests of the isolate; the
shutdown waits for the round in progress. Expiry compares a file's
modification time with `Clock.now()`, so `travel()` in tests ages the
files.

### Redis and cache drivers

`SESSION_DRIVER=redis` needs `daravel_redis` and `withRedis()` next to
`withSession()`, in either order. It is Laravel's `redis` driver: a session is
the key `REDIS_PREFIX` + `CACHE_PREFIX` + session id, holding the payload as
PHP's `serialize()` writes a string, and it expires `SESSION_LIFETIME` minutes
after the last request that saved it. A request that leaves the session as it
found it renews it with `PEXPIRE` and does not write it again; a Redis user
without that command gets it written. Redis expires sessions, so no garbage
collection runs. It uses the `default` Redis connection, as Laravel does when
`SESSION_CONNECTION` is unset; `SESSION_CONNECTION=cache` picks the cache's
(`REDIS_CACHE_DB`), and a name that is not a Redis connection stops the boot.

```dotenv
SESSION_DRIVER=redis
REDIS_PREFIX=my-app-database-   # the Laravel application's prefixes,
CACHE_PREFIX=my-app-cache-      # to share its sessions
```

The value is written with `serialize()` even when `REDIS_SERIALIZER=json`,
so Laravel can read it. To share sessions, give both applications the same
`APP_KEY`, `SESSION_COOKIE`, `REDIS_PREFIX`, `CACHE_PREFIX` and Redis
database. Set the prefixes explicitly: the defaults derived from `APP_NAME`
differ between laravel/laravel versions (`<app>_cache_` or `<app>-cache-`),
so copy them from the Laravel application's `config/cache.php` and
`config/database.php`.

`SESSION_DRIVER=cache` keeps sessions in any cache store: `SESSION_STORE`
names it, and the default store (`CACHE_STORE`) is used without it. Its key is
the store's prefix and the session id, and the entry expires with the
session. On the `process` store it reads past the near copy of
`CACHE_PROCESS_L1_TTL`: a logout in one isolate is seen at once in the
others. Sessions kept in each isolate (`SESSION_DRIVER=array`, or the
`cache` driver on the `memory` store) hold an unset `APP_ISOLATES` to one
isolate, and a server of several warns of them; with `APP_PROCESSES` above
1 the server also warns of the `cache` driver on the `process` store, which
each process keeps ([Operations](operations.md#app_isolatesauto)). Laravel offers the same handler (`CacheBasedSessionHandler`) through
its `apc`, `memcached`, `dynamodb` and `redis` drivers.

#### When the store is gone

While the store of the `redis` or `cache` driver cannot be read, what a
session holds is not known, and it is not taken for an empty one. A request
that reads or changes its session (`Auth.check()`, the `auth` middleware, a
CSRF token in a form, every `POST` behind `csrf`) gets
`503 Service Unavailable`. A page of the `web` group that never touches it
is served, and a warning is logged. The middleware of the route count too:
`throttle` without a key of its own asks who the user is, to count for the
user and not the address,
so with `AUTH_GUARD=web` a page behind it is a `503`, for a
guest as well. Neither writes to the store or sets a
cookie, so everyone is still logged in once the store is back.
`request.session.isUnavailable` lets a page do without:

```dart
router.get('/', (request) async => {
  'name': request.session.isUnavailable
      ? null
      : request.session.get<String>('name'),
});
```

Two things work all the same:

- A visitor with a valid remember cookie is known by it, until the session can
  be read again. Nothing is written, and the cookies stay as they are.
- A login makes a new session with a new id, once the store takes it (else it
  is an error, for a `POST` a `500`). The old one is not touched and stays valid until its lifetime
  is over; what it held, a cart or the user of another guard, is not in the
  new one. A login form behind `csrf` still gets the `503`.

A logout gets the `503`, since the session cannot be ended.

When the store is lost between the read and the save at the end of the
request, the route has run. A request that changed its session (a login, a
cart, a flashed message) then gets an error without a cookie, since the
change is lost and the route's answer says otherwise; what the route did
elsewhere, in the database, stays done. So does a new visitor, whose session
was never stored. The error is a `503` for a `GET`, `HEAD` or `OPTIONS`, and a
`500` without `Retry-After` for any other method: a client that sent the
order again would have it saved twice. That holds for a cache store of your
own too, and the `database` driver gives the same statuses. A request that
left its session as it was gets its answer, and a warning is logged. Behind a
store that takes no writes (a Redis replica), this is what every request sees.

Behind a load balancer, none of this is reached while `/up/ready` fails:
with sessions in Redis, a server leaves the rotation when Redis is down
([Redis](redis.md)). Set `REDIS_HEALTH_CRITICAL=false` to go on serving the
pages that do without a session.

## The session

```dart
final session = request.session;      // or Session.current

session.put('cart.items', ['a']);     // dot keys nest, as in Laravel
session.push('cart.items', 'b');
session.put('cart.items.0', 'c');    // a number is a place in the list
session.get<String>('name', 'guest');
session.pull<int>('hits');
session.increment('views');
session.forget('name');
session.flush();

session.flash('status', 'Saved.');    // next request only
session.now('status', 'Saving...');   // this request only
session.reflash();
session.keep(['status']);

session.token;                        // the CSRF token
await session.regenerate();           // new id, new token, same data
await session.invalidate();           // flush + new id (logout)
session.previousUrl;                  // the last GET page
```

The attributes are written back after the response as `serialize()` text,
with Laravel's keys for the framework's own entries (`_token`, `_flash.old`,
`_flash.new`, `_previous.url`), so a Laravel application reading the same
file or row sees what it would have written. A PHP object Laravel stored
(a `ViewErrorBag`, for example) arrives as a `PhpObject`, a case of an enum as
a `PhpEnum`, and both are written back. A case that is in the session more
than once is written out each time, where PHP refers to the first one:
Laravel reads the same from it, but the payload is longer.

`forget('cart.0')` leaves the other items of a list their numbers, as PHP's
`unset` does. One thing is not as in PHP: after `forget` of the last item, a
`push` in the same request gives its number again, where PHP takes the next
one.

Attributes whose arrays and objects nest deeper than `phpSerializeMaxDepth`
(1024) levels are neither read nor written. A stored session that deep
starts empty, as one does whose `serialize()` text is not a value
`phpUnserialize` reads, and is saved as a new one. Attributes that deep are
not saved: the save throws `ArgumentError`
(a 500), and the stored session keeps what it held. The attributes are one
level themselves, so request input (511 levels of JSON by default) can sit
inside 512 levels of your own. PHP itself reads 4096 levels by default
(`unserialize_max_depth`): a session a Laravel application wrote with 1025
to 4096 levels is not read here.

### A session that ends while a request runs

A logout (`guard.logout()`, `session.invalidate()`) and a login end the
session under its old id. A slower request that loaded it before does not
bring it back: its changes are not saved, its response sets no session or
`XSRF-TOKEN` cookie, and `request.session.isGone` is true after the save. The
same holds for a session deleted from the store, or one whose lifetime ran out
in Redis while the request ran. A `regenerate()` in that request does not keep
the user either; a login in it does. A new id is checked for the users of the
session guards only, not for a login of your own kept in the session.

Of two requests at once that both give the session a new id (a form sent
twice), both keep the user as a rule. For that, a session
that changes its id while somebody is logged in leaves an entry at the place of
the old one that points to the new one; a logout that finds its session gone
leaves one too. No visitor can use it as a session, and in the `sessions` table
it is a row without a `user_id`.

The id in the cookie counts only while the store knows it. For any other the
visitor gets a session with a new id.

Every driver of the framework does this in one step: `SET ... XX` in Redis, an
`UPDATE` in the database, and turns in the `file` driver and the `file` cache
store, where saving a session and ending it come one after the other in all
isolates and processes of the machine. All sessions share one lock file for
that (`.daravel-remove.lock` in the directory of the `file` driver), so run the
processes as the same user; one that dies leaves no lock behind. Where a
process cannot use that file, it logs a warning once and takes turns only
within each isolate. A
`SessionHandler` of your own must do it in one step too, by implementing
`ReplacingSessionHandler`: for one that does not, the session is only read
again before it is written. One that can extend the
life of a session without its payload implements `RenewingSessionHandler`, and
is asked for that when nothing in the session has changed.

Log in, log out and call `regenerate(destroy: true)` outside `DB.transaction`.
With the `database` driver, or the `cache` driver on a `database` store, a
transaction that rolls back brings the session back under its old id, and a
copy of the old cookie works again. After a `regenerate(destroy: true)` the
visitor stays on that old id too: what the request puts in the session after
the rollback, such as a flash message, is not saved, and the response sets no
session cookie.

### Read-only sessions for polling routes

Every request writes its session back after the response, the last one to
end winning (in Redis, every request that changed something in it; the
previous URL and the ageing of flash data are changes). A route that polls (htmx, an SSE fallback, a countdown) can
undo what a form did meanwhile: a poll that loaded the session before an
item went into the cart saves the cart without it, and one that comes
before the next page uses up the flash message. Give such a route a
read-only session with `session.read`:

```dart
router.get('/status', (request) => {
  'seen': request.session.get<int>('seen'),
}).middleware(['session.read']);
```

It loads the session and the guard as `session` does, and writes nothing: no
save, no flash ageing, no session, `XSRF-TOKEN` or queued cookie, no
previous URL and no garbage collection. A route inside the `web` group names
`session.read` only (the group's session middleware sees it and reads only);
one outside it names `session.read` in place of `session`. A route under a
session middleware that runs before routing (a global one) names
`session.read` too. The alias stands for `ReadOnlySessionMiddleware`, so
`.withoutMiddleware(['session.read'])` takes it out of a group of polling
routes and leaves the `web` group's session; the other way round,
`.withoutMiddleware(['web'])` or `.withoutMiddleware(['session'])` leaves
`session.read` in place, and the route keeps a read-only session (name
`encrypt_cookies` with it, as a route outside the group does). A remember
cookie identifies the user for the request without logging them in to the
session. A change to a read-only session stays in the request: in debug mode
(`APP_DEBUG=true`) it throws a `StateError`, so a route is not marked
read-only by mistake, and otherwise the first one is logged as a warning.
`request.session.isReadOnly` tells which session a request has.

A poll does not keep the session alive: it refreshes neither the session's
last activity nor the cookie's lifetime, so a user who only polls is signed
out `SESSION_LIFETIME` minutes after their last ordinary request. A logout
does not work on a read-only route: there `guard.logout()` does not log the
user out, so a logout route must not name `session.read`.
`guard.login(user)` and `guard.logout()` are changes there like any other:
refused in debug mode, and otherwise they hold for the request only, leaving
the session, the remember cookie and the user's remember token in the
database as they are. A failed validation answers `422` there instead of
going back with the errors flashed, since nothing is flashed.

## Cookies

`EncryptCookiesMiddleware` encrypts every cookie the response sets and
decrypts the ones the request carries, with `Crypt` and Laravel's value
prefix (`hmac_sha1(name . 'v2', key) . '|'`), so a cookie cannot be moved
to another name and a Laravel application reads the same cookies. A cookie
that fails to decrypt is dropped from the request. Cookies that must stay
readable by scripts or other systems go in `withSession(cookiesExcept:
['theme'])`.

## CSRF

`VerifyCsrfTokenMiddleware` lets `GET`, `HEAD` and `OPTIONS` through and
requires the session's token on anything else, from the `_token` input, the
`X-CSRF-TOKEN` header or the `X-XSRF-TOKEN` header. Every response sets the
`XSRF-TOKEN` cookie (encrypted, readable by scripts), which Axios and
Angular send back as `X-XSRF-TOKEN`. A missing or wrong token answers `419`
with `{"message": "CSRF token mismatch."}`, as Laravel does. Webhooks and
other endpoints called without a session skip the check with
`withSession(csrfExcept: ['webhooks/*'])`, or on the route itself with
`.withoutMiddleware(['csrf'])`; a whole set of them can live under `api:`
or `then:`, outside the web routes. A `*` in a pattern stands for
any text (`'shops/*/webhook'`), and a pattern that begins with a scheme
(`https://`, also `http*://` and `*://`) is one of the whole URL
(`'https://shop.test/webhooks/*'`).

A whole URL has its query in it, as in Laravel, and anybody can write that:
`'https://shop.test/*/webhook'` also lets a `POST` to
`/account?next=/webhook` through without a token. Let the `*` of such a
pattern stand at its end, behind the path. Any other pattern is matched
with the path only; Laravel looks for it in the whole URL too, so there
`'*webhook'` has the same effect.

```html
<form method="post" action="/profile">
  <input type="hidden" name="_token" value="{{ request.session.token }}">
</form>
```

## Logging in

`SessionGuard` is Laravel's session guard. It keeps the user id under the
same `login_web_<sha1>` key, so a user logged in on either application is
logged in on both. The name of a session guard cannot hold a dot, which the
session takes for a path: the boot stops with a `ConfigException`.

```dart
.withAuth(
  (auth) => auth.session<User>('web', ModelUserProvider(User.definition)),
)
```

<!-- include: packages/daravel_session/test/guide_examples_test.dart#session-login -->
```dart
// lib/app/http/controllers/login_controller.dart
final class LoginController {
  SessionGuard<User> get guard => Auth.guard('web') as SessionGuard<User>;

  Future<Object?> store(Request request) async {
    final data = await request.validate({
      'email': Rules.required().email(),
      'password': Rules.required().string(),
    });
    // A login gives the session a new id and CSRF token (Laravel's
    // regenerate()), so an id fixed before it is worthless after it.
    final loggedIn = await guard.attempt({
      'email': data.string('email'),
      'password': data.string('password'),
    });
    if (!loggedIn) {
      throw ValidationException.withMessages({
        'email': ['These credentials do not match our records.'],
      });
    }
    return Response.redirect('/dashboard');
  }

  Future<Object?> destroy(Request request) async {
    await guard.logout();
    await request.session.invalidate();
    request.session.regenerateToken();
    return Response.redirect('/');
  }
}
```
<!-- /include -->

Log out before any slow work in that route. When the request runs into its
timeout before `logout()` is called, the client gets a `503` and is still
logged in: it has to try again.

`guard.login(user)` logs in a user you already hold (after a registration,
say), with the same new session id and token.

`attempt(..., remember: true)` also writes Laravel's `remember_web_<sha1>`
cookie, which needs a nullable `remember_token` column and logs the user in
on either application once the session is gone; `logout` forgets it and
changes the token. A login without `remember` forgets the cookie when it names
another user, which Laravel does not; one of the same user stays.
`guard.viaRemember` tells whether this request's user came from that cookie.

A failed validation in the `web` group sends a browser or an Inertia visit
back, 303 after an Inertia PUT, PATCH or DELETE, with `session.errors` and
`session.old('name')` on the next request; passwords are never flashed. Clients
expecting JSON keep the 422. Forms name their verb with `_method`, or the
`X-HTTP-Method-Override` header does; `middleware.methodOverride = false` turns
this off. A form body is read for its `_method` only where the path has a
`PUT`, `PATCH` or `DELETE` route, within the largest body limit and timeout of
the routes it may reach; the route it reaches then checks its own `bodyLimit`
against what was read. A `_method` no route has (`FOO`) is a 405, one that is
no word a 400, as in Laravel; `GET`, `HEAD`, `OPTIONS`, `CONNECT` and `TRACE`
are ignored.

Put `Mw.auth(['web'])` (`auth:web`) after the `web` group on protected
routes. The login also stores
`password_hash_web`, which [`auth.session`](#after-a-password-change) compares.

A guest that `auth` refuses goes to the login page when the request does not
expect JSON, as in Laravel: to the route named `login`, or where
`withMiddleware((m) => m.redirectGuestsTo('/login'))` says (a path, or a
function of the request that gives one; `null` keeps the 401). An htmx request
gets the 401 with an `HX-Redirect` header instead, so the whole page goes there
rather than the login form being swapped into a fragment, and a request that
expects JSON keeps the 401. The session keeps the URL to come back to
(`session.intendedUrl`, Laravel's `url.intended`): the page asked for, with its
query string, the page htmx is on, or for a POST the page it came from (a URL of
another site is never kept). After the login, `request.redirectIntended()` goes
there:

```dart
Application.configure(basePath: '.')
    .withMiddleware((middleware) => middleware.redirectGuestsTo('/login'))
    // ...

router.post('/login', (request) async {
  final ok = await guard.attempt({
    'email': await request.input<String>('email'),
    'password': await request.input<String>('password'),
  });
  if (ok) {
    return request.redirectIntended(fallback: '/dashboard');
  }
  return Response.back(request);
});
```

An API route reached without `Accept: application/json` (a script, `curl`) is
redirected too: send that header, or keep the 401 for the API with
`redirectGuestsTo((r) => r.path.startsWith('/api') ? null : '/login')`. A URL of
another origin is never kept: the scheme, host and port must be the ones the
client used (behind a trusted proxy, the forwarded ones,
`request.isSameOrigin(url)`), so an `http` page of an `https` site is not kept
either. `redirectIntended` follows only a path of this site (one `/`, not `//`)
or a URL of its origin, and goes to the fallback otherwise.

### After a password change

`auth.session` (`AuthenticateSessionMiddleware`) is Laravel's
`AuthenticateSession`: once the password of a user is another one, their
sessions on other devices end, with every session driver. `dartisan install
session` turns it on for the `web` group. In an application that has sessions
already, turn it on yourself:

```dart
.withSession(authenticateSessions: true)
```

Without it, a new password ends no session: whoever holds one stays logged in
until they log out or it runs out. `guard.logoutOtherDevices(password)` logs the
user out everywhere else without a new password, and with one it goes first:

<!-- include: packages/daravel_session/test/guide_examples_test.dart#session-password -->
```dart
// lib/app/http/controllers/password_controller.dart
final class PasswordController {
  Future<Object?> update(Request request) async {
    final data = await request.validate({
      'current_password': Rules.required().currentPassword(guard: 'web'),
      'password': Rules.required().string().min(8).confirmed(),
    });
    final guard = Auth.guard('web') as SessionGuard<User>;
    // First: it ends the other sessions and remember cookies.
    await guard.logoutOtherDevices(data.string('current_password'));
    // The guard's own user, so that this session goes on.
    final user = (await guard.user())!
      ..setAttr('password', await Hash.make(data.string('password')));
    await user.save();
    return Response.back(request);
  }
}
```
<!-- /include -->

The session holds an HMAC of the user's password hash (`password_hash_web`), and
each request compares it. When it no longer fits, the session is emptied and the
visitor goes to the login page as a guest does (a `401` for JSON).

- `logoutOtherDevices` stores the present password as a new hash and gives the
  user a new remember token. The remember cookie of this device is renewed. A
  wrong password is an `ArgumentError`, so validate it first. Call it outside
  `DB.transaction`.
- This device stays logged in, under a new session id. A request it has running
  already gets its answer, or a `401`, and cannot bring the old session back. One
  that starts before the answer of the change is there counts as a guest's, as
  during a login: if its own answer comes last, this browser is logged out. So it
  is when a request that was running already gives the session a new id itself
  (`session.regenerate()`, a login with another guard) and answers last.
- A route that only saves the new password works too, when it saves the user
  that `guard.user()` gave it, in the last save of that user. A request of this
  device at that very moment can then end the session.
- A user class that is no `Model` is saved with the new password first; then call
  `logoutOtherDevices` with that one.
- Every session guard with a user in the session is compared. When the password
  of one has changed, the whole session ends. A user logged in with two guards
  stays logged in with both.
- A user without a password is not compared. So taking the password away (an
  account that is locked, or signs in elsewhere from now on) ends no session, also
  right after `logoutOtherDevices`. Store a random one instead,
  `await Hash.make(Str.random(40))`: it ends every session that was logged in
  while the user had a password. One from a login without a password (single
  sign-on) goes on, so refuse a locked account in your own code too.
- A session from before you turned it on has no such value: it gets one, and
  goes on. One that has an older value ends, so a user who changed the password
  since their last login logs in once more.
- When the users cannot be read right after a route saved the new password, nobody
  knows whether it was stored: this device then has to log in again.
- Every request with a logged-in session reads its user, also for a page that
  does not ask for them. While the users cannot be read, it gets a `503` and
  stays logged in.
- When you raise `BCRYPT_ROUNDS`, the next login of a user stores a new hash,
  which ends their other sessions, as in Laravel.
- Name `auth.session` on a route only when it is not in the `web` group: web
  routes that name a middleware of the group are not mounted in it.

A Laravel application on the same sessions reads the same value. Laravel 8 to 11,
and 12 before 12.45, keep the hash itself: set `COMPAT_LARAVEL_VERSION` to the
version, and to 11 for that 12, or one application logs out the users of the
other. The setting says how the hash is written; it is compared in every version,
as is that of a remember cookie. Turn
`$middleware->authenticateSessions()` on there too, or a session that has ended
here goes on there.

API tokens are apart: `Auth.tokenGuard().revokeAll(user)` deletes them, and a JWT
is valid until it expires.

## Not covered

The `cookie` session driver, `back()->withErrors()` (call
`session.flashErrors(...)` before the redirect instead), and session blocking (`Route::block`; a polling route can use a
[read-only session](#read-only-sessions-for-polling-routes) instead). Laravel's `sessions` table and cookie formats are the contract; the
rest is Daravel's own API.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `Route::middleware('web')` | `withRouting(web: routes), or .group(routes, middleware: ['web'])` | `SessionApplicationBuilder` | withSession() registers encrypt_cookies, session and csrf, and the web group that runs them in Laravel's order; withRouting(web:) routes run it, as routes/web.php does, unless they name it or its middleware themselves. |
| `SESSION_DRIVER=file\|database` | `SESSION_DRIVER=file\|database (array for tests)` | `SessionManager.extend` | Laravel's sessions table (payload base64(serialize()) or base64(json_encode()), last_activity) and file format; extend() adds a driver. |
| `redirect()->guest()`, `redirect()->intended()`, `$middleware->redirectGuestsTo()` | `request.redirectIntended(fallback: '/dashboard')`, `middleware.redirectGuestsTo('/login')` | `RequestSession.redirectIntended` | A browser that auth refuses goes to redirectGuestsTo or the route named login, its URL kept as url.intended; JSON keeps the 401, htmx gets HX-Redirect. |
