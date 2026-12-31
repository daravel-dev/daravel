<!-- source: feature-flags.md -->
<!-- sha256:bf141ead3381 -->
# Feature flag

`Feature` adalah Laravel Pennant: sebuah fitur di-resolve sekali per scope
(secara default user yang sedang login), nilainya disimpan, dan pengecekan
berikutnya membacanya. Penyimpanannya adalah tabel `features` dari
Pennant, jadi aplikasi Laravel di database yang sama melihat flag yang sama;
dengan cara itulah sebuah fitur bisa berpindah dari satu framework ke yang
lain.

## Mendefinisikan dan mengecek
<!-- sha256:a0ac726b2e83 -->

Definisikan fitur saat boot: di `boot` sebuah service provider, atau di
`withBindings((_) { ... })` di `bootstrap/app.dart`:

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

Cek di controller, job, dan command:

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

`forScope` adalah `Feature::for` dari Pennant (`for` adalah kata kunci
Dart). Scope diserialisasi seperti di Pennant: `__laravel_null` bila tidak
ada, string dan angka apa adanya, model sebagai `App\Models\User|1`
(`morphClass` dan key-nya), atau implementasikan `FeatureScope` untuk yang
lain. Fitur yang tidak didefinisikan dianggap tidak aktif dan tidak ada yang
disimpan untuknya. Dalam satu request, job, atau command, setiap nilai
dibaca sekali.

Tanpa user (tamu, job, command), scope-nya kosong, dan scope itu dipakai
bersama oleh semua tamu. Bila user tidak bisa dibaca karena store milik
guard sedang mati, `Feature` tidak menganggapnya tamu: membaca atau
mengubah flag melempar error dari guard, untuk JWT sebuah `503`.

## Mengubah nilai
<!-- sha256:21ee5d6a3282 -->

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

Seperti di Pennant, `activateForEveryone` mengubah nilai yang tersimpan;
scope yang belum punya nilai tetap di-resolve melalui definisinya.

## Route
<!-- sha256:387f0f6864c0 -->

`Mw.feature(['a', 'b'])` (alias `feature:a,b`, `EnsureFeaturesAreActive`
dari Pennant) menjawab `400 Bad Request` kecuali setiap fitur yang
dicantumkan aktif untuk user; dengan `APP_DEBUG`, pesannya menyebut
fitur-fitur itu.

<!-- include: packages/daravel/test/docs/security_examples_test.dart#feature-route -->
```dart
router.get('/api/v2/scores', scores.index).middleware([
  Mw.feature(['new-scoring-engine']),
]);
```
<!-- /include -->

## Penyimpanan
<!-- sha256:64081b1fb6a5 -->

`PENNANT_STORE` (variabel dari Laravel) memilih `database` (default;
tambahkan `CreateFeaturesTable()` ke `bootstrap/migrations.dart`, yang sudah
disertakan di proyek baru) atau `array` (memori, per isolate; default saat
`APP_ENV=testing`). Dengan `array`, `APP_ISOLATES` yang tidak diisi menahan
server pada satu isolate, dan server dengan beberapa isolate memberi
warning: fitur yang diaktifkan di satu isolate bisa tidak aktif di isolate
lain.
