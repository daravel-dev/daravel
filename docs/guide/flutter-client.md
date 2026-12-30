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
| `raw: true` beside a shape | the same types; a list that is returned without a resource needs it, a paginator is read without it too |
| `'title': 'User'` in a schema | the model's name: a schema reused inside other responses (the `user` of a token response) is the same `User` class; another object with that title is `User2` when the two differ in Dart: in a field, its type or whether it may be `null` (not in a `description` or a `maxLength`, nor in a `format` that leaves the type as it is), and a note says so |
| `oneOf: [User, {'type': 'null'}]` (or `anyOf`), `'type': ['object', 'null']` | a nullable `User?` field; as the `items` of a list `List<User?>`, as a whole answer `Future<User?>` |
| `{r'$ref': '#/components/schemas/User'}` | the model that `.returns(..., name: 'User')` registers, or else the first with `'title': 'User'`; `Object?` when there is neither, and a note says so |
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
last try its error is thrown. A failure that the server repeats
(`Idempotency-Replayed`) ends the tries at once: the handler ran and failed,
and this key gets no other answer. A try that timed out is told to abort before the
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

Keep the key as long as the outcome is open: after a lost connection, a
timeout, or an `ApiException` whose `replayed` is false. One whose `replayed`
is true is the final answer to that key. The order was begun and failed, and
may exist in part. With a `409` its answer is gone: it was most likely done,
but the server cannot promise it. So do not send it again under the same key
(nothing changes) or by itself under a new one (it could be the second). Show
it to the user, who looks whether the order is there; their next tap is a new
call with a new key:

```dart
try {
  await api.orders.store(productId: 7, idempotencyKey: key);
} on ApiException catch (error) {
  if (error.replayed) {
    // Out of the queue: "This order may not have gone through. Check it."
  }
}
```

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
closures and wildcard (`tags.*`) rules, are left out. So is every rule of a
field that an `exclude` rule can drop, and of what is below it. The input class
lists them ("Checked by the server only"), and so does the command's output. The
server stays the authority: a client that passes still gets a 422 when, for
example, the email is taken.

A field that is null is not sent, except one with `present|nullable`: the
server refuses the request without its key. In a query and next to a file,
where there is no null, it is sent as an empty text. A list or a map is written
there as PHP's `http_build_query` does, `ids[0]=1&ids[1]=2`, and a boolean as
`1` or `0`. An empty list is not sent there, so to the server it is a field that
was not given: next to a file, say with another field that a list was emptied.
Inside a list, an empty one with items after it arrives as null, as the others
keep their places.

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
input get every field; give a provider the same map or list object at every
build, or it fetches again each time, and a new one when what is in it
changes: a map that you change in place is still the same to it.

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

## Old versions of the app

People keep an old version of a mobile app installed for months. Before a
release, `dartisan api:breaking` compares the API as it is now with the one
an old client was built for, and names each change that breaks that client:

```bash
dart run bin/dartisan.dart api:breaking --against=v1.2.0
```

```text
BREAKING GET /api/users/{id} (UserController@show): response 200: field "data.email" removed
WARNING POST /api/orders (OrderController@store): response 201: field "data.status" new value "held"
1 breaking, 1 warning, 0 unknown (against openapi.json committed at v1.2.0, 3f32102)
5 responses declare no body, 2 requests declare no rules; a change there is not seen
```

