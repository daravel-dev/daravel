# Routing

Routes are registered in `routes/api.dart` (mounted under `/api`) and
`routes/web.dart`. A handler receives the `Request` and returns a value:
a `Response`, a resource, a model, a map or list (JSON), a string (text) or
`null` (200 with an empty body, as in Laravel; `Response.noContent()` answers 204).

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#routing -->
```dart
// routes/api.dart
void apiRoutes(Router router) {
  final posts = PostController();

  router.get('/posts', posts.index).name('posts.index');
  router
      .get('/posts/{post}', posts.show)
      .name('posts.show')
      .whereNumber('post');

  router.group((router) {
    router
        .postValidated('/posts', const StorePostRequest(), posts.store)
        .name('posts.store')
        .returns(PostResource.schema, name: 'Post');
    router
        .patchValidated('/posts/{post}', const StorePostRequest(), posts.update)
        .name('posts.update');
  }, middleware: [Mw.auth(), Mw.throttle('writes')]);
}

// lib/app/http/controllers/post_controller.dart
final class PostController {
  Future<Object?> index(Request request) async => JsonResource.collection(
    await Post.query().scope('published').latest().paginate(),
    PostResource.new,
  );

  Future<Object?> show(Request request) async =>
      PostResource(await Post.findOrFail(request.param<int>('post')));

  Future<Object?> store(Request request, ValidatedData data) async =>
      PostResource(await Post.create(data.toMap())); // 201 Created

  Future<Object?> update(Request request, ValidatedData data) async {
    final post = await Post.findOrFail(request.param<int>('post'));
    await post.update(data.toMap());
    return PostResource(post);
  }
}
```
<!-- /include -->

As in Laravel's route files, a route names a controller action, and a
closure is for a one-liner. `postValidated` runs the form request before
the action and passes it the validated input; a resource of a model that
was just created answers `201`.

### Routes outside `/api`

`api:` routes are mounted under `apiPrefix` (`/api`). An application whose
API lives elsewhere, or in several roots, mounts them itself with `then:`:

```dart
.withRouting(
  web: webRoutes,
  apiPrefix: '',                        // or leave api: out
  then: [
    (router) => router.group(adminV1, prefix: '/admin/v1'),
    (router) => router.group(adminV2, prefix: '/admin/v2'),
    (router) => router.group(mobile, prefix: '/{tenant}/v2'),
  ],
)
```

`Request.current` gives the request being handled anywhere in its call
chain (a helper, an observer), as Laravel's `request()` does; it is `null`
outside a request.

## Route features

- Verbs: `get`, `post`, `put`, `patch`, `delete`, `options`, `any`,
  `match([...])`, `redirect`, `permanentRedirect`, `fallback`.
- Parameters: `{id}`, optional `{id?}`, constraints `whereNumber`,
  `whereAlpha`, `whereUuid`, `whereIn`, `where('slug', regex)`.
- `group(..., prefix:, middleware:, name:)` nests freely.
- `apiResource('photos', PhotoController())` registers `index`, `store`,
  `show`, `update` (PUT and PATCH) and `destroy` as `photos/{photo}`, named
  `photos.index` and so on, exactly like Laravel.
- `router.url('posts.show', params: {'post': 1})` builds URLs from names;
  signed URLs are available for the `signed` middleware. A required parameter
  that is missing or empty is an `ArgumentError`, as in Laravel, and so is a
  `.` or `..` segment, which a browser resolves to another path. The empty
  segments of a wildcard's value are left out: `/a//b` for `/files/{path*}`
  gives `/files/a/b`.
- A parameter takes one segment, unless its constraint allows a slash, as in
  Laravel: `get('/{any}', spa).where('any', '.*')` answers every path that
  no other route has, `/` included (without the parameter), and
  `whereIn('page', ['docs/start'])` that path. Its value is the text of the
  path, empty segments included: `ab//cd==` for `/leave/ab//cd==`. Where
  several parameters of one route allow a slash, the first for which the
  constraints hold takes all that the path has more, and each of the others
  one segment. `{any*}` takes the rest of the path without a constraint and
  without its empty segments.
- The value is decoded, and a `%2F` or `%5C` of the URL is a `/` or a `\` in
  it, while Laravel does not match such a path. So a value that becomes a part
  of the path of a file needs a constraint (`where('name', r'[\w-]+')`), or a
  disk of `Storage`, which refuses a path that leaves its root.
- `url` keeps the slashes of such a value where the route answers that path
  with the same values. It escapes them where another route answers it, where
  another parameter would take a part of the value, and where the value has an
  empty, `.` or `..` segment, so that the value comes back as it was.
- A path is taken as the client wrote it. Slashes at its end make no
  difference (`/posts/` is `/posts`); an empty segment before its end does, as
  in Laravel: `//posts` and `/posts//42` are a 404, unless a route takes the
  rest of the path. A target with a segment `.` or `..`, also one written
  `%2e`, is answered with 400 before anything runs: a client resolves those
  itself before it sends them.
- Which route answers does not depend on the order alone, as it does in
  Laravel. In each segment fixed text goes before a parameter, and a parameter
  before `{path*}`: `/posts/latest` answers also when `/posts/{post}` was
  registered before it, where Laravel takes the first that matches. A
  parameter that takes several segments comes after every other route, also a
  `{path*}` nearer to the root, and after the files of `withStatic` that are
  there. Of several such routes whose parameter is in the same place the one
  with more segments behind it goes first, then the one with fixed text there:
  `/{page}/edit` answers `/docs/start/edit` also when `/{any}` was registered
  before it. Of two in different places the later one goes first, as fixed text
  or a plain parameter stands where the other one's begins.
- What the parameters are called makes no difference to that: `/items/{id}`
  and `/items/{slug}` are one path. Of the routes with the same method and
  path the first one registered whose constraints hold answers. In Laravel a
  route written exactly as an earlier one, the names too, replaces it; here a
  route that is to replace another (of a package, say) must be registered
  before it.
- A segment is fixed text or one parameter. `/files/{name}.{ext}` and
  `/@{user}`, which Laravel divides, are an `ArgumentError` here when the
  route is registered: take `/files/{file}` with
  `where('file', r'[\w-]+\.(?:pdf|csv)')` and divide the value in the
  handler.
