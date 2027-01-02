# Teobiefy

`daravel_teobiefy` speaks teobiefy's encrypted payload protocol (v1), as a
Laravel API implements it, so the web and mobile clients of that API talk
to a Daravel backend without a line of change, and a Laravel and a Daravel
backend can serve the same clients during a migration.

The protocol, as the Laravel application implements it:

1. **Handshake.** The client sends its X25519 public key to
   `POST /api/v1/session-key`; the server answers with its own and a
   session id. Both derive a pair of session keys (libsodium's `crypto_kx`):
   the server decrypts with `rx` what the client encrypted with its `tx`,
   and the other way round.
2. **Requests.** A body `{"data_enc": ..., "nonce": ...}` (ChaCha20-Poly1305
   IETF, base64) with the `X-Session-Id` header is decrypted and its JSON
   object merged into the request input.
3. **Responses.** The `data` of the JSON answer is encoded, zstd-compressed,
   base64-encoded (not with `LIBSODIUM_PAYLOAD_V2_ENABLED=true`), sealed with the session's `tx` key and replaced by `data_enc` and
   `nonce`.

```bash
dart pub add daravel_teobiefy
```

```dart
// bootstrap/app.dart
import 'package:daravel_teobiefy/daravel_teobiefy.dart';

Application createApp() => Application.configure(basePath: basePath)
    .withTeobiefy()
    // ...
    .create();
```

<!-- include: packages/daravel_teobiefy/test/guide_examples_test.dart#teobiefy-routes -->
```dart
// routes/api.dart
void apiRoutes(Router router) {
  router
      .post('/v1/session-key', Teobiefy.handshake)
      .middleware([Mw.throttleLimit(maxAttempts: 30)])
      .name('session-key.store');

  router.group(middleware: const ['jwt', 'teobiefy'], (r) {
    r.get('/profile', ProfileController.show);
    r.post('/evaluation-class-students/{id}', EvaluationController.update);
  });
}
```
<!-- /include -->

`Mw.throttleLimit(maxAttempts: 30)` is Laravel's `throttle:30,1`; `jwt` is
the application's own authentication middleware.

```dotenv
LIBSODIUM_SESSION_TTL=1800            # seconds a session lives after its last use, four times that at most
LIBSODIUM_PAYLOAD_V2_ENABLED=false    # true: seal the zstd bytes, enc_v: 2
LIBSODIUM_LEGACY_KEY_ENABLED=false    # the old static key; keep it false
LIBSODIUM_LEGACY_KEY=
LIBSODIUM_STRICT_PAYLOAD=false        # true: only the decrypted payload reaches the handler
TEOBIEFY_ZSTD=compressed              # stored: zstd frames of stored blocks, as up to 1.28
```

`LIBSODIUM_STRICT_PAYLOAD=true` drops clear keys sent beside `data_enc`
(the Laravel application merges them, the payload winning) and answers
`406` to a clear body from a client that holds a session: an object with
fields, a list with entries, a text or a number. Turn it on once
every client encrypts everything; off, the behaviour is Laravel's.

These are the names the Laravel application reads, so one `.env` serves
both.

## Sessions

`Teobiefy.handshake` validates `client_public_key` (base64 of 32 bytes,
else `422`), derives the keys and keeps them in the cache under a random
64-hex session id for `LIBSODIUM_SESSION_TTL` seconds after each use, and for
four times that in all: two hours by default. A client that is still at work
then gets the `409` of an expired session and shakes hands again. The
answer is obiefy/api-response's envelope, as Laravel's:

```json
{
  "status": 200,
  "message": "Sesi enkripsi berhasil dibuat.",
  "data": {"session_id": "…64 hex…", "server_public_key": "…", "expires_in": 1800},
  "data_count": 3
}
```

The session id is not a credential: it names a key pair and grants
nothing. Authentication stays with the guard on the route. The handshake
is open by design (public endpoints encrypt too), hence the rate limit.

Sessions live in the default cache store, or in the `process` store when
the default keeps a copy per isolate: with several workers, a handshake
answered by one must hold on the others. The in-memory stores hold 10 000
entries and drop the least recently used beyond that, which would be sessions
idle longer than that many requests; Redis has no such cap.

The replay check keeps one small entry per encrypted request for as long as
its session can live, so for four times the TTL. In the `database`, `file` or
`redis` store size it for the requests of that time. With a cache in memory
these entries have a store of their own on the coordinator, which every worker
asks and which nothing that the application caches can push them out of. It
holds 100 000. When it is full the oldest goes, **whose body would be accepted
again** while its session lives, and the server logs a warning the first time:
with more encrypted requests than that in two hours use `CACHE_STORE=redis` or
`database`.

## The middleware

Put `teobiefy` on the routes whose payloads are encrypted, as the Laravel
application lists them.

- A request with `data_enc` is decrypted with the session's `rx` key and
  its JSON object merged into the input (`request.merge`); `data_enc` and
  `nonce` are removed. A body that does not decrypt is `406 Invalid
  payload`, and so is a body sent again: each nonce is remembered for the
  session's lifetime (the protocol has no timestamp, so this is the replay
  check; the Laravel application has none).