| Finding | What it means | Examples |
| :-- | :-- | :-- |
| `BREAKING` | The old client fails, or loses something it reads | a route removed; a new required field; a stricter rule (of [those it sees](#what-it-does-not-see)); a login now needed; a response field removed, retyped or now nullable |
| `WARNING` | The generated client goes on, the app around it may not expect this | a new enum value; `200` that became `201` with a body old clients read; a request field that is now ignored |
| `UNKNOWN` | The two versions differ and the documents do not say enough to judge | a response that no longer has `.returns(...)`; a changed `pattern` |

What is added and optional is no finding, and neither is documentation.

| Option | Meaning |
| :-- | :-- |
| `--against` | A git ref (tag, branch, commit) or an OpenAPI 3 document in JSON, relative to the project |
| `--allow` | A file of accepted findings |
| `--strict` | A `WARNING` or an `UNKNOWN` fails too |
| `--json` | The result as JSON, with the list of the bodies that are not declared (`unseen`) |

The exit code is `0` when nothing breaks, `1` when something does (only
`BREAKING` counts, unless `--strict`), and `2` when it could not compare.

For a git ref, the command reads the `openapi.json` committed there. A new
project keeps that file out of git, so most often there is none: then the
command checks the ref out in a temporary git worktree, runs `dart pub get`
and that version's own `openapi:generate` there with a copy of your current
`.env` files, and removes the worktree and the copy, also after an error or
Ctrl-C. The last lines say which of the two it was. The old application
boots with your current settings, so its database is the one in your
`.env`. When it does not boot, what it printed is not shown, because it can
hold values of the `.env`. Each step has ten minutes; one that waits for
something longer is stopped, with exit code 2. To save the time this takes, remove
`openapi.json` from `.gitignore` and commit it with each release.

Give only a ref you trust. `dart pub get` and the application of that ref run
with your rights and can read the copy of your `.env` files: never name the
branch of a stranger's pull request in CI. If the worktree cannot be removed,
the command prints its path, for you to delete; nothing removes it when the
command itself is killed, as with `SIGKILL`.

### Accepting a change

A finding you accept goes into a file, as printed, under a `#` line with the
reason. The reason counts for the lines below it, up to the next empty line;
a finding without one is refused:

```text
# No app since 3.1 shows the address, and 3.0 is refused at the start.
BREAKING GET /api/users/{id} (UserController@show): response 200: field "data.email" removed
```

```bash
dart run bin/dartisan.dart api:breaking --against=v1.2.0 --allow=api-accepted.txt
```

### In CI

Compare with the release that the oldest app still in use was built for.
Name that release itself, never a ref that a pull request brings along: its
code would run with the `.env` of the job.
`actions/checkout` fetches one commit only, so the step fetches the tag
first:

```yaml
- run: cp .env.example .env
- name: Changes that break installed apps
  run: |
    git fetch --depth=1 origin tag v1.2.0
    dart run bin/dartisan.dart api:breaking --against=v1.2.0 --allow=api-accepted.txt
```

### What it does not see

The command compares two OpenAPI documents, so it is silent about what they
do not hold. No finding is no proof for these:

- **Guards.** `auth` and `auth:<guard>` are documented alike: a route that
  moves to another guard is not a finding. Neither is a middleware that is
  not recognised by its alias.
- **Most rules.** The document holds the types, `required`, `present`,
  `accepted`, `declined`, `sometimes`, `nullable`, `confirmed`, `in` and
  enums, `regex`, `digits` and `digits_between` (added: `BREAKING`, changed:
  `UNKNOWN`), the formats of `email`, `url`, `uuid`, `date` and passwords,
  that a field is a file, and `min`, `max`, `between` and `size` of a
  string, a number, a list or a file (there `UNKNOWN`). Any other rule that
  is added or made stricter is no finding: `prohibited`, comparisons
  (`after`, `gt`, `same`), `starts_with`, `not_in`, the types that `mimes`
  allows, `exists`, `unique`, closures and rules of your own without a
  `schemaHint`.
- **Conditions.** A field that only some requests need (`required_if`,
  `required_with`, `exclude_unless:kind,company|required`, `Rules.when`) is
  optional in the document. Its description names the condition, and a
  description is not compared, except that of a file (`UNKNOWN`): such a field
  that is new is no finding, although the server refuses old clients that meet
  the condition.
- **WebSocket routes.** They are not in the document, so one that is removed
  or changed is no finding.
- **Validation in the handler.** `request.validate(...)` is not in the
  document; `.validates(...)` and `.rules(...)` are.
- **Bodies that nobody declared.** A response without `.returns(...)` and a
  request without rules. The last line counts them, and `--json` lists them.
- **Behaviour.** The same field with another meaning, order or unit.

A document written by an older Daravel, committed or generated from the old
ref, can also differ because `openapi:generate` itself has learned to say
more since. Before 1.31 it called `address` optional when `address.city` is
required, allowed null for `required|nullable`, and did not know `present`,
`accepted`, `declined` and `digits`: compared with such a version these are
`BREAKING`, although the server always refused the request. Accept those
findings with that reason.
