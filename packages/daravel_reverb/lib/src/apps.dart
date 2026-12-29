import 'dart:async';
import 'dart:convert';

import 'package:daravel/daravel.dart';

import 'config.dart';

/// Makes the applications a Pusher server serves, at boot: what
/// `withReverb(apps:)` takes.
typedef ReverbAppsFactory = BroadcastAppProvider Function(Container c);

/// The application providers of `withReverb()` (Blueprint #135 §3.2).
abstract final class ReverbApps {
  /// By `REVERB_APPS_PROVIDER`: [fromEnv] (`config`) or [database].
  static BroadcastAppProvider fromSource(Container c) =>
      switch (c.make<ConfigRepository>().section<ReverbConfig>().source) {
        ReverbAppsSource.config => fromEnv(c),
        ReverbAppsSource.database => database()(c),
      };

  /// The applications of `REVERB_APPS`, with the one of the `REVERB_APP_*`
  /// settings unless the list has its id or key; only that one when
  /// `REVERB_APPS` is empty (a server as `withBroadcasting()` alone).
  static BroadcastAppProvider fromEnv(Container c) {
    final config = c.make<ConfigRepository>();
    final settings = config.section<BroadcastConfig>();
    final listed = config.section<ReverbConfig>().apps;
    if (listed.isEmpty) {
      return SingleAppProvider.fromConfig(settings);
    }
    final own = settings.serves ? BroadcastApp.fromConfig(settings) : null;
    return ListAppProvider([
      if (own != null &&
          !listed.any((app) => app.id == own.id || app.key == own.key))
        own,
      ...listed,
    ]);
  }

  /// The applications of the `reverb_apps` table
  /// ([CreateReverbAppsTable]) on [connection], each kept
  /// `REVERB_APPS_CACHE_TTL` (60 s) in the isolate that read it; the one of
  /// the `REVERB_APP_*` settings first.
  static ReverbAppsFactory database({String? connection}) => (c) {
    final config = c.make<ConfigRepository>();
    final settings = config.section<BroadcastConfig>();
    return DatabaseAppProvider(
      c.make<DatabaseManager>(),
      connection: connection,
      ttl: config.section<ReverbConfig>().appsCacheTtl,
      settings: settings.serves ? BroadcastApp.fromConfig(settings) : null,
      onRefused: c.make<Logger>().warning,
    );
  };
}

/// The applications of the `reverb_apps` table: one row per tenant,
/// columns as the entries of `REVERB_APPS` (`allowed_origins` and
/// `rate_limiting` as JSON text).
///
/// What it reads, and what it does not find, is kept [ttl] in this isolate,
/// so a connection costs no query; a changed row is seen after [ttl], or at
/// once after [forget]. The key or id comes from an anonymous client (the
/// path of `/app/{key}`), so at most [maxEntries] lookups are kept (the
/// expired ones go first, then the oldest), and a value no application
/// can have (empty, over 128 characters, or outside `[A-Za-z0-9._-]`) is
/// refused without a query or an entry. A connection's messages are bounded
/// by the larger of `REVERB_APP_MAX_MESSAGE_SIZE` and its application's
/// `max_message_size`.
///
/// A row whose settings cannot work ([ReverbConfig.appFromMap] throws a
/// [ConfigException], or a JSON column does not parse) is kept [ttl] as
/// well, refused: [byKey] and [byId] throw a [BroadcastAppRefused] again
/// without a query, which the Pusher server answers by closing the client
/// with 4100 (it reconnects after a backoff) and the HTTP API with 403.
/// [onRefused] is told each time the row is read: once per [ttl] in each
/// isolate while clients keep coming, and once per lookup that was already
/// reading. An error of the query itself (the connection missing, the
/// database down) is thrown as it is and kept nowhere.
final class DatabaseAppProvider implements BroadcastAppProvider {
  /// The provider reading [table] on [connection] of [database].
  DatabaseAppProvider(
    this.database, {
    this.connection,
    this.table = 'reverb_apps',
    this.ttl = const Duration(seconds: 60),
    this.settings,
    this.maxEntries = 1024,
    this.onRefused,
  });

  /// Told, once each time the row is read, why a row is refused (the
  /// application's logger at `warning` in [ReverbApps.database]).
  final void Function(String message)? onRefused;

  /// The most lookups kept at once.
  final int maxEntries;

  /// What an application key or id may be made of.
  static final RegExp _valid = RegExp(r'^[A-Za-z0-9._-]{1,128}$');

  /// The database.
  final DatabaseManager database;

  /// The connection; the default one when null.
  final String? connection;

  /// The table.
  final String table;

