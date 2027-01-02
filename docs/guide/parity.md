<!-- GENERATED from parity.yaml by tool/docs/generate.dart. -->

# Laravel ⇄ Daravel parity

Laravel 12.x on the left, Daravel 1.x on the right. Every Daravel symbol below is checked against the source by `packages/daravel/test/parity_test.dart`, so this table cannot drift from the code. **async** marks calls you `await`.

## Routing

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `Route::get($uri, $action)` | `router.get(path, handler)` |  |
| `Route::post / put / patch / delete` | `router.post / put / patch / delete` |  |
| `Route::match($methods, ...)` | `router.match(methods, path, handler)` |  |
| `Route::any(...)` | `router.any(path, handler)` |  |
| `Route::redirect($from, $to)` | `router.redirect(from, to)` |  |
| `Route::fallback(...)` | `router.fallback(handler)` |  |
| `Route::middleware(...)->prefix(...)->group(...)` | `router.group((r) {...}, prefix:, middleware:)` |  |
| `Route::middleware('api')->prefix('api')->group(base_path('routes/api.php'))` | `withRouting(api: apiRoutes)` | api: routes are mounted under apiPrefix ('/api') and run the api middleware group when the application registers one, as withRouting's buildRoutingCallback does; apiMiddleware: names another list (const [] for none). web: routes run the web group the same way, with webMiddleware:, unless they name the group or its middleware themselves (then none is mounted, as before 1.29). |
| `Route::apiResource('photos', PhotoController::class)` | `router.apiResource('photos', PhotoController())` |  |
| `Route::resource(...)` | `router.resource(name, controller)` |  |
| `->name('users.show')` | `.name('users.show')` |  |
| `->middleware(['auth'])` | `.middleware(const ['auth'])` |  |
| `->middleware(['auth:sanctum', 'throttle:login', 'can:update,post'])` | `.middleware([Mw.auth(['token']), Mw.throttle('login'), Mw.can('update', ['post'])])` | Each Mw token is the alias string, so tokens and strings mix in one list. |
| `TrimStrings ($except: current_password, password, password_confirmation)` | `TrimStringsMiddleware(except: {...TrimStringsMiddleware.defaultExcept, 'pin'})` | except names dotted paths (user.password), as TransformsRequest::cleanArray passes them. |
| `->where('id', '[0-9]+') / ->whereNumber('id')` | `.where('id', r'\d+') / .whereNumber('id')` |  |
| `->whereUuid('id')` | `.whereUuid('id')` |  |
| `public function store(StorePostRequest $request)` | `.validates(const StorePostRequest())` | Validated before the handler; read with request.validated(). |
| `$request->validated()` | `request.validated()` |  |
| `(none in core; third-party packages)` | `.idempotent()` | Daravel only: a request repeated with the same Idempotency-Key gets the first answer and does not run again. |
| `(Scribe / Scramble response annotations)` | `.returns(schema, name:, shape:)` | Used by dartisan openapi:generate. |
| `route('users.show', ['id' => 1])` | `router.url('users.show', {'id': 1})` |  |
| `route('users.show', $user) (names checked by the IDE plugin)` | `Routes.usersShow(user: user), written by dartisan names:sync` | names:sync boots the application for inspection (Application.bootForInspection): no connection, nothing sent. |

