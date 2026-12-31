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
details for a presence channel. As in Laravel an empty answer (`null`, `0`,
`'0'`, an empty text, list or map) admits nobody: the next pattern that
matches is asked. An empty `Set`, or what `where` gives without a match,
counts as an empty list here; in Laravel an empty `Collection` admits. The
details may hold dates, enums and sets. A value without JSON is a `500`, and the
log names the channel and the type of the value. The routes:

| Route | Purpose |
| :-- | :-- |
| `GET /app/{key}` | The WebSocket endpoint Echo connects to (Pusher protocol 7) |
| `POST /broadcasting/auth` | Signs private and presence channels, behind `authMiddleware` (`['auth']` by default) |
| `POST /apps/{id}/events`, `/apps/{id}/batch_events` | Publishing, for Laravel and other Pusher HTTP clients; with `info` (`user_count,subscription_count`) the answer has the counts of the channels |
| `GET /apps/{id}/channels`, `/channels/{channel}`, `/channels/{channel}/users` | Channel information, with `info=user_count,subscription_count` the counts |
| `GET /apps/{id}/connections` | How many connections are subscribed to a channel |
| `POST /apps/{id}/users/{userId}/terminate_connections` | Closes the connections of a user who is on a presence channel, on every server; one that is cut off from Redis at that moment, or from the database for more than a minute where that is the relay, does not hear of it. The client connects again and is authorized anew, as with Reverb, so refuse the user in `/broadcasting/auth` first |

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

### Without a build step (htmx, Alpine)

A page that Daravel renders with htmx or Alpine.js has no bundler to
`import` Echo. It loads the browser builds with script tags instead, from a
CDN at a pinned version or copied into `public/`. It authorizes channels
with the session cookie and the CSRF token, and turns an event into an htmx
request.

`/broadcasting/auth` runs `['auth']` by default, the default guard
(`AUTH_GUARD`, `token`), which suits bearer tokens. A page logged in with a
[session](sessions.md) needs the session, the CSRF check and the session
guard there, as Laravel's `Broadcast::routes()` gives them with its `web`
middleware:

```dart
.withBroadcasting(
  channels: channelRoutes,
  authMiddleware: ['web', 'auth:web'],
)
```

`auth:web` also makes `web` the guard of the request, so the channel
callbacks and `Auth.id()` see the session's user (plain `auth` does with
`AUTH_GUARD=web`).