  /// How long a lookup is kept.
  final Duration ttl;

  /// The application of the `REVERB_APP_*` settings, served without a row.
  final BroadcastApp? settings;

  final Map<
    String,
    ({BroadcastApp? app, BroadcastAppRefused? refused, DateTime until})
  >
  _cache = {};

  @override
  FutureOr<BroadcastApp?> byKey(String key) =>
      settings?.key == key ? settings : _lookup('key', key);

  @override
  FutureOr<BroadcastApp?> byId(String id) =>
      settings?.id == id ? settings : _lookup('app_id', id);

  /// Drops what was kept, so the next lookup reads the table. What a lookup
  /// already on its way finds is not kept either: it may have read the row
  /// before it changed.
  void forget() {
    _cache.clear();
    _forgotten++;
  }

  /// How often [forget] was called.
  int _forgotten = 0;

  /// How many lookups are kept now.
  int get cached => _cache.length;

  FutureOr<BroadcastApp?> _lookup(String column, String value) {
    if (!_valid.hasMatch(value)) {
      return null;
    }
    final cacheKey = '$column:$value';
    final kept = _cache[cacheKey];
    final now = Clock.now();
    if (kept != null && now.isBefore(kept.until)) {
      final refused = kept.refused;
      if (refused != null) {
        throw refused;
      }
      return kept.app;
    }
    final forgotten = _forgotten;
    return _read(column, value).then(
      (app) {
        if (forgotten == _forgotten) {
          _keep(cacheKey, (app: app, refused: null, until: now.add(ttl)), now);
        }
        return app;
      },
      onError: (Object error, StackTrace stack) {
        if (error is! BroadcastAppRefused) {
          Error.throwWithStackTrace(error, stack);
        }
        final keeps = forgotten == _forgotten;
        if (keeps) {
          _keep(cacheKey, (
            app: null,
            refused: error,
            until: now.add(ttl),
          ), now);
        }
        onRefused?.call(
          'Reverb application refused${keeps ? ' for ${ttl.inSeconds} s' : ''}'
          ': ${error.message}',
        );
        throw error;
      },
    );
  }

  /// Keeps [entry], making room first: the expired lookups, then the
  /// oldest (a map keeps insertion order; a key kept again moves last).
  void _keep(
    String key,
    ({BroadcastApp? app, BroadcastAppRefused? refused, DateTime until}) entry,
    DateTime now,
  ) {
    _cache.remove(key);
    if (_cache.length >= maxEntries) {
      _cache.removeWhere((_, kept) => !now.isBefore(kept.until));
    }
    while (_cache.length >= maxEntries) {
      _cache.remove(_cache.keys.first);
    }
    _cache[key] = entry;
  }

  Future<BroadcastApp?> _read(String column, String value) async {
    final row = await database
        .table(table, connection: connection)
        .where(column, value)
        .first();
    if (row == null) {
      return null;
    }
    // Only what the row holds is a refusal; the query's own errors (the
    // connection missing, the database down) stay the server's.
    final where = '$table row ${row['app_id']}';
    try {
      final entry = {
        for (final MapEntry(:key, :value) in row.entries)
          key:
              (key == 'allowed_origins' || key == 'rate_limiting') &&
                  value is String &&
                  value.isNotEmpty
              ? _json(value, '$where: "$key"')
              : value,
      };
      return ReverbConfig.appFromMap(entry, where);
    } on ConfigException catch (error) {
      throw BroadcastAppRefused(error.message);
    }
  }

  static Object? _json(String text, String what) {
    try {
      return jsonDecode(text);
    } on FormatException catch (error) {
      throw ConfigException('$what is not JSON: ${error.message}.');
    }
  }
}

/// Creates `reverb_apps`, the table of [DatabaseAppProvider]:
/// `withMigrations([...migrations, const CreateReverbAppsTable()])`.
final class CreateReverbAppsTable extends Migration {
  /// The migration.
  const CreateReverbAppsTable();

  @override
  String get name => '2026_11_07_000000_create_reverb_apps_table';

  @override
  Future<void> up(SchemaBuilder schema) async {
    if (await schema.hasTable('reverb_apps')) {
      return;
    }
    await schema.create('reverb_apps', (table) {
      table.id();
      table.string('app_id').unique();
      table.string('key').unique();
      table.string('secret');
      table.text('allowed_origins').nullable();
      table.integer('max_connections').nullable();
      table.integer('max_message_size').nullable();
      table.integer('activity_timeout').nullable();
      table.text('rate_limiting').nullable();
      table.string('encryption_master_key').nullable();
      table.timestamps();
    });
  }

  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('reverb_apps');
}