- `dart run bin/dartisan.dart route:list` prints the table, and
  `route:explain GET /posts/42` why one request matches, misses or runs its
  middleware ([Explaining a request](#explaining-a-request)).
- `dart run bin/dartisan.dart names:sync` writes `lib/app/names.dart`: a URL
  builder per named route (`Routes.postsShow(post: 1)`, a missing parameter
  does not compile) and `RouteNames`, `Abilities`, `RateLimiters`, `Guards`,
  `Disks` and `Connections`, so the editor lists the application's names.
  It boots the application for inspection: no database connection, no
  metrics publisher, nothing sent; a provider that needs the database at
  boot makes it fail with that reason. `names:sync --check` exits 1 when
  the file is out of date: in CI it needs only what boot needs (a `.env`
  with `APP_KEY` when the application reads it), no running service.
  `names:sync --boot` boots the application fully instead, for a provider
  that needs the database while booting.
  - Parameters: `{post}`, `:id`, `{post:slug}` (named `post`, its dartdoc
    names the column) and the wildcards `{path*}`/`*path` are required
    (the router matches no empty wildcard); `{slug?}` is optional. Each
    builder's dartdoc shows its methods and pattern (`GET /posts/{post}`).
  - Routes are code, so the application must compile: add a route, run
    `names:sync`, then use `Routes.x`. A route removed or renamed makes the
    code using it fail to compile, which is the point.
  - The names come from the application booted with the machine's
    environment: the configured disks, connections and guards, and routes
    or limiters registered only in some environments (only with
    `APP_DEBUG`, say), come and go with it. Run `names:sync` and
    `names:sync --check` with the same environment, for example
    `APP_ENV=testing` in both. A failed `--check` lists the names that
    differ (`Disks -s3`, `Routes +posts.show`).

Unknown routes answer `404 {"message": "The route api/x could not be
found."}`. A known path with the wrong verb answers `405` with an `Allow`
header and Laravel's message. With `APP_DEBUG=true` both also name
[the routes you may have meant](responses.md#the-debug-error-page).

## Declared validation and responses

A route can declare its input and output, so the kernel validates before the
handler runs and `dartisan openapi:generate` documents both:

- `.validates(const StorePostRequest())` runs the form request
  (`authorize()` → 403, rules → 422) before the handler;
  `.rules({'q': Rules.required().string()})` does the same with inline
  rules (query input for `GET`). The handler reads the result with
  `request.validated()`, which throws when the route declares no
  validation.
- `router.postValidated('/posts', const StorePostRequest(), posts.store)`
  is `post(...)` with `.validates(...)`, and passes the validated input to
  the handler as its second argument, typed as the request's input type
  (`putValidated`, `patchValidated` and `deleteValidated` too).
- `.returns(PostResource.schema, name: 'Post', shape: .paginated)` documents
  the response: `item` (`{"data": ...}`), `raw`, `collection`, `paginated`,
  `simplePaginated` or `cursorPaginated`, wrapped in Laravel's resource and
  paginator envelopes. Named schemas become `components.schemas`.
  - `raw: true` beside the shape: the route returns the list or the paginator
    itself, not a resource. A page then has its numbers and URLs next to
    `data`, without `meta`.
  - `contentType: 'application/vnd.api+json'`: the route returns a
    `JsonApiResource`, always under `data`. The schema is that of one
    resource object (`id`, `type`, `attributes`).
  - `shape: .raw` with the schema of the whole body
    (`{"data": ..., "version": ...}`): after `ResourceWrapping.disable()`, for
    a resource with `additional` or `withMeta` data. The document cannot see
    that this data puts the resource under `data`.
- `.returnsFile(contentType: 'text/csv')` documents a file instead
  (`Response.download`, `Excel.download`, a stream): a binary body with
  `Content-Disposition`. A `raw` response with
  `RouteResponse.binarySchema` counts as a file too. Generated Flutter
  clients return its bytes and file name (`ApiFile`).
- `.action('PostController@store')` records the controller action
  (`x-daravel-action` in OpenAPI).

### Live API reference

Locally (`APP_ENV=local`), `GET /docs/api` serves an interactive reference
of every route (Scalar, as Laravel Scramble or FastAPI's `/docs`): paths,
parameters, request and response schemas, and a client to send requests,
with a bearer token for `auth` routes. `GET /docs/api.json` is the same
OpenAPI 3.1 document `dartisan openapi:generate` writes (`buildOpenApi`).
`API_DOCS=true` turns it on in another environment and `API_DOCS=false`
off; `API_DOCS_PATH` moves it. The page loads Scalar from jsDelivr, so the
browser needs internet access; the JSON does not.

`rulesToJsonSchema(rules)` is the conversion used for the request schema:
dotted keys nest, `*` becomes array items (the `additionalProperties` of an
object under the rule `map`), `nullable` adds `null`, to the values of `in` too,
`confirmed` adds the field that has to repeat this one, and
`min`/`max`/`between`/`size` map to the bound that fits the type. When
`address.city` is required, `address` is too: without it, the server answers
422. Below `*` only the elements that were sent are checked, so
`items.*.id` does not make `items` required. `required|nullable` does not
allow null, because the server refuses it.

A field that only some requests need is optional in the schema, and its
`description` names the condition: `required_if:kind,company` gives
"Required when `kind` is `company`.", and
`exclude_unless:kind,company|required` gives "Ignored unless `kind` is
`company`. Required otherwise."

## Reading input

The query string is in memory from the start, so its typed readers need no
`await`; the body is read once, asynchronously, and validated input is then
available synchronously:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#reading-input -->
```dart
router.get('/posts', (request) {
  final page = request.queryInt('page', 1); // ?page=2 → 2
  final drafts = request.queryBool('drafts'); // on, 1, true, yes
  final q = request.queryString('q'); // '' when missing
  final tags = request.queryInput['tags']; // ?tags[]=a&tags[]=b → [a, b]
  return {'page': page, 'drafts': drafts, 'q': q, 'tags': tags};
});

router
    .post('/posts', (request) {
      final data = request.validated(); // after .rules or .validates
      final title = data.string('title');
      final views = data.maybeInteger('views') ?? 0;
      return {'title': title, 'views': views};
    })
    .rules({
      'title': Rules.required().string(),
      'views': Rules.nullable().integer(),
    });
```
<!-- /include -->

`queryInt`, `queryDouble`, `queryBool` and `queryString` convert like their
asynchronous counterparts over the whole input (`await request.integer(...)`,
`float`, `boolean`, `string`), accept dot notation (`filter.page`) and see
input transformers such as `TrimStrings`, as Laravel's query bag does.

## Middleware

Global middleware is configured in `bootstrap/app.dart`
(`withMiddleware((m) => m.use([...]))`), groups with `m.group('api', [...])`,
and routes with `.middleware([Mw.auth(), Mw.can('update', ['post'])])`
(the aliases `'auth'` and `'can:update,post'`). The order is global →
group → route as written, but for the middleware that Laravel's
`$middlewarePriority` names. On a route these run in its order, however the
route and its groups write them: the cookies, the session, `auth`,
`throttle`, `auth.session`, the route bindings, `can`. So
`['can:view,match', 'throttle:rooms']` is the same as the other way round:
the throttle counts first, also what is refused then, and the policy gets
the model. What the list does not name stays where it was written, as in
Laravel: a middleware of the list that has to run earlier goes right before
the one that it has to precede.

A middleware of your own runs before the bindings when it implements
`RunsBeforeBindings`, has the place of `auth` (or of another of the list)
with `PrioritizedMiddleware`, and runs after the bindings with
`RunsAfterBindings`. `m.priority([...])` puts the types it names first, in
its order; the others follow as above. A route on which it puts `can`
before the model is bound is refused at boot. `dartisan route:list` shows
the order that runs.

`withRouting(web:)` routes run the `web` middleware group, as Laravel's
`routes/web.php` does, when the application registers one by the time the
routes are mounted (`withSession()` of `daravel_session` registers it, see
[Sessions](sessions.md)); without one, they run no group. When
`webMiddleware:` is not given and a web route runs a middleware of the
group itself (it names the group or one of its middleware and does not
leave that out with `withoutMiddleware`; for a group without middleware,
it names the group), the application picks per route group what runs, as
before 1.29: no web route is mounted in the group, and boot logs a notice
(see [Upgrading to 1.29](upgrading.md#upgrading-to-129)).
`webMiddleware:` names what they run instead, and nothing is decided
then: `const []` for nothing, `['web', 'auth']` for a list of your own.

`withRouting(api:)` routes run the `api` middleware group the same way, as
Laravel's `routes/api.php` does (`Route::middleware('api')`), when the
application registers one (`m.group('api', [...])`); without one, they run
no group. `apiMiddleware:` names what they run instead: `const []` for
nothing, `['api', 'auth']` for a list of your own. The two are apart: web
routes run neither the `api` group nor `apiMiddleware`; api routes run
neither the `web` group nor `webMiddleware`; and the health probes,
`/metrics`, the API reference, `then:` routes and the routes a package
mounts itself (such as the Pulse and Horizon dashboards, the log viewer,
payment webhooks and the Reverb dashboard) run neither group. The api
routes keep their `apiPrefix`.

A route runs each middleware once, where it first comes, as Laravel's
`Router::uniqueMiddleware` keeps one of each: a group named again
(`middleware: ['web']` inside the web routes), the same instance, and an
alias with the same parameters (`'throttle:60,1'` twice) run once, while
`'throttle:30,1'` is another middleware. Two closures are two middleware
unless they are one object. Two rules are Daravel's own: an instance equal
(`==`) to an earlier one of its class counts as the same (in Laravel only
the same object does), and parameters are compared trimmed, so
`'throttle:60, 1'` is `'throttle:60,1'` (in Laravel both run). Two aliases
of one class are two middleware unless they hand out the same instance
(Laravel keeps one).

Where the web routes are mounted in the `web` group, it is their outermost
middleware: with `webMiddleware: ['web']`, a middleware a group writes
before it (`middleware: ['x', 'web']`) runs after it, where Laravel runs it
too, unless a middleware priority orders them otherwise;
`webMiddleware: ['x', 'web']` puts it first, unless a priority orders
them otherwise there too. Left to decide, such a
route names the group, so none is mounted and `x` runs first, as on 1.28,
unless a middleware priority orders them otherwise.
The `api` group of api routes is outermost the same way, and
`apiMiddleware: ['x', 'api']` puts `x` first.

`.withoutMiddleware(['csrf'])` leaves middleware out of a route, also what
an outer group or a middleware group brought in. Each entry leaves out what
it names, as in Laravel:

- an alias with parameters, `'throttle:60,1'`: the middleware of that class
  with those parameters, so `'throttle:1,1'` and `'throttle:api'` stay;
- an alias without parameters, `'throttle'` or `'csrf'`: every middleware
  of that class, whatever its parameters;
- a type, `.withoutMiddleware<ThrottleMiddleware>()` or
  `.withoutMiddleware([ThrottleMiddleware])`: every middleware of that
  class;
- an instance: that instance, or one of its class equal to it (`==`);
- a group, `'web'`: what each entry of the group names.

An alias names the class it builds, as in Laravel when two names map to
one class: two aliases of one class name each other's entries
(`'throttle.strict:2,1'` leaves out `'throttle:2,1'` when both build a
`ThrottleMiddleware`), and a bare alias names its whole class even when it
was registered as one configured instance (an `'auth.admin'` alias of
`AuthenticateMiddleware(['admin'])` leaves out `'auth'` too). Parameters
are compared as the alias gets them, split at the commas and trimmed:
`'throttle:60, 1'` is `'throttle:60,1'` (Laravel compares the spelling),
while `'throttle:60,1.0'` is another entry. A type names its own class, not
the classes that extend it (in Laravel a class name names those too).

A closure (`FunctionalMiddleware`) is left out by itself, and by its alias
only when the alias hands out that same closure object: an alias whose
factory builds a new closure on each call names none of them.
`.withoutMiddleware<FunctionalMiddleware>()` leaves out every closure. An
entry left out stays out, also when `.middleware([...])` adds it
afterwards, and global middleware is not touched. An alias that builds
nothing without parameters (`can`) is named with them (`'can:update,post'`)
or by its type (`.withoutMiddleware<AuthorizeMiddleware>()`); named bare,
it is refused when the routes compile. `dartisan route:list` and the
OpenAPI document show the middleware that run on a route.

`Mw` writes the aliases, so the editor lists them and their parameters
and a misspelled alias does not compile:

```dart
router
    .patchValidated('/posts/{post}', const StorePostRequest(), posts.update)
    .middleware([
      Mw.auth(['token']), // 'auth:token'
      Mw.can('update', ['post']), // 'can:update,post'
      Mw.throttle('writes'), // 'throttle:writes'
      Mw.cacheHeaders(noStore: true), // 'cache.headers:no_store'
    ]);
```

Each token is the alias string itself, so tokens and strings mix in one
list. `Mw` covers the aliases Daravel registers (`auth`, `can`, `throttle`,
`cache.headers`, `feature`, `signed`). The aliases a package registers
(`role`, `permission`, `session`, `csrf`, `teobiefy`, ...) are written as
strings: those packages have no tokens yet.

An exception becomes a response where it was thrown, so outer middleware still
finish and a `try` around `next` catches nothing. Read `response.exception`
instead, as in Laravel.

## Rate limiting

Named limiters are defined in `withRateLimits` and applied with
`Mw.throttle('<name>')` (`throttle:<name>`):

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#rate-limit -->
```dart
limiter.define(
  'writes',
  (request) => Limit.perMinute(30).by(request.ip),
);
```
<!-- /include -->

Responses carry `X-RateLimit-Limit` and `X-RateLimit-Remaining`; a limited
request gets `429 {"message": "Too Many Attempts."}` with `Retry-After` and
`X-RateLimit-Reset`. `throttle:60,1` (no named limiter) counts per user as
Laravel does, and a guest by the matched route's domain and the client address,
never the `Host` header the client sends, so every route under that limit
shares the user's bucket; a named limiter keys by its own `Limit.by(...)`. A
limiter that returns several limits gives each a key of its own, with a word
before it: `by('minute|$ip')` and `by('day|$ip')`. Limits of one list that have
the same key, or none, count by themselves too, but under names of their own
(see below), which one that is returned alone does not have. Limits are shared by
every isolate of the process through the coordinator. Like Laravel, a window
starts with the first hit and resets `decay` later. With several isolates, keys
with generous limits (32 or more attempts) are served from small local leases
that grow on hot keys and give unused hits back: the limit is never exceeded (a
hit leased by one worker may briefly be unavailable to another, for at most 200
ms, even when that worker goes quiet), and the coordinator is no longer on
every request: concurrent requests for one key on one worker share a single
lease request. A lease ends with its window at the latest, and a change of the
system's clock neither ends a window nor makes it longer. `limiter.clear`
starts the count of a key again at once; for at most 200 ms the other workers
may still spend what they had leased of it before (never more than one limit
between them) or answer `429` from memory.

The coordinator keeps the counts of about 100,000 keys. Every 6,250 keys past
that, it drops the windows that are over. Only if more than 100,000 are left does
it drop open ones too, down to that number: about those with the fewest hits
first (it tells apart 1 hit, 2 to 3, 4 to 7 and so on), the least recently used of
them before the others. So a flood of keys with one hit each does not drive out a
login that has failed several times. A key whose count is dropped starts at zero,
and the server logs a warning the first time that happens before the end of a
window. `CACHE_LIMITER=database` or `redis` has no such bound.

A fixed window lets up to twice the limit through around a reset.
`Limit.perMinute(60).slidingWindow()` also weighs the previous window, and
`.gcra()` spreads the limit evenly (one attempt every decay / limit, the
whole limit as a burst after a quiet period). Both need
`CACHE_LIMITER=redis` with [daravel_redis](redis.md#rate-limit-algorithms);
other stores count them as a fixed window.

When the store of the limits cannot count, the server counts by itself: a
login limit of 5 per minute is then 5 per minute on each server, so an outage
neither lifts it nor locks everybody out. With `CACHE_LIMITER=database` or
`redis` that is the coordinator, for all isolates together; while the
coordinator does not answer in time (an overloaded process, say), it is each
isolate. Each process has a coordinator of its own: with `APP_PROCESSES=4`
the limit of 5 is up to 20 per minute on that server during the outage. A
warning is logged, at most once a second, with the number of those
it skipped. The shared counts go on where they were once the store is back. A
single counter that is no number (another program wrote under its key) is
counted on the server in the same way until its entry ends, also for
`limiter.tooManyAttempts` and `limiter.availableIn`; on SQLite the next attempt
starts it over. During an outage those two read what the server has counted by
itself, so a login that asks before it counts is stopped as well.
`limiter.clear` clears that count; the one in the store stays until its window
ends.

Inside a `DB.transaction` on the connection of `CACHE_LIMITER=database` the
limiter, `attempt` too, throws an error that ends the transaction instead: on
PostgreSQL every error of a query, since it refuses each query after one, and on
the others a deadlock, a lock timeout or an error at which SQLite rolls back.
`attempts:` then starts the transaction again where that can help. Ask the
limiter before the transaction and call `clear` after it.

A limit that must hold over all servers whatever happens can fail closed:
while its store cannot count, every request gets the `429` with
`Retry-After: 1`, those of your users too.

```dart
limiter.define(
  'sms',
  (request) => Limit.perHour(3).by(request.ip).failsClosed(),
);
```

`ThrottleMiddleware(failClosed: true)` does the same for every limit of one
middleware, and `ProcessRateLimitStore(failClosed: true)` for the whole
store. With such a store `limiter.tooManyAttempts`, `limiter.availableIn` and
`limiter.clear` throw during an outage. They do not know the `failsClosed()` of
a limit: `limiter.attempt(..., failClosed: true)` refuses for one that is
counted by hand.

A key often holds what the client sent (`Limit.by('$email|${request.ip}')`),
so its length is the client's choice, and the limiter never stores it as it
is: a store counts under the key's SHA-1, 40 characters
(`RateLimiter.storeKey`). Laravel's `ThrottleRequests` hashes the keys of
the middleware only; here `RateLimiter` hashes the key in every method, so
a call with the key the middleware counts (the limiter's name, a colon and
the `Limit.by` value) reads and clears the same counter:
`limiter.clear('login:$email|${request.ip}')` after a successful login, or
`limiter.attempts(...)`. This does not hold for limits that a limiter returns
together with the same key, or without one: their keys end in
`:attempts:<max>:decay:<milliseconds>`, so give them keys of their own when the
code asks for them. Since 1.28.0 counters are stored under the hash:
those counted before the upgrade are not read again, and every limit starts
over once.

Keys count as one when they differ only in letter case, accents and other
marks, wide and narrow forms, the digits of another script, characters that are
not seen, zeros or a plus before a number, or blanks, but for one blank between
two words: a database may find one account by all of these spellings, and
`Ana@x.io|203.0.113.7` shares the attempts of `ana@x.io|203.0.113.7`. Give the
limiter the text itself, not a hash of it that you made: that has no spelling
left to compare. A hash is right for the part of a key where letter case tells
two things apart, such as the code of a voucher. A date that somebody types has
spellings that a database takes for one and a limit does not (`1990-05-07`,
`19900507`): parse it first, or leave it out of the key.

A key in its plain spelling, which is lower case and ASCII, costs a cache store
one round trip and any other three, so name your limiters in lower case.

`limiter.clear` forgets the attempts whose key was written as the one it is
given. When others of the same window were written in another way, they stay
counted: somebody who signs in as `Ana@x.io` does not let off who tries
`ana@x.io`.

## Safe retries

A phone sends `POST /orders`, the server writes the order, and the answer is
lost on the way back. The app cannot know which of the two failed, and
sending again could make a second order. `.idempotent()` makes sending
again safe:

```dart
router
    .post('/orders', orders.store)
    .middleware([Mw.auth(['token'])])
    .rules({'product_id': 'required|integer'})
    .idempotent();
```

The client sends a key of its own choice in the `Idempotency-Key` header, a
new one for each order and the same one each time it sends that order again.
The first request runs; a repeat gets its status, headers and body with
`Idempotency-Replayed: true`, and the handler does not run. The
[Flutter client](flutter-client.md#safe-retries) does this by itself.
Laravel has no such option in its core. The header follows the IETF draft
`draft-ietf-httpapi-idempotency-key-header`.

| Request | Answer |
| :-- | :-- |
| no key | runs as without the option; `400` with `.idempotent(required: true)` |
| a malformed key: not 1 to 255 visible ASCII characters, or with a comma, a backslash or a quote inside (the draft's quotes around it are optional); or the header sent twice | `400` |
| the same key while the first request still runs | `409` with `Retry-After` |
| the same key with another path, query or body | `422` |
| the same key after an answer below 400, also one an exception of the handler was rendered as | that answer |
| the same key after the handler began and the answer was a 5xx (an exception, a `503` of its own, a cache or a pool that failed inside it, a request cancelled at its timeout) | that 5xx; the handler does not run again |
| the same key after a 4xx (also a validation or authorization error rendered as a redirect), or after a 5xx from before the handler (maintenance, `throttle`, the declared validation) | runs again |
| the same key after the handler answered below 400 and something after it failed (a middleware, the save of the session, the timeout of the route) | the answer of the handler |
| the same key after a transaction that a middleware opened around the route rolled back | runs again; when something was saved on another connection, `409` as in the next line |
| the same key after such a transaction, when [nobody knows whether it committed](database.md#when-nobody-knows-whether-it-committed) | `409` with `Idempotency-Replayed: true` and without `Retry-After`; the handler does not run |
| the cache store cannot be reached, was too slow to keep the key locked, or lost the transaction around the route before the handler began | `503` with `Retry-After`; the handler does not run |
| the same key, when what was kept of its answer is damaged | `409` with `Idempotency-Replayed: true` and without `Retry-After`; the handler does not run |

**Who asks.** An answer belongs to one route, method, host and user, so a key
another user happens to send, or guesses, never shows it. The user is the
one of the guard that `auth` let in (without `auth`, of the default guard),
and user 7 of two guards is two users: a repeat that signs in through another
guard runs again. A handler that asks a guard itself
(`request.user(guard: 'admins')`) must put `auth:admins` on the route, or the
answer belongs to the user of the default guard, or to a guest. A guest is told
apart by the client address, as `throttle` does; behind a proxy that is not
in `TRUSTED_PROXIES` all guests have one address. A phone that moves from
Wi-Fi to the mobile network has another address, and its repeat runs again:
put a route whose repeats matter behind `auth`.

**Tenants.** User 7 of one tenant and user 7 of another are the same user to
the framework. Tenants told apart by the host are safe as they are. An
application that finds its tenant in another way, such as a header, must put
it into the scope, or one tenant can be shown the answer of another:

```dart
router
    .post('/orders', orders.store)
    .idempotent(scope: (request) => request.header('X-Tenant'));
```

The middleware that finds the tenant can say it once for all routes instead:

```dart
IdempotentMiddleware.tellApart(request, 'tenant', tenant.id);
```

The current team of [permissions](permissions.md#teams) is told apart
without either, when a middleware sets it: the form request and the handler
are too late.

**Where it runs.** After every other middleware of the route, wherever you
write `.idempotent()`: a user who may no longer do this gets the `401` or
`403`, not the stored answer. It runs before the declared validation, because
the first request may be what makes the repeat invalid (a `unique` rule on
the order number). Of the form request declared with `.validates()` only
`authorize()` is asked again before a repeat gets the stored answer, and a
"no" is its `403`: let it answer who may do this, not whether it was done
already. A check inside the handler (`Gate.authorize`, a form request
you run yourself) is not asked, since the handler does not run: put a right
that can be taken away in a middleware such as `can:`, or in `authorize()`.
[Model binding](#route-model-binding) comes earlier: when
the handler deletes the model that the route binds, as in
`DELETE /orders/{order}`, a repeat gets the `404` of the binding, not the
stored answer. The handler does not run twice, so a client can take that
`404` as done. To answer the repeat as the first request, look the model up in
the handler instead of binding it.

**Not for a login.** A stored answer cannot hold a session: a repeat of
`POST /login` would say "logged in" without the cookie that makes it true,
and for 24 hours that key could not log in. Leave `.idempotent()` off a
route whose result is the session: login, logout, a two-factor step.
Repeating those is safe without it. The session package logs a warning the
first time the handler of such a route logs in or out, or gives the session
a new id, under a key; it still keeps the answer, because a checkout that
also logs in must not run twice. Other values that a handler put into the
session or flashed are not put there again by a repeat either, also when the
session could not be saved the first time.

**One key, one run.** A handler that commits the order and then loses the
cache answers `503`, and so does one that wrote nothing. The server cannot
tell them apart, so a 5xx of a handler that began is kept like a success: a
repeat gets it with `Idempotency-Replayed: true` and without its
`Retry-After`, for as long as the key is kept. To try again is a new request
with a new key, for a person or a program that knows whether the first one
left something behind. The same holds while you repair a handler that throws:
send a new key.

A handler that knows that it did nothing, such as one that found the payment
provider down before it wrote, can leave the key free: answer a 4xx. A `409`
with `Retry-After` is sent again by the Flutter client under the same key:

```dart
throw const HttpException(
  409,
  'The payment provider is down.',
  headers: {'Retry-After': '10'},
);
```

**What is not kept.** A 4xx is not kept, so that a corrected request can
succeed. Whatever the handler wrote before such an answer is written again by
the next one: write in a transaction. `Set-Cookie`, headers of the
connection, a stream and a body above 256 KiB are not kept either. A repeat of a request whose answer was a stream or too large gets a
`409` with `Idempotency-Replayed: true` and without `Retry-After`, and does
not run. A repeat has the cookies that
the session middleware sets for the one who sends it, but a page in a stored
answer still holds the CSRF token of the first.

**The store.** Answers are kept for 24 hours (`ttl:`) in `CACHE_STORE`, or
in the store you name with `store:`. They hold what the handler answered, so
the store must be as private as your database. Every process that serves the
route must share the store: `database` or `redis`.

Not every store keeps an answer that long, and a repeat whose answer is gone
runs again:

- `database` keeps it for the whole `ttl:`.
- `redis` does too, unless Redis evicts keys when its memory is full
  (`maxmemory-policy` other than `noeviction`) or restarts without
  persistence.
- `process`, the default, does not promise it. It is shared by the isolates
  of one process, forgets everything at a restart, so at every deployment,
  and when it holds `CACHE_PROCESS_MAX_ENTRIES` (10 000) entries of any kind,
  none of them expired, it drops the least recently used. The server logs a
  warning the first time that is a stored answer.
- `memory` is the same for each isolate alone, without that warning.

In production use one of the first two, for the application or with `store:`
for the route; `dartisan doctor` warns there about the other two. The server
warns about a store its isolates do not share, and refuses to start with one
its processes do not share under `APP_PROCESSES` above 1 or `APP_CLUSTERED`.
`cache:clear` forgets the answers too.

**Keys cost storage.** The client makes up the keys, and each new one keeps
an answer of up to 256 KiB (about 350 KiB as stored) for the whole `ttl:`.
The framework sets no limit of its own, not for guests either: 1,000 such
answers took some 370 MiB of the `process` store, and a client that fills it
pushes out the answers of others. Put `throttle` on a route that guests may
call; it runs first, so what it refuses keeps nothing. `dartisan doctor`
names the routes in production that have neither `throttle` nor `auth`.

**When the store fails.** A store that cannot be read is a `503`, never a
second run, also when only the values of Redis are gone and its locks still
work. The stores of the framework report such an error. A store of your own
whose `get` takes an error for a missing key must implement
`StrictReadCacheStore`: without it the middleware cannot see the failure, and
a repeat runs the handler again.

A store that hangs without an error delays the request by the store's own
timeouts. With Redis a command waits up to `REDIS_COMMAND_TIMEOUT` (1
second), after up to `REDIS_CONNECT_TIMEOUT` (2 seconds) when it needs a new
connection. With `database` those are `DB_QUERY_TIMEOUT` (30 seconds) and
`DB_CONNECT_TIMEOUT` (10 seconds). The first failure ends the request, so
before the handler that is one such wait, or two when the store begins to
hang just after it gave the lock. After the handler the answer is written up
to three times, with 1.2 seconds of pauses: a store that began to hang
meanwhile delays a finished answer by about 4 seconds on an open Redis. A try
that takes longer than `lockFor:` counts as failed, also with a store that has
no timeout of its own. Then
the client has its answer and the server goes on trying once a second, for 30
times `lockFor:` or the timeout of the request, whichever is longer. A repeat
meanwhile is a `503` or a `409`, not a second run. Three cases remain in
which it can run again: the process ends during the outage; the store is away
for longer than those tries last; or the lock did not survive the outage (it
was longer than `lockFor:`, or the store restarted empty) and the repeat comes
before the first try that succeeds: within a second, or, when a try still
hangs on the old connection, once the timeout above has ended it.

**A damaged record.** A power failure can leave a file of the `file` store cut
off, and another program can overwrite a row or a Redis key. Such a record
still says that the key was used, but not what was answered. The server
cannot know whether the order was made, so a repeat gets a final `409` and
does not run. The client must find out before it sends the order again with a
new key: look the order up, or ask a person. The key is free again when its
`ttl:` ends (a Redis key that another program wrote without an end stays until
you forget it). The log has an error for each such repeat, with the route, the
store and the name of the entry, without the key and the answer. If you know
that the first request did nothing, forget that entry, and the same key runs:

```dart
await Cache.store('redis').forget('idempotency:5f0c…');
```

**It is not exactly-once.** This protects against a request that is repeated.
The answer is stored after the handler, not in the transaction of its
database writes. If the process dies between the two, the key stays locked for
`lockFor:` (30 seconds by default, at least 2) and then a repeat runs the
handler again.

The handler can run twice for one key when

- the process is killed after the order was saved and before the answer was,
- the lock is lost while the handler still runs: the store restarted empty,
  dropped it, or could not be reached for longer than it lasts,
- the server stands still for longer than the lock lasts, such as a virtual
  machine that is paused, or a handler that computes for that long without an
  `await`: nothing extends the lock meanwhile. Such work belongs in
  [`Concurrency.run`](background.md) or in a job,
- the lock is in the `database` store, which goes by the clocks of the servers,
  and that of one is ahead of another's by more than two thirds of `lockFor:` (20
  seconds by default): it takes the lock for one that has run out. Keep the
  clocks together (NTP). `redis` goes by its own clock, or
- the store is down after the handler for longer than the server goes on trying.

It also runs again after a 4xx, whatever it had saved before that.

**For money, that is not enough.** Write the key into a column with a unique
index, in the same transaction as the payment: the second run then fails with a
`UniqueConstraintViolationException` and takes its payment back. For a payment
at a provider, send it the same key.

A slow handler extends its lock while it runs, for 30 times `lockFor:`
(15 minutes by default) or for the timeout of the request, whichever is
longer. One that still runs then, because what it waits for never answers,
loses its key, the log says so, and a repeat runs beside it: raise `lockFor:`
for a handler that needs longer.

**A transaction around the route.** Inside a `DB.transaction` that a middleware
opened, the answer is stored once that transaction has committed, and the key
stays locked until then. After a rollback, a failed commit or a request
cancelled before the commit nothing is stored, and a repeat runs the handler
again, with whatever it did outside the database. What it saved on another
database connection is not rolled back, so then the key stays taken and a
repeat gets a `409`; only the `attempts:` of that transaction run it again. With the `database` store open
the transaction in the handler instead: the lock would be part of it, unseen by
others until the commit. Repeats that meet there wait for each other, and MySQL
or MariaDB may end one of the transactions (a deadlock, or error 1020 of MariaDB
11.6 and later). Before the handler began that is a `503` with `Retry-After`;
with `DB.transaction(attempts: 3)` in the middleware it is tried again on the
server instead. On PostgreSQL at `REPEATABLE READ` or `SERIALIZABLE` a repeat
whose transaction began before the first request ended cannot read its answer:
that is the same `503`, and the next try gets it. At `SERIALIZABLE` PostgreSQL
may also refuse the commit of that transaction (error `40001`), when the route
has already answered: give it `attempts`, or the request ends in a `500` with
nothing of it stored.

**What makes it another request.** The path, the query, the media type and
the body (of a form with files: its fields and the name, type and content of
each file). A [signed URL](#signed-urls) made anew has another signature and
is a `422`; send the first URL again, and once that has expired the repeat
gets the `403` of `signed`. Other headers are not compared: a repeat with
another `Accept` or `If-Match` gets the stored answer. `GET`, `HEAD` and
`OPTIONS` of the same route ignore the key.

**The body.** A request with a key is compared with the first one, so its
body is read before the handler runs. Any body but a multipart form is held
in memory whole, up to the body limit of the route: do not raise that limit
far on such a route, also when its handler reads `request.bodyStream()`. The
files of a multipart form are read as for `request.file(...)`; use that,
since `request.bodyStream()` is empty after it.

A middleware that reads `request.bodyStream()` leaves nothing to compare: a
repeat with a body then gets a `409` with `Idempotency-Replayed: true` and
without `Retry-After`, and does not run, be its body the same or another. (The
[native engine](deployment.md#native-http-engine-experimental) holds a body of
up to `HTTP_NATIVE_INLINE_BODY`, 1 MiB, in memory; one that small can be read
again and is compared.) Such a middleware says what it read, and repeats are
compared by that on both engines:

```dart
IdempotentMiddleware.compareBody(request, checksum);
```

For a browser app
on another origin, expose `Retry-After` and `Idempotency-Replayed` in your
CORS settings (`exposedHeaders`), or the client cannot see them: it takes the
`409` of a running request as final, and sends a request that failed for good
a few times more. When you list `allowedHeaders`, add
`Idempotency-Key`.

## Subdomains

A group or a route can answer on one host only:

```dart
router.group((router) {
  router.get('/', dashboard);
}, domain: 'admin.example.com');

router.group((router) {
  router.get('/exams/{exam}', show).scopeBindings();
}, domain: '{tenant:slug}.example.com');

router.get('/health', health).domain('api.example.com');
```

A parameter is one label and lands in `request.routeParams` before the path's,
so a bound `{tenant}` scopes the models after it. Routes with a domain are tried
first, and the host is matched without its port or case. An IPv6 address matches
no domain. Behind a proxy, `TRUSTED_PROXIES` and `TRUSTED_HEADERS` decide which
host counts.

`router.url()` answers an absolute URL on that host, with the scheme of the base
URL. A host parameter has to be one the route answers: 1 to 63 letters, digits,
`-` and `_`, without a dot, that satisfy its `where`. Any other is an
`ArgumentError`, for `router.signedUrl()` too. Write an international name in
its ASCII form (`xn--bcher-kva`). A parameter at the end of the domain may carry
a port, as in `localhost:8000` for `{host}`.

A `router.fallback()` in a group with a domain answers on the hosts of that
domain only, and there before the one without a domain.

## Signed URLs

```dart
router.get('/unsubscribe/{user}', unsubscribe)
    .name('unsubscribe')
    .middleware(['signed']);

final link = router.signedUrl(
  'unsubscribe',
  params: {'user': 1},
  expires: const Duration(days: 7),
);
```

`router.signedUrl` adds `signature` (and `expires`, with `expires:`) to the
route's URL, absolute unless `absolute: false`. The `signed` middleware
answers `403` to a URL whose signature is missing or wrong, or whose time
has passed. The signature is an HMAC-SHA256 of the path and query string,
which is what Laravel signs for a relative URL
(`URL::signedRoute(..., absolute: false)`), and its key is `APP_KEY` as
written, `base64:` prefix included, as in Laravel. So a Laravel application
with the same `APP_KEY` accepts these URLs on routes with its
`signed:relative` middleware, and Daravel accepts the relative URLs that
Laravel signs. Laravel's default, absolute signatures cover the scheme and
host and do not verify here; nor does a URL of a route with a domain, whose
host Daravel signs in a form of its own.

A signed URL holds for the path and query it was made for: of a route with a
domain on that host only, of one without on every host. A path that begins with `//` is not one of
them: it is neither signed nor accepted on a route without a domain. In
`query:`, `signature` and `expires` are reserved, as in Laravel. Add a
`#fragment` to the signed URL: a browser does not send it.

After a key rotation, a URL signed with a key of `APP_PREVIOUS_KEYS` still
verifies while that key is listed (and until the URL expires, if it has an
expiry); new URLs are signed with `APP_KEY`. Listing an old key there
revives the URLs signed with it, and removing it revokes them. A previous
key counts only when it is `base64:` with 32 bytes, as `APP_KEY` must be,
or 32 bytes as written, as Laravel accepts, and when at least 16 of those
bytes remain once its trailing zero bytes are removed: HMAC pads a key with
zero bytes, so an all-zero placeholder is the empty key, which anybody has.
Any other non-blank entry is skipped, and boot logs a warning that names its
position in the list, not its value; a blank entry is skipped silently.
An `APP_KEY` that is all zero bytes boots only with `APP_ENV=testing`; there
it verifies no signed URL, not even the ones the application signs, and boot
logs a warning.

Daravel 1.28 and earlier keyed the HMAC with the bytes a `base64:` key
decodes to. Those URLs still verify, under `APP_KEY` and under each
previous key. `SIGNED_URL_DECODED_KEY=true` signs new URLs in that older
form, for as long as a server on 1.28 or earlier must accept them (during
a rolling deploy, or to keep a rollback possible); Laravel does not accept
them. Accepting the decoded form is what keeps URLs signed by 1.28 and
earlier working; as a change in what verifies, it would be removed only in
a minor release, with a breaking upgrade note, never in a patch.

## Route model binding

Bind a parameter to a model, explicitly, because a Dart handler has no
parameter types to tell a model from an id:

```dart
router.bindModel('author', Author.definition);
router.bindModel('post', Post.definition);

router.get('/posts/{post}', (request) => request.binding<Post>('post'));
router.get('/blog/{post:slug}', show); // by another column
router.get('/authors/{author}/posts/{post}', show).scopeBindings();
```

`scopeBindings()` looks each model up through the relation of the one before
it, so another author's post is a 404. A custom column such as
`{author}/{post:slug}` implies it, as in Laravel; `withoutScopedBindings()`
turns it off, and `router.group(..., scopeBindings: true)` sets it for a group.
Without either, a nested path does not check ownership.

`withTrashed()` also finds soft deleted models, and `missing((request) => ...)`
replaces the 404.

A custom column is compared with the value from the URL as the column's type,
which Daravel reads from the database once per table (`Schema.getColumns`).
For an integer column the value must be an integer as PostgreSQL reads one
(spaces around it, a sign and leading zeros are fine, so `007` finds 7), and
a decimal column takes a plain decimal. Anything else is a 404, on every
database. Laravel answers those with a 500 on PostgreSQL, and on MySQL it
binds the row the value coerces to (`abc` as 0). A uuid, date or boolean
column given a value of another shape is a 404 too, and so is a uuid primary key.

## Explaining a request

`route:explain` answers why one request reaches a route, misses it or runs
the middleware it runs, without starting the server:

```bash
dart run bin/dartisan.dart route:explain GET /posts/42
dart run bin/dartisan.dart route:explain POST /webhooks/stripe --json
dart run bin/dartisan.dart route:explain GET /dashboard --host=admin.example.com
dart run bin/dartisan.dart route:explain GET https://acme.example.com/exams/7
```

For a match, the command shows the route's name, methods, URI, action and
domain. Each parameter includes its source and the constraint checked at
lookup (`where` or `Router.pattern`). A path capture takes precedence over
a host capture with the same name. Defaults apply after lookup, so they
have no evaluated constraint.

The binding list shows the model, column, scope and whether the lookup
includes soft deleted models. If scope depends on a custom `Router.bind`
resolver returning a model, JSON reports `scoped: null`. An invalid integer
or typed primary key ends the list. The route's `missing()` handler then
answers if present, otherwise the response is a 404.

Middleware appears in the configured order, with its origin (global, group,
route or bindings) and group name such as `web`. Layers after a refused
binding are marked `unreachable`. The command also identifies duplicate
entries and those excluded by `withoutMiddleware`.

For a miss, the command shows the 405 and allowed methods or the 404. It
lists routes of the same path shape and explains which method, constraint
or domain ruled each out. It also reports automatic `OPTIONS` responses,
the fallback route (`GET` and `HEAD` only) and forwarding by `withUpstream`.
The exit code is 0 for a route match, even if binding would fail. All other
outcomes, including fallback, exit with 1. When the application does not
boot, or fails while it explains, the exit code is 2 and no report is
written: a file that an earlier run wrote with `--output` stays as it was.

`--host` overrides the host of an absolute URL, which takes precedence
over `APP_URL`. A path beginning with `//` keeps both slashes. Query strings
are ignored. With `--json`, stdout contains the result of
`RouteExplanation.toJson()` plus `request.hostFrom`. Boot and shutdown
messages go to stderr. Output written by the application's own detached
tasks (`runDetached`) during boot is not redirected and can reach stdout.
When a tool reads the report, give `--output=<path>`: the file holds the
report alone, as JSON with `--json` or as text without it. The command is also available through `run_command`
in `mcp:serve --allow-write`.

The CLI boots the application fully, as for `route:list`. Service providers
may query the database. The command calls
`HttpKernel.explain(method, path, host:)`, which uses the router's lookup
and the kernel's middleware order. It skips framework binding queries and
does not invoke middleware, binding resolvers or route handlers. It does
call application-supplied `IdType.parse` functions, which may run queries.
Pass the method and host as they would be after global middleware handles
a form's `_method` or a trusted proxy's forwarded host.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `Route::match($methods, ...)` | `router.match(methods, path, handler)` | `Router.match` |  |
| `Route::any(...)` | `router.any(path, handler)` | `Router.any` |  |
| `Route::fallback(...)` | `router.fallback(handler)` | `Router.fallback` |  |
| `Route::apiResource('photos', PhotoController::class)` | `router.apiResource('photos', PhotoController())` | `Router.apiResource` |  |
| `->whereUuid('id')` | `.whereUuid('id')` | `RouteEntry.whereUuid` |  |
| `/users/{user}/posts/{post:slug}` | the same path | `RouteEntry.bindingFields` |  |
| `->withTrashed() / ->missing(fn () => ...)` | `.withTrashed() / .missing((request) => ...)` | `RouteEntry.missing` |  |
