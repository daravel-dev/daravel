# Flutter client

`dartisan client:flutter` generates a typed Dart client package from your
routes. The package is plain Dart on `package:http`, so it works in a
Flutter app (mobile and desktop) and in Dart command-line tools. Because the
server and the app share a language, the client is built from the server's
own route table and validation rules, not from a hand-written spec, and you
don't need `build_runner`.

```bash
dart run bin/dartisan.dart client:flutter --output=../mobile/packages/app_client
```

| Option | Default | Meaning |
| :-- | :-- | :-- |
| `--output` | `../app_client` | Directory of the package, relative to the app |
| `--package-name` | `app_client` | Package name, also the client class (`AppClient`) |
| `--prefix` | `/api` | Only routes under this path (`/` for all) |
| `--base-url` | `APP_URL` | Default base URL of the client |
| `--locale` | `APP_LOCALE` | Language of the validation messages |
| `--state` | none | State adapters: `riverpod`, `bloc`, `cubit` (comma-separated) |
| `--watch` | | Regenerate when routes, requests, resources or `.env` change |

Add it to the Flutter app with a path dependency (`app_client: {path:
packages/app_client}`) and run the command again whenever the routes
change. Generated files are overwritten. `pubspec.yaml` and
`analysis_options.yaml` are written only once, so you can add to them.

## What comes from where

The command boots the application like `openapi:generate` and reads each
route's metadata ([Routing](routing.md#declared-validation-and-responses)).
A new project (`dartisan new`) already declares it for its auth routes, so
`api.auth.register(...)`, `login(...)`, `me()` and `logout()` are typed from
the start:

| On the route | In the client |
| :-- | :-- |
| `.name('users.store')` | `api.users.store(...)`; a one-segment name such as `ping` is a method on the client itself |
| `{id}` with `.whereNumber('id')` | a positional `int id` (other parameters are `String`) |
| `.validates(FormRequest)` / `.rules({...})` | named parameters typed from the rules, plus an input class with the rules checked on the device |
| `.returns(schema, name: 'User')` | a `User` model with `fromJson` and `toJson`; date-time strings are `DateTime` |
| `shape: .paginated` / `.simplePaginated` / `.cursorPaginated` | `ApiPage<User>`, `SimplePage<User>`, `CursorPage<User>` and a `page` or `cursor` parameter |
| `shape: .collection` | `List<User>` |
| `'title': 'User'` in a schema | the model's name: a schema reused inside other responses (the `user` of a token response) is the same `User` class |
| `oneOf: [User, {'type': 'null'}]` (or `anyOf`), `'type': ['object', 'null']` | a nullable `User?` field |
| `.returns(const {}, status: 204)` | `Future<void>` |
| `.returnsFile(contentType: ...)` | `Future<ApiFile>`: the bytes, the `Content-Disposition` file name (`filename*` first) and the content type |
| `file` rules | `http.MultipartFile` parameters, sent as `multipart/form-data` |
| `router.ws(...)` | a method returning the `ws://` / `wss://` URL |
| no metadata | `Future<Object?>` with a `body` or `query` map |

```dart
final api = AppClient(baseUrl: 'https://api.example.com');

final user = await api.users.store(
  name: 'Teo',
  email: 'teo@example.com',
  password: 'Secret123',
  passwordConfirmation: 'Secret123',
);

final ApiPage<User> page = await api.users.index(page: 2);
print('${page.items.length} of ${page.total}');
```

## Errors

Laravel's error bodies become exceptions:

| Status | Exception | Useful fields |
| :-- | :-- | :-- |
| 422 | `ValidationException` | `errors` per field, `first('email')` |
| 401 | `UnauthenticatedException` | |
| 429 | `TooManyRequestsException` | `retryAfter` |
| other 4xx/5xx | `ApiException` | `status`, `message`, `body` |

```dart
try {
  await api.users.store(...);
} on ValidationException catch (e) {
  setState(() => emailError = e.first('email'));
}
```

## Safe retries

