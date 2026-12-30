# Authentication and authorization

Guards are registered in `bootstrap/app.dart`:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-guards -->
```dart
.withAuth((auth) {
  auth.token<User>('token', ModelUserProvider(User.definition));
  auth.jwt<User>('jwt', ModelUserProvider(User.definition));
})
```
<!-- /include -->

The model mixes in `AuthenticatableModel`. `Auth.user()`, `Auth.id()`,
`Auth.check()` and `Auth.guard('jwt')` work anywhere inside a request, job or
command; the `auth` (or `auth:jwt`) middleware answers 401 with
`{"message": "Unauthenticated."}`. A request that does not expect JSON (a
browser) is sent to the login page instead when there is one: the route
named `login`, or `middleware.redirectGuestsTo('/login')`, as in Laravel
(see [Sessions](sessions.md)).

## Personal access tokens (Sanctum)

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-token -->
```dart
// lib/app/http/controllers/token_controller.dart
final class TokenController {
  Future<Object?> store(Request request) async {
    final data = await request.validate({
      'email': Rules.required().email(),
      'password': Rules.required().string(),
    });
    final user = await Auth.retrieveByCredentials<User>({
      'email': data.string('email'),
      'password': data.string('password'),
    });
    if (user == null) {
      throw ValidationException.withMessages({
        'email': ['Invalid credentials.'],
      });
    }
    final token = await Auth.issueToken(user, 'cli', abilities: ['posts:read']);
    return {'token': token.plainTextToken, 'token_type': 'Bearer'};
  }
}
```
<!-- /include -->

`Auth.retrieveByCredentials` looks the user up and checks the password
against the stored hash, and answers `null` when either fails; Laravel's
provider method of that name only looks the user up.

