# Broadcasting

Daravel speaks the Pusher protocol, as Laravel Reverb does, on the port it
already serves HTTP on. Laravel Echo connects to it unchanged, Laravel can
broadcast through it, and Daravel can broadcast through a Reverb (or Pusher
Channels) instead. One `.env` serves both frameworks: the keys are
Laravel's.

## Serving Echo

```dotenv
REVERB_APP_ID=my-app
REVERB_APP_KEY=my-key            # public: Echo connects with it
REVERB_APP_SECRET=my-secret      # signs channel authorizations and API requests
```

<!-- include: packages/daravel/test/docs/security_examples_test.dart#broadcast-channels -->
```dart
// routes/channels.dart
void channelRoutes(ChannelRegistry channels) {
  channels.channel(
    'App.Models.User.{id}',
    (user, params) => '${user.authIdentifier}' == params['id'],
  );
  channels.channel('orders.{orderId}', (user, params) async {
    final {'orderId': orderId} = params;
    final order = await Order.find(int.parse(orderId));
    return order?.userId == user.authIdentifier;
  });
  channels.channel(
    'chat.{room}',
    (user, _) => user is User ? {'id': user.id, 'name': user.name} : false,
  );
}
```
<!-- /include -->

`channelRoutes`, served by `.withBroadcasting(channels: channelRoutes)` in
`bootstrap/app.dart`, is Laravel's `routes/channels.php`: a pattern without
the `private-` or `presence-` prefix, `{placeholders}` that match up to the
next dot and arrive as strings (`final {'orderId': orderId} = params;` is
PHP's `['orderId' => $orderId] = $params;`), and a callback that returns
`false` to refuse, `true` for a private channel, or the user's public
details for a presence channel. The routes:

| Route | Purpose |
| :-- | :-- |
| `GET /app/{key}` | The WebSocket endpoint Echo connects to (Pusher protocol 7) |
| `POST /broadcasting/auth` | Signs private and presence channels, behind `authMiddleware` (`['auth']` by default) |
| `POST /apps/{id}/events`, `/apps/{id}/batch_events` | Publishing, for Laravel and other Pusher HTTP clients |
| `GET /apps/{id}/channels`, `/channels/{channel}`, `/channels/{channel}/users` | Channel information |

The front end is Laravel's:

```js
import Echo from 'laravel-echo';
import Pusher from 'pusher-js';

window.Echo = new Echo({
  broadcaster: 'reverb',
  key: import.meta.env.VITE_REVERB_APP_KEY,
  wsHost: 'api.example.com',
  wsPort: 443,
  forceTLS: true,
  enabledTransports: ['ws', 'wss'],
  authEndpoint: 'https://api.example.com/broadcasting/auth',
  auth: { headers: { Authorization: `Bearer ${token}` } },
  Pusher,
});

Echo.private(`orders.${orderId}`).listen('OrderShipped', (e) => { /* ... */ });
Echo.join(`chat.${room}`).here(users).joining(user).leaving(user);
Echo.private(`App.Models.User.${userId}`).notification((n) => { /* ... */ });
```

Connections, subscriptions and presence members are shared by every
worker isolate through the coordinator, so `APP_ISOLATES=4` behaves as one
server. Several servers (machines, or processes behind a load balancer)
share them through the database, as Reverb shares them through Redis; see
[Several servers](#several-servers).

## Broadcasting events

<!-- include: packages/daravel/test/docs/security_examples_test.dart#broadcast-event -->
```dart
final class OrderShipped with ShouldBroadcast {
  OrderShipped(this.order);
  final Order order;

  @override
  List<String> broadcastOn() => [Channels.private('orders.${order.id}')];

  @override
  Map<String, Object?> broadcastWith() => {'id': order.id, 'status': 'shipped'};
}
```
<!-- /include -->

Dispatch it as an event, or broadcast without one:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#broadcast-dispatch -->
```dart
// The listeners, then the broadcast:
await Event.dispatch(OrderShipped(order));
// Laravel's broadcast($event)->toOthers():
await Broadcast.event(OrderShipped(order).toOthers());
// An event without a class:
await Broadcast.send('price.updated', ['prices'], {'sku': 'A1', 'price': 12});
```
<!-- /include -->

- Channel names carry Pusher's prefixes, as Laravel's `PrivateChannel` and
  `PresenceChannel` write them: `Channels.private('orders.7')` is
  `private-orders.7`, `Channels.presence('chat.1')` is `presence-chat.1`,
  and `Channels.encrypted` writes `private-encrypted-`.
- The event name is `App\Events\<Class>` unless `broadcastAs` says
  otherwise, which is what Echo's `.listen('OrderShipped')` expects; a
  custom name is listened for with a leading dot (`.listen('.shipped')`).
- Dart has no reflection, so `broadcastWith` says what to send (Laravel
  sends the public properties by default). `broadcastWhen` can skip it.
- `toOthers()` reads Echo's `X-Socket-ID` header from the current request
  and leaves that browser tab out.
- Broadcasting happens when the event is dispatched, not on a queue
  (Laravel's `ShouldBroadcastNow`).
- The `broadcast` notification channel sends Laravel's
  `BroadcastNotificationCreated` on `private-App.Models.User.1`, which
  Echo's `.notification()` receives ([Mail and notifications](mail.md#broadcast)).

## Where events go

`BROADCAST_CONNECTION` picks the destination:

| Value | Events go to |
| :-- | :-- |
| `daravel` (default) | this server's connections, on every isolate |
| `reverb` | a Laravel Reverb (or another Daravel) at `REVERB_HOST`, `REVERB_PORT`, `REVERB_SCHEME`, through its HTTP API |
| `pusher` | Pusher Channels: `PUSHER_APP_ID`, `PUSHER_APP_KEY`, `PUSHER_APP_SECRET`, `PUSHER_APP_CLUSTER` (or `PUSHER_HOST`) |
| `log` | the log |
| `null` | nowhere |

With `daravel`, a broadcast is best effort: when the server's coordinator
cannot take it (it sheds broadcasts under a flood, or does not answer in
time), the request that sent it does not fail. The broadcast is dropped,
logged (a warning at most once a second), counted in
`broadcast_shed_total{reason}` and dispatched as a `BroadcastShed` event
(its event, channels and reason), for instance to tell those clients to
reload. Inside a job a worker runs the error is raised instead, so the job
is retried: an application that must not lose an event sends it from a
job on a real queue (a `sync` job runs inline and is never retried, so
there it is dropped as in a request).
Other errors, and the other connections, behave as before.

A shed broadcast means "back off or drop". Code that calls
`Broadcaster.publish` itself and catches `CoordinatorOverloaded` must not
publish again at once in a loop. A refusal decided in the worker (a full
bulk buffer, a saturated coordinator) arrives on the next turn of the event
loop, not at once, so such a loop still lets the isolate's timers and
sockets run, but it gains nothing.

Laravel broadcasts through Daravel the same way: `BROADCAST_CONNECTION=reverb`
with `REVERB_HOST` pointing at the Daravel server, and the same app id, key
and secret. Daravel checks the request signatures as Pusher does, and also
refuses requests whose timestamp is more than ten minutes off, so a captured
request cannot be replayed (Reverb does not check the time).

## Cache and encrypted channels

A channel whose name starts with `cache-` (or `private-cache-`,
`presence-cache-`) keeps its last event for 30 minutes, as Pusher Channels
does: a client that subscribes later gets it right after
`subscription_succeeded`, or `pusher:cache_miss` when there is none.

```dart
await Broadcast.send(
  'price.updated',
  ['cache-prices'],
  {'sku': 'A1', 'price': 13},
);
```

```js
Echo.channel('cache-prices').listen('.price.updated', (e) => { /* the last price */ });
```

`private-encrypted-` channels are end-to-end encrypted, as with Pusher:
set `REVERB_ENCRYPTION_MASTER_KEY_BASE64` (32 random bytes, base64:
`openssl rand -base64 32`) and listen with `Echo.encryptedPrivate`.
Each channel's key is derived from the master key, `/broadcasting/auth`
hands it to clients the channel admits, and events are sealed with
libsodium's `secretbox` before they leave the application, so the
WebSocket server only relays ciphertext. Clients cannot whisper on them.

```dart
await Broadcast.send(
  'secret',
  ['private-encrypted-orders.7'],
  {'code': '4821'},
);
```

```js
Echo.encryptedPrivate('orders.7').listen('.secret', (e) => { /* decrypted */ });
```

The same key works with `BROADCAST_CONNECTION=reverb` or `pusher`: Laravel
(with `encryption_master_key_base64`) and Daravel encrypt the same way.

## Several servers

```dotenv
REVERB_SCALING_ENABLED=true
# REVERB_SCALING_CONNECTION=pgsql   # a connection other than the default
```

Add `CreateBroadcastingTables()` to `bootstrap/migrations.dart` and run
`dartisan migrate`. Each server then writes the frames it sends to
`broadcast_messages`, and every server reads the others' frames and hands
them to its own clients, so an event published on one server (by the HTTP
API, `Broadcast.send` or a whisper) reaches clients connected to any of
them. On PostgreSQL the servers wake each other with `NOTIFY`; on MySQL and
MariaDB they read every `REVERB_SCALING_POLL` (`100ms`) while frames flow, and
back off to once a second while none do, so idle worker isolates do not
query ten times a second each.

Presence members are shared too, unlike Reverb, whose `here` lists only
the members on the same server: `here`, `member_added` (once per user,
whichever server the user's tabs are on) and the HTTP API's `channels`,
`channel` and `users` answer for the whole cluster, and so does the last
event of a cache channel. Each worker isolate of each server sends a
heartbeat every ten seconds; the members of one silent for 30 seconds (it
crashed) stop counting and are deleted a minute later, and a worker
respawned under the same name deletes them as it starts. A connection that
subscribes again to a channel it is on is still one member.

With [daravel_redis](redis.md), `REVERB_SCALING_DRIVER=redis` shares the
same things through Redis instead: frames over Pub/Sub, members and cache
channels in Redis, so the database sees none of it.

Give each server a stable `REVERB_SERVER_ID` if the host name and process
id do not tell them apart. A load balancer needs no sticky sessions: a
client stays on the server its WebSocket reached.

## Origins and limits

| Variable | Default | Purpose |
| :-- | :-- | :-- |
| `REVERB_ALLOWED_ORIGINS` | `*` | Comma-separated host patterns that may connect (`app.example.com,*.example.com`) |
| `REVERB_APP_ACTIVITY_TIMEOUT` | `30` | Seconds of silence before a client pings; the server also pings |
| `REVERB_APP_MAX_MESSAGE_SIZE` | `10000` | The largest message a client may send, in bytes |
| `REVERB_MAX_BUFFERED_BYTES` | `1048576` | How much may wait to be sent to one client; past it the client is closed with `4100` (over capacity) and reconnects after a backoff |
| `REVERB_APP_MAX_CHANNELS_PER_CONNECTION` | `100` | Channels one connection may be subscribed to at once (`0`: no limit); past it `pusher:error` `4300`, the connection stays open |
| `REVERB_APP_CLIENT_EVENTS_PER_SECOND` | `10` | Client events one connection may send per second, as Pusher Channels (`0`: no limit); past it the event is dropped with `pusher:error` `4301` |
| `REVERB_APP_MAX_PRESENCE_MEMBERS` | none | Users one presence channel may hold (Reverb has no limit; `100`, as Pusher Channels documents, is advised for a public application); a new user past it gets `pusher:error` `4300` "Presence channel is full", the connection stays open, and another connection of a member still joins. The count holds across servers and isolates: the Redis state counts and joins in one script, the database state under a lock on the channel (advisory on PostgreSQL, row locks on MySQL and MariaDB, the write lock on SQLite) |
| `REVERB_APP_MAX_PRESENCE_USER_ID_LENGTH` | none | The longest `user_id` of a presence member, in characters (`128` as Pusher Channels is advised); a longer one gets `pusher:error` `4300` |
| `REVERB_APP_MAX_PRESENCE_USER_INFO_BYTES` | none | The largest `user_info` of a presence member, in bytes of JSON (`1024` as Pusher Channels is advised; each member's info goes to every member); a larger one gets `pusher:error` `4300` |
| `REVERB_APP_VALIDATE_CHANNEL_NAMES` | `true` | Channel names follow Pusher's rule: at most 164 characters of `A-Z a-z 0-9 _ - = @ , . ;`; others get `pusher:error` `4300` |
| `REVERB_APP_MAX_CONNECTIONS` | none | Connections the application may have open on this server, every worker isolate counted (Reverb's `max_connections`); past it `pusher:error` `4004` "Application is over connection quota" and the connection is closed before `connection_established` |
| `REVERB_APP_RATE_LIMITING_ENABLED` | `false` | Rate limits each connection's messages, as Reverb's `rate_limiting`: every message counts, `pusher:ping` included; past the limit `pusher:error` `4301` |
| `REVERB_APP_RATE_LIMIT_MAX_ATTEMPTS` | `60` | Messages allowed per window |
| `REVERB_APP_RATE_LIMIT_DECAY_SECONDS` | `60` | The window, from the connection's first message in it |
| `REVERB_APP_RATE_LIMIT_TERMINATE` | `false` | Closes a connection over the limit (code `4301`) instead of only refusing the message |
| `REVERB_DRAIN_SPREAD` | `2s` | At shutdown, Pusher connections close (`1001`) at random moments within this (at most the shutdown timeout), so their clients do not all reconnect at once |
| `BROADCAST_AFTER_COMMIT` | `true` | A broadcast made inside a database transaction is sent when it commits and dropped when it rolls back (`Broadcast.send(..., afterCommit: false)` sends at once) |

Client events (`client-*`, Echo's `whisper`) are forwarded only on private
and presence channels the sender has joined, as Pusher Channels requires.
One whose `data` nests more than 32 levels deep, or holds a number JSON
cannot write (`1e999`), is refused with `pusher:error` `4200`; the
connection stays open.

When a worker isolate crashes, the presence members whose every connection
it held are announced to the remaining subscribers with
`pusher_internal:member_removed` (Echo's `leaving`), as if they had left.
Server-sent event streams get a random `retry:` of 1 to 5 seconds before
they end at shutdown, for the same reason as the drain spread.
`/metrics` counts the refusals in `reverb_rejected_total{reason}`
(`connection_quota`, `rate_limit`, `client_event_rate`, `channel_limit`) and
`reverb_rate_limited_total{app}`; slow clients are in
`realtime_slow_clients_total`. `Channels.private('orders.7')`,
`Channels.presence(...)` and `Channels.encrypted(...)` write the prefixes.

When the coordinator cannot answer (overloaded, or the scaling store is
down) while a client subscribes or leaves, the client gets `pusher:error`
and the connection is closed with `4100` (over capacity), so Echo
reconnects after a backoff; a channel left behind by a failed `leave` is
tried again and logged, and never keeps the connection's other channels
subscribed. A relay that could not start (Redis down) is started again by
the next client.

## Several applications

One server can serve several Pusher applications, as Reverb's
`reverb.apps.apps` does: each has its own key, secret, allowed origins,
connection quota, message size and rate limiting, and the same channel name
in two applications is two channels.

```dart
.withBroadcasting(
  apps: ListAppProvider([
    BroadcastApp(id: '42', key: 'shop-key', secret: env.string('SHOP_SECRET')),
    BroadcastApp(
      id: '43',
      key: 'admin-key',
      secret: env.string('ADMIN_SECRET'),
      allowedOrigins: ['admin.example.com'],
      maxConnections: 200,
    ),
  ]),
)
```

A client connects with its application's key (`/app/shop-key`), and a
backend publishes through `/apps/43/events` signed with that application's
secret; a channel authorization signed by another application is refused
with `4009`. Implement `BroadcastAppProvider` (`byKey`, `byId`) to read the
applications from a table instead. Without `apps:` the server serves the
one application of the `REVERB_APP_*` settings, as before, and that
application keeps its channels and state as they were. `/broadcasting/auth`
signs for the `REVERB_APP_*` application; the others are authorized by
their own backends. Channel names cannot contain `:`, which keeps the
applications apart even with `REVERB_APP_VALIDATE_CHANNEL_NAMES=false`.

With [`daravel_reverb`](https://pub.dev/packages/daravel_reverb),
`.withReverb()` reads the applications from the environment instead:
`REVERB_APPS` holds the entries of Reverb's `config/reverb.php` as JSON
(`app_id`, `key`, `secret`, `allowed_origins`, `max_connections`,
`max_message_size`, `activity_timeout`, `rate_limiting`), served beside the
application of `REVERB_APP_*`; with `REVERB_APPS_PROVIDER=database` they
come from a `reverb_apps` table (`CreateReverbAppsTable`), each row kept 60
seconds in the isolate that read it (`REVERB_APPS_CACHE_TTL`). The config
check refuses duplicate ids or keys and origins that are not host names,
and warns of secrets under 32 bytes.

Each entry or row is read with the rules Reverb's settings imply. Numbers
are whole numbers (`60`, or `60.0` as PHP writes a float), or their text
(`"60"`); `max_message_size` and `activity_timeout` are at least 1;
`max_connections` of 0 or less is no quota. `rate_limiting.enabled` is
`true` or `false`, or what the environment's booleans accept (`1`, `0`,
`"true"`, `"yes"`, `"on"`, `"false"`, `"no"`, `"off"`); when it is on,
`max_attempts` and `decay_seconds` are at least 1. `encryption_master_key`
is base64; the config check warns of one in `REVERB_APPS` that is not 32
bytes (`openssl rand -base64 32`). Reading an entry of `REVERB_APPS` that
breaks a rule stops the boot with a `ConfigException` naming it.

A `reverb_apps` row that breaks a rule, or whose `allowed_origins` or
`rate_limiting` is not JSON, is refused when it is read and kept refused
for `REVERB_APPS_CACHE_TTL`, as a row is kept. The refusal is logged at
`warning` each time the row is read: once per `REVERB_APPS_CACHE_TTL` in
each isolate while its clients keep coming, and once more for each lookup
already reading it. Its clients get `pusher:error` `4100` and are closed
with `4100`, so they reconnect after a backoff and come back once the row
is corrected; the HTTP API answers `403`. A fault of the database itself
(its connection missing or down) is no refusal: the client is closed with
`1011` and the call answered `500`, and the next one reads the table
again.

## A separate WebSocket server

`withBroadcasting()` serves Echo on the HTTP port, which is enough for most
applications. For a WebSocket tier of its own, as Laravel's
`php artisan reverb:start`, add `daravel_reverb` (`dartisan pub:add
reverb`) and run `dartisan reverb:start` beside `dartisan serve`:

```bash
dartisan reverb:start --port=8080 --isolates=4   # REVERB_SERVER_PORT, REVERB_SERVER_ISOLATES
dartisan reverb:restart                         # after a deploy
dartisan reverb:stats                           # connections per isolate, from /metrics
```

`reverb:start` builds the same application but serves only its Pusher
server (`/app/{key}`, `/apps/{id}/*`, under `REVERB_SERVER_PATH` when set),
`/up`, `/up/ready` and `/metrics`: no application route, provider route or
static file. `/broadcasting/auth` stays with the HTTP application
(`REVERB_SERVER_AUTH=app`, Echo's `authEndpoint`) unless
`REVERB_SERVER_AUTH=local`. `--debug` logs every frame within the rate
limit and the size limit, with the `auth` signature, `channel_data`, the
members of presence channels, the `user_data` of a sign-in and secrets
masked, also inside `data` sent as JSON text; it looks 32 levels deep and
shows `[deeper than 32 levels]` for anything deeper, never its value, and
text that is not JSON as its length. The application's `SERVER_EMBED_*` and `APP_PROCESSES` are for
`serve`, not this server.

`reverb:restart` writes a time to the queue's signal store
(`QUEUE_SIGNAL_STORE`, as `queue:restart`); the main isolate of `reverb:start`
reads it every second, waits a random moment within `REVERB_DRAIN_SPREAD`
and restarts the workers one at a time: each closes its connections over
that spread, and the next one follows once the previous one is ready (not
counted as a crash). Clients reconnect with their own backoff. A server
started with `--isolates=1` ends instead, for its process manager to start it
again, as Laravel's does. The signal reaches only the servers that read
the same store: the default `file` store (with the database queue) covers
one machine, so Reverb servers on several machines need a store they all
share (`QUEUE_SIGNAL_STORE=database` or `redis`); with the `process` store
`reverb:restart` reaches nothing, and the server logs a warning when the
queue has no signal store at all. `reverb:stats` reads
`reverb_connections`, `reverb_channels` and `reverb_messages_total` from
the server's `/metrics` (`METRICS_ENABLED=true`; `--url`, `--token`,
`--json`).

## Reverb dashboard

`withReverb()` serves a dashboard at `/reverb` from the HTTP application
(not from `reverb:start`):

```dart
.withReverb() // dashboard: '/reverb'
```

```dart
// bootstrap/policies.dart
gate.define('viewReverb', (user, _) => user is User && user.isAdmin);
```

Its tabs: **Overview** (connections per application and per isolate,
channels by type, messages per second in and out, fan-out p50 and p95),
**Limits** (slow consumers closed with `4100`, messages rate limited with
`4301`, connections and subscriptions refused by reason), **Apps** (id, key,
origins, quota and limits of each application, never its secret) and
**Workers** (connections per worker isolate). A **Restart servers** button
sends `reverb:restart`. The numbers come from `/metrics`: the application's
own when Echo connects to its HTTP port, or, with `reverb:start` apart, the
WebSocket server's at `REVERB_METRICS_URL`
(`http://127.0.0.1:8080/metrics`, with `METRICS_TOKEN` when set; http or
https only, read within 2 seconds, and shown as "Metrics unreachable"
when it does not answer, without the URL or the token). The page
updates over server-sent events (`GET /reverb/api/stream`, every second);
`GET /reverb/api/stats` is what `reverb:stats --json` prints, and
`GET /reverb/api/apps` lists the applications.

Outside `APP_ENV=local` (`testing` too), every route of the dashboard, the
restart included, answers `403` unless `ReverbDashboard.auth` (per request,
for applications without sessions; call it inside `createApp`) or the
`viewReverb` gate allows the request. `middleware:` only runs before that
decision (by default the `web` group when the application has sessions);
`withReverb(dashboard: '')` serves none. The page carries its own
Content-Security-Policy with a fresh nonce, loads nothing from another
origin, and writes every value as text. Pulse's *Reverb* card links to it.
An htmx request for the page (`HX-Request: true`, which an `hx-boost`ed
link sends) gets `204` with `HX-Redirect` to the same URL, so htmx loads it
as a whole page: swapped into another page, it would lose its style, which
is in its head (htmx 1.x and 2.x keep only the body), and under that page's
policy its script would not run.

## Describing channels

`channels.channel()` takes the channel's `type` (`private`, `presence` or
`encrypted`) and the `events` it carries, each with an optional JSON Schema
of its data. They change nothing at run time; tools read them:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#broadcast-describe -->
```dart
channels.channel(
  'orders.{orderId}',
  (user, params) async {
    final {'orderId': orderId} = params;
    final order = await Order.find(int.parse(orderId));
    return order?.userId == user.authIdentifier;
  },
  type: 'private',
  events: [
    BroadcastEventSchema(
      'OrderShipped',
      data: JsonSchema.object({'id': JsonSchema.integer().required()}),
    ),
  ],
);
```
<!-- /include -->

`dartisan route:list --channels` lists them (`--json` for the same as
`ChannelRegistry.describe()`), and `Application.broadcastChannels` gives
the registry to your own tools.

## Testing broadcasts

`Broadcast.fake()` records broadcasts instead of sending them, with the
transaction rules kept: a broadcast made in a transaction that rolls back
is not recorded, as it would not be sent. Laravel tests the same with
`Event::fake()`.

<!-- include: packages/daravel/test/docs/security_examples_test.dart#broadcast-fake -->
```dart
final broadcasts = Broadcast.fake();
await client.post('/orders/7/ship');
broadcasts
  ..assertBroadcasted<OrderShipped>(channel: 'private-orders.7')
  ..assertBroadcasted<OrderShipped>(where: (e) => e.order.id == 7)
  ..assertBroadcastedTimes<OrderShipped>(1)
  ..assertSent('price.updated', channel: 'prices') // Broadcast.send(...)
  ..assertNothingBroadcastedTo('private-admin');
Broadcast.restore();
```
<!-- /include -->

`assertNotBroadcasted<E>()` and `assertNothingBroadcasted()` check the
opposite; `broadcasts.broadcasts` holds every `BroadcastRecord` (event,
channels, data, the connection left out, the event object).

## Watching the server

`/metrics` has, by application: `reverb_connections` (and by worker
isolate), `reverb_channels` (subscriptions by channel type),
`reverb_messages_total` (`direction="in"` from clients, `"out"` to them),
`reverb_fanout_seconds` (how long one frame takes to reach every isolate
and the other servers) and `reverb_rejected_total` (with its `reason`).
Each worker isolate also reports its activity to the coordinator every
`REVERB_PULSE_INGEST_INTERVAL` seconds (15) while it has connections, which
Pulse shows as its *Reverb* card. `PusherServer(observer:)` takes a
`PusherObserver` of your own.

## Capacity

`bench/interop/connections.sh` opens idle Echo connections against the AOT
build, all subscribed to one channel, and times one event reaching every
one of them. With 10 000 connections:

| | Memory (RSS) | One event to all |
| :-- | --: | --: |
| Daravel, 1 isolate | 11 MB idle, 189 MB loaded (about 18 KB per connection) | 0.62 s |
| Daravel, 4 isolates | 12 MB idle, 188 MB loaded | 0.43 s |
| `dart:io` alone (a bare `WebSocket` server) | 7 MB idle, 98 MB loaded (about 9 KB per connection) | 0.63 s |
| Laravel Reverb 1.12 | 54 MB idle, about 21 KB per connection (1 000 connections) | |

About half of each connection is `dart:io`'s own WebSocket. Reverb without
`ext-uv` or `ext-event` stops near 1 000 connections (PHP's
`stream_select`). The WebSocket runs without permessage-deflate, as
Reverb's does: compressing each frame for each connection made the same
event take 7.9 s.

## Verified against the real clients

`bench/interop/run.sh` (Linux and Docker) checks this against the software
it has to work with: `laravel-echo` and `pusher-js` from npm against Daravel
(public, private, `toOthers`, whispers, presence, notifications, cache and
encrypted channels, a refused authorization), two Daravel servers sharing one database, Laravel 12 broadcasting through Daravel with
`pusher/pusher-php-server`, and Daravel broadcasting through Laravel Reverb,
with one or four worker isolates (`ISOLATES=4`).

## Lower level: Daravel's own channels

`Broadcast.publish`, `subscribe` and `pipe` move messages between worker
isolates without the Pusher protocol, for your own WebSocket or SSE routes
([Responses](responses.md#broadcasting-to-every-isolate)).

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `php artisan reverb:start (Laravel Reverb)` | `.withBroadcasting(...) with REVERB_APP_ID / _KEY / _SECRET` | `PusherServer` | The Pusher protocol on the HTTP port; Laravel Echo and pusher-js connect unchanged. |
| `Echo.channel('cache-prices') (Pusher cache channels)` | `Broadcast.send(..., ['cache-prices'], ...)` | `PusherServer.isCacheChannel` | The last event is kept 30 minutes for new subscribers. |
| `Echo.encryptedPrivate('orders.7') with encryption_master_key_base64` | `REVERB_ENCRYPTION_MASTER_KEY_BASE64` | `BroadcastConfig.encryptionMasterKey` | private-encrypted- channels, sealed with libsodium's secretbox. |
| `REVERB_SCALING_ENABLED=true (Reverb with Redis)` | `REVERB_SCALING_ENABLED=true (the database)` | `DatabaseBroadcastRelay` | Frames, presence members (here included) and cache channels span every server; PostgreSQL NOTIFY, MySQL polling. |