- A JSON response with a `data` key is encrypted with the session's `tx`
  key, unless `encryptResponse` leaves it in clear ([below](#answers-in-clear)).
  Other keys (`status`, `message`, `data_count`) stay in clear.
  Responses without `data`, and anything that is not JSON, pass as they
  are. JSON is what says so in its `content-type`, in whatever letter case.
  One that the handler compressed, or passes on from another server in `gzip`
  or `deflate`, is unpacked first; in any other `content-encoding`, or in
  another character set than UTF-8, it cannot be sealed and is a `500`:
  compress outside of this middleware. So is a part of a JSON file, which a
  client asks for with `Range`. Several texts of JSON in one body
  (`application/x-ndjson`) are no JSON here and pass in clear.
- Without a session and without the legacy key the answer is `409` with
  `type: SESSION_KEY_REQUIRED`, never plain data; the client handshakes
  again and repeats the request. A clear body from such a client is
  refused before the handler runs, and a session id the store does not
  know (expired, another server) is `409` even with the legacy key.
- A request that may change something (any method but `GET`, `HEAD` and
  `OPTIONS`) and sends a session id the store does not know gets that `409`
  before its handler on a route whose answers are encrypted, with or without a
  body: the client repeats it after the handshake, and the work is done once.
  See [writes with an expired session](#writes-with-an-expired-session) for
  what this cannot tell.
- While that store cannot be reached (Redis is down) a request with a
  session, and a handshake, is `503`. The session is still good: the client
  keeps its keys and tries again later. No handler ran. Seal the body anew
  for that: the store may have kept the old nonce without being able to say
  so, and a nonce that is sent again is a `406`. A `503` can also come from
  inside a handler, which may have written before it: repeat a write only on
  a route with [`.idempotent()`](routing.md#safe-retries).
- On such a route a repeat is compared by the input that was sealed, so the
  client sends the same `Idempotency-Key` and seals the body anew for each
  try. The same goes for `teobiefy.aes` and the profiles below. The answer is
  kept in clear in the store of the route and sealed again for each repeat,
  with the key of the session that asks: a client may handshake again between
  two tries. Without `auth` that is anyone at the same address who has the key
  and the input, so put the route behind `auth`.

`LIBSODIUM_PAYLOAD_V2_ENABLED=true` seals the zstd bytes directly and adds
`enc_v: 2`; clients recognise it by zstd's magic number after decrypting.
Enable it only once every client does, as in Laravel.

Responses are compressed zstd frames, as the PHP side's `zstd_compress`
writes them, from a compressor in pure Dart: no native library is needed.
On JSON they come out about as small as `zstd -3`'s (a synthetic exam
answer of 308 003 bytes becomes 26 977, where `zstd -3` writes 27 889
without its 4-byte checksum), and a block that would not shrink is stored
as it is. Every zstd decoder reads them (checked with the reference
`zstd -t` and `zstd -d`). A frame
of up to 1 MiB is a single segment, its window the size of the content; a
larger one declares a 1 MiB window, so a decoder that limits its window
(`zstd -d --memory=1MB` reads every one) needs no more than that.

`TEOBIEFY_ZSTD=stored` brings back the frames of 1.28 and earlier: stored
blocks only, as large as the JSON, for a client that cannot read
compressed frames. Every zstd decoder reads both kinds, so the clients of
the Laravel application need no change either way; another value warns
in `dartisan doctor` and keeps compressing. The same setting applies to
the `compressed` profiles below. An encoder the application gives
(`zstdEncoder`, next) is used whatever `TEOBIEFY_ZSTD` says.

### A zstd encoder

`zstdEncoder` replaces the function that writes those frames, so an
application can compress with its own encoder (libzstd through FFI, for
example, for another level or more speed) without forking the package.
`withTeobiefy` and `withTeobiefyProfiles` both take it. Without it each
uses the built-in writer: `TeobiefyCrypto.zstdFrame`, or
`TeobiefyCrypto.zstdStoredFrame` with `TEOBIEFY_ZSTD=stored`. With it,
the encoder is used whatever `TEOBIEFY_ZSTD` says.

<!-- include: packages/daravel_teobiefy/test/guide_examples_test.dart#teobiefy-zstd-encoder -->
```dart
// bootstrap/app.dart: Libzstd is the application's own FFI binding;
// level 3 is what the PHP side uses.
Uint8List compressPayload(Uint8List json) => Libzstd.compress(json, level: 3);

ApplicationBuilder withCompressedPayloads(ApplicationBuilder app) => app
    .withTeobiefy(zstdEncoder: compressPayload)
    .withTeobiefyProfiles(zstdEncoder: compressPayload);
```
<!-- /include -->

The encoder is a `TeobiefyZstdEncoder`, `FutureOr<Uint8List>
Function(Uint8List data)`. It gets the bytes that the built-in writer would
otherwise frame: on the `teobiefy` middleware the JSON of the response's
`data`; on a `compressed` profile the JSON of `data`, or, with
`TEOBIEFY_REPLAY_PROTECTION` and a `compressed_signed` or
`compressed_encrypted` profile, the replay envelope (`ts`, `rnonce`,
`payload`) that wraps it. The bytes are an unmodifiable view: an encoder that
writes into them throws.

It must return one complete Zstandard frame (RFC 8878) that any decoder reads,
without a dictionary and with nothing before or after it. The frame is sealed,
signed or base64-encoded as it is, so clients need no change; only its first
four bytes are checked, against the frame's magic number `28 B5 2F FD`.

It may return a `Future`, for example to compress a large body with
`Isolate.run`. The future must complete: the response waits for it and Daravel
sets no timeout, so an encoder that offloads its work should put its own
timeout on it.

If the encoder throws, its future fails, or its output does not start with the
magic number (raw JSON, an empty list), that response is framed by the
built-in writer instead, the one `TEOBIEFY_ZSTD` chooses (`zstdFrame`, or
`zstdStoredFrame` with `stored`), so a broken native library does not take
responses down. A warning is logged the first time, once for each of the two
paths of an application (the `teobiefy` middleware and the profiles) and in
each worker isolate; it names the type of the exception, not its message,
which could quote the payload. The encoder belongs to the application it was
given to: another one, a test's included, keeps its own.

### Writes with an expired session

A `DELETE`, or a `POST` without a body ("send the mail again"), with an
`X-Session-Id` that has expired is refused before the handler by what is known
then: the route has the `teobiefy` middleware, and `encryptResponse`, where
there is one, says that its answer is encrypted. What the handler would have
answered is not known, so:

- A route whose answer has nothing to encrypt (`204 No Content`, a text, JSON
  without `data`) is refused too, though its answer would have passed. A client
  that sends a session id shakes hands on the `409` and notices nothing. To
  serve it at once, let `encryptResponse` return false for the route, or take
  the middleware off it with `withoutMiddleware`. The same goes for a handshake
  that takes no body and sets `Teobiefy.handshakeAttribute` in its handler or
  in a middleware after `teobiefy`, if the client sends its old id there.
- As global middleware, `teobiefy` runs before the route is known. There a
  write without a body still runs, and its `409` comes after it. Put the
  middleware on the routes.
- An `encryptResponse` that reads what only the handler sets does not have it
  yet. If it throws or returns false then, the write runs, and the `409` still
  comes after it when the function returns true the second time. If it returns
  true, the write is refused, also where it would have returned false after the
  handler. Decide on the route instead.

A client that sends no `X-Session-Id` may not know the handshake at all, so its
write without a body runs. An answer without `data` reaches it; one with `data`
becomes the `409` after the work is done, unless the legacy key encrypts it. A
client that then shakes hands and repeats the request has the work done twice:
shake hands before the first write, or put
[`.idempotent()`](routing.md#safe-retries) on the route and send an
`Idempotency-Key`.

### Answers in clear

The Laravel application encrypts the answers of the routes it lists by
name; the other routes answer in clear, and its clients rely on that
(cheaper, cacheable, readable in logs). `encryptResponse` gives the
`teobiefy` middleware such a list: a function of the request that says
whether its answer is encrypted.

<!-- include: packages/daravel_teobiefy/test/guide_examples_test.dart#teobiefy-encrypt-response -->
```dart
// bootstrap/app.dart: these answers are encrypted, the others in clear.
ApplicationBuilder withPostEncryption(ApplicationBuilder app) =>
    app.withTeobiefy(
      encryptResponse: (request) =>
          Teobiefy.routeIs(request, const ['posts.show', 'comments.*']),
    );

// routes/api.dart
void postRoutes(Router router) {
  router.group(middleware: const ['teobiefy'], (r) {
    r.get('/posts', PostController.index).name('posts.index'); // clear
    r.get('/posts/{id}', PostController.show).name('posts.show');
    r
        .get('/posts/{id}/comments', CommentController.index)
        .name('comments.index');
  });
}
```
<!-- /include -->

`Teobiefy.routeIs(request, patterns)` is Laravel's `$request->routeIs()`:
the route's name against `Str::is` patterns, where `*` stands for any text,
dots included, and the pattern is anchored at both ends, so `comments.*`
takes `comments.index` and not `admin.comments.index`. Case counts, and a
route without a name matches nothing.

Decide on the route, by its name through `routeIs` or by its template
(`request.route?.path`, such as `/api/posts/{id}`), never on the path as
the client sent it (`request.path`): `/api/posts/7/` and `/api/posts/%37`
reach `posts.show` as well, so a test of the path that does not expect them
leaves their answers in clear. An answer that no named route gave counts
as unnamed: a `router.fallback` without `.name(...)`, and, where
`teobiefy` is global middleware, what `withUpstream` passes on from the
upstream application, which has no route at all. An allowlist leaves those
answers in clear; a denylist keeps them encrypted.

Where the middleware is built by hand,
`TeobiefyMiddleware(encryptResponse: ...)` takes the same function, also as
global middleware (`middleware.use([...])`): the route is known once the
handler has answered, though not before it
([writes with an expired session](#writes-with-an-expired-session)). Two
instances with the same function, or both without one, are one middleware on a
route, and `withoutMiddleware(const [TeobiefyMiddleware()])` leaves out
the `teobiefy` alias registered without a function.

- Requests are decrypted on every route behind `teobiefy`, whatever the
  function says: an encrypted body is opened with the session's `rx` key
  and checked as above (`406` for a body that does not open or is sent
  again, `409` for one from a client without a key, and a clear body from
  such a client is refused before the handler). Only the answer changes.
- A request that sends `X-Session-Id` has its session looked up, and
  renewed, before the handler on these routes too, so it is a `503` while
  the session store cannot be reached. A client that wants such a page
  regardless leaves the header out.
- An answer left in clear goes as the handler wrote it, `data` included,
  also to a client without a session (a request without a body); the answers
  that stay encrypted still need a session (`409`).
- Without `encryptResponse`, every JSON answer with `data` is encrypted, as
  before.
- The function is asked after the handler has answered, and not for the
  handshake: `Teobiefy.handshakeAttribute` keeps its meaning, "the client
  has no key yet", and the handshake's answer stays in clear whatever the
  function says. Do not set that attribute to leave other answers in
  clear. For a write with a session id the store does not know it is asked
  before the handler as well, and true is the `409` at once.
- If the function throws, the exception handler answers, as for an
  exception from the handler: an error, not the data in clear.

An answer left in clear is a decision about that route's data: it leaves
with TLS as its only protection, readable by whatever sees the HTTP
traffic after TLS (a proxy, a log, a cache, the browser's developer
tools). An allowlist of the encrypted routes, as above, leaves every route
it does not name in clear, a new route, a renamed one and one without a
name included. To keep those encrypted, list the routes that answer in
clear instead:

```dart
.withTeobiefy(
  encryptResponse: (request) =>
      !Teobiefy.routeIs(request, const ['posts.index', 'comments.index']),
)
```

## The legacy key

`LIBSODIUM_LEGACY_KEY_ENABLED=true` accepts the old static key for clients
without a session. That key was shipped to browsers and must be treated as
public: it is a bridge for cached old frontends during a rollout, not a
protection. Boot warns while it is enabled and fails when it is not a
base64 32-byte key.

## The OpenSSL envelope (`teobiefy.aes`)

Some Laravel APIs do not use libsodium but an obiefy/api-response override
that encrypts `data` with OpenSSL and a static key (`App\Helpers\OpenSslHelper`):

```php
$key = base64_decode(config('openssl.openssl_key')); // 32 bytes
$iv = random_bytes(16);
$data = json_encode($json['data']);
$json['data_enc'] = base64_encode(openssl_encrypt($data, 'aes-256-cbc', $key, OPENSSL_RAW_DATA, $iv));
$json['iv'] = base64_encode($iv);
unset($json['data']);
```

`withTeobiefyAesCbc()` adds that envelope to a Daravel application: AES-256-CBC
with PKCS#7 padding, the key from `OPENSSL_KEY` (base64 of 32 bytes, with or
without `base64:`; boot fails when it is not a key) and a random 16-byte IV
per message. Put `teobiefy.aes` on the routes the Laravel application
encrypts (it decides by route name, `request()->routeIs('admin.user.login')`),
and the clients' `DecryptInterceptor` opens the answers as before:

```dart
Application.configure(basePath: basePath).withTeobiefyAesCbc() // OPENSSL_KEY

router.post('/admin/v1/user/login', AuthController.login)
    .middleware(const ['teobiefy.aes']);
```

```json
{"status": 200, "message": "ok", "data_count": 1, "data_enc": "…base64…", "iv": "…base64…"}
```

- Without parameters the `data` of a JSON object response is replaced by
  `data_enc` and `iv`; the other keys (`status`, `message`, `data_count`,
  `errors`) stay in clear, as `OpenSslHelper` leaves them. A JSON response
  without `data`, and anything that is not JSON, pass as they are; the
  status code and the headers are kept.
- `teobiefy.aes:body` encrypts the whole JSON body, whatever it is, into
  `{"data_enc": …, "iv": …}`.
- `teobiefy.aes:decrypt` also opens a request body sent as
  `{"data_enc": …, "iv": …}` and merges its JSON object into the input
  (clear keys beside it stay, the payload winning; `data_enc` and `iv` are
  removed). A body that does not open is `406 Invalid payload`. Clear
  bodies still pass: this mode cannot tell a client without the key from
  one that chose not to encrypt. Parameters combine: `teobiefy.aes:body,decrypt`.
- `teobiefy.aes:php` writes the clear text and the envelope as PHP's
  `json_encode` does (escaped slashes inside `data_enc` and `iv`, non-ASCII
  as escapes), for clients that compare or sign the bytes a Laravel API
  sent.
- `TeobiefyAesCbc.current.encrypt(value)` and `.decrypt(envelope)` do the
  same by hand (a payload built in a job, say); `TeobiefyAesCbc.fromKey(key)`
  gives a cipher outside the container.

The implementation is checked against NIST SP 800-38A (F.2.5, CBC-AES256)
and against `openssl enc`, the library the Laravel side calls.

**This mode has no MAC.** The key is static and was shipped with the
clients, so it hides nothing from whoever has a client, and nothing stops
an altered ciphertext from reaching the handler: an altered block decrypts
to garbage or, with luck for the attacker, to something that parses. It
exists so the clients of a ported API keep working; it is not a protection.
New work, and those clients once they can be updated, belong on the X25519
+ ChaCha20-Poly1305 protocol above.

## With Laravel

The tests check the key exchange and the cipher against vectors made by
PHP's sodium (libsodium): the session keys of `crypto_kx` and
ChaCha20-Poly1305 IETF both ways. Differences:

- A body that does not decrypt answers `406`. The Laravel middleware calls
  `api()->error(406, 'Invalid payload')`, whose arguments are a message and
  data, and so answers `500` with `message: 406`.
- Session keys are stored under the key Laravel uses
  (`libsodium:session-key:<id>`, an array of base64 `rx` and `tx`). On one
  Redis cache with `REDIS_SERIALIZER=php` ([Redis](redis.md)) and the same
  cache prefix, both applications can read each other's sessions (not
  checked end to end here). The core `database` store wraps values in JSON,
  so through it they cannot: behind a proxy that sends a client to both,
  the client meets a `409` and handshakes again.
- Which responses are encrypted is decided by where the middleware is and,
  with `encryptResponse`, by the route names the application lists, as
  Laravel's list of route names does; Laravel's sensitive relation
  keywords are not read.

The blueprint's protocol v2 (keys derived from the bearer token, request
signatures) is not implemented: a key derived from a token that travels
in the same request protects nothing the TLS connection does not.

## Payload profiles

teobiefy-laravel-api-response 0.3 replaces the session with a profile per
route. `withTeobiefyProfiles()` adds them and the `teobiefy.profile`
middleware:

```dart
// bootstrap/app.dart, which runs before `.env` is read: the function is
// called once it is.
.withTeobiefyProfiles(
  keysFromEnv: (env) => {'v1': env.string('TEOBIEFY_ENCRYPTION_KEY_V1')},
  responseProfiles: {'api/v1/exams/*': 'encrypted'},
  requestProfiles: {'api/v1/exams/*': 'encrypted'},
)
```

A variable that is not set stops the boot, by its name; `env.string(name, '')`
leaves the key out instead. `keys:` takes a map of keys that are at hand
already, and both may be given. With either,
`TEOBIEFY_ENCRYPTION_ACTIVE_KID` names the one new bodies are
written with, here `TEOBIEFY_ENCRYPTION_ACTIVE_KID=v1`; the others still read
what they wrote. Without it an encrypted response is a 500, and the config
check warns. `signingKeysFromEnv:`, `signingKeys:` and
`TEOBIEFY_SIGNING_ACTIVE_KID` are the same for the signed profiles. One key without an id is `TEOBIEFY_ENCRYPTION_KEY`
(`TEOBIEFY_SIGNING_KEY`), with no `keys:`. A key is base64 of its bytes, with
or without `base64:` before it, or the text itself: 32 bytes for encryption,
at least 32 for signing. Hex is not decoded. Text that is also valid base64
of 32 bytes or more is read as base64: 64 hex digits as a signing key are the
48 bytes they decode to, not the 64 characters. If the other side signs with
the characters, write `base64:` and the base64 of them. The config check names
a key of another length.

Put `'teobiefy.profile'` on the routes or their group: the patterns hold only
where it runs. They match a route name or path, as `route_profiles` in
`config/teobiefy.php`, and the path as the router reads it, decoded and without
a slash at its end. `'teobiefy.profile:encrypted,plain'` on a route sets
the response and request profiles, as the `ResponseProfile` and
`RequestProfile` attributes. The profiles are `plain`, `compressed`,
`encrypted`, `compressed_encrypted`, `signed` and `compressed_signed`.

Only the member `data` of a JSON object goes through the profile. An answer
without it, such as a bare map or a list, is sent as it is, in clear: return a
resource, or wrap it as `{'data': …}`.

`TEOBIEFY_ENCRYPTION_DRIVER` is `xchacha20-poly1305`,
`chacha20-poly1305-ietf` or `aes-256-gcm`; `TEOBIEFY_ENCRYPTION_KEY`,
`TEOBIEFY_ENCRYPTION_ACTIVE_KID`, `TEOBIEFY_SIGNING_KEY`,
`TEOBIEFY_SIGNING_ACTIVE_KID` and `TEOBIEFY_REPLAY_PROTECTION` keep their
names.

Responses are compressed Zstandard frames, or frames of stored blocks with
`TEOBIEFY_ZSTD=stored`: every decoder reads both. An encoder given to
`withTeobiefyProfiles(zstdEncoder:)` writes them instead, whatever
`TEOBIEFY_ZSTD` says ([A zstd encoder](#a-zstd-encoder)). Requests may use
any frame `ext-zstd` or a mobile library writes; dictionaries are refused.
The decoder is pure Dart, so the server needs no native Zstandard library.