A phone loses connections, often after the server has done the work. A write
to a route with [`.idempotent()`](routing.md#safe-retries) is therefore sent
again by the client, with one random `Idempotency-Key` for all tries of a
call, so the server runs it once:

```dart
final order = await api.orders.store(productId: 7); // up to 6 tries, 1 order
```

It is sent again after a lost connection, no answer within 60 seconds, a
`502`, `503` or `504`, and a `409` with `Retry-After` (the first try still
runs on the server). The wait doubles from half a second to at most 30
seconds, partly random, and is never shorter than `Retry-After`. After the
last try its error is thrown. A try that timed out is told to abort before the
next one starts, and the default HTTP client then stops its upload. An
`httpClient:` of your own that cannot abort a request gets no further try once
it began to read the body as a stream. One that takes the whole body at once
cannot be noticed: it may still upload the old try beside the next, and the
server runs only one of them because their key is the same.

A write to a route without the option is never sent again: the client
cannot know whether it was done. A `GET` can be repeated safely, but the
client does so only when you ask, so that a screen without a network says
so at once:

```dart
final api = AppClient(
  retry: const RetryPolicy(
    retries: 3,
    delay: Duration(milliseconds: 250),
    maxDelay: Duration(seconds: 10),
    timeout: Duration(seconds: 20),
    reads: true, // GET too
    maxBytes: 32 * 1024 * 1024, // forms with files, 16 MiB by default
  ),
);
```

The `timeout` covers one whole try, uploads included: raise it for large
files. A form with files is held in memory so that it can be sent again,
because `package:http` gives the bytes of a file only once. Above `maxBytes`
(16 MiB unless you set it) it is read from its files while it is sent: once,
without a retry or a `timeout`. `RetryPolicy.none` turns retries off, for the client or, as `retry:`,
for one call.

When every try failed, the order may still exist. To send it later without a
second one, make the key yourself and keep it with the order, as an offline
queue does:

```dart
final key = newIdempotencyKey(); // stored with the order, before sending
await api.orders.store(productId: 7, idempotencyKey: key);
```

The server remembers a key for 24 hours, unless the route says otherwise, and
only in a [store that keeps it that long](routing.md#safe-retries): `database`
or `redis`, not the default `process`. A queue that sends hours later needs
one of those.
Send the same values each time: other values under the same key are a `422`,
which is thrown as a `ValidationException` without field errors.

## Validation on the device

Each input class has the server's rules as `static const rules`, a
`validate()` method returning the messages per field, and one
`validate<Field>` function per field that fits `TextFormField.validator`:

```dart
TextFormField(
  decoration: const InputDecoration(labelText: 'Email'),
  validator: UsersStoreInput.validateEmail,
);
```

The messages are not translated a second time. They were resolved by the
server's translator when the client was generated, with the form request's
`attributes()` and `messages()`, so they read exactly like the 422 the
server would send. The rule semantics are copied from the server too. They
cover empty values, `nullable`, `sometimes` and `bail`, and `min`/`max`
choose the string, numeric, array or file message by the value's type, as on
the server. A file field is checked on its `http.MultipartFile`, and its size
rules count kilobytes. The generator's test runs both on the same inputs and
expects the same messages.

Rules that need the server, such as `unique`, `exists`, dates, file types,
closures and wildcard (`tags.*`) rules, are left out. The input class lists
them ("Checked by the server only"), and so does the command's output. The
server stays the authority: a client that passes still gets a 422 when, for
example, the email is taken.

`confirmed` compares two fields, so a single-field validator skips it unless
you pass the other values: `validatePassword(value, {'password_confirmation':
confirmController.text})`. `validate()` on the whole input includes it.

## Tokens

Requests send `Authorization: Bearer <token>` when the client's `TokenStore`
has one. The default `MemoryTokenStore` forgets the token when the app
restarts. Implement `TokenStore` over `flutter_secure_storage` to keep it:

```dart
final class SecureTokens implements TokenStore {
  const SecureTokens(this.storage);
  final FlutterSecureStorage storage;
  @override
  Future<String?> read() => storage.read(key: 'token');
  @override
  Future<void> write(String? token) => token == null
      ? storage.delete(key: 'token')
      : storage.write(key: 'token', value: token);
}

final api = AppClient(tokens: SecureTokens(const FlutterSecureStorage()));
final login = await api.auth.login(email: email, password: password);
await api.tokens.write(login.token);
final me = await api.auth.me(); // sent with the token
```

## Server-sent events and WebSockets

`events(path)` reads a `Response.sse` stream as `SseMessage`s (`event`,
`data`, `id`, `json`). It ends at the server's `</stream>` event:

```dart
await for (final message in api.events('/api/orders/7/status')) {
  print(message.json);
}
```

A WebSocket route becomes a method that returns its URL. Connect with the
client's headers so the route's `auth` middleware sees the token:

```dart
final socket = await WebSocket.connect(
  api.socketRoomsByRoom('lobby').toString(),
  headers: await api.requestHeaders(),
);
```

On Flutter web, browsers can't set WebSocket headers and `package:http`
buffers streamed responses, so use these two on mobile and desktop.

## State management

`--state` adds adapters on top of the client. They use the pure-Dart
`riverpod` and `bloc` packages, which `flutter_riverpod` and `flutter_bloc`
build on, so `ProviderScope`, `BlocProvider` and `BlocBuilder` work with
them as usual. The command adds the dependencies to a new package's
`pubspec.yaml`. For an existing one, it prints the line to add.

```bash
dart run bin/dartisan.dart client:flutter --state=riverpod,cubit
```

**Riverpod** (`providers.dart`). There is one provider for the client and
a `FutureProvider.autoDispose` for each `GET` route that returns data. A
route with parameters is a family. With several parameters, the argument
is a record, which compares by value, so each build gets the same cached
request:

```dart
ProviderScope(
  overrides: [
    appClientProvider.overrideWithValue(
      AppClient(
        baseUrl: 'https://api.example.com',
        tokens: SecureTokens(storage),
      ),
    ),
  ],
  child: const App(),
);

final user = ref.watch(usersShowProvider(7)); // AsyncValue<User>
final page = ref.watch(usersIndexProvider(2)); // AsyncValue<ApiPage<User>>
ref.invalidate(usersShowProvider); // refetch
```

Writes have no provider. Call the client from a handler:
`ref.read(appClientProvider).auth.login(...)`.

**Cubit** (`cubits.dart`) and **Bloc** (`blocs.dart`). There is one per
route: `load(...)` for a `GET` and `submit(...)` for a write, or an event
such as `UsersShowRequested(7)` for a Bloc. The state is a
`RemoteState<T>`:

| State | Meaning |
| :-- | :-- |
| `RemoteIdle` | nothing requested yet |
| `RemoteLoading` | in flight; `previous` keeps the last data while reloading |
| `RemoteData` | `data` |
| `RemoteError` | `error`; `validation` is the `ValidationException` of a 422 |

```dart
BlocProvider(
  create: (_) => AuthLoginCubit(api),
  child: BlocBuilder<AuthLoginCubit, RemoteState<AuthToken>>(
    builder: (context, state) => switch (state) {
      RemoteLoading() => const CircularProgressIndicator(),
      RemoteError(:final validation) => Text(
        validation?.first('email') ?? 'Failed',
      ),
      _ => LoginForm(
        onSubmit: (email, password) => context.read<AuthLoginCubit>().submit(
          email: email,
          password: password,
        ),
      ),
    },
  ),
);
```

Untyped `body`/`query` maps are left out of the adapters, because a new
map on every build would never compare equal. Routes that declare their
input get every field.

## Watch mode

`--watch` regenerates the package whenever a file under `lib`, `routes`,
`bootstrap` or `config` changes, or `.env` does. The route table is compiled
into the running program, so each run is a fresh `client:flutter` process.
Changes saved during a run start another one. The generated package
itself is ignored when it sits inside the project. Keep it running next
to `dartisan serve --watch`:

```bash
dart run bin/dartisan.dart client:flutter --output=../mobile/packages/app_client --state=riverpod --watch
```