The layout ([Responses](responses.md#layouts-and-components)) puts the
application key, the CSRF token and the user's id in meta tags, and loads
the scripts in order: Pusher, Echo, the page's own `echo.js`, then htmx and
Alpine. The `integrity` hashes are those of the versions named, and change
with them:

<!-- include: packages/daravel_session/test/echo_no_build_test.dart#echo-layout -->
```dart
const String cdn = 'https://cdn.jsdelivr.net/npm';

/// What `echo.js` reads: the public key of the application, the CSRF token
/// of the session and the user's id. For the layout's `head`.
Future<List<Object?>> echoMeta(Request request) async => [
  meta(name: 'reverb-key', content: env('REVERB_APP_KEY')),
  meta(name: 'csrf-token', content: request.session.token),
  meta(name: 'user-id', content: '${await Auth.id()}'),
];

/// The scripts, after the page's content, in this order: Echo needs
/// `window.Pusher`, `echo.js` needs both, and Alpine starts once
/// `window.Echo` is there.
List<Object?> echoScripts() => [
  script(
    src: '$cdn/pusher-js@8.6.0/dist/web/pusher.min.js',
    integrity: 'sha384-yz6oLe92Sren05O3WPhu8DK05E9PEkh7kTQJ819acmwKwcCMwJXGu9Kta5wYhfaJ',
    crossorigin: 'anonymous',
  ),
  script(
    src: '$cdn/laravel-echo@2.6.3/dist/echo.iife.js',
    integrity: 'sha384-vcnRnwaK69JM9Rnaqb99zix6y3Do2m7sQtvqCWlS1Ky6CukP9rmdEYMmhLhRHDvt',
    crossorigin: 'anonymous',
  ),
  // public/js/echo.js, served by withStatic('public', prefix: '/assets').
  script(src: asset('js/echo.js')),
  script(
    src: '$cdn/htmx.org@2.0.11/dist/htmx.min.js',
    integrity: 'sha384-2OatzQy1H+Zd/IIrjr1TcuDGqLXeHhbooAyJY1KdQMKnr4LZ22k31GBLdYKHmVjg',
    crossorigin: 'anonymous',
  ),
  script(
    src: '$cdn/alpinejs@3.17.6/dist/cdn.min.js',
    defer: true,
    integrity: 'sha384-xIMl+lkjsDN8G/RIDBscY4bn6EwDgUiYfxXAt02gtaARqjJCvekwd9j1fMnY6n5x',
    crossorigin: 'anonymous',
  ),
];
```
<!-- /include -->

`public/js/echo.js`, served with `withStatic('public', prefix: '/assets')`
([Static files](responses.md#static-files)), connects to the host that
served the page:

<!-- echo-no-build-js -->
```js
const meta = (name) => document.querySelector(`meta[name="${name}"]`).content;
const secure = location.protocol === 'https:';

// The browser build of laravel-echo is a module object: the class is its
// default export.
window.Echo = new Echo.default({
  broadcaster: 'reverb',
  key: meta('reverb-key'),
  wsHost: location.hostname,
  wsPort: Number(location.port) || 80,
  wssPort: Number(location.port) || 443,
  forceTLS: secure,
  enabledTransports: ['ws', 'wss'],
  // The session cookie goes along; the token passes the CSRF check.
  authEndpoint: '/broadcasting/auth',
  auth: { headers: { 'X-CSRF-TOKEN': meta('csrf-token') } },
});

// Echo adds X-Socket-ID to axios, jQuery and Turbo requests, not htmx's:
// toOthers() needs it on the requests that broadcast.
document.addEventListener('htmx:configRequest', (event) => {
  event.detail.headers['X-Socket-ID'] = Echo.socketId();
});

// A private channel: on an event, htmx fetches the row it names, and the
// response swaps itself in (hx-swap-oob).
Echo.private(`inbox.${meta('user-id')}`).listen('MessageReceived', (e) => {
  htmx.ajax('GET', `/inbox/conversations/${e.conversationId}/row`, {
    swap: 'none',
  });
});
```
<!-- /echo-no-build-js -->

`new Echo(...)` throws here: `laravel-echo`'s `echo.iife.js` is a module
object, so the class is `Echo.default`. Echo finds Pusher as `window.Pusher`.
It adds `X-Socket-ID` to the requests of axios, jQuery and Turbo but not of
htmx, so the `htmx:configRequest` listener adds it, and `toOthers()` then
leaves out the tab that sent the request. A presence channel suits Alpine,
which keeps the members in its state:

```html
<ul x-data="{ users: [] }"
    x-init="Echo.join('lobby')
      .here((list) => users = list)
      .joining((user) => users.push(user))
      .leaving((user) => users = users.filter((u) => u.id !== user.id))">
  <template x-for="user in users" :key="user.id">
    <li x-text="user.name"></li>
  </template>
</ul>
```

On the server, the channels authorize the user of the session. The event
carries only the conversation's id, and the row comes from a route of its
own: its query checks the user as any page does, and no HTML crosses the
socket, whose messages Pusher caps at 10 KB. Because of `hx-swap-oob`, htmx
replaces the element with that id wherever it is on the page, whatever
`target` the request had:

<!-- include: packages/daravel_session/test/echo_no_build_test.dart#echo-server -->
```dart
// routes/channels.dart: the user's own inbox, and a presence channel.
void channelRoutes(ChannelRegistry channels) {
  channels.channel(
    'inbox.{userId}',
    (user, params) => '${user.authIdentifier}' == params['userId'],
  );
  channels.channel(
    'lobby',
    (user, _) => user is User ? {'id': user.id, 'name': user.name} : false,
  );
}

/// Broadcast when a message arrives: the id only, and the page asks for
/// the row.
final class MessageReceived with ShouldBroadcast {
  MessageReceived(this.conversation);
  final Conversation conversation;

  @override
  List<String> broadcastOn() => [
    Channels.private('inbox.${conversation.userId}'),
  ];

  @override
  Map<String, Object?> broadcastWith() => {'conversationId': conversation.id};
}

/// One row of the inbox. With [oob], htmx swaps it in wherever the row
/// with its id is, whatever the request's target.
Element conversationRow(Conversation conversation, {bool oob = false}) => tr(
  id: 'conv-${conversation.id}',
  attributes: {'hx-swap-oob': oob ? 'true' : null},
  [
    td([conversation.title]),
    td(classes: 'last', [conversation.lastMessage ?? '']),
  ],
);

/// The user's conversation [id], or a 404 for anyone else's.
Future<Conversation> ownConversation(Request request) async =>
    await Conversation.query()
        .where('user_id', await Auth.id())
        .where('id', request.param<int>('id'))
        .first() ??
    (throw const HttpException(404, 'Not Found'));

void webRoutes(Router router) {
  router.group((router) {
    router.get('/inbox', (request) async {
      final conversations = await Conversation.query()
          .where('user_id', await Auth.id())
          .orderBy('id')
          .get();
      return document(
        title: 'Inbox',
        head: await echoMeta(request),
        // htmx sends the token with its own requests too.
        bodyAttributes: {
          'hx-headers': jsonEncode({'X-CSRF-TOKEN': request.session.token}),
        },
        [
          table([
            tbody(id: 'inbox', [
              for (final conversation in conversations)
                conversationRow(conversation),
            ]),
          ]),
          // The presence list of the guide, the Alpine HTML above.
          raw(presenceList),
          ...echoScripts(),
        ],
      );
    });

    // What the event makes htmx fetch: the row, swapped in out of band.
    router.get(
      '/inbox/conversations/{id}/row',
      (request) async =>
          conversationRow(await ownConversation(request), oob: true),
    );

    // A new message: stored, then broadcast to the inbox of its user.
    router.post('/inbox/conversations/{id}/messages', (request) async {
      final conversation = await ownConversation(request);
      await conversation.update({
        'last_message': await request.input<String>('body'),
      });
      await Broadcast.event(MessageReceived(conversation).toOthers());
      return Response.noContent();
    });
  }, middleware: ['auth:web']);
}
```
<!-- /include -->

`packages/daravel_session/test/echo_no_build_test.dart` serves this page,
with the `echo.js` above as it is written here. It was also run in headless
Chromium with the versions named. The private channel was authorized
through the session and the CSRF token, and another user's was refused. An
event swapped the row in. A message sent through htmx did not come back to
the tab that sent it (`toOthers()`). The presence list followed a second
user who joined and left.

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
request cannot be replayed (Laravel Reverb 1.15 has the same limit).

## Cache and encrypted channels

A channel whose name starts with `cache-` (or `private-cache-`,
`presence-cache-`) keeps its last event for 30 minutes, as Pusher Channels
does: a client that subscribes later gets it right after
`subscription_succeeded`, or `pusher:cache_miss` when there is none. Events
sent while it subscribes follow in their order; one sent at the very moment
the last event is read may come twice, as the last event and by itself.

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

The same key works with `BROADCAST_CONNECTION=reverb`, and with `pusher` as
`PUSHER_ENCRYPTION_MASTER_KEY_BASE64`: Laravel (with
`encryption_master_key_base64`) and Daravel encrypt the same way.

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
query ten times a second each. An event sent inside a transaction
(`afterCommit: false`) reaches the other servers when the transaction
commits, up to a minute after events that were sent later. An event stays in
the table for at least a minute after it could be read, so a server that reads
nothing for longer than that (a stalled process, a database it cannot reach)
misses events. The applications of `REVERB_APPS`, of the `reverb_apps` table
and of `withBroadcasting(apps:)` are shared between the servers in the same way
([Several applications](#several-applications)).

`CreateBroadcastingTables` makes its tables on `REVERB_SCALING_CONNECTION`;
the `migrations` table stays on the default connection. A rollback drops there
only the tables that are empty. One with rows stays, and the log names it, the
connection and the statement that drops it. An application that ran the
migration before it chose the connection has the tables on the default one and
the migration recorded as run, so `migrate` has nothing to do, and the log
says that the tables are missing. Run `delete from migrations where migration
= '0001_01_01_000003_create_broadcasting_tables'` on the default connection,
then `dartisan migrate`. The old tables stay until you drop them.

What one server sends to a channel, one event after the other, arrives in that
order on every server. Between events of different servers there is no order,
and Pusher Channels promises none either: a server hands its own events to its
clients at once and reads those of the others a moment later, so two clients
can get the same two events the other way round. Where the order matters, send a
number or the state itself with the event. Of a user who leaves on one server
and joins on another at the same moment, clients hear in that order through
Redis. With the database, and on channels with
`REVERB_APP_MAX_PRESENCE_MEMBERS`, it can be the other way round until the
members are compared (below).

Presence members are shared too, unlike Reverb, whose `here` lists only
the members on the same server: `here`, `member_added` (once per user,
whichever server the user's tabs are on) and the HTTP API's `channels`,
`channel` and `users` answer for the whole cluster, and so does the last
event of a cache channel. Each worker isolate of each server sends a
heartbeat every ten seconds. The members of one silent for 30 seconds (it
crashed) stop counting. Within two minutes another server deletes them, and
the clients of every server get `member_removed` for each user who has no
connection elsewhere; a worker respawned under the same name does the same as
it starts. After an outage of the database or Redis no server takes another
one for dead before it has sent heartbeats of its own for 30 seconds. A
connection that subscribes again to a channel it is on is still one member.

A server can be silent and live after all: its process stalled, or it could not
reach the database. When another server has deleted its members, it notices with
its next heartbeat, within ten seconds of being back, and writes down again
those who are still connected. The clients of the other servers get
`member_added` for them. They also get it, within ten more seconds, for a user
they were told had left because the connection on the silent server did not
count. The members come back in the same way after Redis lost its data. When it
lost only some of them, as when one node of a Redis Cluster did, the servers
that wrote those see it as they compare. On a cluster a join can look at the
heartbeat of its server in the same step only with a hash tag in `REDIS_PREFIX`
(`{app}-`), which keeps all keys of the application on one node. Without one, a
server that writes a member right after Redis lost its heartbeat, and is killed
before it sends the next, leaves a member behind until somebody joins the
channel or asks for its members.

`member_added` and `member_removed` tell a client what changed, and one of them
can be missing: a server loses its connection to Redis for a moment, or is
killed after it wrote a member to the database and before it told the others.
So each worker isolate compares the members of the presence channels it has
clients on with what it told each client, every `REVERB_SCALING_RECONCILE`
(`30s`, `0` for never) and as soon as its connection to Redis is back. A client
that shows something else gets the `member_added` or `member_removed` it is
missing, the others get nothing. The isolate reads up to 100 channels at once,
with up to 10,000 members together or one larger channel, for all its clients on
them, and spreads the reads over that time; with more than 3,000 such channels,
or 300,000 members on them, a round takes longer. It compares who is there: a
`user_info` that changed is not sent again. After Redis lost its data it waits
for four heartbeats, in which the servers write their members down again.

The list a client gets as it subscribes (`here`) and `users` of the HTTP API are
read from the shared state. Use the events to keep a list on the screen up to
date, and ask the server where something depends on who is there.

A server that stops takes its members with it: it waits for its connections
to close (`REVERB_DRAIN_SPREAD`) before it closes Redis or the database, so
the clients on the other servers get `member_removed` for each. One that is
killed, or whose Redis or database is down as it stops, cannot: its members
are deleted by another server as above, and until then a client already on the
channel shows them. The wait ends 10 seconds before
`SHUTDOWN_TIMEOUT` does, or at half of it when that is later, which leaves
Redis and the database the time to close: keep `REVERB_DRAIN_SPREAD` well
below that.

With [daravel_redis](redis.md), `REVERB_SCALING_DRIVER=redis` shares the
same things through Redis instead: frames over Pub/Sub, members and cache
channels in Redis, so the database sees none of it. While a server has lost the
connection on which it hears the others, a client that subscribes to a presence
channel there waits until it is back, for up to five seconds.

Give each server a stable `REVERB_SERVER_ID` if the host name and process
id do not tell them apart. A load balancer needs no sticky sessions: a
client stays on the server its WebSocket reached.

## Origins and limits

| Variable | Default | Purpose |
| :-- | :-- | :-- |
| `REVERB_ALLOWED_ORIGINS` | `*` | Comma-separated host patterns that may connect (`app.example.com,*.example.com`), in any case; one with a port (`app.example.com:8443`) allows that port only, one without allows every port |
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
On a presence channel the others also get the `user_id` the sender joined
with, which it cannot choose itself (`metadata.user_id` in pusher-js).
One for a channel the sender has not joined is refused with `pusher:error`
`4009`, and one for a public channel is dropped. One whose `data` nests more than 32 levels deep, or holds a number JSON
cannot write (`1e999`), is refused with `pusher:error` `4200`; the
connection stays open.

A refused subscription (a limit above, a signature that is wrong) is told to
its channel as well: after `pusher:error`, which names no channel, comes
`pusher:subscription_error` with `type` (`LimitReached`, `AuthError` or
`SubscriptionError`), `error` and `status`, the code. Echo hands it to
`.error()`:

```js
Echo.join('room').error((e) => { /* e.type === 'LimitReached' */ });
```

Rate limiting is the exception: a message past it is refused unread, so a
subscription among them gets `pusher:error` `4301` and nothing that names its
channel.

When a worker isolate crashes, the presence members whose every connection
it held are announced to the remaining subscribers with
`pusher_internal:member_removed` (Echo's `leaving`), as if they had left.
Server-sent event streams get a random `retry:` of 1 to 5 seconds before
they end at shutdown, for the same reason as the drain spread.
`/metrics` counts the refusals in `reverb_rejected_total{reason}`
(`connection_quota`, `rate_limit`, `client_event_rate`, `channel_limit`,
`presence_limit`, `presence_user`) and `reverb_rate_limited_total{app}`; slow clients are in
`realtime_slow_clients_total`. `Channels.private('orders.7')`,
`Channels.presence(...)` and `Channels.encrypted(...)` write the prefixes.

When the coordinator cannot answer (overloaded, or the scaling store is
down) while a client subscribes or leaves, the client gets `pusher:error`
and the connection is closed with `4100` (over capacity), so Echo
reconnects after a backoff; a channel left behind by a failed `leave` is
tried again and logged, and never keeps the connection's other channels
subscribed. When the second try fails too, the `database` driver removes the
member with the next heartbeat that reaches the database. The same happens when the store does not answer (it waits for a
lock, or hangs): after 30 seconds, or as soon as more than
`REVERB_MAX_BUFFERED_BYTES` of the channel's events wait for the
subscription; for an unsubscribe or a client event, 30 seconds after the
client sent something else. A client that goes away meanwhile is let go at
once. A relay that could not start (Redis or the database down) is started
again by the next client; while a start hangs, clients are refused with
`4100` once it has taken 30 seconds.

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
come from a `reverb_apps` table (add `const CreateReverbAppsTable()` to
`bootstrap/migrations.dart` and migrate), each row kept 60 seconds in the
isolate that read it (`REVERB_APPS_CACHE_TTL`). The config
check refuses duplicate ids or keys and origins that are not host names,
and warns of secrets under 32 bytes.

Each entry or row is read with the rules Reverb's settings imply. Numbers
are whole numbers (`60`, or `60.0` as PHP writes a float), or their text
(`"60"`); `max_message_size` and `activity_timeout` are at least 1;
`max_connections` of 0 or less is no quota. An application's
`max_message_size` may be above `REVERB_APP_MAX_MESSAGE_SIZE`. A message
above its application's limit is answered with `pusher:error` `4200`; one
above the setting as well closes the connection with `1009` (with
`REVERB_APPS`, one above the largest limit of all). `rate_limiting.enabled` is
`true` or `false`, or what the environment's booleans accept (`1`, `0`,
`"true"`, `"yes"`, `"on"`, `"false"`, `"no"`, `"off"`), and so is
`terminate_on_limit`; when it is on, `max_attempts` and `decay_seconds` are
at least 1. `rate_limiting` itself is an object, or none (left out, `null`,
`false`, `0`, an empty text or `[]`): `true` or another number breaks the
rules rather than leave the application without a limit. `encryption_master_key` is
base64; the config check warns of one in `REVERB_APPS` that is not 32
bytes (`openssl rand -base64 32`). It is stored with the application only:
Daravel's own broadcasts and `/broadcasting/auth` use
`REVERB_ENCRYPTION_MASTER_KEY_BASE64`, and the application's backend
encrypts with the key in its own configuration. Reading an entry of `REVERB_APPS` that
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
WebSocket server's once `REVERB_METRICS_URL` names it (such as
`http://127.0.0.1:8080/metrics`, with `METRICS_TOKEN` when set; http or
https only, read within 2 seconds, and shown as "Metrics unreachable"
when it does not answer, without the URL or the token). The page
updates over server-sent events (`GET /reverb/api/stream`, every second);
`GET /reverb/api/stats` is what `reverb:stats --json` prints, and
`GET /reverb/api/apps` lists the applications that the WebSocket endpoint
of this application serves, as the **Apps** tab does. Of a table it lists
the first 500 rows, and says in `note` when there are more; a provider of
your own
(`"provider": "custom"`) finds applications but cannot list them.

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
one of them. With 10 000 connections, measured with 1.11 in October 2026
(a server of 1.36 idles at about 23 MB):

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
