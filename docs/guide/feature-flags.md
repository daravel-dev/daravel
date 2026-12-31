# Feature flags

`Feature` is Laravel Pennant: a feature resolves once per scope (by default
the authenticated user), its value is stored, and later checks read it. The
store is Pennant's `features` table, so a Laravel application on the same
database sees the same flags, which is how a feature can move from one to
the other.

## Defining and checking

Define features at boot: in the `boot` of a service provider, or in
`withBindings((_) { ... })` in `bootstrap/app.dart`:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#feature-define -->
```dart
Feature.define(
  'new-scoring-engine',
  (scope) => scope is User && scope.email.endsWith('@company.com'),
);

// Rich values: any value but false is active.
Feature.define('checkout', (scope) => scope == null ? 'classic' : 'v2');
```
<!-- /include -->

Check them in controllers, jobs and commands:

<!-- include: packages/daravel/test/docs/security_examples_test.dart#feature-check -->
```dart
if (await Feature.active('new-scoring-engine')) {
  // ...
}
final variant = await Feature.value('checkout'); // 'classic' or 'v2'
final forTeam = await Feature.forScope(team).active('new-scoring-engine');
final both = await Feature.allAreActive(['new-scoring-engine', 'checkout']);
```
<!-- /include -->

`forScope` is Pennant's `Feature::for` (`for` is a Dart keyword). A scope is
serialized as Pennant does: `__laravel_null` for none, strings and numbers
as they are, models as `App\Models\User|1` (their `morphClass` and key), or
implement `FeatureScope` for anything else. An undefined feature is
inactive and nothing is stored for it. Within one request, job or command
each value is read once.

Without a user (a guest, a job, a command) the scope is none, which every
guest shares. When the user cannot be read, because the store of the guard
is down, `Feature` does not take them for a guest: reading or changing a
flag throws the guard's error, for a JWT a `503`.

## Changing values

<!-- include: packages/daravel/test/docs/security_examples_test.dart#feature-change -->
```dart
await Feature.activate('checkout', 'v3'); // for the current user
await Feature.forScope(user).deactivate('new-scoring-engine');
await Feature.forget('checkout'); // resolve again next time
await Feature.activateForEveryone('new-scoring-engine');
await Feature.deactivateForEveryone('new-scoring-engine');
await Feature.purge(['checkout']); // or purge() for all
```
<!-- /include -->

As in Pennant, `activateForEveryone` changes the stored values; scopes that
have none yet still resolve through the definition.

## Routes

`Mw.feature(['a', 'b'])` (the alias `feature:a,b`, Pennant's
`EnsureFeaturesAreActive`) answers `400 Bad Request` unless every listed
feature is active for the user; with `APP_DEBUG` the message names them.

<!-- include: packages/daravel/test/docs/security_examples_test.dart#feature-route -->
```dart
router.get('/api/v2/scores', scores.index).middleware([
  Mw.feature(['new-scoring-engine']),
]);
```
<!-- /include -->

## Storage

`PENNANT_STORE` (Laravel's variable) picks `database` (the default; add
`CreateFeaturesTable()` to `bootstrap/migrations.dart`, which new projects
include) or `array` (memory, per isolate; the default when
`APP_ENV=testing`). With `array` an unset `APP_ISOLATES` holds the server
to one isolate, and a server of several warns: a feature activated in one
isolate would be inactive in another.
