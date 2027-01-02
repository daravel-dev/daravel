# Responses and resources

Handlers can return `Response.json(data, status: 201)`, `Response.text`,
`Response.html`, `Response.redirect`, `Response.stream`,
`Response.noContent()`, any `JsonSerializable` or `Responsable`, maps,
lists, models and paginators. Dates serialize like Carbon's `toJSON()`:
UTC with microseconds, `2026-01-02T03:04:05.000000Z`.

`Response.json(data, phpCompatible: true)` writes the bytes of PHP's
`json_encode()` instead: `/` as `\/`, non-ASCII characters as `\u`
escapes, and an empty map as `[]` (an empty PHP array). An object that
must stay `{}` when empty, as PHP's `(object) []`, is a
`PhpObject('stdClass', {...})`. Use it when a client compares or signs
the body a Laravel endpoint used to send.

## Cookies

```dart
final theme = request.cookie('theme', 'light');
return Response.json({'theme': theme})
    .withCookie('theme', 'dark', maxAge: 30.days)
    .withoutCookie('legacy');
```

`request.cookies` holds every cookie, decoded like PHP's `$_COOKIE`.
`withCookie` adds a `Set-Cookie` header in the format Laravel sends, with
Laravel's defaults (`path=/`, `httponly`, `samesite=lax`); without
`maxAge` the cookie lasts for the browser session (`30.days` is Daravel's
duration shorthand, see [Helpers](helpers.md#time)). Values are sent as
given, and a cookie Laravel encrypted reads as its encrypted payload, except
on routes with the `encrypt_cookies` middleware of
[`daravel_session`](sessions.md#cookies), which its `web` group has.

## API resources

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#resource -->
```dart
final class PostResource extends JsonResource<Post> {
  PostResource(super.resource);

  /// Documents the item for `dartisan openapi:generate` (`.returns(...)`).
  static const Map<String, Object?> schema = {
    'type': 'object',
    'properties': {
      'id': {'type': 'integer'},
      'title': {'type': 'string'},
      'published': {'type': 'boolean'},
    },
  };

  @override
  Map<String, Object?> toArray(Request? request) => {
    'id': resource.id,
    'title': resource.title,
    'published': resource.published,
  };
}
```
<!-- /include -->

- A single resource is wrapped in `{"data": {...}}`.
- `JsonResource.collection(items, PostResource.new)` wraps lists, and for
  paginators produces Laravel's `{data, links: {first, last, prev, next},
  meta}`, where `meta` is the paginator array without `data` and the URLs.
- `when`, `whenLoaded`, `mergeWhen`, `additional({...})` and
  `withMeta(request)` (Laravel's `with()`) are available. A key that an
  entry and a merge both give keeps the value that comes first, as in
  Laravel, and `whenLoaded` gives null for a loaded relation that is null,
  without calling its function.
- `ResourceWrapping.wrap('items')` names another key than `data`, for the
  rows of a page too; `ResourceWrapping.disable()` leaves it out. A page is
  then still under `data`, and so is an item or a list with `additional` or
  `withMeta` data beside it, as in Laravel. The OpenAPI document and the
  generated Flutter client follow it, so call it where the application is
  built, not in a request.
- Three answers do not follow it. A `JsonApiResource` always has `data`, and
  so has a paginator that a route returns without a resource. A resource with
  a member of the wrapper's name (a notification that has `data`) gets no
  wrapper, as in Laravel. The Flutter client reads all three. The document
  knows the last one by its schema; for the other two the route
  [says it](routing.md#declared-validation-and-responses).

### JSON:API

`JsonApiResource` writes the JSON:API v1.1 shape Laravel 13 writes, with the
`application/vnd.api+json` content type.

```dart
final class PostJsonApiResource extends JsonApiResource<Post> {
  PostJsonApiResource(super.resource);

  @override
  String toType(Request? request) => 'posts';

  @override
  Map<String, Object?> toArray(Request? request) => {'title': resource.title};

  @override
  Map<String, JsonApiRelationship<Model>> toRelationships(Request? request) => {
    'author': JsonApiRelationship<User>(UserJsonApiResource.new),
  };
}

// where UserJsonApiResource extends JsonApiResource<User>
router.get(
  '/posts/{post}',
  (request) async =>
      PostJsonApiResource(await Post.findOrFail(request.param<int>('post'))),
);

router.get(
  '/posts',
  (request) async => JsonApiResource.collection(
    await Post.query().paginate(perPage: 20),
    PostJsonApiResource.new,
  ),
);
```

`?fields[posts]=title` narrows the attributes, and `?include=author,comments.user`
adds relationships and `included`. A relationship shows only when asked for, and
an unknown name is ignored, as in Laravel. For a resource a route returns, the
kernel loads what the query asks for before it writes the response, a page at a
time. Called anywhere else, what is not loaded is left out.

`included` holds an object once, however many parents name it. A many-to-many
relation is the exception, as in Laravel: the same object with other content
for another parent, such as pivot data in `meta`, is there again. The
`resolver:` of a relationship gives its models, a `JsonApiResource` or a
`JsonApiCollection`.

`toType` has no default, because naming it after the class would need reflection.
`toId` defaults to the model's key. `toLinks` and `toMeta` add those members, and
`JsonApiResource.configure(version: '1.1')` adds `jsonapi`. `maxRelationshipDepth`
limits how deep `include` reaches, 5 by default.

### JSON Schema

`JsonSchema` builds schema documents, like Laravel's `Illuminate\JsonSchema`.

```dart
final schema = JsonSchema.object({
  'name': JsonSchema.string().required().max(255),
  'age': JsonSchema.integer().min(0).nullable(),
  'tags': JsonSchema.array().items(JsonSchema.string()),
}).withoutAdditionalProperties();

schema.toArray();
```

`default` and `enum` are reserved in Dart, so they are `defaultTo` and `enumValues`.

## HTML

`package:daravel/html.dart` builds pages from Dart functions instead of Blade
templates. Text and attribute values are always escaped; markup that must be
written as is goes through `raw()`, like Blade's `{!! !!}`. A node returned
from a handler is sent as `text/html`:

```dart
import 'package:daravel/html.dart';

HtmlNode userCard(User user) => div(classes: 'card', [
  h2([user.name]), // escaped
  p(classes: 'muted', [user.email]),
  if (user.isAdmin) span(classes: 'badge', ['Admin']),
]);

router.get(
  '/users/{id}',
  (request) async => document(title: 'Profile', [
    mainEl([userCard(await User.findOrFail(request.param<int>('id')))]),
  ]),
);
```

Children are nodes, strings (escaped text), numbers, `null` (skipped) and
nested lists, so `if` and `for` work inside them. There are helpers for the
common elements (`div`, `span`, `p`, `h1`–`h3`, `a`, `ul`/`ol`/`li`, tables,
`form`, `input`, `label`, `button`, `img`, `meta`, `link`, `br`, `hr`, …),
`el(tag, ...)` for any other, and attributes where `true` writes a bare
attribute (`required`) and `false`/`null` leave it out. Every element helper
takes `id`, `classes` and `attributes` by name (`el()` takes them by position:
`el('details', [...], null, null, {'open': true})`), and `attributes` is written last, so
`link(rel: 'stylesheet', href: ..., attributes: {'integrity': ...})` or
`tbody(id: 'rows', [...])` need no `el()`. It is a separate import because
names such as `a`, `p` and `text` would clash with ordinary variables.
`escapeHtml` (Laravel's `e()`) is exported by both `package:daravel/daravel.dart`
and `package:daravel/html.dart` as one declaration, so a file can import both.

`script(src: '/js/app.js', defer: true)` writes an external script
(`module: true` writes `type="module"`, and `nonce`, `integrity` and
`crossorigin` are parameters too). `script(content: ...)` and `style(css)`
write inline code as it is, not escaped, so it must be trusted code; a
`</script` or `</style` in it is written `<\/script` (`<\/style`) so it cannot
close the element. To hand data to a script, do not interpolate it into
`content`: `jsonScript(data, id: 'props')` writes
`<script type="application/json">` with `<`, `>` and `&` escaped, which the
page reads with `JSON.parse(document.getElementById('props').textContent)`.

### Layouts and components

Blade's `@extends`/`@yield` and `<x-card>` components with slots are plain
functions: the layout takes a parameter for every section it yields, and a
component takes one for every slot (the default slot is `body`):

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#html-layout -->
```dart
/// The site layout (Blade's `@extends('layouts.app')`): every `@yield` and
/// `@stack` is a parameter, and `body` is the default slot.
HtmlDocument appLayout({
  required String title,
  required List<Object?> body,
  List<Object?> head = const [],
  List<Object?> scripts = const [],
  String? csrfToken,
}) => document(
  title: '$title | Example',
  head: [
    link(rel: 'stylesheet', href: '/css/app.css'),
    ...head,
  ],
  // htmx sends these headers with every request from the page.
  bodyAttributes: {
    if (csrfToken != null)
      'hx-headers': jsonEncode({'X-CSRF-TOKEN': csrfToken}),
  },
  [
    header(classes: 'topbar', [
      a(['Home'], href: '/'),
    ]),
    mainEl(id: 'content', body),
    script(src: '/js/htmx.min.js', defer: true),
    ...scripts,
  ],
);

/// A component with named slots (Blade's `<x-card>` with `$title`, the
/// default slot and `<x-slot:actions>`).
Element card({
  required Object? title,
  required List<Object?> body,
  List<Object?>? actions,
}) => article(classes: 'card', [
  h2(classes: 'card-title', [title]),
  div(classes: 'card-body', body),
  if (actions != null) footer(classes: 'card-actions', actions),
]);
```
<!-- /include -->

A page is then `appLayout(title: 'Posts', body: [card(title: ..., body: [...])])`.
`document(bodyAttributes: {...})` sets the attributes of `<body>`.

### htmx

htmx requests send `HX-Request: true`, and `package:daravel/html.dart` reads
it as `request.isHtmx` (with `isHtmxBoosted`, `htmxTarget` and
`htmxTrigger`). A handler answers an htmx request with the fragment to swap
in, any `HtmlNode`, and a browser with the whole page:

<!-- include: packages/daravel/test/docs/guide_examples_test.dart#htmx -->
```dart
Element postRow(Post post) => tr(id: 'post-${post.id}', [
  td([post.title]),
  td([
    if (post.published)
      'Published'
    else
      button(
        ['Publish'],
        attributes: {
          'hx-post': '/posts/${post.id}/publish',
          'hx-target': 'closest tr',
          'hx-swap': 'outerHTML',
        },
      ),
  ]),
]);

void webRoutes(Router router) {
  router.get('/posts', (request) async {
    final rows = tbody(id: 'posts', [
      for (final post in await Post.all()) postRow(post),
    ]);
    // htmx asks for the rows only; a browser gets the whole page.
    if (request.isHtmx) {
      return rows;
    }
    return appLayout(
      title: 'Posts',
      body: [
        card(
          title: 'Posts',
          body: [
            table([rows]),
          ],
        ),
      ],
    );
  });

  // The answer is the fragment htmx swaps in: the updated row.
  router.post('/posts/{id}/publish', (request) async {
    final post = await Post.findOrFail(request.param<int>('id'));
    await post.update({'published': true});
    return postRow(post);
  });

  // `HX-Redirect` for htmx (which would swap a followed 302 into the
  // target), an ordinary 303 for a plain form.
  router.post('/posts/clear', (request) async {
    await Post.query().delete();
    return htmxRedirect(request, '/posts', status: 303);
  });
}
```
<!-- /include -->

- **Redirects.** The browser follows a `302` inside htmx's request, and htmx
  swaps the page it lands on into the target. `htmxRedirect(request, url)`
  answers an htmx request with `200` and `HX-Redirect: url`, which htmx
  turns into a full page load, and any other request with an ordinary
  redirect (pass `status: 303` after a `PUT`, `PATCH` or `DELETE`).
- **CSRF.** With [sessions](sessions.md#csrf), `POST`, `PUT`, `PATCH` and
  `DELETE` need the token. Put it in `hx-headers` on `<body>`, which htmx
  sends with every request from the page:
  `appLayout(csrfToken: request.session.token, ...)` above writes
  `<body hx-headers='{"X-CSRF-TOKEN": "..."}'>`.

## Caching and compression

Laravel's `cache.headers` middleware sets `Cache-Control`, `ETag` and
`Last-Modified` on successful `GET`/`HEAD` responses and answers
`304 Not Modified` when the client's copy is current:

```dart
router.get('/catalog', catalog).middleware([
  Mw.cacheHeaders(public: true, maxAge: 3600, etag: true),
]);
```

`Mw.cacheHeaders(...)` writes the alias
`'cache.headers:public;max_age=3600;etag'`.

The options are Laravel's (`public`, `private`, `max_age`, `s_maxage`,
`must_revalidate`, `no_cache`, `no_store`, `immutable`, `etag`,
`last_modified=<unix time or date>`, ...) and the headers come out as
Laravel writes them (`Cache-Control: max-age=3600, public`; `private` is
added when neither `public`, `private` nor `s_maxage` is given). `etag`
hashes the body (MD5; Laravel uses xxh128, so the values differ but behave
the same). `If-None-Match` matches exactly, weakly (`W/`), from a list or
with `*`; `If-Modified-Since` is used only without it.

`CompressResponseMiddleware` gzips bodies of at least 1 KB with a text, JSON,
XML, SVG or JavaScript type for clients that send `Accept-Encoding: gzip`
(JSON usually shrinks by 70–90%), sets `Vary: Accept-Encoding` and turns a
strong `ETag` into a weak one. A `304` of `cache.headers` gets the same `Vary`
and weak `ETag` as the compressed `200`, so a cache can refresh its copy; a
`304` that a handler makes itself is sent as it is. Streams are left alone. A
body of 1 MiB or more (`offloadAbove`) is compressed on a worker isolate of
`Concurrency`, so the other requests of the isolate do not wait for it (4 to
24 ms per MiB at the default level, more the less the body repeats itself);
`offloadAbove: null` keeps every body on the event loop. A large body waits up
to 2 seconds for a worker (`HTTP_COMPRESS_OFFLOAD_WAIT`, or `offloadWait` of
the middleware). When every worker stays busy that long, or a bounded
`Concurrency.maxQueue` refuses the body, it is sent uncompressed: compressing
it on the event loop would hold up every other request just when the server is
busy. When the pool fails (shut down, a worker lost), the body is compressed
on the event loop. Each isolate's pool spawns up to `Concurrency.maxWorkers`
workers, so `serve --isolates=N` can run N times that many. Behind a proxy
that already compresses (Caddy's `encode`, nginx's `gzip`), leave it out.

```dart
.withMiddleware((middleware) {
  middleware.use(const [CompressResponseMiddleware()]);
})
```

## Streaming a large JSON array

`Response.streamJson` is Laravel's `response()->streamJson()`: the items of
a stream go out as one JSON array, encoded as they arrive, so a report of
thousands of rows is never held whole in the isolate. The bytes are exactly
what `Response.json` writes for the collected list, so clients need no
change; `wrap: 'data'` puts the array under a key (`{"data":[...]}`) and
`phpCompatible: true` writes PHP's `json_encode()` bytes.
`QueryBuilder.streamJson()` does the same straight from a query, without
building models: it reads the rows in pages of `chunk` (500) like `lazy()`,
so order the query.

```dart
router.get(
  '/users/export',
  (request) => Response.streamJson(
    DB.table('users').select(['id', 'name', 'email']).orderBy('id').lazy(),
    wrap: 'data',
  ),
);

// A bare array, from the query builder. Name the columns: DB.table knows
// nothing of a model's hidden ones, such as the password.
router.get(
  '/users/export',
  (request) => Response.stream(
    DB.table('users').select(['id', 'name', 'email']).orderBy('id').streamJson(),
    contentType: 'application/json',
  ),
);
```

Streaming bounds memory, not CPU: the rows are still decoded and encoded
(1 000 rows of 40 columns took 30 ms streamed against 23 ms for
`get()` plus `Response.json`, AOT, SQLite). It is for responses too large
to hold comfortably, or that a client should start reading before the last
page query has run; paginate when it can.

### Large answers and slow readers

`Response.text`, `Response.html` and `Response.json` make the whole body first,
and it stays in memory until its client has read the last byte. With a few
kilobytes nobody notices. 200 clients that read an answer of 8 MB slowly held
1.8 GB on `dart:io` and 668 MB on the native engine, and while the 200 bodies were
made, other requests of the same isolates waited up to 2.9 seconds.

Send what is large in pieces: `Response.stream` or `Response.streamJson` for what
is made for the request, `Response.file` or a [disk](#files) for what is stored.
They read on only as fast as the client does. A proxy that buffers answers
(nginx does) takes the slow client off the application, as long as the answer
fits its buffers.

## Server-sent events and WebSockets

`Response.sse` is Laravel's `response()->eventStream()`: each item of the
stream goes out as soon as it is produced. A plain value is an `update` event
(JSON unless it is a string or number), and an `SseEvent` sets the event
name, `id` and `retry`. When the stream ends, `</stream>` is sent as Laravel
does, or pass `endStreamWith: null` to send nothing.

```dart
router.get('/api/orders/{id}/status', (request) {
  final id = request.param<int>('id');
  return Response.sse(
    Stream<void>.periodic(2.seconds)
        .asyncMap((_) async => (await Order.find(id))?.toJson())
        .take(30),
  );
});
```

The frames match Laravel's (`event: update`, `data: ...`), so a client
written against either backend works with both. On top of that:

- A `: keep-alive` comment is sent every 15 seconds while the stream is idle
  (`heartbeat:`), so proxies keep the connection open. That write is also how
  a closed tab is noticed, because TCP reports nothing on an idle
  connection. The source stream is then cancelled.
- `x-accel-buffering: no` and unbuffered writes keep nginx and `dart:io`
  from holding events back.
- On shutdown (SIGTERM, `ServerEngine.stop`) open streams end with their end
  event instead of holding the shutdown until its timeout, and `EventSource`
  reconnects to another instance. Read `request.header('last-event-id')` to
  resume from the last `id` it received.
- A client that stops reading (a paused tab, a phone on a bad network) is
  not queued for without limit: the source is read as fast as it produces,
  and once more than `maxBufferedBytes` (1 MiB) wait for the client and do
  not become less for a quarter of a second, the stream ends with
  `retry: 1000` instead of its end event and the source is cancelled, so
  `EventSource` reconnects a second later. What waited is dropped: the
  client gets the rest of the event it was taking, then `retry: 1000`. Where
  no event may be missed, give each an `id` and resume from `last-event-id`.
  A client that then takes nothing for 30 seconds loses its connection (with
  the `core` of the native engine, for `HTTP_NATIVE_SEND_TIMEOUT`, or without
  that for `HTTP_SEND_TIMEOUT`, 300 seconds). One event
  larger than the limit still reaches a client that reads, and so do several
  sent at once; the stream goes on when each write ends within that quarter of
  a second, so send large data in several events. Past four times
  `maxBufferedBytes` the stream ends without waiting: count with that much
  memory for a client that is behind. Pass `maxBufferedBytes: null` to pause
  the source while the client is behind instead, for a generator that
  honours pause.
- With `dart:io` on Linux, a client that confirms nothing of what was sent for
  [`HTTP_SEND_TIMEOUT`](configuration.md) (300 seconds) loses its connection,
  and the source is cancelled. The time starts with the first thing sent that
  is not confirmed. For a phone out of reach that is the next event or
  `: keep-alive` comment, up to 15 seconds after it was lost; `EventSource`
  reconnects. With `heartbeat: null` and a quiet source nothing is sent, and
  nobody is disconnected. A client whose system still confirms what arrives, a
  tab in the background, stays.

`router.ws` upgrades a connection to a WebSocket after the route's
middleware has passed. `auth`, `throttle` and route parameters work as on
any route, and the handler runs in the request's scope, so `Auth.user()`
works there:

```dart
router
    .ws('/ws/rooms/{room}', (socket, request) async {
      final room = request.param<String>('room');
      socket.add(jsonEncode({'joined': room, 'user': await Auth.id()}));
      socket.listen((message) => socket.add('echo: $message'));
    })
    .middleware([
      Mw.auth(['token']),
    ]);
```

A plain HTTP request to that path gets `426 Upgrade Required`. On shutdown
open sockets are closed with `1001` (going away). This is a raw WebSocket;
Laravel Echo connects through [Broadcasting](broadcasting.md).
permessage-deflate is off unless a route asks for it with
`router.ws(path, handler, compress: true)`; clients that offer it connect
uncompressed otherwise. Compression keeps zlib state per connection, and
a small compressed message can inflate to its route's `maxPayloadBytes`:
turn it on for known clients sending large, repetitive text, not for
public endpoints. An offer naming a window size RFC 7692 does not allow
(outside 8 to 15), or holding a quote or a backslash anywhere (clients do
not quote these parameters), is declined, and that client connects
uncompressed.

The server sees a client leave only while something listens to its
socket. Listen before the handler returns, or within 5 s after: a handler
may return and listen once its setup is done. When nothing has listened
5 s after the handler returned, the server listens itself and drops what
the client sends, so the client's close or its going away still ends the
session. What the client had sent before and nobody had read is dropped
then too. A `listen` after that takes the reading over and gets what
arrives from then on; after the client closed, it gets just the end.

While nothing listens, the server goes on reading the client and holds
what it sends, in order, for the listener to come: up to 64 KiB (or the
route's `maxPayloadBytes`, if smaller) plus one message or 64 KiB of
frames, after which it stops parsing. The rest of what it last read from
the connection waits unparsed (one read, which can be as large as the
system's receive buffer lets it be), and TCP holds the client back. So a
handler that waits on `socket.done` without
listening, or writes in a loop while `socket.readyState ==
WebSocket.open`, still learns that the client closed or went away: 5 s
after it did, the session ends, `socket.closeCode` is the client's code
(1006 when it left without a close), and what was held is dropped. When
what is held is full and nothing has listened for 5 s, the server ends
the session itself with `1008` and logs a warning with the path: a
handler that never reads cannot keep a session, whatever the client
sends. Which code it ends with depends on where the client's close was
when the server stopped: within what it had parsed, the client's code;
after it (in the rest of the read or still in TCP), `1008`. A PING there
is answered only once what comes before it is read. A `listen` after that gets
just the end. Listen when you can, with
`socket.listen((_) {})` when the messages do not matter.

Every frame the client sends is checked as it arrives, whether the
handler reads or not: a frame RFC 6455 refuses (unmasked, a reserved
opcode or bit, a control frame that is fragmented or over 125 bytes, a
close code a client may not send) closes the connection with `1002`, and
a close reason that is not UTF-8 with `1007`.

Once something listens, nothing is dropped: a listener that pauses (an
`await for` that takes its time over each message) gets every message
and then the close when it reads on, however long it took; one that never
reads on keeps its session, as a stalled reader always did, and what is
held for it (the bound above, one read included) until it reads on or
cancels: while the server holds the client back it does not see the
client go away. A fragmented
message that is still arriving while the server holds the client back
(more than the bound above waiting) keeps its `assembleTimeout` running.
After a handler cancels its subscription and keeps the socket, what the
client sends is read and dropped (its frames still checked): what the
handler sends goes out as before, and the client's close or its going
away ends the session at once. A client's close is answered with its code
before the connection ends, also when its end of stream comes with it.

When the server closes the socket (`close()`), messages the handler has
not read yet are dropped once the close ended the session (its `done`
completed), even if the handler resumes after (one that resumes before,
in the same turn as its `close()`, still gets them), and `closeCode` stays
null unless the client's own close was read before; the connection ending
afterwards does not make it `1006`. Once a session has ended (its `done`
completed), however it ended, nothing it held stays held, and its
connection is destroyed at the latest one second after. From the moment the
server starts closing (`close()`, a slow client, a shutdown) a client is
read for at most 4 MiB more, about what can be in flight. Past that the
server stops reading it: what waits to be sent and the close frame still
go out. What waits is dropped once the client took no frame of it for 5
seconds, and 30 seconds after the close at most, so a client that reads
late but steadily still gets it. The connection ends at most 11 seconds
after the close or after the last frame the client took, and 36 seconds
after the close at most.

What waits to be sent on a WebSocket is counted. A client that reads more
slowly than the server writes made `dart:io` queue every frame in memory;
once more than `maxBufferedBytes` (4 MiB) wait, the queue is dropped and
the socket is closed with `1008` (`slowClientCode:`), and the client
reconnects. Frames added after a socket started closing are dropped instead
of throwing. `realtime_slow_clients_total` (`transport`: `websocket`, `sse`)
counts these clients on `/metrics`.

Both need a real connection. `TestClient` collects a response in full, so
test a finite `Response.sse` with it, and test WebSockets with `ServerEngine`
on port 0 and `WebSocket.connect`.

### Broadcasting to every isolate

With several isolates, the socket of one user is held by one of them, and
the request that has news for that user may run in another. `Broadcast`
publishes to a channel and every isolate delivers to its own listeners,
through the coordinator, without Redis:

```dart
router.ws(
  '/ws/orders/{id}',
  (socket, request) =>
      Broadcast.pipe(socket, ['orders.${request.param<int>('id')}']),
);

// Anywhere: a controller, a job, a listener.
await Broadcast.publish('orders.7', {'status': 'shipped'});
```

`pipe` forwards a channel to a socket until it closes. `subscribe` gives
the messages as a stream, for SSE or anything else:

```dart
router.get('/orders/{id}/events', (request) async {
  final id = request.param<int>('id');
  final updates = await Broadcast.subscribe('orders.$id');
  return Response.sse(updates.messages);
});
```

A message is a string, or anything else as JSON. It reaches only the
isolates that have a listener on the channel, in publish order, and is
not stored: a listener gets what is published after `subscribe` returns.
It stays within one server; for several machines, publish through
something they share, such as a database table or a queue.

For Laravel Echo clients, events go through the Pusher protocol instead
([Broadcasting](broadcasting.md)), which runs on top of these channels.

### State channels

A live view (a leaderboard, a dashboard, a game session) has a state that
changes in parts. Publishing all of it to every open stream on each tick
sends unchanged events again to every client, and a client that connects
mid-session sees nothing until the next change. `SseStateChannel` sits
between the state and its streams:

<!-- include: packages/daravel/test/http/sse_state_channel_test.dart#sse-state-channel -->
```dart
final session = SseStateChannel(
  throttle: {'leaderboard': const Duration(seconds: 10)},
);

// The game loop, every tick: the whole state.
void tick(String leaderboardHtml, String phase) => session.publish([
  SseEvent(leaderboardHtml, event: 'leaderboard'),
  SseEvent({'phase': phase}, event: 'state'),
]);

void sessionRoutes(Router router) {
  router.get(
    '/sessions/42/events',
    (request) => Response.sse(session.subscribe(), endStreamWith: null),
  );
}
```
<!-- /include -->

- A subscriber gets the last frame of each event name first, in the order
  the names first came, then only the events whose frame changed.
- `publish` takes the whole state as often as it is computed. An event that
  is the same as the last one sent under its name goes nowhere. Give the
  channel a `changeKey:` to compare something else, such as the data without a
  volatile field:
  `SseStateChannel(changeKey: (event) => (event.event, phaseOf(event)))`.
  The key is compared with `==`, so return a string or a record, not a map.
  A name given twice in one `publish` keeps the last. The whole list is
  checked and encoded before anything changes, so a `publish` that throws
  (an event without a name, data that cannot be encoded) leaves the state
  as it was. Data changed after `publish` does not change what is sent.
- What subscribers and `snapshot` get is the data as it was published: a
  string or a number as it is, anything else as its JSON, decoded and
  unmodifiable (an object with `toJson()` comes as its map).
- A `publish` from inside a subscriber's listener goes out after the
  current one has reached every subscriber, so all of them see the same
  order. It is still checked and encoded at once, and throws to the
  listener that called it. After 1,000 publishes in a row (a listener that
  always publishes again), the rest go out in a later event-loop turn, so
  other work can run. A publish of a name that already waits joins what
  waits from there on into one batch, the latest change of each name.
  Subscribers may skip states in between but, once all of a batch went out,
  never have one that was not, and at most a batch per name waits, however
  long a listener goes on. A listener may also `close()` the channel: the
  publish under way still reaches every subscriber.
- `close()` loses no `publish` that has returned: what still waits goes
  out first, in order, as the latest of each name, and any `publish` from
  outside after `close()` throws (one from a listener is dropped). A
  change waiting for its throttle period is dropped. A batch is the
  state whole or not at all: when one of its events throws, none of them
  is recorded or sent. The error of a `publish` that waited goes to the
  zone (the request, the job) it was called in.
- An event named in `throttle:` goes out at most once per its period while
  anyone subscribes. A change within the period waits, and only the latest
  one is sent at its end. Other events go out at once. When the last
  subscriber leaves, what waited becomes the state and the throttle starts
  afresh. The throttle reads `Clock.now()`, so tests can `Clock.travel()`.
- Each frame is encoded once and the same bytes are written to every
  stream. With 1,800 streams and a four-event state published every
  second, a tick costs about 0.55 ms instead of 24 ms on one core, and
  0.39 MB of frames instead of 2.5 MB (`dart run bin/sse_fanout.dart` in
  `bench/`).

A client that stops reading costs one frame per event name. With
`Response.sse`'s default `maxBufferedBytes`, it is cut off when it stays
past 1 MiB and leaves the channel. When all the events of a channel together can be
larger than that, set a larger `maxBufferedBytes`, or a client on a slow
network is cut off again at every reconnect, by the state it gets first.
With `maxBufferedBytes: null`, the channel holds the
latest frame of each name for it, and it gets the current state when it
reads on, not every change it missed. No heartbeat is added behind it
while it is paused; one that fell due then goes out when it reads on, so
a proxy's idle timeout does not cut it. `close()` hands what is held on
before the stream ends. Each frame's bytes are shared by
every stream and cannot be modified.

What was held arrives as events of their own, the newest of each name, in
the order the names last changed. Until the last of them is there, a client
that shows each event as it comes may show a combination that never was: the
new score beside the old phase. The order holds again once all of them went
out. The same is true, for a moment, of the first events of a new stream and
of a `publish` that changes several names. `EventSource`, HTMX and the
generated client take one event at a time and have no sign for the end of a
batch, so put what must never be seen apart into one event:
`SseEvent({'phase': phase, 'score': score}, event: 'state')`.

A channel lives in one isolate, and with several isolates each holds its
own clients. Give each isolate its channel and the same state: compute the
state in every isolate, or publish it through `Broadcast` (above) and feed
each isolate's channel from one subscription. A channel receives only what
is published after that subscription, so publish the whole state on every
tick, not only what changed: the channel sends only the changes anyway.

Do not compress an event stream at the proxy (Caddy's `encode`, nginx's
`gzip`). A compressor keeps its state for each open connection, which cost
about 550 KB of memory per stream in the proxy in one load test. Sending
only what changed is what keeps the bytes down.

## Files

```dart
return Response.download('storage/report.xlsx', name: 'Report.xlsx');
return Response.download(tmp, deleteFileAfterSend: true);
return Response.file('storage/manual.pdf', request: request);

return Storage.download('reports/q3.pdf', request: request);
return Storage.disk('s3').response('videos/intro.mp4', request: request);
```

`download` answers an attachment and `file` shows the file in the browser, with
the type from its name, an `ETag` and `Last-Modified`. File names that are not
plain ASCII get `filename*`, and a name with a path or a control character is
an error. A missing file is a 404.

Pass `request` for `Range`: 206 for one range, 416 past the end, as PDF viewers
and iOS players need, and 304 for `If-None-Match`. A request for several ranges
gets the whole file, and so does an `If-Range` that is not the `ETag`: a date
cannot tell two versions of one second apart. An `etag` of your own in
`headers:` takes the place of ours in all of this. `deleteFileAfterSend`
removes the file once it was sent and offers no ranges, because a viewer's
first small range would delete it. A file that has replaced it meanwhile is
neither sent nor deleted as far as its size and time tell, which is best effort:
give each request a file name of its own.

A disk reads from the start to reach a range, which on S3 means downloading what
comes before it. Do not build the path of `Response.file` from user input; a
disk checks its paths.

It checks that a path stays on the disk, not in a folder of it:
`tenants/1/$name` with `../2/invoice.pdf` as the name is a file of tenant 2, and
a local disk follows symbolic links. Give each tenant a disk of its own, with
its folder as the root, rather than a folder on a shared one:

```dart
final disk = LocalDisk('tenant', 'storage/app/tenants/${tenant.id}');
return disk.response(name, request: request);
```

### Content made for the request

A file that never exists on disk, built for this request, is downloaded
without writing it first:

```dart
return Response.downloadBytes(utf8.encode(plist), name: 'exam.seb');

return Response.streamDownload(            // Laravel's streamDownload
  DB.table('orders').lazy().map((row) => utf8.encode(csvLine(row))),
  name: 'orders.csv',
);
```

Both take the type from the name (`text/csv`), else
`application/octet-stream`, unless `contentType` says otherwise, and send the
`Content-Disposition` that `contentDisposition(name)` writes (also exported, for
a response built by hand). `downloadBytes` holds the bytes. `streamDownload`
writes the stream as it is produced: a client that goes away cancels it, so an
`async*` producer stops at its next `yield`, and a `HEAD` request gets the
headers without starting it.

`Response.pdf(bytes, filename: 'minutes.pdf')` serves a PDF made for the
request as `application/pdf`, shown by the browser (`inline: false`
downloads it). Daravel does not make the PDF itself: [PDF](pdf.md) shows
the ways to, and how to keep a document whose hash is recorded.

## Static files

Laravel leaves `public/` to the web server. A Daravel application is the web
server, so it serves a directory itself:

```dart
Application.configure(basePath: basePath)
    .withStatic('public', prefix: '/assets')
```

```dart
Response.html('<link rel="stylesheet" href="${asset('neo.css')}">');
// <link rel="stylesheet" href="/assets/neo.css?v=1a2b3c4d5e6f">
```

`asset(path)` adds the first 12 hex digits of the file's SHA-256. A request
carrying the current version is answered with
`Cache-Control: public, max-age=31536000, immutable`; without it, or with a
stale one, with `public, max-age=300` (`maxAge:`). `ETag`, 304 and ranges come
from `Response.file`, and no `Content-Disposition` is sent. Types are exact for
what browsers check: `text/javascript`, `text/css`, `application/wasm`,
`image/svg+xml`, `font/woff2`, `font/woff`, `font/ttf`, `font/otf`
(`mimeTypeOf`).

The directory is scanned at boot and a request is answered by looking its path
up among the files found, so no part of the URL reaches the file system: `..`,
`%2e%2e`, `%2f` and backslashes only miss the lookup. Dot files (`.env`, `.git`,
`.vite`) and symbolic links are skipped; the `public/storage` link of
`storage:link` leads to uploads, which a disk serves (`Storage.response`). A
missing directory aborts the boot. Several `withStatic` calls add directories;
`asset` uses the first that has the file, and `prefix: '/'` serves from the root
without hiding your routes.

That is the other way round than under Laravel, where the web server looks into
`public/` first and a file always wins. Here `get('/{slug}', ...)` answers
`/app.js` too, wherever it is registered: keep such names out of the parameter,
with `.where('slug', '[^.]+')`, and the file answers.

For a single page application whose build is served from the root,
`get('/{any}', page).where('any', '[^.]*')` gives the page for every path without a
dot, `/` and `/users/42/edit` among them, and leaves `/favicon.ico` and
`/js/app.js` to the files. With `.*` a file in a folder still goes before the
route, and one at the root does not: a parameter of one segment goes before files.

With `APP_ENV=local` (or `rescan: true`) a new file is found without a restart
and an edited one gets a new version. In production the files found at boot are
all there is: deploy, then restart. Hashing reads every file once at boot (per
isolate); `dartisan static:hash` in the deploy step writes
`public/.static-manifest.json` with each version, size and modification time, and
the boot then reads no file whose size and time still match.

With Vite, `Assets.vite('resources/js/app.js')` (Laravel's `Vite::asset()`) reads
`public/build/manifest.json` (or plain Vite's `.vite/manifest.json`) and gives
`/assets/build/assets/app-4ed993c7.js`; `asset()` does the same for a source the
manifest lists. Built files are named by their hash, so they are always served
as immutable. An entry missing from the manifest throws, as in Laravel.

## Errors

Exceptions are rendered by the exception handler with Laravel's bodies. With
`APP_DEBUG=false` nothing internal leaks:

| Situation | Status | `message` |
| :-- | :-- | :-- |
| Validation failed | 422 | first error + `(and N more errors)`, plus `errors` |
| Not authenticated | 401 | `Unauthenticated.` |
| Gate / policy denied | 403 | `This action is unauthorized.` |
| Unknown route | 404 | `The route api/x could not be found.` |
| `findOrFail` / `firstOrFail` | 404 | `No query results for model [App\Models\Post] 1` |
| Wrong verb | 405 | `The DELETE method is not supported for route ... Supported methods: GET, HEAD.` |
| Body too large | 413 | `The POST data is too large.` |
| Rate limited | 429 | `Too Many Attempts.` |
| `abort(404)` without message | 404 | empty string, like Laravel |
| Anything else | 500 | `Server Error` |

These are Laravel 10 to 13's messages; `COMPAT_LARAVEL_VERSION=8` or `9`
answers with an older Laravel's ([Laravel coexistence](laravel-coexistence.md#older-laravel-versions)).
As in Laravel, every error but 401 and 422 is written pretty-printed (four
spaces, `/` unescaped: `Handler::prepareJsonResponse`), and 401 `Unauthenticated.`
and 422 bodies are compact, so clients that compare bytes see the same body.

A handler that answers with a status below 200 is a mistake: such a status
ends no request, and the client would take the next answer on the connection
for this one. Daravel sends a `500` and logs the status.

Register custom renderers with `withExceptions((e) => e.render<MyError>((error,
request) => Response.json({...}, status: 409)))`. A renderer may be
`async`: it can write an audit row or read a translation before it answers.

An error that is a `500` is logged with its stack trace. When the same one (type,
text and place; numbers in the text count only as a status or a code) comes more
than five times a second, the rest is counted: one line a second then says how
many were left out (`suppressed`) and has the stack trace once a minute, so that
a page that fails for everybody does not fill the disk. A reporter (`e.report`)
hears of each. It never decides on the answer: one that throws is logged, and the
answer waits for all reporters together for three seconds at most
(`e.reportTimeout`); a report that takes longer goes on after it.

### An error page of your own

A renderer for `Object` sees every error, so it needs the status of each:

<!-- include: packages/daravel_session/test/error_page_outage_test.dart#error-page -->
```dart
// In withExceptions((e) { ... }) of bootstrap/app.dart
e.render<Object>((error, request) {
  // JSON for a client of the API, back to the form, or to the login page.
  if (request.expectsJson ||
      error is ValidationException ||
      error is AuthenticationException) {
    return null;
  }
  // 503 with Retry-After for what is busy or gone, but not when something
  // is saved already.
  final (:status, :headers) = e.statusOf(error, request);
  // The store of the sessions may be what is down.
  final session = request.sessionOrNull;
  final notice = session == null || session.isUnavailable
      ? null
      : session.get<String>('notice');
  return Response.html(
    errorPage(status, notice),
    status: status,
    headers: headers,
  );
});
```
<!-- /include -->

- **The error page needs less than the pages it stands in for.** While Redis is
  down, a session kept there cannot be read, and reading it throws. A layout that
  shows a flash message reads it, so ask `isUnavailable` first
  ([When the store is gone](sessions.md#when-the-store-is-gone)).
- **Take the status and the headers from `e.statusOf`**: they are those of the
  answer Daravel gives by itself. The headers hold the `Allow` of a `405`, what
  `abort` was given, and the `Retry-After` of a full database pool or of a
  database, a cache or a session store that is down.
- **Do not answer `503` by the type of the error.** The same
  `DatabaseUnreachableException` is a `500` without `Retry-After` when it comes
  after something was saved, in `DB.afterCommit` for example: a client that sends
  the request again would write it twice. The type does not say so; `statusOf`
  does.

When a renderer fails, or the page it renders, the client still gets the answer to
the error it was for: its status and its headers, as JSON or, for a browser, as a
short HTML page with the status alone (a failed validation stays JSON, and a guest
is still sent to the login page). The second error is reported and logged too
(`The renderer of ... failed`, once a second at most), and is in no answer. Laravel
does the same for its error views, except with `APP_DEBUG=true`, where it shows the
second error; what a `render` callback throws there takes the place of the first.

A renderer may still answer with another error by throwing it: `abort(404)` in the
renderer of your own exception is a `404`. That holds for `abort` with any status,
for a failed validation and for every `HttpException` below 500.

### The debug error page

With `APP_DEBUG=true` (never in production: the boot refuses it with
`APP_ENV=production`), an exception that is not an HTTP one gets an error
page, as Laravel's Ignition. A browser (`Accept` names `text/html`, and JSON
is not what it prefers, by `q` and then by order) sees:

- the exception and its message, and the frames of the stack trace, the
  application's apart from the framework's, each with the 15 lines of
  source around its line (the first application frame opened);
- the request: method, URL, headers and route (name, path, action,
  parameters); `authorization`, `cookie`, `x-api-key` and every other
  sensitive name are shown as `***`, and so are sensitive values in the
  query string and route parameters named like a secret (`{token}`): in
  the path and URL, a segment or query value that is one is masked
  whole, and a part of one only when the secret has 6 characters or
  more, so a short one does not hide an id, the port or `api`;
- the queries the request ran (the first 100), with the type and size of
  each binding (`string(12)`, `int`), never its value, since a password
  or a token could be one; their time and connection;
- the application: `APP_NAME`, `APP_ENV`, the Daravel, Dart and system
  versions (no other setting, and no environment value);
- the solutions (below);
- **Copy as Markdown**: the same report as Markdown, for an issue or an
  assistant.

A JSON client keeps the keys it had (`message` is still `Server Error`,
with `exception`, `error` and `trace`) and gets `file` and `line` (of the
first application frame) and `frames`, each a place (`file`, `line`,
`column`, `member`, `application`) without its source. The source, the
request, the queries and the solutions are the page's only, as with
Laravel, since a JSON body often ends up in an API client's logs; nothing
is read for it. HTTP errors (404, 403, 422, ...) keep
their own responses, except for a request no route answers (below). The page is at most 256 KiB: a larger report is cut
down. It is sent with `cache-control: no-store` and a Content-Security-Policy
that runs only its own script (named by its hash) and allows no `<base>`,
form posts or framing; a solution's `docs` link is a link only when it is
`http:` or `https:`. A compiled executable (`dart compile exe`) usually has no sources to
read, so its frames come without excerpts.

A request no route answers is told what would have worked. A 404 names up
to three of the nearest paths with their routes: a segment mistyped, one too
few or too many at an end (a forgotten `/api`), another domain, or a
constraint the path does not meet. A 405 names the methods and the routes
that have them. A browser gets it on the error page, with the same status and
`Allow` header; a JSON client gets it as `solutions` beside the `message` it
always had:

```json
{
    "message": "The route usres could not be found.",
    "solutions": [
        {
            "title": "Did you mean /users?",
            "description": "The nearest routes: GET|HEAD /users (users.index), POST /users (users.store).",
            "command": "dartisan route:list"
        }
    ]
}
```

A renderer you registered for the exception still comes first, and a 404
that a handler throws (`abort(404)`, `findOrFail`) keeps its body. Without
`APP_DEBUG` no route is searched for or named, and with
`APP_ENV=production` never, also not with `APP_ALLOW_DEBUG_IN_PRODUCTION=true`.
Nor with `APP_ENV=testing`: a test gets the body that production sends.

Solutions are fixes shown on the page: an exception can name its own
(`implements ProvidesSolution`), a provider registered for a type adds
more, and those for a missing container binding (where to bind it), a missing
table (`dartisan migrate`) and an `APP_KEY` that is missing
(`dartisan key:generate`) or cannot be used are built in:

```dart
.withExceptions((e) => e.solution<PaymentDeclined>(
  (error, request) => [
    Solution(
      'Use a test card',
      description: 'The sandbox declines real card numbers.',
      docs: Uri.parse('https://example.com/testing-cards'),
    ),
  ],
))
```

`e.sourceLocator` reads the sources (`PackageSourceLocator`, the files and
the packages of the running program). Without `APP_DEBUG` none of this is
built: the body is `{"message": "Server Error"}`, no source is read and
no query is kept.

The terminal helps too with `APP_DEBUG=true`: above the stack trace of an
exception that a request left unhandled, the `console` and `stderr` channels
print the first frame of the application with its line of source, and the
command of a built-in solution:

```text
2026-12-29T12:52:16.944Z [ERROR] Unhandled exception while handling GET /notes {"request_id":"..."}
  error: ConfigException: APP_KEY is not set; Crypt needs it. Run `dartisan key:generate`.
  at lib/app/http/controllers/note_controller.dart:18
      return Crypt.encryptString(note.body);
  run: dartisan key:generate
#0      ...
```

The `json` and file channels write what they always wrote.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `$request->replace([...])` | `request.replace({...})` | `Request.replace` |  |
| `$request->float('price') / ->string('name')` | `await request.float('price') / .string('name')` | `Request.float` |  |
| `$request->bearerToken()` | `request.bearerToken()` | `Request.bearerToken` |  |
| `$request->expectsJson()` | `request.expectsJson` | `Request.expectsJson` |  |
| `$request->getRealMethod()` | `request.originalMethod` | `Request.originalMethod` |  |
| `back()` | `Response.back(request)` | `Response.back` |  |
| `<input name="_method"> / X-HTTP-Method-Override` | on by default; middleware.methodOverride = false | `MethodOverrideMiddleware` |  |
| `->additional([...])` | `.additional({...})` | `JsonResource.additional` |  |
| `$this->when($cond, $value) / whenLoaded('posts')` | `when(cond, value) / whenLoaded('posts')` | `JsonResource.whenLoaded` |  |
| `public function with($request)` | `Map<String, Object?> withMeta(Request? request)` | `JsonResource.withMeta` | `with` is a reserved word in Dart. |