Put a limiter on every route that checks a password or a code: a project from
`dartisan new` has `Mw.throttle('login')`, 5 attempts a minute for an e-mail
address and a client. End it with `.failsClosed()`, as new projects do: while
the store of the limits is down a login is then refused. Without it
[each server counts by itself](routing.md#rate-limiting) meanwhile.

Tokens use Sanctum 4's format and table: the client receives
`{id}|{40 random characters}{crc32b checksum}`, the `personal_access_tokens`
row stores the SHA-256 of everything after the `|`, and `tokenable_type` is
the model's Laravel class (`App\Models\User`). A token created by Laravel
authenticates in Daravel and the other way round. `SANCTUM_TOKEN_PREFIX`
adds Sanctum's `token_prefix`; `AUTH_TOKEN_EXPIRATION` (minutes) sets a
global lifetime. Without it, a token whose `expires_at` is `NULL` (or
PostgreSQL's `infinity`) never expires; one whose `expires_at` is no date
counts as expired. `tokenCan`, `revokeCurrent`, `revokeAll` and
`pruneExpired` are available on `Auth.tokenGuard()`. There is no
`sanctum:prune-expired` command: call
`Auth.tokenGuard().pruneExpired(olderThan: const Duration(hours: 24))` from the
schedule, where `olderThan` is the command's `--hours`. Without it, every expired
token is deleted. As with the command, a token past the global lifetime of the
guard is expired, whatever its `expires_at` says; only those of the guard's own
users are looked at for that. Where several guards share the users and the table,
prune with the one that has the longest lifetime.

`tokenable_id` is a column of whole numbers, as in Sanctum's migration. Where
the keys of your users are texts (UUIDs, ULIDs, `0007`), make it a text in a
migration first: `table.string('tokenable_id', length: 36).change()`. Until
then `Auth.issueToken` throws an `ArgumentError` for a key that the column
would take for another one.

Each guard keeps the token it authenticated the request with, and answers
only from a token it authenticated itself.
`Auth.tokenGuard('api').currentAccessToken()`, `tokenCan` and `revokeCurrent`
read the token the guard `api` authenticated with, and
`Auth.jwtGuard('jwt').claims()` and `invalidate()` the claims of the JWT the
guard `jwt` verified. Asked on a request, a guard authenticates what the
request carries for it, whichever guard authenticated the request: a guard
that accepts no credential of the request answers as for a guest
(`currentAccessToken()` and `claims()` are `null`, `tokenCan` is `false`, and
`revokeCurrent` and `invalidate()` revoke nothing), and guards that accept
one each keep their own token. Sanctum keeps the token on the user
(`$user->currentAccessToken()`); here the guard is asked.

Without a name, `Auth.tokenGuard()` and `Auth.jwtGuard()` are the request's
active guard (the one the `auth` middleware authenticated with, or else the
default guard) when it is of that kind, and otherwise the first registered
guard of that kind. On a route a guard of another kind authenticated (behind
`auth:web`, say), that first guard answers from whatever bearer token the
request carries for it, so name the guard in ability checks:
`Auth.tokenGuard('api').tokenCan('posts:read')`.

A guard is registered under its own name, once: `register` refuses with a
`ConfigException` a guard whose `name` is not the name it is registered as,
or is the name of a guard registered already. A guard of your own keeps its
token with `AuthScope.state().setToken(name, token)` and reads it with
`tokenOf(name)`.

The token's `{id}` is the table's key: an integer, as Sanctum's migration
makes it. When the Laravel side gives its `PersonalAccessToken` model
`HasUuids` or `HasUlids`, register the guard with the same key, so new tokens
get a UUID or ULID and only such ids are looked up:
`auth.token<User>('token', provider, keyType: KeyType.uuid)`. A token whose
id cannot be the table's key is refused before the database is asked.

A failed login through `ModelUserProvider` costs one password check, whatever
the stored value or the credentials hold: against the account's stored hash
when a check can run against it, and otherwise against a dummy hash of the
configured driver and cost; the answer is `false`. A check costs what the
hash it runs against costs, so an account whose stored hash has other
parameters than the configured ones is answered in another time until a
successful login rehashes it. A stored hash `HASH_VERIFY` refuses is answered
`false` as well, and the application logs a warning naming the two drivers,
at most one a minute.

With a provider of your own, a login that finds no account runs a password
check only when it is sent a string credential whose name contains
`password`: a provider that does not hash (a one-time code, an API key) and
is sent none costs no password check. One that hashes can answer
`validateCredentials` through `HashManager.checkLogin`; its failed logins
then cost alike when it uses the container's `HashManager`, on which a login
that finds no account is checked.

`ModelUserProvider` looks the account up by every credential except those
whose name contains `password`, which is Laravel's rule, and except the one
named by its `passwordKey`, which Daravel leaves out in addition: a
`passwordKey` is never a lookup column.

A database may find a text by others than the one it holds: the usual collations
of MySQL and MariaDB look past letter case, accents and blanks at the end. The
provider finds the account by such a spelling, and
[a rate limit counts them all as one](routing.md#rate-limiting). A staff number
in a column of numbers is found with the zeros that are printed on the card
(`000123`), and a date or a time in the forms that begin with its year, as
`DateTime.toIso8601String` writes them too. By any other text that the database
takes for the stored one there is no account, such as a UUID without its
hyphens: bring it into the form that is stored before you ask. A provider of
your own that asks such a database can do the same:
`RateLimiter.storeKey(asked) == RateLimiter.storeKey(stored)` says whether two
texts count as one.

## JWT

`Auth.issueJwt(user)` signs HS256 tokens with `JWT_SECRET` (or `APP_KEY`),
or [EdDSA](#eddsa) or [ES256](#es256) with `JWT_PUBLIC_KEY` /
`JWT_PRIVATE_KEY`. Verification rejects
`alg: none`, algorithms without a configured key, bad signatures and expired
tokens. A token must also carry the claims in `JWT_REQUIRED_CLAIMS`
(comma-separated, `exp` by default, as tymon/jwt-auth's `required_claims`;
set it empty to require none): one without them is refused like any
invalid token, so a token without `exp` no longer lasts for ever. An
`exp`, `nbf` or `iat` that is not a finite NumericDate within `DateTime`'s
range, `null` included, is always refused, and so is a token with a `crit`
header, since Daravel knows no critical extension (RFC 7515 §4.1.11). A token
is read as the RFCs spell it and no other way: base64url without padding, the
`alg` in its registered case (`HS256`, not `hs256`) and, where `JWT_AUDIENCE`
is set, an `aud` that is a text or a list of texts. The guard
writes `exp`, `iat`, `sub` and `jti` into its own tokens, and `nbf` and
`iss` when they are required; the boot warns about a required claim it
does not write. A token of another issuer that carries no `jti` can be revoked
too: its id is then `sha256:` and 43 characters, made from what is signed, and
a `JwtDenylist` of your own is given that. `Auth.jwtGuard().invalidate()` revokes a token until it expires (plus
the leeway): the denylist lives in the default cache store, so with
`CACHE_STORE=database` (or Redis) every machine refuses the token. When
the cache store is `process` or one that each isolate keeps (`memory`, or one
of your own whose scope is the isolate), the revoked ids get
a store of their own on the coordinator, so every worker isolate refuses
the token and keys the application caches cannot evict it. That store
keeps `JWT_DENYLIST_MAX_ENTRIES` ids (100 000). When it is full it removes the
expired ones, at most once per sixteenth of that number of new ids; when that
makes no room, or was done a short while ago, the id goes that was revoked or last
sent the longest ago. If that token has not expired, **it is accepted again**
until it does, and the server logs a warning
the first time. Size it from
the token lifetime times the logouts per second, or use `CACHE_STORE=database`
or `redis`, which have no such bound. The id of a token without `exp`, which passes only where
`JWT_REQUIRED_CLAIMS` leaves `exp` out, is kept for good, so such ids add up. The
`database` store keeps an id until 18 January 2038 at the latest, near the end
of a 32-bit `expiration` column. It takes ids of any length and any characters, also
of tokens another issuer signed: a revocation is two rows in the `cache` table,
one under a hash of the id, and one under the id itself for servers of an
earlier release during a deployment. PostgreSQL, MySQL and MariaDB cannot hold
the second one for an id that has more than 255 characters with its prefix
(`CACHE_PREFIX` and `jwt_denylist:`): such a revocation holds everywhere once
no server of the earlier release is left.

> **`dartisan cache:clear` and `Cache.flush()` delete the revoked ids too**
> when `CACHE_STORE` is `file`, `database`, `redis` or `tiered`. After either,
> a revoked token counts again until it expires, and one without `exp` for
> good. If that must not happen, change the signing key with it and leave the
> old one out of `JWT_PREVIOUS_SECRETS`, which ends every token. A short
> `JWT_TTL` keeps the time small.

While that store cannot be read (Redis or the database is down), a request
with a valid token gets `503 Service Unavailable` where its user is asked
for: behind `auth`, by `request.user()`, a feature flag or an MCP session, or
by a `throttle` limit without a key of its own, which counts by user. Whether the token was revoked is not
known, so it is not admitted, and it is not a `401`, on which a client would
throw a good token away. A request without a token, and a route that never
asks for the user, go on. A logout (`Auth.jwtGuard().invalidate()`)
that the store does not take is a `503` too: the token still works, so the
client keeps it and logs out again later.

With `CACHE_STORE=file` a revocation is on the disk before `invalidate()`
returns, so a power failure right after a logout does not undo it (unless
the disk confirms what it has not written). A revoked id whose file is
damaged all the same stays revoked, and so does one whose `value` in the
`cache` table is, with `CACHE_STORE=database`: only a logout writes it, so
its token gets the `401`. A file that cannot be read (its permissions) is a
`503`, as above. Deleting the file, or `dartisan cache:clear`, forgets the
revocation: do it only when the token has expired.

Call `invalidate()` before any slow work in the logout route. When the request
runs into its timeout before that call, the client gets a `503` and the token
is still valid: it has to try again.

On Linux, EdDSA tokens are signed and verified by the system's `libcrypto`
(OpenSSL 3, `libcrypto.so.3`): the same tokens, byte for byte, some twenty
times as fast as the Dart implementation (about 0.05 ms to sign a token and
0.1 ms to verify one, instead of 2 ms). Where the library is missing (a slim container image may not have
it), on other systems, or with `DARAVEL_NATIVE_CRYPT=false` in the environment of the
process (it is not read from `.env`), the Dart implementation signs and verifies.

### Register, login and logout with JWT

A new project logs in with personal access tokens. To use JWT instead,
register that guard and make it the default one, so that `Mw.auth()` and
`Auth.user()` ask it (`shouldUse` wins over `AUTH_GUARD` in `.env`):

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-jwt-guard -->
```dart
.withAuth((auth) {
  auth
    ..jwt<User>('jwt', ModelUserProvider(User.definition))
    ..shouldUse('jwt'); // the guard of Mw.auth() and Auth.user()
})
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-jwt-controller -->
```dart
// lib/app/http/controllers/auth_controller.dart
final class AuthController {
  Future<Object?> register(Request request) async {
    final data = await request.validate({
      'name': Rules.required().string().max(255),
      'email': Rules.required().email().unique('users'),
      'password': Rules.required().string().min(8).confirmed(),
    });
    final user = await User.create({
      'name': data.string('name'),
      'email': data.string('email'),
      'password': await Hash.make(data.string('password')),
    });
    return Response.created(await _token(user));
  }

  Future<Object?> login(Request request) async {
    final data = await request.validate({
      'email': Rules.required().email(),
      'password': Rules.required().string(),
    });
    final user = await Auth.retrieveByCredentials<User>({
      'email': data.string('email'),
      'password': data.string('password'),
    });
    if (user == null) {
      throw ValidationException.withMessages({
        'email': ['These credentials do not match our records.'],
      });
    }
    return _token(user);
  }

  Future<Object?> logout(Request request) async {
    await Auth.jwtGuard().invalidate(); // the token of this request
    return Response.noContent();
  }

  Future<Map<String, Object?>> _token(User user) async => {
    'token': await Auth.issueJwt(user),
    'token_type': 'Bearer',
  };
}
```
<!-- /include -->

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-jwt-routes -->
```dart
// routes/api.dart
void apiRoutes(Router router) {
  final auth = AuthController();

  router.post('/auth/register', auth.register).middleware([
    Mw.throttle('register'),
  ]);
  router.post('/auth/login', auth.login).middleware([Mw.throttle('login')]);
  router.post('/auth/logout', auth.logout).middleware([Mw.auth()]);
}
```
<!-- /include -->

`Mw.throttle('login')` is the limiter `login` of `withRateLimits`, 5 attempts a
minute for an e-mail address and a client in a project from `dartisan new`.
Keep one on every route that checks a password or a code. While the store of
the limits is down, that limiter refuses every login (`failsClosed()`); without
it, [each server counts by itself](routing.md#rate-limiting).

In a project from `dartisan new` the controller and the routes are there
already: write `Auth.issueJwt(user)` for `Auth.issueToken(user, 'api')` and
use its result as the token (it is a string, without `.plainTextToken`), and
write `Auth.jwtGuard().invalidate()` for `Auth.tokenGuard().revokeCurrent()`.
Remove the `tokens:prune` task from `routes/console.dart` as well: it deletes
expired personal access tokens and fails when no token guard is registered.
One test of the template then no longer applies: delete
`tokens are Sanctum tokens` in `test/conformance/api_contract_test.dart`,
since a JWT is not one. `test/feature/auth_test.dart` stays as it is.

### ES256

`JWT_ALGO=ES256` signs with ECDSA P-256 and SHA-256, as tymon/jwt-auth and
firebase/php-jwt do, so tokens pass both ways between a Laravel and a
Daravel application that share the key pair. The keys are PEM, as `openssl`
writes them and tymon reads them, or `file://` and the path of one:

```bash
openssl ecparam -name prime256v1 -genkey -noout -out jwt-private.pem
openssl ec -in jwt-private.pem -pubout -out jwt-public.pem
```

```dotenv
JWT_ALGO=ES256
JWT_PRIVATE_KEY=file:///etc/app/jwt-private.pem   # to sign; SEC 1 or PKCS#8
JWT_PUBLIC_KEY=file:///etc/app/jwt-public.pem     # derived from the private key when left out
```

A key kept on one line of `.env` may write its line breaks as `\n`. An
encrypted key is not read (`JWT_PASSPHRASE` has no equivalent), nor a
curve other than P-256. A service that only verifies sets
`JWT_PUBLIC_KEY` alone. In code, `Es256JwtKey.fromPem(privateKey:,
publicKey:)` and `Es256JwtKey.fromJwk({...})` (a JWK of `crv` `P-256`, as a
JWKS lists them) make the key for a `JwtCodec`.

The signature is the 64 bytes `r || s` of RFC 7518. On Linux the system's
`libcrypto` signs and verifies, some thirty times as fast as the Dart
implementation (`pointycastle`): about 0.15 ms instead of 6 ms to verify a
token, and the same with a key read from PEM, whose public key OpenSSL
derives. Elsewhere, or with `DARAVEL_NATIVE_CRYPT=false` in the environment, the Dart
implementation does. Verification gives the same answers either way: for
the few invalid signatures on which OpenSSL reports an error instead of a
refusal (5 of the 262 Wycheproof vectors), the Dart implementation
answers. ECDSA
signatures are not deterministic: `libcrypto` takes a random nonce, the
Dart implementation the nonce of RFC 6979, so signing the same claims twice
gives two tokens, both valid. Compare claims, never tokens.

### EdDSA

`JWT_ALGO=EdDSA` signs with Ed25519. It takes no PEM but the base64 of the 32
bytes of each key:

```bash
openssl genpkey -algorithm ed25519 -out jwt.pem
openssl pkey -in jwt.pem -outform DER | tail -c 32 | base64           # JWT_PRIVATE_KEY
openssl pkey -in jwt.pem -pubout -outform DER | tail -c 32 | base64   # JWT_PUBLIC_KEY
```

### Sharing tokens with tymon/jwt-auth

A Laravel application on tymon/jwt-auth (its `jwt` guard with
`lock_subject`) shares its tokens with Daravel when both use the same
secret and these settings:

```dotenv
JWT_SECRET=<the Laravel JWT_SECRET>
JWT_SUBJECT_CLASS=App\Models\User   # prv = sha1 of this class name, as tymon writes it
JWT_ISSUER_CLAIM=https://api.example.com   # iss for issued tokens (default APP_URL); tymon requires it, checks nothing
JWT_TTL=23040                       # minutes, tymon's ttl
JWT_LEEWAY=0                        # seconds, tymon's leeway
```

A token Laravel issued then signs the same user in on Daravel and the
other way round; a `prv` for another model class is refused.

### Rotating the HS256 secret

New tokens are signed with the secret in use (`JWT_SECRET`, or `APP_KEY`
without it). A secret of before a rotation verifies the tokens it signed,
and never signs, once it is listed in `JWT_PREVIOUS_SECRETS` (comma
separated), whichever of the two the guard signs with:

```dotenv
JWT_SECRET=<the new secret>
JWT_PREVIOUS_SECRETS=<the old secret>
```

`APP_PREVIOUS_KEYS` is not read: an old `APP_KEY` kept there so that
`Crypt` still decrypts, perhaps one rotated out after it leaked, verifies
no JWT. To rotate an `APP_KEY` that a JWT guard signs with, and keep its
users signed in, generate the new key, put the old one in
`APP_PREVIOUS_KEYS` for `Crypt` and signed URLs, and in
`JWT_PREVIOUS_SECRETS` too:

```dotenv
APP_KEY=<the new key>
APP_PREVIOUS_KEYS=<the old key>
JWT_PREVIOUS_SECRETS=<the old key>   # as written, base64: included
```

A previous secret is written as the secret is, text or `base64:`
followed by its bytes, so an old `APP_KEY` listed as written gives the
bytes the guard signed with. Spaces around an entry are ignored, and a
secret that holds a comma is listed in its `base64:` form. A guard that
moves from `APP_KEY` to a `JWT_SECRET` of its own lists the `APP_KEY` the
same way. Once the tokens a previous secret signed have expired
(`JWT_TTL`), remove it: from then on, a token it signed is refused. The
list is read for HS256 only, not with `JWT_ALGO=EdDSA` or `ES256`.

A previous secret verifies a token whatever `kid` its header holds, so
`JWT_KID` may stay, change, appear or go at the rotation: the tokens
signed before still verify, and the new ones carry the `JWT_KID` of now.
A `kid` chooses the keys a token is checked against and proves nothing,
since a token without one is checked against all of them.

HMAC pads a key with zero bytes up to its block size, so a key of zero
bytes only, such as the placeholder `base64:AAAA...A=`, is the empty key,
which anybody can sign with. The secret in use must be at least 32 bytes
and keep at least 16 of them once its trailing zero bytes are removed, or
the boot stops with a `ConfigException`. A previous secret that would not
do as the secret in use (shorter, mostly zero bytes, malformed base64
after `base64:`) is skipped, and the boot logs a warning that names its
position in the list, never its value; blank entries are skipped without
one.

A codec of your own handles a `kid` the same way: `JwtCodec(keys:
[current], previousKeys: [old])` signs with `current` and verifies with
both. A previous key without a `kid` is tried whatever `kid` a token
holds; one with a `kid`, for the tokens of that `kid` and those without
one. The length rules above are the guard's: such a codec only gets the
refusal of `HmacJwtKey`, which throws for a secret that is empty or all
zero bytes.

### Tokens of an identity provider (RS256, JWKS)

Google, Firebase Authentication, Auth0, Okta, Keycloak and the like sign
their tokens with RS256 and publish the public keys as a JSON Web Key Set.
`JwksVerifier` checks a token with those keys:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-jwks -->
```dart
// ID tokens of Firebase Authentication (Google, email, ...).
final firebase = JwksVerifier.firebase('my-project');

// ID tokens of Google Sign-In, for one OAuth client.
final google = JwksVerifier.google('123.apps.googleusercontent.com');

// Any other provider: here the access tokens Auth0 issues for an API.
final auth0 = JwksVerifier(
  Uri.parse('https://tenant.eu.auth0.com/.well-known/jwks.json'),
  issuers: {'https://tenant.eu.auth0.com/'},
  audience: 'https://api.example.com',
  algorithms: {JwtAlgorithm.rs256},
);

Future<String?> firebaseUid(String idToken) async {
  try {
    return (await firebase.verify(idToken)).subject;
  } on JwtKeysUnavailableException {
    abort(503); // Google's keys could not be loaded: not the token's fault
  } on JwtException {
    return null; // refused
  }
}
```
<!-- /include -->

**Whose tokens.** `issuers` and `audience` must be given. A provider signs
the tokens of all its customers with the same keys, so a token issued to
somebody else's application has a good signature too, and only `aud` tells it
apart. `algorithms` narrows the RS256, ES256 and EdDSA accepted by default;
the presets take RS256 only. `validate:` is for any further claim: it may be
asynchronous, and throws `JwtException` to refuse.

An `aud` that is a list passes when your `audience` is in it (the presets
refuse a list). Such a token is for others too, and `azp`, where the provider
writes it, names the client it was issued to. `verify` does not check `azp`,
because another client there can be right: when a mobile app signs in with
Google, `aud` is the client id of your server and `azp` that of the app. If
only some clients may call you, compare `azp` in `validate:` with the ids of
all of them.

**What kind of token.** An ID token tells an application who signed in, and
its `aud` is the OAuth client. An access token opens an API, and its `aud` is
that API. Do not accept one for the other: `verify` checks who signed a token
and for whom, not its kind, so where both can carry the same audience, check
what the provider documents, such as the `typ` header (`at+jwt`) in
`claims.header` or a claim. Amazon Cognito's access tokens, for one, carry an
`aud` only when a resource was asked for: pass `audience: null`, and check
`token_use` (`access`), `client_id` and the scopes in `validate:`.

**Which user.** A `sub` is unique within its issuer: store the two together
when you accept several. With tenants, the project's keys sign the tokens of
all of them, so check the tenant as well (`firebase.tenant` in a Firebase
token). Google signs the tokens of service accounts with the keys and the
issuer of Google Sign-In, for any `aud` the owner of the account asks for:
where only people may sign in, check in the claims that `azp` is one of your
own client ids, and trust an `email` only when `email_verified` is true. In
Microsoft Entra ID, give the URL and the issuer of one tenant and
not those of `common`: which issuer each key there may sign for is written in
the key set, and `JwksVerifier` does not read it. Nor does it ask the
provider about a token, so a user disabled after sign-in passes until `exp`.

**The keys** are fetched on first use and kept for the rest of their
`Cache-Control: max-age` or, without one, until their `Expires` (less their age:
`Age`, or the time since their `Date` when that is more), a day at most, or for a minute (`refetchInterval`) with `no-store` or
`no-cache`. A token whose `kid` is
unknown fetches them again, since providers rotate keys, but not sooner than
10 seconds after the last fetch (a sixth of `refetchInterval`), whoever sent
it. So made-up names make each isolate ask the provider 6 times a minute at
most (12 while it holds no key at all, as when the provider cannot be reached
from the start), and a new key is refused for about 10 seconds at most once the
provider serves it. A `refetchInterval` under a minute lets it ask more often.
A key replaced under the same `kid` is noticed
only when the set's time is up. `flush()` forgets the keys at once, in the
isolate that calls it. It is for a key known to be withdrawn, not for the path
of a request: after every call the provider is asked again.

When a fetch fails, the keys held go on verifying for a day (`maxStale`) and
a warning is logged. The requests that meet the first failure wait for it,
`fetchTimeout` (10 seconds) at most; later tries run in the background and
hold up nobody. After the day, with no keys yet, or for a `kid` that is not
among the keys held, `verify` then throws `JwtKeysUnavailableException` at
once, until a request after a successful fetch. It is a
`JwtException`, so code that catches that refuses the token; catch it first
to answer `503`. The JWT guard (`auth.jwt`) never meets it: it verifies its
own tokens with its own keys.

The fetch is strict, because the key set decides whom the application
believes: https only (`allowHttp: true` permits http, to any host: use it for
a provider on the local machine), no redirect followed, `fetchTimeout`, 512
KiB and 100 keys at most. A key or a URL in the token's own header (`jwk`, `jku`,
`x5u`) is ignored, and a token without a `kid` is refused when several keys
could be meant.

Keep one verifier per provider, as a top-level `final` or a container
singleton: the keys live in it, one copy per isolate and application
container.

RS256 keys (`RsaJwtKey`: 2048 to 8192 bits, exponent 65537 or more) only
verify: `JwtCodec` refuses to sign with them, and `JWT_ALGO=RS256` stops the
boot, since the JWT guard signs its own tokens, with HS256, EdDSA or ES256.
Verification is pure Dart and runs on the isolate of the request: compiled,
about 0.1 ms with a key of 2048 bits and 0.6 ms with 4096 on the server we
measured. `JsonWebKeySet.parse` reads a JWKS document on its own (RS256, ES256
and EdDSA signature keys; others are skipped), for keys you load yourself and
a `JwtCodec`, to which you then give the `issuer`, the `audience` and
`requiredClaims: ['exp']`.

## Hashing

`Hash.make` / `Hash.check` run in compute isolates. Drivers: `bcrypt`
(default, cost 12, `$2y$` like Laravel), `argon2id` and `pbkdf2`.
`Hash.check` detects the driver from the hash. With `HASH_VERIFY=true` (the
default) it refuses foreign formats except the strong family (bcrypt and
argon2id), so switching `HASH_DRIVER` between those two keeps every
existing password valid while `Hash.needsRehash` and
`rehashPasswordIfRequired` upgrade hashes at login. Keep bcrypt while a
Laravel app shares the users table: Laravel verifies only bcrypt by default.

Under `APP_ENV=testing` the costs a variable does not set are lowered, so
test suites stay fast: `BCRYPT_ROUNDS` 4 (the value Laravel's
`phpunit.xml` sets), `ARGON_MEMORY` 1024 (KiB), `ARGON_TIME` 1 and
`PBKDF2_ITERATIONS` 1000.

One bound applies to stored argon2id hashes: a hash that names more memory
than 256 MiB, or than `ARGON_MEMORY` when that is more, is not read. The
login fails and a warning says so (at most one a minute). Raising
`ARGON_MEMORY` reads such hashes again, and it also raises the memory of
every new argon2id hash.

At most `HASH_CONCURRENCY` hashes run at once (by default, what the
isolates the VM runs at a time leave for each HTTP isolate, at most its share of the processors, or 2 with several HTTP isolates when that is less and the processors and
that number allow it:
[Deployment](deployment.md#isolates-that-run-at-the-same-time)), each in a
warm isolate that is reused, so a burst of logins waits its turn
instead of starting an isolate per attempt (with argon2id at 64 MiB each,
enough to run out of memory). Up to `HASH_QUEUE` hashes (1024; `0` for no
limit) wait, each for at most `HASH_QUEUE_TIMEOUT` (`30s`); past either
`Hash.make` and `Hash.check` throw `HashingSaturatedException`, answered as
`503` with a `Retry-After` of 1 to 3 seconds.

On Linux, bcrypt runs in the system's C library (libxcrypt's `crypt_rn`,
the implementation PHP uses), so a login costs what it costs in Laravel; on
other systems, or with `DARAVEL_NATIVE_CRYPT=false` in the environment of the
process (it is not read from `.env`), a Dart implementation
gives the same hashes about 1.5 times slower. Both read `$2a$`, `$2b$` and
`$2y$` hashes and use the first 72 bytes of a password, as PHP does.

## Encryption

`Crypt.encryptString` / `decryptString` produce Laravel's payload
(`base64(json{iv, value, mac, tag})`) keyed by `APP_KEY`. The cipher is
`APP_CIPHER`: `AES-256-CBC` (the default, like Laravel; encrypt-then-MAC
with HMAC-SHA256) or `AES-256-GCM`. Use the same value as any Laravel app
you share data with.
Decryption reads the cipher from the payload (a non-empty `tag` is GCM),
so a payload of either shape decrypts whichever `APP_CIPHER` is set.
`APP_PREVIOUS_KEYS` enables key rotation. Code of your own that signs with
the key (HMACs of codes or tokens) reads it as
`Config.get<String>('app.key')` (`AppConfig.appKey`) or `env('APP_KEY')`,
and should refuse an empty key; under `APP_ENV=production` the server does
not start without one. `Crypt.encrypt` carries values
as PHP `serialize()` text, as Laravel's `Crypt::encrypt` does: a map or
list encrypted here is an array in Laravel and the other way round (a PHP
object arrives as `PhpObject`, a case of an enum as `PhpEnum`). Payloads made by Daravel 1.17 or earlier,
which held JSON, still decrypt.

On Linux, the system's `libcrypto` (OpenSSL 3, `libcrypto.so.3`) does the
encrypting and the HMACs, those of `HS256` tokens too: the same payloads, and
about 20 µs less for a request with an encrypted session cookie. Where the
library is missing (`debian:bookworm-slim` has it only with `ca-certificates`
or `libssl3` installed), on other systems, or with `DARAVEL_NATIVE_CRYPT=false`
in the environment of the process (it is not read from `.env`), the Dart
implementation does it.

## Authorization

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-policy -->
```dart
// lib/app/policies/post_policy.dart
final class PostPolicy extends Policy<Post> {
  const PostPolicy();

  @override
  bool create(Authenticatable? user) => user is User && user.isEditor;

  @override
  bool update(Authenticatable? user, Post post) =>
      user is User && user.id == post.userId;

  @override
  AuthResponse view(Authenticatable? user, Post post) =>
      user is User && user.id == post.userId
      ? const AuthResponse.allow()
      : const AuthResponse.denyAsNotFound(); // a 404 in place of the 403

  @override
  AuthResponse delete(Authenticatable? user, Post post) =>
      user is User && user.isEditor
      ? const AuthResponse.allow()
      : const AuthResponse.deny('Only an editor deletes a post.');
}
```
<!-- /include -->

Gates and policies are registered in `bootstrap/policies.dart`, which
`bootstrap/app.dart` passes to `.withPolicies(registerPolicies)`:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-gates -->
```dart
// bootstrap/policies.dart
void registerPolicies(AuthorizationGate gate) {
  gate.define('publish', (user, _) => user is User && user.isEditor);
  gate.policy<Post>(const PostPolicy());
}
```
<!-- /include -->

`Gate.allows`, `Gate.denies`, `Gate.authorize` (403 with `This action is
unauthorized.`) and the `Mw.can('update', ['post'])` middleware
(`can:update,post`) work like Laravel's. A policy method that you do not write
refuses, and the ones `make:policy --model` writes answer `false` until you
change them.

`viewAny` and `create` get the user only, the others the user and the model;
the user is `null` for a guest. A policy method, and the callback of
`gate.define`, answers `true`, `false` or an `AuthResponse` with a message,
or a `Future` of one of these; anything else, `null` included, refuses.
Declare the type you return (`bool`, `Future<bool>`, `AuthResponse`), as
above. An ability without a model, such as `create`, is asked with the class:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-gate-calls -->
```dart
final bool may = await Gate.allows('create', [Post]);
final AuthResponse answer = await Gate.inspect('delete', [post]);
await Gate.authorize('create', [Post]); // or a 403
```
<!-- /include -->

`allows` and `denies` return a `Future<bool>`, so `await` them; `authorize`
and `inspect` return a `Future<AuthResponse>`. `Mw.can` passes route
parameters only, so check `create` in the handler.

A 403 tells a stranger that the row exists. `AuthResponse.denyAsNotFound()`
answers 404 with `Not Found` instead, and
`AuthResponse.denyWithStatus(423, 'Locked for now.')` any other status from
400 to 599, from wherever the ability is asked: `Gate.authorize`, `Mw.can`, a
`before` hook, and a form request whose `authorize` awaits `Gate.authorize`. A
denial is an answer: none is logged as an error, a `503` neither. A policy may
also throw `AuthorizationException.withStatus(404)`; `Gate.allows` and
`Gate.inspect` take what it throws as its denial.

The status alone does not hide the row, in Laravel neither: a model that a
route binds and does not find answers `No query results for model
[App\Models\Post] 8`, and the denial `Not Found`. A message in the policy does
not make the two alike. Where a stranger must not see a difference, register
a renderer that writes one body for every 404:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#auth-hidden-404 -->
```dart
// bootstrap/app.dart
builder.withExceptions((exceptions) {
  exceptions.render<HttpException>(
    (error, request) => error.status == 404
        ? Response.json({'message': 'Not Found'}, status: 404)
        : null,
  );
});
```
<!-- /include -->

A hook of `gate.before` that returns something decides the check. One of
`gate.after` sees every result. It allows only where nothing else answered, as
in Laravel: the ability is not defined, or its callback or policy method
returned `null` or is not written. It can also refuse what was allowed, which
Laravel ignores; a denial stays as it is.

## Laravel equivalents

More of Laravel that this works with, and the API to look up on pub.dev.

| Laravel | Daravel | API | Note |
| :-- | :-- | :-- | :-- |
| `$user->currentAccessToken()->delete()` | `await Auth.tokenGuard().revokeCurrent()` | `TokenGuard.revokeCurrent` |  |
| `$user->tokenCan('posts:read')` | `await Auth.tokenGuard().tokenCan('posts:read')` | `TokenGuard.tokenCan` |  |