## Requests & responses

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `$request->validate($rules)` | `await request.validate(rules)` | **async** |
| `$request->all()` | `await request.all()` | **async** |
| `$request->input('a.b')` | `await request.input<T>('a.b')` | **async** |
| `$request->json() (json_decode depth 512)` | `request.jsonMaxDepth (HTTP_JSON_MAX_DEPTH, 512)` | As PHP's json_decode $depth: 511 nested levels are read, 512 or deeper are no input (not a 400). Counted on the bytes before decoding, so a body that deep is no input even when it is malformed too. Any other malformed JSON body stays a 400, where Laravel reads no input: a deliberate difference. |
| `$request->merge([...])` | `await request.merge({...})` | **async** |
| `$request->replace([...])` | `request.replace({...})` |  |
| `$request->has('key')` | `await request.has('key')` | **async** |
| `$request->integer('page', 1)` | `await request.integer('page', 1)` | **async** |
| `$request->boolean('remember')` | `await request.boolean('remember')` | **async** |
| `$request->float('price') / ->string('name')` | `await request.float('price') / .string('name')` | **async** |
| `$request->query('page')` | `request.query['page']` |  |
| `$request->query() (ids[]=1&ids[]=2)` | `request.queryInput` | Brackets build lists and maps, as PHP parse_str. |
| `$request->query->getInt('page', 1)` | `request.queryInt('page', 1) / queryDouble / queryBool / queryString` | Synchronous: the query string is in memory. |
| `$request->header('x-id')` | `request.header('x-id')` |  |
| `$request->file('avatar') / hasFile('avatar')` | `await request.file('avatar') / hasFile('avatar')` | **async**; Multipart bodies stream to temporary files. |
| `$file->store('avatars', 'public') / storeAs(...)` | `await file.store('avatars', disk: 'public')` | **async** |
| `UploadedFile::fake()->image('a.png')` | `UploadedFile.fake.image('a.png')` |  |
| `$request->bearerToken()` | `request.bearerToken()` |  |
| `$request->ip()` | `request.ip` |  |
| `$request->url()` | `request.url` |  |
| `$request->fullUrl() / fullUrlWithQuery([...]) / fullUrlWithoutQuery([...])` | `request.fullUrl / fullUrlWithQuery({...}) / fullUrlWithoutQuery([...])` | fullUrl keeps the query string in the order the client sent it (escapes of characters that need none decoded, as Dart's Uri reads it), where Laravel sorts it by key and encodes it again; the other two encode it as http_build_query. |
| `$middleware->trustProxies(at: '*', headers: Request::HEADER_X_FORWARDED_AWS_ELB)` | `middleware.trustProxies(at: '*', headers: TrustProxiesMiddleware.awsElbHeaders)` | Or TRUSTED_PROXIES / TRUSTED_HEADERS; X-Forwarded-Prefix and the Forwarded header are not read. X-Forwarded-For hops are read as Laravel reads them; request.ips lists every hop that is an address in forwarding order, trusted proxies and the peer included, where Laravel's ips() leaves out the trusted ones and starts from the nearest. An IPv4-mapped address meets ranges as its IPv4 host, where Laravel also matches it against IPv6 ranges and never matches an IPv4 peer against a mapped range. |
| `$request->route('id')` | `request.param<int>('id')` |  |
| `(none)` | `request.param<PostId>('post', parse: PostId.parse); .withIds((ids) => ids.register<PostId>('post', PostId.parse))` | Daravel-only, opt-in: typed id parsers by route parameter name (bootstrap/ids.dart); a parser that throws answers 404. |
| `$request->expectsJson()` | `request.expectsJson` |  |
| `$request->wantsJson()` | `request.wantsJson` |  |
| `$request->cookie('theme') / ->cookies->all()` | `request.cookie('theme') / request.cookies` | Decoded like $_COOKIE; EncryptCookies is not applied. |
| `response(...)->withCookie(cookie('theme', 'dark', 60))` | `response.withCookie('theme', 'dark', maxAge: 60.minutes)` | Same Set-Cookie text as Laravel's. |
| `response(...)->withoutCookie('theme') / Cookie::forget('theme')` | `response.withoutCookie('theme')` |  |
| `response()->json($data, $status)` | `Response.json(data, status: status)` | phpCompatible: true writes json_encode's bytes (\/, \u escapes, [] for an empty map). |
| `Blade views ({{ $name }}, {!! $html !!})` | `div([user.name]) / raw(html) from package:daravel/html.dart` | Typed builder, escaped by default; a separate import. |
| `e($value)` | `escapeHtml(value)` | Same entities as htmlspecialchars with ENT_QUOTES; exported by package:daravel/daravel.dart and package:daravel/html.dart. |
| `response()->noContent()` | `Response.noContent()` |  |
| `redirect($to)` | `Response.redirect(to)` |  |
| `response()->streamDownload(...)` | `Response.stream(...)` |  |
| `response()->streamJson(['data' => $generator])` | `Response.streamJson(stream, wrap: 'data')` | One JSON array written as the items arrive, the bytes of `Response.json` for the collected list; `phpCompatible: true` for `json_encode()` bytes. |
| `response()->eventStream(fn () => ...)` | `Response.sse(stream)` | Same frames and `</stream>` end event; adds heartbeats and ends on shutdown. |
| `new StreamedEvent(event: 'tick', data: $data)` | `SseEvent(data, event: 'tick')` |  |
| `A custom WebSocket endpoint (outside Reverb channels)` | `router.ws('/ws/x', (socket, request) {...})` | A plain WebSocket after the route's middleware; Reverb and Pusher channels are under Broadcasting. |
| `abort(404, $message)` | `abort(404, message)` | Without a message the JSON message is empty, as in Laravel. |
| `APP_DEBUG=true error page (Ignition)` | `APP_DEBUG=true error page` | For a browser: the exception, the frames with the source around each line, the request (sensitive headers and query values masked), the route, the request's queries, the application, the solutions, and Copy as Markdown. Other clients get JSON with exception, error, trace, file, line and frames (a route that was not found: solutions); the request, the queries and the application are on the page only. Nothing of it without APP_DEBUG. |
| `Spatie\Ignition ProvidesSolution / solution providers` | `ProvidesSolution / exceptions.solution<T>((error, request) => [Solution(...)])` | Built in: a missing container binding, a missing table (dartisan migrate). |
| `class StoreUserRequest extends FormRequest` | `final class StoreUserRequest extends FormRequest` |  |

## Mail and notifications

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `Mail::to($user)->send(new OrderShipped($order))` | `await Mail.to(user).send(OrderShipped(order))` | **async** |
| `class OrderShipped extends Mailable (envelope, content, attachments)` | `final class OrderShipped extends Mailable` |  |
| `<img src="{{ $message->embed($pathToImage) }}">` | `'<img src="${embed(MailAttachment.file(path))}">'` | Called in content(). |
| `Mail::to($user)->queue(new OrderShipped) / later($delay, ...)` | `await Mail.to(user).queue(OrderShipped()) / later(delay, ...)` | **async**; Rendered when queued; the job carries the message. |
| `class OrderShipped extends Mailable implements ShouldQueue` | `final class OrderShipped extends Mailable with ShouldQueue` | Also for notifications. |
| `Mail::fake(); Mail::assertSent(OrderShipped::class)` | `final mail = Mail.fake(); mail.assertSent<OrderShipped>()` |  |
| `MAIL_MAILER=smtp / log / array` | `MAIL_MAILER=smtp / log / array` | Same keys as config/mail.php; MAIL_ENCRYPTION from Laravel 10 is read too. |
| `$user->notify(new InvoicePaid($invoice))` | `await user.notify(InvoicePaid(invoice))` | **async** |
| `Notification::send($users, new InvoicePaid)` | `await Notifications.send(users, InvoicePaid())` | **async**; Notifications, plural: Notification is the base class. |
| `Notification::route('mail', $address)->notify(...)` | `Notifications.route('mail', address).notify(...)` |  |
| `(new MailMessage)->line()->action()` | `NotificationMail().line().action()` |  |
| `$user->unreadNotifications / markAsRead()` | `user.notifications(unreadOnly: true) / Notifications.markAsRead(user)` | **async** |
| `php artisan make:notifications-table` | `CreateNotificationsTable()` | Laravel's table; created only when missing. |
| `new Content(markdown: 'mail.orders.shipped')` | `MailContent(markdown: '...')` | Markdown in Dart, not a Blade view; Laravel's default theme, inlined. |
| `<x-mail::button :url="$url" color="success">` | `mailButton(label, url, color: 'success')` | The <x-mail::button> and <x-mail::panel> tags work in the markdown too. |
| `php artisan vendor:publish --tag=laravel-mail (theme CSS)` | `.withMailTheme((theme) => theme.copyWith(primary: '#4f46e5'))` |  |
| `via() => ['broadcast'] (BroadcastNotificationCreated)` | `via() => ['broadcast']` | Same event, data and channel (private-App.Models.User.1): Echo's .notification() receives it. |

## Broadcasting

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `php artisan reverb:start (Laravel Reverb)` | `.withBroadcasting(...) with REVERB_APP_ID / _KEY / _SECRET` | The Pusher protocol on the HTTP port; Laravel Echo and pusher-js connect unchanged. |
| `php artisan reverb:start --host= --port= --debug` | `dartisan reverb:start [--host] [--port] [--path] [--isolates] [--debug] (daravel_reverb)` | The Pusher server in a process of its own: broadcasting, /up and /metrics only, in worker isolates; --debug logs frames with signatures masked. |
| `php artisan reverb:restart` | `dartisan reverb:restart (daravel_reverb)` | Each isolate closes its connections over REVERB_DRAIN_SPREAD and is spawned again. |
| `(none)` | `.withReverb() /reverb dashboard + Gate.define('viewReverb', ...) or ReverbDashboard.auth((request) => ...)` | Daravel-only (Laravel Reverb has no dashboard): open in APP_ENV=local only, 403 elsewhere unless the callback or the gate allows; middleware never opens it. |
| `(none)` | `createApp()..serveBroadcastingOnly(path: '/ws', auth: false, debug: false)` | Daravel-only: the same application serving only its Pusher server, /up, /up/ready and /metrics (what reverb:start runs); app.router keeps every route. |
| `(none)` | `await app.restart()` | Daravel-only: drain and start again; a supervisor worker is spawned again at once, not counted as a crash. |
| `config/reverb.php 'apps' => ['apps' => [...]] from .env` | `.withReverb() with REVERB_APPS (JSON) or REVERB_APPS_PROVIDER=database (daravel_reverb)` | The entries of config/reverb.php as JSON, or a reverb_apps table read per key and cached 60 s. |
| `Echo.private('orders.42').listen('OrderShipped', cb) (laravel-echo)` | `Echo.reverb(key:, host:, auth: EchoAuth.bearer(...)).private('orders.42').listen('OrderShipped', cb) (daravel_reverb_client)` | Dart and Flutter (VM, mobile, desktop, web) against Laravel Reverb or Daravel; Echo's event names, whispers, notifications. |
| `Echo.join('room').here(cb).joining(cb).leaving(cb)` | `echo.join('room')..here(cb)..joining(cb)..leaving(cb)` | Presence members, one join per user. |
| `Echo.encryptedPrivate('chat.9')` | `echo.encryptedPrivate('chat.9')` | Opened with the shared_secret of /broadcasting/auth, as pusher-js. |
| `Broadcast::channel('orders.{id}', fn ($user, $id) => ...)` | `channels.channel('orders.{id}', (user, p) => ...)` | routes/channels.php: false refuses, true admits, a map is the presence member. |
| `(none)` | `channels.channel('orders.{id}', ..., type: 'private', events: [BroadcastEventSchema('OrderShipped', data: ...)])` | Daravel-only: channel type and event schemas for tools; dartisan route:list --channels. |
| `config/reverb.php 'apps' => ['apps' => [...]] (Reverb)` | `.withBroadcasting(apps: ListAppProvider([BroadcastApp(id:, key:, secret:), ...]))` | Several Pusher applications on one server, each with its own secret, origins and limits; their channels are apart. |
| `(none; Event::fake() for ShouldBroadcast events)` | `final broadcasts = Broadcast.fake(); broadcasts.assertBroadcasted<OrderShipped>(channel: 'private-orders.7')` | Daravel-only: records what would be sent (a broadcast rolled back with its transaction is not), with assertBroadcastedTimes, assertSent, assertNothingBroadcastedTo. |
| `Reverb's Pulse recorders (reverb_connections, reverb_messages)` | `/metrics reverb_connections, reverb_channels, reverb_messages_total, reverb_fanout_seconds; Pulse's Reverb card` | REVERB_PULSE_INGEST_INTERVAL as Reverb; reported only while the isolate has connections. |
| `class OrderShipped implements ShouldBroadcast` | `final class OrderShipped with ShouldBroadcast` | broadcastWith says what to send (no reflection); broadcast when dispatched. |
| `broadcast(new OrderShipped($order))->toOthers()` | `await Broadcast.event(OrderShipped(order).toOthers())` | **async** |
| `BROADCAST_CONNECTION=reverb / pusher / log / null` | `BROADCAST_CONNECTION=daravel / reverb / pusher / log / null` | **async**; daravel: this server; reverb and pusher: their HTTP API, signed as pusher-php-server. |
| `Pusher HTTP API (POST /apps/{id}/events)` | `the same endpoints, signatures checked` | **async**; Laravel broadcasts through Daravel with BROADCAST_CONNECTION=reverb. |
| `Echo.channel('cache-prices') (Pusher cache channels)` | `Broadcast.send(..., ['cache-prices'], ...)` | The last event is kept 30 minutes for new subscribers. |
| `Echo.encryptedPrivate('orders.7') with encryption_master_key_base64` | `REVERB_ENCRYPTION_MASTER_KEY_BASE64` | private-encrypted- channels, sealed with libsodium's secretbox. |
| `REVERB_SCALING_ENABLED=true (Reverb with Redis)` | `REVERB_SCALING_ENABLED=true (the database)` | Frames, presence members (here included) and cache channels span every server; PostgreSQL NOTIFY, MySQL polling. |
| `(Reverb's internal pub/sub)` | `await Broadcast.publish('orders.7', data)` | **async**; Daravel's own channels between isolates, for custom WebSocket and SSE routes. |
| `new PrivateChannel('orders.7') / PresenceChannel / EncryptedPrivateChannel` | `Channels.private('orders.7') / Channels.presence / Channels.encrypted` |  |
| `'max_connections' => env('REVERB_APP_MAX_CONNECTIONS')` | `REVERB_APP_MAX_CONNECTIONS` | 4004 Application is over connection quota, counted over every worker isolate of the server. |
| `'rate_limiting' => [...] (REVERB_APP_RATE_LIMITING_ENABLED, REVERB_APP_RATE_LIMIT_*)` | `the same variables` | Every message counts, pusher:ping included; 4301 Rate limit exceeded. |
| `ShouldDispatchAfterCommit on a broadcast event` | `BROADCAST_AFTER_COMMIT=true (default)` | Every broadcast inside a transaction waits for the commit and is dropped on rollback. |

## Scout (daravel_scout)

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `use Searchable; public function toSearchableArray()` | `with Searchable; toSearchableArray()` | the database engine only |
| `Post::search('laravel')->where('a', 1)->get()` | `Scout.search(Post.definition, 'laravel').where('a', 1).get()` | **async** |
| `Post::search($q)->semantic()->get()` | `Scout.search(def, q).semantic().get()` | **async**; embeddings through Scout.embedder, not laravel/ai |
| `Post::search($q)->hybrid()->get()` | `Scout.search(def, q).hybrid().get()` | **async** |
| `#[SearchUsingFullText(['body'])]` | `List<String> get searchUsingFullText => ['body']` |  |

## Redis (daravel_redis)

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `Redis::command('HSET', [...])` | `await Redis.command(['HSET', ...])` | **async** |
| `Redis::throttle('key')->allow(10)->every(60)->then(fn, fn)` | `await Redis.throttle('key').allow(10).every(60.seconds).then(() {...}, (e) {...})` | **async**; Laravel's DurationLimiter script and key: both count against one limit. |
| `Redis::funnel('key')->limit(3)->then(fn, fn)` | `await Redis.funnel('key').limit(3).then(() {...}, (e) {...})` | **async**; Laravel's ConcurrencyLimiter script and slot keys. |
| `Redis::publish($channel, $message)` | `await Redis.publish(channel, message)` | **async** |
| `Redis::subscribe([...], fn ($message) => ...)` | `Redis.subscribe([...]).messages.listen(...)` | Subscribes again after the connection drops. |
| `CACHE_STORE=redis` | `CACHE_STORE=redis with .withRedis()` | Numbers stored raw; cache:clear deletes the cache's keys, not the database (no FLUSHDB). |
| `Cache::lock('report')->get(...) on Redis` | `Cache.lock('report') on CACHE_STORE=redis` | **async**; Laravel's RedisLock: the same keys and release script. |
| `SESSION_DRIVER=redis (SESSION_CONNECTION)` | `SESSION_DRIVER=redis with .withSession() and .withRedis()` | Laravel's key layout: REDIS_PREFIX + CACHE_PREFIX + session id, serialize($payload), SETEX for SESSION_LIFETIME, on the default connection unless SESSION_CONNECTION names one: both frameworks share sessions. |
| `QUEUE_CONNECTION=redis` | `QUEUE_CONNECTION=redis` | BLPOP wakes idle workers; keys under daravel:, apart from Laravel's queues:. |
| `REVERB_SCALING_ENABLED=true (Redis)` | `REVERB_SCALING_DRIVER=redis (with REVERB_SCALING_ENABLED=true)` | Pub/Sub between servers; presence members shared across them. |

## Sessions (daravel_session)

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `Route::middleware('web')` | `withRouting(web: routes), or .group(routes, middleware: ['web'])` | withSession() registers encrypt_cookies, session and csrf, and the web group that runs them in Laravel's order; withRouting(web:) routes run it, as routes/web.php does, unless they name it or its middleware themselves. |
| `$request->session() / session()` | `request.session / Session.current` |  |
| `session()->get('key', $default) / put / has / forget` | `session.get<T>('key', fallback) / put / has / forget` | Dot keys nest as in Laravel; stored as PHP serialize() or JSON (SESSION_SERIALIZATION) with Laravel's _token, _flash and _previous keys. Both are read, and a stored session keeps its format. |
| `session()->flash('status', 'Saved') / reflash / keep / now` | `session.flash('status', 'Saved') / reflash / keep / now` |  |
| `session()->regenerate() / invalidate()` | `await session.regenerate() / invalidate()` | **async** |
| `csrf_token()` | `session.token` |  |
| `$exceptions->dontFlash(['card.number'])` | `withSession(dontFlash: ['card.number'])` | Added to current_password, password and password_confirmation; dot notation as Arr::forget. Uploaded files are never flashed, at any depth (RedirectResponse::removeFilesFromInput); a list that loses one keeps the other indices, as a PHP array. |
| `Auth::guard('web')->attempt($credentials) / login($user) / logout()` | `guard.attempt(credentials) / login(user) / logout()` | **async**; auth.session<User>('web', provider). The login_web_<sha1> key and, from Laravel 12, password_hash_web, so a login holds on both sides, with remember-me cookies. |
| `$middleware->authenticateSessions() / 'auth.session'` | `withSession(authenticateSessions: true) / 'auth.session'` | A session ends once its user has another password. Compares every session guard with a user in the session (Laravel: the default guard), reads both forms of password_hash_<guard> and accepts APP_PREVIOUS_KEYS. |
| `Auth::logoutOtherDevices($password)` | `await guard.logoutOtherDevices(password)` | **async**; Also gives the user a new remember token and this session a new id. |
| `EncryptCookies middleware` | `EncryptCookiesMiddleware` | Crypt payload with CookieValuePrefix (hmac_sha1(name.'v2', key).'|'), so cookies are shared with the Laravel app. |
| `VerifyCsrfToken ($except, X-CSRF-TOKEN, X-XSRF-TOKEN)` | `VerifyCsrfTokenMiddleware(except: [...])` | 419 CSRF token mismatch.; the XSRF-TOKEN cookie is set on every response. |
| `SESSION_DRIVER=file\|database` | `SESSION_DRIVER=file\|database (array for tests)` | Laravel's sessions table (payload base64(serialize()) or base64(json_encode()), last_activity) and file format; extend() adds a driver. |
| `CacheBasedSessionHandler (SESSION_STORE)` | `SESSION_DRIVER=cache, SESSION_STORE=<store>` | Any Cache store, the default one without SESSION_STORE; the entry expires with SESSION_LIFETIME. Laravel reaches it through the apc, memcached, dynamodb and redis drivers. |
| `create_sessions_table migration` | `CreateSessionsTable` | Does nothing when the table exists already. |

## Permissions (daravel_permission)

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `$user->assignRole('writer')` | `await user.assignRole('writer')` | **async**; spatie/laravel-permission's tables and morph types: shared with Laravel. |
| `$user->hasRole('admin\|writer')` | `await user.hasRole('admin\|writer')` | **async** |
| `$user->hasPermissionTo('posts.edit')` | `await user.hasPermissionTo('posts.edit')` | **async**; Throws PermissionDoesNotExist for unknown names, as Spatie. |
| `$user->syncRoles(['editor'])` | `await user.syncRoles(['editor'])` | **async** |
| `Role::create(['name' => 'writer'])` | `await Role.create('writer')` | **async** |
| `$role->givePermissionTo('posts.edit')` | `await role.givePermissionTo('posts.edit')` | **async**; Names, ids or models. |
| `Permission::findById(3)` | `await Permission.findById(3)` | **async** |
| `Route::middleware('role:admin\|editor')` | `.middleware(['role:admin\|editor'])` | Also permission: and role_or_permission:, with Spatie's 403 messages. |
| `php artisan permission:show` | `dartisan permission:show` |  |
| `app(PermissionRegistrar::class)->forgetCachedPermissions()` | `await PermissionRegistrar.current.forgetCachedPermissions()` | **async** |
| `setPermissionsTeamId($team->id)` | `setPermissionsTeamId(team.id)` | With PERMISSION_TEAMS=true (permission.teams); it belongs to the current request, job or command. |
| `getPermissionsTeamId()` | `getPermissionsTeamId()` |  |

## Excel and CSV (daravel_excel)

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `class UsersExport implements FromQuery, WithHeadings, WithMapping` | `final class UsersExport implements FromQuery, WithHeadings, WithMapping` | Laravel Excel 3.1's concerns; a query is read a chunk at a time and the file streamed. |
| `public function styles(Worksheet $sheet) { return [1 => ['font' => ['bold' => true]]]; } (WithStyles)` | `Map<Object, CellStyle> styles() => {1: const CellStyle(bold: true)}` | A typed CellStyle in place of PhpSpreadsheet's style array: font, solid fill, a border on all sides, alignment, wrap, number format. The file is streamed, so only the rows the export writes are styled. |
| `$sheet->mergeCells('A1:C1')` | `List<String> mergeCells() => ['A1:C1'] (WithMergeCells)` | A concern, since a streamed sheet has no Worksheet object; overlapping ranges are refused. |
| `return Excel::download(new UsersExport, 'users.xlsx')` | `return Excel.download(UsersExport(), 'users.xlsx')` |  |
| `Excel::store(new UsersExport, 'users.xlsx', 's3')` | `await Excel.store(UsersExport(), 'users.xlsx', disk: 's3')` | **async** |
| `Excel::import(new UsersImport, $request->file('file'))` | `await Excel.import(UsersImport(), (await request.file('file'))!)` | **async**; In one transaction; failures carry the sheet row. Reads .xlsx, .xls (Excel 97-2003, BIFF8, read by its content), .csv and .tsv; a .xls of Excel 5.0/95 (BIFF5), which Laravel Excel reads, throws UnsupportedSpreadsheetFormatException. |
| `class UsersImport implements ToModel, WithHeadingRow, WithValidation` | `final class UsersImport with WithHeadingRow implements ToModel, WithValidation` |  |
| `$e->failures() (Maatwebsite\Excel\Validators\ValidationException)` | `e.failures (ExcelValidationException)` |  |
| `Excel::toArray(new UsersImport, 'users.xlsx')` | `await Excel.toArray('users.xlsx', headingRow: true)` | **async** |
| `Date::excelToDateTimeObject($value)` | `ExcelDate.toDateTime(value)` |  |
| `php artisan make:export UsersExport --model=User` | `dartisan make:export UsersExport --model=User` |  |

## Log viewer (daravel_log_viewer)

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `composer require opcodesio/log-viewer (/log-viewer)` | `.withLogViewer()` | Reads Daravel's JSON logs and Laravel's Monolog files from their end; open in APP_ENV=local only, 403 elsewhere unless LogViewer.auth or the viewLogViewer gate allows; middleware never opens it. |
| `LogViewer::auth(fn ($request) => ...) / Gate::define('viewLogViewer', ...)` | `LogViewer.auth((request) => ...) / Gate.define('viewLogViewer', ...)` | Unlike opcodesio/log-viewer, an environment other than local with neither is closed (staging too). |

## Pulse (daravel_pulse)

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `composer require laravel/pulse (/pulse)` | `.withPulse()` | Kept in memory by each isolate and merged through the coordinator; PULSE_STORAGE_DRIVER=database writes every server to daravel_pulse_* tables (CreatePulseTables), not Laravel's pulse_*; open in APP_ENV=local only, as laravel/pulse. |
| `Gate::define('viewPulse', fn ($user) => ...)` | `Gate.define('viewPulse', (user, _) => ...)` | Decides outside APP_ENV=local, as laravel/pulse's Authorize middleware. Pulse.auth((request) => ...) is a Daravel addition (Laravel Pulse has only the gate), for applications without sessions. |
| `PULSE_SLOW_QUERIES_THRESHOLD, PULSE_SLOW_REQUESTS_THRESHOLD, PULSE_SLOW_JOBS_THRESHOLD` | `the same .env keys` |  |
| `DB::transaction($fn, attempts: 5)` | `DB.transaction(fn, attempts: 5), with jitter between retries` |  |
| `(none)` | `QueryExecuted.poolWait` |  |

## Media library (daravel_medialibrary)

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `class User extends Model implements HasMedia { use InteractsWithMedia; }` | `final class User extends Model with InteractsWithMedia (observers: [MediaObserver<User>()])` | spatie/laravel-medialibrary v11's media table and file layout; the observer deletes the media with the model. |
| `$user->addMedia($request->file('avatar'))->toMediaCollection('avatars')` | `await user.addMedia((await request.file('avatar'))!).toMediaCollection('avatars')` | **async** |
| `$this->addMediaCollection('avatars')->singleFile()` | `addMediaCollection('avatars').singleFile()` |  |
| `$this->addMediaConversion('thumb')->fit(Fit::Crop, 200, 200)->nonQueued()` | `addMediaConversion('thumb').fit(Fit.crop, 200, 200).nonQueued()` | Pure Dart (package:image): JPEG by default as Spatie; PNG, GIF, BMP and TIFF too, no WebP or AVIF encoding. |
| `$user->getFirstMediaUrl('avatars', 'thumb')` | `await user.getFirstMediaUrl('avatars', 'thumb')` | **async** |
| `$user->getMedia('documents')` | `await user.getMedia('documents')` | **async** |
| `$user->clearMediaCollection('avatars')` | `await user.clearMediaCollection('avatars')` | **async** |
| `$user->addMediaFromStream($stream)->usingFileName('scan.pdf')->toMediaCollection()` | `await user.addMediaFromStream(stream, fileName: 'scan.pdf').toMediaCollection()` | **async**; Written to the disk as it is read, never held whole; Spatie writes the stream to a temporary file first. text.txt by default, as Spatie. |
| `$user->addMediaFromBase64($data, 'image/png', 'image/jpeg')` | `user.addMediaFromBase64(data, allowedMimeTypes: ['image/png', 'image/jpeg'])` | A data URI in front is removed; data that is not canonical base64 is refused with FileCannotBeAdded (Spatie: InvalidBase64Data), a type not listed with MimeTypeNotAllowed; image/* allows every image type, as Laravel's mimetypes rule. The file is named file.<ext> from its type, or the fileName given; Spatie's takes the name of its temporary file. |
| `$user->addMediaFromUrl($url, 'image/jpeg')->toMediaCollection()` | `await (await user.addMediaFromUrl(url, allowedMimeTypes: ['image/jpeg'])).toMediaCollection()` | **async**; https:// only unless MEDIA_DOWNLOADER_ALLOW_HTTP; a host with an address that is not public (loopback, private, link-local, metadata, ...) is refused, the connection goes to the checked addresses, and redirects (at most 5) are checked the same way: Spatie's downloaders fetch any address. Streamed to the disk within MEDIA_MAX_FILE_SIZE and MEDIA_DOWNLOADER_TIMEOUT; no compressed response. Spatie's InvalidUrl, UnreachableUrl and MimeTypeNotAllowed, the URL in their messages without its query. Named from the URL's path as Spatie, or the fileName given. |
| `User::with('media')->paginate()` | `await User.query().with_(['media']).paginate() (relations: {'media': InteractsWithMedia.mediaRelation})` | **async**; getMedia, hasMedia, getFirstMedia, getLastMedia, getFirstMediaUrl and getFirstMediaPath read a loaded media relation without a query, as Spatie does. |
| `Media::setNewOrder([3, 1, 2])` | `await Media.setNewOrder([3, 1, 2])` | **async** |
| `$media->getUrl('thumb')` | `media.url('thumb')` |  |
| `$media->getTemporaryUrl(now()->addMinutes(30), 'thumb')` | `media.temporaryUrl(expiration: 30.minutes.fromNow, conversion: 'thumb')` | Named arguments (Dart has no optional positional ones beside named ones); Spatie's $options are responseContentType and responseContentDisposition. Without an expiration, MEDIA_TEMPORARY_URL_DEFAULT_LIFETIME (5 minutes) from Clock.now(). The conversions disk for a conversion; a disk without temporary URLs throws StorageException. |
| `(none)` | `await MediaLibrary.presignUpload(fileName: name, size: size, disk: 's3') / await (await user.addMediaFromPresignedUpload(token)).toMediaCollection()` | **async**; Daravel-only: Spatie has no direct upload. A presigned POST form to _media_staging/<uuid>/<name>, capped at size, and a token signed with a key derived from APP_KEY for this use only (APP_PREVIOUS_KEYS read too); the file is added once, on that disk, checked for size and type from its content, then copied to the media's path, checked again, and deleted from staging. |
| `$media->human_readable_size` | `media.humanReadableSize` |  |
| `php artisan media-library:regenerate` | `dartisan media:regenerate` |  |
| `php artisan media-library:clean` | `dartisan media:clean` |  |

## Activity log (daravel_activitylog)

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `use LogsActivity; getActivitylogOptions()` | `with LogsActivity, observers: [ActivityLogObserver<T>()]` | spatie/laravel-activitylog v4's activity_log table: shared with Laravel. |
| `LogOptions::defaults()->logOnly([...])->logOnlyDirty()` | `LogOptions.defaults().logOnly([...]).logOnlyDirty()` |  |
| `activity('log')->performedOn($m)->causedBy($u)->log('...')` | `await activity('log').performedOn(m).causedBy(u).log('...')` | **async** |
| `activity()->withoutLogs(fn () => ...)` | `await ActivityLog.withoutLogs(() async {...})` | **async**; Scoped to the callback, not the whole process. |
| `LogBatch::withinBatch(fn ($uuid) => ...)` | `await LogBatch.within((uuid) async {...})` | **async** |
| `$model->activities` | `await model.activities().get()` | **async** |
| `Activity::inLog('x')->causedBy($u)->get()` | `await Activity.query().inLog('x').causedBy(u).get()` | **async** |
| `$activity->changes()` | `activity.changes` |  |
| `php artisan activitylog:clean` | `dartisan activitylog:clean` |  |

## Query filters (daravel_teorion)

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `Post::query()->filterAndPaginate($request)` | `await Post.definition.query().filterAndPaginate(request)` | **async**; laravel-teorion's request format: filters, scopes[], withs[], sort, is_paginate, pagination=cursor. |
| `Post::findFiltered($request, $id)` | `await Post.definition.query().findFiltered(request, id)` | **async** |
| `class PostQueryFilter extends QueryFilter` | `final class PostQueryFilter extends QueryFilter<Post>` |  |
| `Filter::multiLike(['title'])->alias('q')` | `Filter.multiLike(['title']).alias('q')` | default() is withDefault(); enum/in/null are enum_/in_/null_. |
| `Filter::scope('published')` | `Filter.scope('published')` | The scope is given the request, as ScopeFilter calls $query->$method($request). |
| `(none)` | `Filter.scopeValue('search').alias('q')` | Daravel-only: the scope is given the value, after alias and withDefault (scopeSearch($query, $term)). |
| `(none)` | `String? get sortScope => 'sortBy';` | Daravel-only: every allowed sort without a customSorts entry calls the scope with [column, direction]; laravel-teorion routes sorts to sortBy<Column> methods (customSorts). |
| `FilterMacroRegistry::register('phone', fn ...)` | `FilterMacroRegistry.register('phone', (q, value, param, request) {...})` |  |
| `php artisan make:query-filter PostQueryFilter` | `dartisan make:query-filter Post` | Registered in bootstrap/query_filters.dart (no reflection). |

## MCP servers (daravel_mcp)

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `class WeatherServer extends Server { protected array $tools = [...]; }` | `McpServerDefinition(name: 'weather', tools: [...])` | A value, not a subclass: name, version, instructions, tools, resources, resourceTemplates and prompts. |
| `Mcp::web('/mcp/weather', WeatherServer::class)` | `router.mcp('/mcp/weather', server: weather)` | Streamable HTTP; a RouteEntry, so ->middleware(['auth:sanctum']) is .middleware(['auth:token']). stateless: true keeps no session. |
| `Mcp::local('weather', WeatherServer::class)` | `withMcp(servers: [weather]) + dartisan mcp:app weather` | stdio, with mcpAppCommands in bootstrap/commands.dart. |
| `class CurrentWeather extends Tool { public function handle(Request $request) }` | `final class CurrentWeather extends McpServerTool { handle(ValidatedData input, McpContext context) }` | **async**; Explicit name (no class-name derivation without reflection). |
| `public function schema(JsonSchema $schema): array` | `Map<String, Object> get rules => {'city': 'required\|string'}` | Rules are the inputSchema (rulesToJsonSchema) and are validated before handle; Laravel validates inside handle with $request->validate(). |
| `#[IsReadOnly] #[IsDestructive] #[IsIdempotent] #[IsOpenWorld]` | `McpToolAnnotations(readOnlyHint: true, ...)` |  |
| `public function shouldRegister(Request $request): bool` | `FutureOr<bool> authorize(McpContext context)` | Hidden from tools/list and unknown to tools/call when it says no. |
| `Response::text('...') / Response::error('...')` | `McpToolResult.text('...') / McpToolResult.error('...')` |  |
| `Response::structured([...])` | `McpToolResult.structured({...})` | structuredContent, with its JSON as text for older clients. |
| `class WeatherGuidelines extends Resource` | `final class WeatherGuidelines extends McpServerResource` | **async** |
| `class WeatherForecast extends Resource implements HasUriTemplate` | `final class WeatherForecast extends McpServerResourceTemplate` | {name} and {+name} (RFC 6570 levels 1-2); the variables are validated by rules. |
| `class DescribeWeather extends Prompt { public function arguments(): array }` | `final class DescribeWeather extends McpServerPrompt { rules }` | Arguments are the top-level rule keys. |
| `Response::notification('...') / streaming generators` | `context.progress(1, total: 3) / context.log(McpLogLevel.info, data)` | The POST response becomes a server-sent event stream at the first notification. |
| `WeatherServer::tool(CurrentWeather::class, [...])->assertOk()` | `(await McpTestClient(client).callTool('current_weather', {...})).assertToolSucceeded()` | **async**; package:daravel_mcp/testing.dart, over TestClient (socket transport too). |

## Validation

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `Validator::make($data, $rules)` | `Validator(data, rules)` | A placeholder of a validation message is found in the text of its template only: a name, a custom attribute name or a value that holds text such as :max is shown as written, where Laravel replaces that text too (deliberate, see [Validation](validation.md#where-daravel-differs-from-laravel)). |
| `'attributes' => ['email' => 'email address'] in lang/en/validation.php` | `withTranslations({'en': {'validation': {'attributes': {'email': 'email address'}}}})` | Read after the attributes: argument, in Laravel's order. What differs (keys with *, the fallback locale, names with upper case letters or of wildcard rules, lines that are not strings, JSON lines) is listed in the validation guide under Field names in messages. |
| `'date_format:Y-m-d'` | `'date_format:Y-m-d' or Rules.dateFormat(['M d, Y'])` | createFromFormat('!' . $format) and the value must format back, as Laravel. |
| `$validator->fails()` | `await validator.fails()` | **async** |
| `$validator->validate()` | `await validator.validate()` | **async** |
| `ValidationException` | `ValidationException` |  |
| `Rule::in([...]) / Rule::unique('users')` | `Rules.inList([...]) / Rules.unique('users')` |  |
| `'gt:field' / 'decimal:2' / 'multiple_of:5' / 'min_digits:3'` | `same strings, or Rules.gt(field)` |  |
| `'exclude_if:type,free'` | `same string, or Rules.excludeIf('type', ['free'])` |  |
| `'prohibited_if:a,b' / 'prohibits:a' / 'required_with_all:a,b'` | `same strings` | The message of prohibited_if shows the other field's input as :value up to 255 characters, then '...'; Laravel shows it whole (deliberate, see [Validation](validation.md#where-daravel-differs-from-laravel)). |
| `Rule::enum(Status::class)` | `Rules.enum_(Status.values)` |  |
| `Rule::when($condition, [...], [...]) / Rule::unless(...)` | `Rules.when(condition, [...], otherwise: [...]) / Rules.whenInput((input) => ..., [...]) / Rules.unless(...)` | Decided once per validation, on the whole input, as filterConditionalRules. |
| `Rule::forEach(fn ($value, $attribute) => [...])` | `Rules.forEach((item) => [...]) / Rules.forEachNested((item) => {'key': [...]})` | Keyed rules validate keys of each element, which are part of validated(). |
| `Rule::anyOf([[...], [...]])` | `Rules.anyOf([[...], [...]]) / Rules.anyOfKeyed([{...}, {...}])` | Each alternative is validated on the value alone, as Laravel's AnyOf. |
| `'email:rfc,dns' / 'email:filter' / 'email:filter_unicode'` | `same strings, or Rules.email(rfc: true, dns: true)` | dns as egulias DNSCheckValidation (suffix walk capped at 4); filter is PHP's FILTER_VALIDATE_EMAIL, read in one pass instead of with PHP's regex (which backtracks exponentially) and compared with PHP 8.3; rfc is a port of egulias/EmailValidator 4's RFC parser and strict the same without warnings (155 addresses checked against Laravel 13.40), linear in the address length; spoof needs ICU and throws when the rules are built. |
| `'active_url'` | `same string, or Rules.activeUrl()` | A/AAAA through the OS resolver, which also reads /etc/hosts; an IP address fails, as in Laravel. The host is parse_url's, asked as written (Laravel passes it to dns_get_record with no IDN conversion or percent-decoding), so an internationalized or percent-escaped host never has an address and fails in both, here without a lookup (a golden of 91 URLs). Unlike email:dns, where egulias converts the domain with idn_to_ascii, as Daravel does: do not make the two alike. |
| `Validator::$fakeDnsLookups = true` | `container.instance<DnsResolver>(FakeDnsResolver())` |  |
| `'current_password' / 'current_password:api'` | `same strings, or Rules.currentPassword(guard: 'api')` | Through CurrentPasswordVerifier, which the Application binds from AuthManager and Hash; outside an Application it throws instead of passing. |
| `Rule::can('update', $post)` | `Rules.can('update', [post])` | The gate gets the arguments and the value, without PHP's empty values (array_filter), as Laravel. |
| `'dimensions:min_width=100,ratio=3/2' / Rule::dimensions()->minWidth(100)` | `same string, or Rules.dimensions(minWidth: 100, ratio: '3/2')` | PNG, GIF, JPEG, WebP and BMP headers as getimagesize, from the first 256 KiB; an SVG passes. A ratio over a declared height of 0 fails the rule (Laravel throws DivisionByZeroError, a 500). min_ratio and max_ratio follow Laravel 13 (a lower and an upper bound, with the ratio precision); Laravel 12 compares them the other way round. A bound that is not a number (max_width=abc) fails here, where PHP 8 compares it as text. |
| `'array' / 'array:name,email' / 'list'` | `same strings, or Rules.array(['name', 'email']) / Rules.list()` | array is a JSON array or object, as a PHP array; list only a JSON array. |
| `->withoutMiddleware('csrf') / ->withoutMiddleware('throttle:60,1')` | `.withoutMiddleware(['csrf']) / .withoutMiddleware(['throttle:60,1'])` | As Router::resolveMiddleware: an alias with parameters names that class with those parameters, one without them the class with any, and an alias names the class it builds, so two aliases of one class name each other's entries and a bare alias names its whole class even when it was registered as one configured instance (Laravel does the same when two names map to one class). Differences: parameters are compared as trimmed text (Laravel compares the spelling); a type names its own class (Laravel's class name names its subclasses too); a closure is left out by itself, by an alias that hands out that same closure, or by FunctionalMiddleware (Laravel never leaves out a closure); a bare can is refused when the routes compile (Laravel leaves out every Authorize); an alias or group that is not registered is refused (Laravel ignores it). A middleware named twice runs once, as uniqueMiddleware keeps one; an instance equal (==) to an earlier one of its class and an alias with the same trimmed parameters count as the same (Laravel: the same object, the same spelling), and two aliases of one class run both unless they hand out one instance (Laravel keeps one). |
| `Route::get('/posts/{post}', fn (Post $post) => ...)` | `router.bindModel('post', Post.definition)` |  |
| `/users/{user}/posts/{post:slug}` | `the same path` | The value is read as the column's type first (Schema.getColumns, once per table): for an integer column, what PostgreSQL reads as one (spaces, a sign, leading zeros), else a 404. Laravel answers 500 for those on PostgreSQL, and on MySQL binds the row the value coerces to (abc as 0, 7abc as 7): a deliberate difference. A PostgreSQL data exception (a uuid, date or boolean of another shape, a uuid primary key included) is a 404 too. PostgreSQL 16 also reads 1_000 and 0x1A as integers; Daravel answers 404 for them (a difference). |
| `->scopeBindings() / ->withoutScopedBindings()` | `.scopeBindings() / .withoutScopedBindings()` |  |
| `Route::domain('{tenant}.example.com')->group(...)` | `router.group(..., domain: '{tenant}.example.com')` |  |
| `->withTrashed() / ->missing(fn () => ...)` | `.withTrashed() / .missing((request) => ...)` |  |
| `where('meta->lang', 'id') / update(['meta->lang' => 'en'])` | `where('meta->lang', 'id') / update({'meta->lang': 'en'})` |  |
| `whereNone(['a', 'b'], 'like', '%x%')` | `whereNone(['a', 'b'], 'like', '%x%')` |  |
| `where('owner_id', '<=>', $id) / whereNullSafeEquals('owner_id', $id)` | `where('owner_id', '<=>', id)` | Equal, or both null. |
| `belongsTo(User::class)->withDefault()` | `BelongsTo<User>(...).withDefault()` |  |
| `belongsTo(User::class) / hasMany(Post::class) (guessed foreign key)` | `BelongsTo<User>(() => User.definition) / HasMany<Post>(() => Post.definition)` | BelongsTo guesses from the relation name, HasMany and HasOne from the parent's morphClass. |
| `hasOne(Order::class)->latestOfMany('score')` | `HasOne<Order>(...).latestOfMany('score')` |  |
| `$user->roles()->syncWithoutDetaching($ids) / toggle($ids) / updateExistingPivot($id, $attrs)` | `relation.syncWithoutDetaching(user, db, ids) / toggle / updateExistingPivot` |  |
| `$user->roles()->sync([1 => ['expires' => true], 2])` | `await user.sync('roles', {1: {'expires': true}, 2: null})` | attach, syncWithoutDetaching and toggle take such a map too. |
| `$model->updateQuietly($attrs) / deleteQuietly()` | `model.updateQuietly(attrs) / deleteQuietly()` |  |
| `withoutGlobalScope('active')` | `withoutGlobalScope('active')` |  |
| `Rule::unique('users')->ignore($id)->where(fn ($q) => $q->whereNull('deleted_at'))` | `Rules.unique('users').ignore(id).where((QueryBuilder q) => q.whereNull('deleted_at'))` |  |
| `'unique:users,email,[id],id,deleted_at,NULL' / 'exists:users,id,active,1'` | `the same strings` | The column,value where conditions and the [field] ignore as Laravel 13 reads them. Differences: a [field] whose value is a list skips nothing here (Laravel's strtolower throws, a 500), and a \0 in the ignore stays 0 (PHP's stripslashes makes it NUL). With a list from the client, exists fails where an element is a list or a map (Laravel accepts one by accident and throws for more), and above ExistsRule.maxListValues distinct values (Laravel gets a database error). |
| `['required', 'email', 'max:255']` | `Rules.required().email().max(255)` | Chained rule objects, checked by the compiler. |
| `'integer:strict' / 'numeric:strict'` | `the same strings, or Rules.integer(strict: true) / Rules.numeric(strict: true)` | A number sent as a string fails, as every form and query field is. |
| `'alpha:ascii' / 'alpha_num:ascii' / 'alpha_dash:ascii'` | `the same strings, or Rules.alpha(ascii: true) / alphaNum(ascii: true) / alphaDash(ascii: true)` |  |
| `'url:https' / 'url:ftp,sftp'` | `the same strings, or Rules.url(protocols: ['https'])` | Without protocols Daravel takes http and https, Laravel a long list of schemes. |
| `'uuid' / 'uuid:4' / 'uuid:0' / 'uuid:max'` | `the same strings, or Rules.uuid(version: 4)` | uuid alone takes any UUID, the nil one and old GUIDs included. |
| `'boolean' / 'boolean:strict'` | `the same strings, or Rules.boolean() / Rules.boolean(strict: true)` | boolean:strict passes only true and false, as Laravel (only a first parameter that is strict counts, compared exactly; Laravel does not trim a parameter, so boolean: strict and boolean:strict with a space are strict only in Daravel, whose parser trims every parameter of every rule; a form, multipart or query value is always a string, so it never passes boolean:strict). Plain boolean is a known deviation (see [Validation](validation.md#where-daravel-differs-from-laravel)): Laravel's strict in_array accepts only true, false, 0, 1, '0' and '1'; Daravel also accepts 'true', 'false', 1.0 and 0.0. |
| `'accepted' / 'accepted_if:plan,paid' / 'declined' / 'declined_if:plan,paid'` | `the same strings, or Rules.accepted() / acceptedIf('plan', ['paid']) / declined() / declinedIf(...)` | The other field is compared as Laravel 13's parseDependentRuleParameters and loose in_array (a golden of 3 438 rows from Laravel 13.44.1, shared with prohibited_if, missing_if, present_if, exclude_if and their unless forms): 1.0, '1.0' and '01' match 1. Daravel's boolean rule also passes 'true', 'false' and 1.0, which Laravel's rejects; with that rule on the other field the two strings match the booleans they name. The message of accepted_if and declined_if shows the other field's input as :value up to 255 characters, then '...'; Laravel shows it whole (deliberate, see [Validation](validation.md#where-daravel-differs-from-laravel)). |
| `'required_if:role,admin,owner' / 'required_unless:role,guest,bot'` | `the same strings, or Rules.requiredIfIn('role', ['admin', 'owner']) / requiredUnlessIn(...), Rules.requiredIf('role', 'admin') for one value` | Compared as Laravel 13's parseDependentRuleParameters: 'true'/'false' as booleans for a bool input or a field with a boolean rule, 'null' as null, strictly for a bool or null input and with PHP's loose == otherwise ('05' is 5); a missing field never requires the other for required_if. The message of required_if (as of prohibited_if, missing_if and present_if) shows the other field's input as :value up to 255 characters, then '...'; Laravel shows it whole (deliberate, see [Validation](validation.md#where-daravel-differs-from-laravel)). |
| `'missing' / 'missing_if:a,x' / 'missing_unless:a,x' / 'missing_with:a,b' / 'missing_with_all:a,b'` | `the same strings, or Rules.missing() / missingIf('a', ['x']) / missingUnless(...) / missingWith(['a', 'b']) / missingWithAll(...)` | Presence is the key's, as Arr::has: a key with a null value is present. The message of missing_if (as of present_if) shows the other field's input as :value up to 255 characters, then '...'; Laravel shows it whole (deliberate, see [Validation](validation.md#where-daravel-differs-from-laravel)). |
| `'present_unless:a,x' / 'present_with:a,b' / 'present_with_all:a,b'` | `the same strings, or Rules.presentUnless('a', ['x']) / presentWith(['a', 'b']) / presentWithAll(...)` |  |
| `'prohibited_if_accepted:a' / 'prohibited_if_declined:a' / 'required_if_declined:a'` | `the same strings, or Rules.prohibitedIfAccepted('a') / prohibitedIfDeclined('a') / requiredIfDeclined('a')` |  |
| `'required_array_keys:name,email'` | `the same string, or Rules.requiredArrayKeys(['name', 'email'])` |  |
| `'contains:a,b' / 'doesnt_contain:a,b'` | `the same strings, or Rules.contains(['a', 'b']) / doesntContain(...)` | contains compares loosely, as in_array. doesnt_contain compares the text of each item, as Laravel 13: 1, 1.0 and true are '1', false and null are the empty text, and '01' is not '1'. |
| `'starts_with:a' / 'ends_with:a'` | `the same strings, or Rules.startsWith(['a']) / endsWith(...)` | As Laravel 13 (a golden of 1 344 cases, with doesnt_*): a number is cast to text as PHP casts it (123 starts with 1), anything else but a string fails, and an empty parameter matches nothing. |
| `'doesnt_start_with:a' / 'doesnt_end_with:a'` | `the same strings, or Rules.doesntStartWith(['a']) / doesntEndWith(...)` |  |
| `'distinct' / 'distinct:strict' / 'distinct:ignore_case'` | `the same strings, or Rules.distinct() / distinct(strict: true) / distinct(ignoreCase: true)` | As Laravel 13 decides it (a golden of 1 149 cases): the values are every key the attribute's pattern matches, across items for items.*.tags.*; compared by PHP 8's == (1, 1.0, '1.0' and true are one value), by === with strict, and case-insensitively as PHP writes them with ignore_case (0.1 + 0.2 is '0.3'). Difference: where a list or map is among the values of ignore_case, Laravel throws (a 500); Daravel validates. |
| `'in_array:items.*.id'` | `the same string, or Rules.inArray('items.*.id')` | Strict, as Laravel 13's validateInArray: 1 is not 1.0 or '1'. A * matches any text, dots included (Str::is). |
| `'in_array_keys:en,id' / 'array_keys:en,id' (13.x)` | `the same strings, or Rules.inArrayKeys([...]) / arrayKeys([...])` | A custom message of array_keys can show :unexpected, the keys the rule does not allow: that list is shown up to 255 characters, then '...'; Laravel shows it whole (deliberate, see [Validation](validation.md#where-daravel-differs-from-laravel)). |
| `'hex_color' / 'mac_address' / 'base64' (13.x)` | `the same strings, or Rules.hexColor() / macAddress() / base64()` |  |
| `'encoding:UTF-8'` | `the same string, or Rules.encoding('UTF-8')` | UTF-8, ASCII and ISO-8859-1 (any string passes ISO-8859-1, as mb_check_encoding on bytes). Another encoding PHP knows (UTF-16, Windows-1252, SJIS...) throws UnsupportedError when the rule runs, and invalid_validation_rule flags it; a name that is no encoding throws ArgumentError, as Laravel. |

## Eloquent

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `class User extends Model` | `final class User extends Model` |  |
| `protected $table / $fillable / $hidden / $casts` | `ModelDefinition<User>(table:, fillable:, hidden:, casts:)` |  |
| `protected $attributes = ['status' => 'draft']` | `ModelDefinition<Exam>(attributes: {'status': 'draft'})` | Stored values, before casts; a new model starts with them. |
| `use HasUuids; / use HasUlids;` | `ModelDefinition<Order>(keyType: .uuid) / (keyType: .ulid)` | UUIDs of version 4, as HasVersion4Uuids; HasUuids gives version 7. |
| `public function uniqueIds() { return ['public_id']; }` | `ModelDefinition<Order>(uniqueIds: {'public_id': .uuid})` | Columns besides the key. DB.table(...).upsert adds none, where Eloquent's upsert does. |
| `protected $dateFormat = 'Y-m-d H:i:s.v'` | `ModelDefinition<Job>(dateFormat: 'Y-m-d H:i:s.v')` | Applies to the date casts and the timestamps the model and its queries write; pivot timestamps stay in seconds. |
| `(none)` | `dartisan model:sync --typed-ids; ModelDefinition<Post>(idType: IdType.integer(PostId.new))` | Daravel-only, opt-in: an extension type per primary key (TypedId<T> for generic code), so a wrong-typed id is caught at compile time; erased to the plain key at runtime. |
| `$table->vector('embedding', dimensions: 1536)` | `table.vector('embedding', dimensions: 1536)` |  |
| `$table->vectorIndex('embedding')` | `table.vectorIndex('embedding')` |  |
| `$table->timestamp('next_run_at', precision: 3) / timestamps(precision: 3) / softDeletes('deleted_at', 3)` | `table.timestamp('next_run_at', precision: 3) / timestamps(precision: 3) / softDeletes('deleted_at', 3)` | Also dateTime and time. softDeletes takes the precision as its second positional argument; SQLite ignores it. |
| `->whereVectorSimilarTo('embedding', $vector, 0.7)` | `.whereVectorSimilarTo('embedding', vector, minSimilarity: 0.7)` |  |
| `'embedding' => AsVector::class (casts)` | `casts: {'embedding': Cast.vector}` |  |
| `'national_id' => 'encrypted' (casts)` | `casts: {'national_id': Cast.encrypted}` | The same payload with the same APP_KEY and either APP_CIPHER, decrypted at each read. pluck returns it encrypted, where Laravel's decrypts. |
| `'medical' => 'encrypted:array' / 'encrypted:json' / 'encrypted:collection' / 'encrypted:object' (casts)` | `casts: {'medical': Cast.encryptedJson}` |  |
| `Model::encryptUsing($encrypter)` | `container.instance<StringEncrypter>(encrypter)` | In a service provider; Crypt keeps the Encrypter of APP_KEY. |
| `'published_at' => 'datetime:Y-m-d H:i' (casts)` | `casts: {'published_at': Cast.dateTimeFormat('Y-m-d H:i')}` | PHP date() tokens, formatted in UTC as Laravel 8 to 13 do; formatPhpDate() for other values. |
| `php artisan model:show User` | `dartisan model:show User (models listed in bootstrap/models.dart)` | No class discovery: the registry is explicit, like migrations and jobs. |
| `$model->getMorphClass()` | `Relation.morphClassOf(User.definition)` | The morph alias, else `ModelDefinition.morphClass` (`App\Models\User` by default). |
| `User::query()` | `User.query()` |  |
| `User::where('a', $b)->first()` | `await User.query().where('a', b).first()` | **async** |
| `User::find($id) / findOrFail($id)` | `await User.query().find(id) / findOrFail(id)` | **async**; throws `ModelNotFoundException` |
| `->firstOrFail()` | `.firstOrFail()` | **async**; throws `ModelNotFoundException` |
| `User::create($attributes)` | `await User.query().create(attributes)` | **async** |
| `User::firstOrCreate / updateOrCreate` | `firstOrCreate / updateOrCreate` | **async**; Through createOrFirst, as Laravel 12: a concurrent create returns the winner's row. After an orWhere the query's conditions are grouped first, (a OR b) AND attributes, also in updateOrInsert; Laravel reads a OR (b AND attributes). |
| `User::createOrFirst($attributes, $values)` | `await User.query().createOrFirst(attributes, values)` | **async**; In a savepoint inside a transaction. |
| `catch (UniqueConstraintViolationException $e)` | `on UniqueConstraintViolationException catch (e)` | Extends QueryException (sql, bindings, connectionName, previous); the message keeps the ? placeholders. |
| `->with(['posts'])` | `.with_(['posts'])` | `with` is a reserved word in Dart. |
| `->with('posts.comments.author')` | `.with_([User.rels.posts.comments.author])` | Daravel-only, opt-in: dartisan model:sync writes a relation path getter per relation (<Model>RelationPath), checked at each step; the path is the string at run time, which stays accepted. |
| `->with('user:id,name')` | `.with_('user:id,name')` | Keys the relation matches on are added when the selection leaves them out. |
| `->with(['comments' => fn ($q) => $q->latest()->limit(5)])` | `.with_({'comments': (q) => q.latest().limit(5)})` | The limit and offset apply per parent, as in Laravel 11 (ROW_NUMBER() OVER (PARTITION BY ...)), also on BelongsTo and MorphTo, where Laravel applies them to the whole batch; needs window functions: PostgreSQL, MySQL 8.0.2, MariaDB 10.2, SQLite 3.25. |
| `->withCount('posts')` | `.withCount('posts')` |  |
| `->withSum('orders', 'total') / withAvg / withMin / withMax / withExists` | `.withSum('orders', 'total') / withAvg / withMin / withMax / withExists` |  |
| `->whereHas('posts', fn)` | `.whereHas('posts', (q) {...})` |  |
| `->whereHas('posts.comments', fn) / whereDoesntHave / orWhereHas` | `.whereHas('posts.comments', (q) {...})` | Nested relations become nested EXISTS, as in Laravel. |
| `->whereHasMorph('commentable', [Post::class], fn)` | `.whereHasMorph('commentable', [Post.definition], (q, type) {...})` |  |
| `$this->hasOneThrough(Owner::class, Car::class)` | `HasOneThrough<Owner>(() => Owner.definition, through: () => Car.definition, firstKey: 'mechanic_id', secondKey: 'car_id')` |  |
| `$this->hasManyThrough(...)->withTrashedParents()` | `HasManyThrough<Comment>(...).withTrashedParents()` | Also on HasOneThrough: soft deleted models between are gone through too. |
| `$this->morphMany(Comment::class, 'commentable')` | `MorphMany<Comment>(() => Comment.definition, morphName: 'commentable')` |  |
| `$this->morphOne(Image::class, 'imageable')` | `MorphOne<Image>(() => Image.definition, morphName: 'imageable')` |  |
| `$this->morphTo()` | `MorphTo(types: [() => Post.definition, () => Video.definition])` | No reflection: possible targets come from `types:` or the morph map. |
| `$this->morphToMany(Tag::class, 'taggable') / morphedByMany` | `MorphToMany<Tag>(..., morphName: 'taggable', relatedPivotKey: 'tag_id') / MorphedByMany` |  |
| `Relation::morphMap([...]) / enforceMorphMap([...])` | `Relation.morphMap({'post': () => Post.definition}) / enforceMorphMap` |  |
| `->paginate(15)` | `await query.paginate(perPage: 15)` | **async**; Page and path come from the current request, like Laravel. |
| `->simplePaginate() / cursorPaginate()` | `.simplePaginate() / .cursorPaginate()` | **async** |
| `->latest() / oldest()` | `.latest() / .oldest()` |  |
| `->withTrashed() / onlyTrashed()` | `.withTrashed() / .onlyTrashed()` |  |
| `$model->save() / update() / delete()` | `await model.save() / update() / delete()` | **async** |
| `$model->restore() / forceDelete()` | `await model.restore() / forceDelete()` | **async** |
| `$model->isForceDeleting()` | `model.isForceDeleting` |  |
| `$model->isDirty() / wasChanged()` | `model.isDirty() / wasChanged()` |  |
| `$model->getChanges()` | `model.getChanges()` |  |
| `$model->refresh() / fresh()` | `await model.refresh() / fresh()` | **async** |
| `$model->load('posts')` | `await model.load('posts')` | **async** |
| `Model::preventSilentlyDiscardingAttributes()` | `Model.preventSilentlyDiscardingAttributes = true` | While it is off, debug mode and tests log a warning that names the dropped attributes. |
| `Model::automaticallyEagerLoadRelationships()` | `Model.automaticallyEagerLoad = true` | through load and loadMissing: related never queries |
| `->withRelationshipAutoloading()` | `.withRelationshipAutoloading()` |  |
| `$model->toArray() / toJson()` | `model.toJson()` |  |
| `$model->makeVisible(['password']) / makeHidden(['email'])` | `model.makeVisible(['password']) / makeHidden(['email'])` | For one instance, and on a ModelCollection for each of its models. As in Eloquent, makeVisible takes the names out of what is hidden and adds them to the visible list only when the model has one, so the other attributes stay. There is no setVisible, setHidden, mergeVisible, mergeHidden, makeVisibleIf or makeHiddenIf. |
| `$model->append(['label'])` | `model.append(['label'])` | Adds accessors to toJson for one instance; hidden and visible still apply to them. |
| `ModelNotFoundException` | `ModelNotFoundException` |  |

## Database

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `DB::table('users')` | `DB.table('users')` |  |
| `DB::select($sql, $bindings)` | `await DB.select(sql, bindings)` | **async** |
| `DB::statement($sql)` | `await DB.statement(sql)` | **async** |
| `DB::unprepared($sql)` | `await DB.unprepared(sql)` | **async**; The only call that runs several statements; select, statement and insertGetId refuse a second one on every driver. Laravel on SQLite runs the first statement of a stack and drops the rest; Daravel refuses it. |
| `DB::transaction(fn)` | `await DB.transaction(() async {...})` | **async** |
| `DB::transactionLevel()` | `DB.transactionLevel() / DB.applicationTransactionLevel()` | Counts refreshDatabase's transaction, as Laravel's counts RefreshDatabase's. applicationTransactionLevel() and DB.inApplicationTransaction leave it out (a Daravel addition), for a guard that must hold in tests too. |
| `DB::afterCommit(fn)` | `DB.afterCommit(fn)` | Runs once the transaction around it has committed (the outermost level, not a savepoint), or at once outside one. With transactions on several connections, one inside the other, it is the innermost that counts, whatever its connection, as in Laravel. A callback that throws does not stop the others; its error reaches the caller. |
| `DB::afterRollBack(fn)` | `DB.afterRollback(fn)` | Runs when the active level rolls back, on whatever connection, and before a transaction(attempts:) retry; a released savepoint passes its callbacks to the level around it (Laravel drops them). |
| `DB_CONNECTION=mysql / mariadb` | `withDatabaseDriver('mysql', MySqlDriver.fromConfig)` | package:daravel_mysql; registered by new projects. |
| `DB::connection('legacy')->table('orders')` | `DB.table('orders', connection: 'legacy')` |  |
| `DB_URL=postgres://user:pass@host/db (ConfigurationUrlParser)` | `DB_URL, ConnectionConfig.withUrl(url)` | Merged like Laravel 12: URL parts replace DB_* values, the rest stay. |
| `'connections' => ['legacy' => ['url' => env('LEGACY_DB_URL')]]` | `withDatabaseConnection('legacy', (env) => ConnectionConfig.fromUrl(env.string('LEGACY_DB_URL')))` |  |
| `DB::connection('legacy')->transaction(fn)` | `DB.transaction(() async {...}, connection: 'legacy')` | **async**; Transactions are per connection, as in Laravel. |
| `DB::raw($sql)` | `DB.raw(sql)` |  |
| `Event::listen(TransactionCommitted::class, fn)` | `Event.listen<TransactionCommitted>(fn)` |  |
| `DB::listen(...) for transactions` | `DB.listenTransactions((e) {...})` | with poolWait |
| `DB::listen(fn (QueryExecuted $q) => ...)` | `DB.listen((QueryExecuted q) {...})` |  |
| `DB::whenQueryingForLongerThan(500, fn)` | `DB.whenQueryingForLongerThan(500.milliseconds, (q) {...})` | Total per request, job or command; once. |
| `(none)` | `DB_IDLE_TRANSACTION_TIMEOUT=15` | Daravel-only: the server ends a session idle inside a transaction this long (PostgreSQL, MariaDB; MySQL has no such setting). |
| `(none)` | `DB.manager.openSessions(); (driver as SessionTerminatingDriver).terminateSession(id)` | **async**; Daravel-only: ends the server session of a connection left inside a transaction (pg_terminate_backend, KILL CONNECTION), for supervisors that kill isolates. |
| `(none)` | `app.overrideEnv({...}) before app.boot()` | Daravel-only: environment overrides for a host given a built Application (a worker isolate, a test harness); they win over withEnv. |
| `DB::enableQueryLog(); ... count(DB::getQueryLog())` | `final (result, count, queries) = await DB.withQueryCount(() => ...)` |  |
| `->whereToday('starts_at') / wherePast / whereFuture / whereBeforeToday` | `.whereToday('starts_at') / wherePast / whereFuture / whereBeforeToday` | Against Clock.now(). |
| `->insertGetId($values)` | `await DB.table(t).insertGetId(values)` | **async** |
| `->upsert($values, $uniqueBy)` | `.upsert(values, uniqueBy)` | **async** |
| `->chunkById(100, fn)` | `.chunkById(100, (rows) async {...})` | **async** |
| `->lazy(500) / ->cursor()` | `.lazy(500)` | A stream of rows read a page at a time; order the query. |
| `response()->streamJson(['data' => $query->cursor()])` | `Response.stream(query.streamJson(), contentType: 'application/json')` | The rows as the bytes of one JSON array, a page at a time, without building models; or `Response.streamJson(query.lazy(), wrap: 'data')`. |
| `->toSql() / toRawSql()` | `.toSql() / .toRawSql()` |  |
| `->selectSub($query, 'alias')` | `.selectSub(query, 'alias')` |  |
| `->whereNested(fn ($q) => ..., 'or')` | `.whereNested((q) => ..., 'or')` | where(closure) builds the same group, as in Laravel; the typed callback needs no parameter type under strict-inference. A group without a condition adds nothing. |

## Schema & migrations

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `->selectSub($query, 'alias')` | `.selectSub(query, 'alias')` |  |
| `Schema::create('users', fn (Blueprint $table) => ...)` | `schema.create('users', (table) {...})` | **async** |
| `Schema::table / dropIfExists / hasTable / hasColumn` | `schema.table / dropIfExists / hasTable / hasColumn` | **async** |
| `Schema::getForeignKeys('sessions')` | `await Schema.getForeignKeys('sessions')` | **async**; Laravel 13's shape (name, columns, foreign_schema, foreign_table, foreign_columns, on_update, on_delete) as a ForeignKeyInfo; name is null on SQLite, as in Laravel. |
| `$table->id() / string() / foreignId()->constrained()` | `table.id() / string() / foreignId().constrained()` |  |
| `$table->morphs('taggable') / nullableMorphs / uuidMorphs / ulidMorphs` | `table.morphs('taggable') / nullableMorphs / uuidMorphs / ulidMorphs` |  |
| `$table->timestamps() / softDeletes() / rememberToken()` | `table.timestamps() / softDeletes() / rememberToken()` |  |
| `$table->timestamp('seen_at')->useCurrent()->useCurrentOnUpdate()` | `table.timestamp('seen_at').useCurrent().useCurrentOnUpdate()` | MySQL and MariaDB; PostgreSQL and SQLite ignore useCurrentOnUpdate(), as in Laravel. |
| `$table->string('code')->charset('latin1')->collation('latin1_bin')` | `table.string('code').charset('latin1').collation('latin1_bin')` | charset() on MySQL and MariaDB only, as in Laravel. A name with any other letter than a collation or character set has is an ArgumentError. change() on SQLite keeps a collation it does not name. |
| `$table->charset('latin1') / collation('latin1_bin')` | `table.charset('latin1') / collation('latin1_bin')` | Schema.create on MySQL and MariaDB, as in Laravel; one named alone takes the other that belongs to it from the server, not from the connection. |
| `$table->integer('n')->virtualAs($expression) / storedAs($expression)` | `table.integer('n').virtualAs(expression) / storedAs(expression)` | PostgreSQL gets storedAs only, as in Laravel; MariaDB needs nullable() on a generated column. |
| `return new class extends Migration { up / down }` | `final class CreateX extends Migration { up / down }` |  |
| `php artisan migrate --isolated` | `dartisan migrate` | Always on, for migrate:rollback, migrate:reset and migrate:fresh too, and held in the database itself (PostgreSQL advisory lock, MySQL GET_LOCK, a lock file beside SQLite) instead of the cache. The second command waits up to DB_MIGRATION_LOCK_TIMEOUT seconds (60) for the first to finish, then finds nothing to migrate, or fails with exit code 1; Laravel's ends at once with exit code 0 (or the one given to --isolated) while the first still runs. |
| `class DatabaseSeeder extends Seeder` | `final class DatabaseSeeder extends Seeder` |  |
| `User::factory()->count(3)->create()` | `UserFactory().count(3).create()` |  |

## Auth & security

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `auth()->user() / Auth::user()` | `await Auth.user()` | **async** |
| `Auth::id() / check() / guest()` | `await Auth.id() / check() / guest()` | **async** |
| `Auth::guard('api')` | `Auth.guard('api')` |  |
| `$request->getRealMethod()` | `request.originalMethod` |  |
| `<input name="_method"> / X-HTTP-Method-Override` | `on by default; middleware.methodOverride = false` | The header first, then a form body, then the query, as in Laravel. A form body is read for it only where the path has a PUT, PATCH or DELETE route, under the loosest limit and timeout of the routes it may reach; elsewhere it stays unread, so a _method in the body of a path with only POST stays POST (Laravel: 405), while one in the query still gives 405. JSON bodies are not read for it (Laravel does). GET, HEAD, OPTIONS, CONNECT and TRACE are ignored (Laravel takes them); any other word is taken, so FOO is a 405, and a value that is no word a 400, as there. |
| `back()` | `Response.back(request)` |  |
| `session()->get('errors') / old('name')` | `session.errors / session.old('name')` |  |
| `Auth::viaRemember()` | `guard.viaRemember` |  |
| `$user->createToken($name, $abilities)` | `await Auth.issueToken(user, name, abilities: [...])` | **async** |
| `$user->currentAccessToken()->delete()` | `await Auth.tokenGuard().revokeCurrent()` | **async** |
| `JWT_ALGO=ES256 with JWT_PUBLIC_KEY / JWT_PRIVATE_KEY (tymon/jwt-auth, firebase/php-jwt)` | `JWT_ALGO=ES256 / Es256JwtKey.fromPem(privateKey: ..., publicKey: ...)` | PEM text or file:// paths, unencrypted (no JWT_PASSPHRASE). Signatures are not deterministic on either side; every one verifies on both. |
| `JWT::decode($jwt, JWK::parseKeySet($jwks)) (firebase/php-jwt)` | `JwtCodec(keys: JsonWebKeySet.parse(jwks).keys).verify(jwt)` | **async**; RS256 (RSA, 2048 bits or more), ES256 (EC P-256) and EdDSA (OKP Ed25519) keys verify; RS256 keys never sign. This checks the signature and, where present, exp, nbf and iat, as JWT::decode does: give JwtCodec issuer:, audience: and requiredClaims: to check the rest, or use JwksVerifier. Keys for encryption, other algorithms and malformed entries are skipped. |
| `new CachedKeySet($jwksUri, ...) (firebase/php-jwt)` | `JwksVerifier(uri, issuers: {...}, audience: ...)` | **async**; Fetches the provider's key set on first use, keeps it for its Cache-Control max-age less Age, refetches for an unknown kid at most every 10 seconds, over https without redirects; issuers and audience are required arguments, which php-jwt leaves to the caller to check; presets JwksVerifier.firebase(projectId) and JwksVerifier.google(clientId). |
| `config('jwt.required_claims') (tymon/jwt-auth)` | `JWT_REQUIRED_CLAIMS=exp,... / JwtCodec(requiredClaims: [...])` | The JWT guard requires exp by default (jwt-auth requires iss, iat, exp, nbf, sub and jti); empty requires nothing. A token without a required claim is refused like any invalid one, and an exp, nbf or iat outside the finite NumericDate range DateTime can hold always is. |
| `$user->tokenCan('posts:read')` | `await Auth.tokenGuard().tokenCan('posts:read')` | **async** |
| `Hash::make / check / needsRehash` | `await Hash.make / check, Hash.needsRehash` |  |
| `Crypt::encryptString / decryptString` | `await Crypt.encryptString / decryptString` | **async**; Byte-compatible with APP_CIPHER=AES-256-CBC or AES-256-GCM. |
| `Crypt::encrypt / decrypt` | `await Crypt.encrypt / decrypt` | **async**; PHP serialize() inside, as Laravel: maps and lists are arrays on both sides. |
| `php artisan env:encrypt / env:decrypt` | `dartisan env:encrypt / env:decrypt` | Same .env.encrypted file (default and --readable); decrypted in memory at boot with DARAVEL_ENV_ENCRYPTION_KEY or LARAVEL_ENV_ENCRYPTION_KEY. |
| `Gate::define / allows / denies / authorize` | `Gate.define / allows / denies / authorize` | **async** |
| `Gate::before(fn) / Gate::after(fn)` | `Gate.before((user, ability, args) => ...) / Gate.after((user, ability, result, args) => ...)` | result is an AuthResponse, denied where Laravel's is null. An after hook allows only what nothing else decided; it can also refuse what was allowed, which Laravel ignores. |
| `class PostPolicy` | `final class PostPolicy extends Policy<Post>` |  |
| `Response::denyAsNotFound() / denyWithStatus(423, $message)` | `AuthResponse.denyAsNotFound() / AuthResponse.denyWithStatus(423, message)` | Without a message the body says what the status is called (Not Found), as Laravel's handler. In a form request, await Gate.authorize(...) in authorize. |
| `(new AuthorizationException)->withStatus(404) / ->asNotFound()` | `AuthorizationException.withStatus(404)` | Thrown in a policy, it is the answer of Gate.allows and Gate.inspect too. |
| `RateLimiter::for('login', fn)` | `limiter.define('login', (request) => Limit.perMinute(5))` |  |
| `Limit::perMinute(60)->by($key)` | `Limit.perMinute(60).by(key)` |  |

## Cache, queue, events, scheduling

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `Cache::get / put / forget / has` | `await Cache.get / put / forget / has` | **async** |
| `Cache::remember($key, $ttl, fn)` | `await Cache.remember(key, ttl, () async {...})` | **async** |
| `Cache::flexible($key, [$fresh, $stale], fn)` | `await Cache.flexible(...)` | **async**; With nothing stored one caller computes and the others wait for its value, as remember does; Laravel runs the callback in every caller that misses. |
| `Event::listen(CacheHit::class / CacheMissed::class, fn)` | `Event.listen<CacheHit>(fn) / Event.listen<CacheMissed>(fn)` | Dispatched by every read (get, has, many, remember, flexible) while one of them, or CacheEvent, is listened to; a read nobody listens to dispatches nothing. KeyWritten and KeyForgotten are not dispatched: cache_operations_total on /metrics counts writes and forgets by store. |
| `Cache::tags(['people'])->put($key, $value, $ttl)` | `await Cache.tags(['people']).put(key, value, ttl: ttl)` | **async**; memory, process and redis stores (Laravel's layout on Redis); file and database cannot tag, as in Laravel. |
| `Cache::lock('name', 10)->get(fn)` | `await Cache.lock('name', ...)` | On the file store the lock holds across processes sharing the directory (a lock file) and across each process's isolates (the coordinator), both taken and released together. |
| `(none)` | `await Cache.lock('import', ttl: 15.seconds).refresh()` | **async**; Daravel-only: the owner extends its lock, checked and extended in one step in every store; false when it expired or another owner holds it. |
| `Cache::increment($key) on a value that is not a number` | `await Cache.increment(key)` | **async**; The database store leaves the value alone and throws a StateError, where Laravel's DatabaseStore answers false (an int result cannot); the memory and file stores count it as 0, as Laravel's array and file stores do. Cache values are not interchangeable between Laravel and Daravel (each serializes its own way, so a Laravel counter is not a number here): give each its own CACHE_PREFIX. |
| `CACHE_STORE=array / Cache::store('array')` | `CACHE_STORE=array / Cache.store('array')` | The memory store (per isolate), unless a store named array is registered. |
| `SendEmail::dispatch($user)` | `await Queue.dispatch(SendEmail(user))` | **async** |
| `Concurrency::run([fn () => 1, fn () => 2])` | `await Concurrency.run<int>([() => 1, () => 2])` | **async**; on worker isolates: no facades in a task |
| `Concurrency::defer([fn () => report()])` | `await Concurrency.defer([report])` | **async** |
| `Concurrency::driver('sync')->run($tasks)` | `await Concurrency.sync(() => Concurrency.run(tasks))` | **async** |
| `Queue::route(SendEmail::class, 'emails')` | `Queue.manager.route<SendEmail>(queue: 'emails')` |  |
| `SendEmail::dispatch()->withoutDelay()` | `.withoutDelay()` |  |
| `public $deleteWhenMissingModels = true` | `bool get deleteWhenMissingModels => true` |  |
| `#[DebounceFor(60)]` | `Duration? get debounceFor => ...` |  |
| `Queue::later($delay, $job)` | `await Queue.later(delay, job)` | **async** |
| `public function tags() (Horizon)` | `List<String> get tags` |  |
| `Queue::size('default')` | `await Queue.connection().size('default')` | **async** |
| `QUEUE_CONNECTION=database` | `QUEUE_CONNECTION=database` | Laravel's jobs table and payloads; a Laravel app can share it, each skipping the other's jobs (a job name registered in this app is always Daravel's). Stricter than Laravel: a delete or release acts only while the row is still the worker's reservation (Laravel's deleteReserved checks only that the row exists), a failed job is written to failed_jobs before it is removed (in one transaction on the same connection; Laravel removes it first), and a job at 255 attempts (the TINYINT column's limit, where Laravel's increment fails on MySQL) fails with MaxAttemptsExceededException without running, also with tries 0. |
| `(none)` | `await (Queue.connection() as BrowsableQueueDriver).pending('default', limit: 50)` | **async**; Daravel-only: the waiting jobs of a queue without reserving them (memory, database, redis), for queue dashboards such as daravel_horizon. |
| `php artisan queue:retry {id\|all}` | `await App.make<QueueManager>().retryFailed(uuid) / retryAllFailed()` | **async**; What queue:retry and the Horizon dashboard's retry use. retryAllFailed reads failed_jobs a page at a time up to the last id there was when it began, one run at a time (a lock), and leaves a job whose payload cannot be read, or that is in its queue still (Redis), in failed_jobs, reported as skipped; Laravel pushes such a payload as null. queue:retry --queue=name retries a queue's failed jobs, as Laravel; all --queue=name retries that queue only, where Laravel's all takes every queue. |
| `Horizon's routes/web.php (horizon.stats.index, horizon.failed-jobs.show, horizon.retry-jobs.show, ...)` | `.withHorizon(createApp: createApp) + Gate.define('viewHorizon', ...) or HorizonDashboard.auth` | daravel_horizon: the same route names under HORIZON_PATH, plus horizon.stream (server-sent events) and horizon.retry-all; batches wait for a core batch repository. |
| `Horizon::auth(fn ($request) => ...)` | `HorizonDashboard.auth((request) => ...)` | daravel_horizon: decides outside APP_ENV=local instead of the viewHorizon gate; a callback that throws denies, logged. |
| `(none)` | `await (Queue.connection() as ReclaimableQueueDriver).reclaim('default', jobId)` | **async**; Daravel-only: a reserved job of a worker known to be gone is available again at once, attempts kept, instead of after retry_after. |
| `(none)` | `await (Queue.connection() as AttemptReclaimableQueueDriver).reclaimReservation('default', jobId, attempts: attempt)` | **async**; Daravel-only: the same, only while the job is still the reservation of that attempt (memory, database, redis), so a job another worker reserved since stays with it; daravel_horizon uses it. Laravel Horizon hands no job back: a killed worker's job waits for retry_after. |
| `(none)` | `worker.reassign(['high', 'default'])` | Daravel-only: a running worker polls other queues from its next job on (daravel_horizon auto-scaling). |
| `php artisan queue:prune-batches --hours=48 --unfinished=72 --cancelled=72 / queue:prune-failed --hours=48` | `dartisan queue:prune-batches --hours=48 --unfinished=72 --cancelled=72 / queue:prune-failed --hours=48` | Laravel's options, defaults (24 hours), comparisons and output lines; the rows go 1,000 at a time. The hours are whole numbers from 0 to 876000 (100 years), digits only; any other value is a usage error. |
| `php artisan queue:pause database:default / queue:continue` | `dartisan queue:pause database:default / queue:continue` |  |
| `public $maxExceptions = 3;` | `int? get maxExceptions => 3;` |  |
| `php artisan queue:work --memory=128` | `dartisan queue:work --memory=128` |  |
| `php artisan queue:work --force` | `dartisan queue:work --force` | Takes jobs while the application is down; without it a worker waits for `up`. A Horizon supervisor has `force: true`. |
| `(none)` | `.withEmbeddedWorker('indexer', (app, control) async {...}); dartisan serve --embed-worker=indexer` | Daravel-only: an isolate of a package or the application beside the HTTP server, with the queue worker's respawn and stop (daravel_horizon's supervisor). |
| `(none)` | `.withCoordinatorService(MyService.new)` | Daravel-only: process-wide state every worker isolate reaches, in every topology. |
| `class SendEmail implements ShouldQueue` | `final class SendEmail extends Job` |  |
| `event(new OrderShipped($order))` | `await Event.dispatch(OrderShipped(order))` | **async** |
| `Event::listen(OrderShipped::class, fn)` | `Event.listen<OrderShipped>((e) async {...})` |  |
| `Event::fake() / Queue::fake()` | `Event.fake() / Queue.fake()` |  |
| `Schedule::command('reports:send')->daily()` | `schedule.command('reports:send').daily()` |  |
| `->everyFiveMinutes() / dailyAt('13:00')` | `.everyFiveMinutes() / .dailyAt('13:00')` |  |
| `->twiceMonthly(1, 16, '13:00') / daysOfMonth(1, 10, 20) / quarterlyOn(4, '14:00') / yearlyOn(6, 1, '17:00')` | `.twiceMonthly(1, 16, '13:00') / .daysOfMonth([1, 10, 20]) / .quarterlyOn(4, '14:00') / .yearlyOn(6, 1, '17:00')` |  |
| `->lastDayOfMonth('15:00')` | `.lastDayOfMonth('15:00')` | The cron day `L`, looked up in each month; Laravel puts the last day of the current month into the expression. |
| `->days([0, 3]) / tuesdays() / saturdays()` | `.days([0, 3]) / .tuesdays() / .saturdays()` | A list of numbers; Laravel also takes '1-5' and separate arguments. |
| `->withoutOverlapping() / onOneServer()` | `.withoutOverlapping() / .onOneServer()` |  |
| `->evenInMaintenanceMode()` | `.evenInMaintenanceMode()` | Every other due task is skipped while the application is down. |
| `->everyTenSeconds() / everySecond()` | `.everyTenSeconds() / .everySecond()` | Ticks on fixed seconds of the minute; a tick still running is skipped. |
| `->timezone('America/New_York')` | `.timezone('America/New_York')` |  |
| `config('app.schedule_timezone')` | `SCHEDULE_TIMEZONE` | No fallback to APP_TIMEZONE in 1.x (doctor warns). |
| `php artisan schedule:clear-cache` | `dartisan schedule:clear-cache` |  |
| `php artisan schedule:interrupt` | `dartisan schedule:interrupt` | Needs a CACHE_STORE the scheduler shares. |

## Resources, storage, logging, config

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `class UserResource extends JsonResource { toArray }` | `final class UserResource extends JsonResource<User> { toArray }` |  |
| `class PostResource extends JsonApiResource` | `final class PostResource extends JsonApiResource<Post>` | toType is required: no reflection |
| `PostResource::collection($posts)` | `JsonApiResource.collection<Post>(posts, PostResource.new)` |  |
| `JsonApiResource::configure(version: '1.1')` | `JsonApiResource.configure(version: '1.1')` |  |
| `JsonSchema::object([...])` | `JsonSchema.object({...})` |  |
| `UserResource::collection($users)` | `JsonResource.collection(users, UserResource.new)` |  |
| `->additional([...])` | `.additional({...})` |  |
| `$this->when($cond, $value) / whenLoaded('posts')` | `when(cond, () => value) / whenLoaded('posts')` |  |
| `public function with($request)` | `Map<String, Object?> withMeta(Request? request)` | `with` is a reserved word in Dart. |
| `Storage::disk('public')->put($path, $contents)` | `await Storage.disk('public').put(path, contents)` |  |
| `Storage::copy($from, $to) / Storage::move($from, $to)` | `await Storage.disk().copy(from, to) / move(from, to)` | Onto the same normalised path, both do nothing once the file is found (Flysystem 3.36: ResolveIdenticalPathConflict::TRY, and its local adapter skips an identical copy), on every disk. A path naming the disk root (an empty one, '.', 'dir/..') is no file: exists is false, reads are not found, writes and URLs throw StorageException. On Windows, a file on a local disk that somebody holds open can be neither moved nor replaced: move and put throw, and the files stay as they were. |
| `Storage::url($path)` | `Storage.url(path)` |  |
| `Storage read-through driver` | `ReadThroughDisk(primary: a, fallback: b)` |  |
| `Cache::touch($key, $ttl)` | `Cache.touch(key, ttl)` |  |
| `(new WithoutOverlapping($key))->shared()` | `WithoutOverlapping(key, shared: true)` |  |
| `Storage::download($path, $name)` | `await Storage.download(path, name: name)` |  |
| `Storage::response($path)` | `await Storage.response(path, request: request)` |  |
| `response()->download($path, $name)->deleteFileAfterSend()` | `await Response.download(path, name: name, deleteFileAfterSend: true)` |  |
| `response()->streamDownload($callback, $name)` | `Response.streamDownload(stream, name: name) / Response.downloadBytes(bytes, name: name)` | The content type comes from the name (else application/octet-stream), where Laravel sends text/html; a stream instead of a callback that echoes. |
| `response()->file($path)` | `await Response.file(path, request: request)` |  |
| `public/ (served by the web server)` | `.withStatic('public', prefix: '/assets')` | Scanned at boot, served by name only; dartisan static:hash writes the versions for production. |
| `asset('css/app.css')` | `asset('css/app.css')` | Adds ?v= with a SHA-256 prefix; that URL is cached for a year (immutable). |
| `Vite::asset('resources/js/app.js')` | `Assets.vite('resources/js/app.js')` | Reads public/build/manifest.json. |
| `Storage::disk('s3')->temporaryUrl($path, now()->addMinutes(30))` | `Storage.disk('s3').temporaryUrl(path, expiration: 30.minutes.fromNow)` | package:daravel_s3 (withS3()); same AWS_* variables. |
| `Storage::disk('s3')->temporaryUploadUrl($path, $expiration)` | `Storage.disk('s3').temporaryUploadUrl(path, expiration: ...)` | Returns url and headers, as Laravel's array. |
| `Storage::disk('s3')->providesTemporaryUrls()` | `Storage.disk('s3').providesTemporaryUrls` | True for a TemporaryUrlDisk: an S3 disk, or Storage.fake() (a placeholder URL with ?expiration=, as Laravel's fake). The local disks give none: Laravel's need 'serve' => true and its route, which Daravel has not; temporaryUrl on them throws StorageException. providesTemporaryUploadUrls too. |
| `Storage::disk('s3')->put($path, $contents, ['ContentType' => $type])` | `await Storage.disk('s3').putWithOptions(path, contents, DiskWriteOptions(contentType: type))` | putStreamWithOptions and copyWithOptions too (a copy with a content type replaces the source's metadata, S3's REPLACE directive). A disk that stores no metadata (local, Storage.fake()) writes the bytes only, as Flysystem's local adapter ignores mimetype. |
| `Http::withToken($t)->retry(3, 100)->post($url, $data)` | `await Http.withToken(t).retry(3).post(url, json: data)` | **async** |
| `Http::retry(3, [100, 200, 500])` | `Http.retry(3, backoff: Http.backoffSequence([...]))` |  |
| `Http::retry(3, 100, fn ($exception, $request) => ...)` | `Http.retry(3, when: (response, error) => ...)` | Every failed response is retried by default, as in Laravel; when: Http.retryOnConnectionOr5xx leaves other 4xx alone. |
| `(none)` | `Http.retry(5, backoff: Http.exponentialBackoff(), jitter: 0.2, honorRetryAfter: true)` | Daravel-only: exponential waits, jitter and Retry-After on 429/503. |
| `Http::withoutRedirecting()->get($url)` | `await Http.withoutRedirecting().get(url)` | **async**; The 3xx is the response. Without it up to five redirects of a GET or HEAD, and the 303 of a POST, are followed. |
| `(none)` | `Http.breaker(service: 'payments', failures: 5, coolDown: 30.seconds, maxConcurrent: 20)` | Daravel-only: calls to a service that keeps failing (5 failures a minute that are half of its calls) throw HttpBreakerException at once (503 with Retry-After when uncaught) until one call after the cool-down succeeds; counted per isolate. |
| `Http::fake([...]) / Http::assertSent(...)` | `Http.fake({...}).assertSent(...)` |  |
| `Http::attach('file', fopen($path, 'r'), 'photo.jpg')->post($url, $data)` | `await Http.attach('file', File(path), filename: 'photo.jpg').post(url, form: data)` | **async**; Streamed: a File or Stream is read as the connection sends it; exact Content-Length when every length is known, else chunked. A request with a Stream part is not retried. |
| `Http::assertSent(fn ($request) => $request->hasFile('file', $contents, $name))` | `http.assertSent((request) => request.hasFile('file', contents: contents, filename: name))` | The fake reads every part into request.parts (ClientPart). |
| `Http::sink(storage_path('app/a.pdf'))->get($url)` | `await Http.sinkToFile(File(path)).get(url) / Http.sink(Storage.disk('s3'), path).get(url)` | **async**; Streamed through Disk.putStream or a temporary file, never held whole; only a 2xx body is written (Guzzle writes any), and the timeout and maxResponseSize (32 MiB by default) cover the download. response.bytesWritten gives the size. |
| `php artisan down --secret / up` | `dartisan down --secret / up` | Same storage/framework/down file; bypass cookie daravel_maintenance. |
| `APP_MAINTENANCE_DRIVER=cache, APP_MAINTENANCE_STORE=redis` | `APP_MAINTENANCE_DRIVER=cache, APP_MAINTENANCE_STORE=redis` | Laravel's payload under illuminate:foundation:down, after CACHE_PREFIX, with no expiry; servers read it at most once a second, in the background after the first read, keep the last state when the store cannot be read, and answer as down before their first read. |
| `app()->maintenanceMode()->active()` | `await app.maintenanceMode.active()` | **async**; FileBasedMaintenanceMode or CacheBasedMaintenanceMode. |
| `Log::info($message, $context)` | `Log.info(message, context)` |  |
| `Log::withContext([...])` | `Log.withContext({...})` |  |
| `config('app.name')` | `Config.get<String>('app.name')` |  |
| `app(Service::class)` | `App.make<Service>()` |  |
| `resolve(Service::class)` | `inject<Service>() / maybeInject<Service>()` | The type is inferred where the value goes: `orders ?? inject()`. |
| `$this->app->singleton(...) in AppServiceProvider::register()` | `.withBindings((c) => c.singleton((c) => OrderService(c(), c())))` | Calling the container (`c()`) resolves the type each argument needs. |
| `now('Asia/Makassar')` | `Clock.nowIn('Asia/Makassar')` |  |
| `now()` | `Clock.now()` | Frozen by freezeTime()/travel() in tests. |

## Localization

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `__('auth.failed') / trans('auth.failed', ['name' => $name])` | `trans('auth.failed', {'name': name})` | No __: a leading underscore makes a Dart name private. |
| `trans_choice('apples', $count)` | `transChoice('apples', count)` | Laravel's plural rules for 280 locales. |
| `Lang::get / Lang::has` | `Lang.get / Lang.has` |  |
| `App::setLocale('id') / App::getLocale()` | `App.setLocale('id') / App.locale` | Per request, job or command scope. |
| `lang/id.json` | `lang/id.json (loaded at boot)` |  |

## Feature flags (Pennant)

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `Feature::define('beta', fn (User $user) => ...)` | `Feature.define('beta', (scope) => ...)` |  |
| `Feature::active('beta') / Feature::value('beta')` | `await Feature.active('beta') / Feature.value('beta')` | **async** |
| `Feature::for($team)->active('beta')` | `Feature.forScope(team).active('beta')` | `for` is a Dart keyword. |
| `Feature::activateForEveryone('beta')` | `Feature.activateForEveryone('beta')` |  |
| `EnsureFeaturesAreActive::using('beta')` | `'feature:beta'` | Same features table, scope format and 400 response. |

## Strings, helpers, collections

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `Str::slug / snake / camel / studly / kebab / title / headline` | `Str.slug / snake / camel / studly / kebab / title / headline` |  |
| `Str::limit / words / mask / squish` | `Str.limit / words / mask / squish` |  |
| `Str::after / before / between / start / finish` | `Str.after / before / between / start / finish` |  |
| `Str::contains / startsWith / endsWith` | `Str.contains / startsWith / endsWith` |  |
| `Str::plural / singular / pluralStudly` | `Str.plural / singular / pluralStudly` | English rules with common irregulars. |
| `Str::random / uuid / ulid / isUuid / isJson` | `Str.random / uuid / ulid / isUuid / isJson` |  |
| `Uri::of($url)->withQuery([...])` | `DaravelUri.of(url).withQuery({...})` |  |
| `Str::of($title)->after(':')->squish()->slug()` | `title.after(':').squish().slug()` | Str methods chain on the string itself. |
| `now()->addMinutes(10) / Carbon::now()->subDays(7)` | `10.minutes.fromNow / 7.days.ago` |  |
| `$date->diffForHumans() / isPast() / isToday() / startOfDay()` | `date.diffForHumans() / isPast / isToday / startOfDay` | Carbon's units and wording, en and id. |
| `$date->addMonth() / addMonthsNoOverflow(1) / startOfWeek() / between($a, $b)` | `date.addMonths(1) / addMonthsNoOverflow(1) / startOfWeek / isBetween(a, b)` | Same overflow rules as Carbon. |
| `Context::add('tenant_id', $id) / Context::get('tenant_id') / addHidden` | `Context.add('tenant_id', id) / Context.get<int>('tenant_id') / addHidden` | Logged, and carried into queued jobs. |
| `Number::format / percentage / currency / fileSize / abbreviate / ordinal` | `Number.format / percentage / currency / fileSize / abbreviate / ordinal` | en and id locales, as Laravel's intl output. |
| `abort_if / abort_unless` | `abortIf / abortUnless` |  |
| `retry(, fn, )` | `await retry(times, (attempt) async {...}, delay:)` | **async** |
| `rescue(fn, )` | `await rescue(() async {...}, fallback:)` | **async** |
| `once(fn)` | `once(key, () => ...)` | Keyed explicitly; memoized per request/job/command scope. |
| `blank / filled / tap / value / data_get` | `blank / filled / tap / value / dataGet` |  |
| `now() / today()` | `now() / today()` |  |
| `collect($rows)->pluck('email')` | `rows.pluck('email')` | Extensions on Iterable: no conversion to a Collection. |
| `->keyBy / groupBy / chunk / unique` | `.keyBy / groupBy / chunk / unique` |  |
| `->sum / avg / sortBy / sortByDesc / partition` | `.sumBy / avgBy / sortBy / sortByDesc / partition` |  |

## Testing

| Laravel | Daravel | Notes |
| :-- | :-- | :-- |
| `$this->getJson('/api/users')` | `await client.get('/api/users')` | **async** |
| `$this->postJson($uri, $data)` | `await client.post(uri, json: data)` | **async** |
| `$this->actingAs($user)` | `client.actingAs(user)` |  |
| `$this->get('/login') (session kept in memory, CSRF skipped)` | `client.browser().get('/login')` | **async**; A CookieJar keeps the cookies the application sets and the XSRF-TOKEN cookie goes back as X-XSRF-TOKEN, since Daravel reads the session from its cookie and checks CSRF in tests too. browser(xsrf: false) tests the 419. |
| `$this->followingRedirects()` | `client.followingRedirects()` |  |
| `$this->withSession(['cart' => [...]])` | `client.withSession({'cart': [...]})` | Needs daravel_session's web group on the route. |
| `$this->withCookie($name, $value) / withCookies` | `client.withCookie(name, value) / withCookies` | Encrypted with Laravel's CookieValuePrefix, as EncryptCookies expects. |
| `$this->withUnencryptedCookie($name, $value) / withUnencryptedCookies` | `client.withUnencryptedCookie(name, value) / withUnencryptedCookies` |  |
| `->assertSessionHas($key, $value) / assertSessionHasAll / assertSessionMissing` | `.assertSessionHas(key, value) / assertSessionHasAll / assertSessionMissing` | A value, a Matcher or a bool Function(Object?) (Laravel's closure). |
| `->assertSessionHasErrors(['email']) / assertSessionHasNoErrors / assertSessionDoesntHaveErrors` | `.assertSessionHasErrors(['email']) / assertSessionHasNoErrors / assertSessionDoesntHaveErrors` |  |
| `->assertSessionHasInput('email')` | `.assertSessionHasInput('email')` |  |
| `$this->assertAuthenticated('web') / assertGuest / assertAuthenticatedAs($user)` | `response.assertAuthenticated(guard: 'web') / assertGuest / assertAuthenticatedAs(user)` | On the response: the user each guard had when the request ended; a guard nothing asked counts as a guest. |
| `->assertRedirect('/path') / assertRedirectContains` | `.assertRedirect('/path') / assertRedirectContains` | Compares absolute URLs, as assertLocation does. |
| `->assertCookie / assertPlainCookie / assertCookieExpired / assertCookieMissing` | `.assertCookie / assertPlainCookie / assertCookieExpired / assertCookieMissing` |  |
| `->assertOk() / assertCreated() / assertUnprocessable()` | `.assertOk() / .assertCreated() / .assertUnprocessable()` |  |
| `->assertJsonPath('data.id', 1)` | `.assertJsonPath('data.id', 1)` |  |
| `->assertJsonMissingPath('data.password')` | `.assertJsonMissingPath('data.password') / .assertJsonPathExists('data.deleted_at')` | assertJsonPath(path, null) also passes when the path is missing, as in Laravel; assertJsonPathExists requires the field, also a null one. |
| `use RefreshDatabase;` | `refreshDatabase(() => createApp(env: testEnv()))` |  |
| `$this->freezeTime() / travel(5)->minutes()` | `freezeTime() / travel(5.minutes)` |  |
| `$this->artisan('stock:report', ['--next' => true])->assertExitCode(0)` | `(await db.dartisan(commands, ['stock:report', '--next'])).assertExitCode(0)` | **async**; In the test's application and transaction; dartisan(app, commands, args) without refreshDatabase. |
| `->expectsQuestion($q, $a) / expectsConfirmation / expectsChoice` | `.expectsQuestion(q, a) / expectsConfirmation / expectsChoice` | Before the await, in the order the command asks. |
| `->expectsOutput / doesntExpectOutput / expectsOutputToContain / expectsTable / assertSuccessful` | `.expectsOutput / doesntExpectOutput / expectsOutputToContain / expectsTable / assertSuccessful` | After the await; stderr has its own (expectsErrorOutput). |

## Middleware aliases

| Laravel | Daravel |
| :-- | :-- |
| `auth` | `auth` |
| `auth:sanctum` | `auth:token` |
| `throttle` | `throttle` |
| `can` | `can` |
| `signed` | `signed` |
| `cache.headers` | `cache.headers` |
| `auth.session` | `auth.session` |
| `Laravel\Pennant\Middleware\EnsureFeaturesAreActive` | `feature` |

## Not available yet

| Laravel | Plan |
| :-- | :-- |
| optional() helper | Not planned: Dart has ?. and ?? |
| app() / route() / url() global helpers | Use App.make<T>(), router.url(...); a global app() would be shadowed by the idiomatic app variable |
| dd() / dump() | Not planned: use print or Log in development |
