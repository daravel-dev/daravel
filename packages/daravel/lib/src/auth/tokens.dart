import 'dart:convert';
import 'dart:typed_data';

import '../foundation/cancellation.dart';
import '../foundation/clock.dart';

import 'package:meta/meta.dart';

import '../database/column_rows.dart';
import '../database/database_manager.dart';
import '../database/orm/casts.dart';
import '../database/orm/keys.dart';
import '../database/query/query_builder.dart';
import '../database/query/query_grammar.dart';
import '../database/query_executor.dart';
import '../database/schema/blueprint.dart';
import '../database/schema/keeps_tables.dart';
import '../database/schema/migration.dart';
import '../database/schema/schema_builder.dart';
import '../foundation/container.dart';
import '../foundation/text_digest.dart';
import '../http/request.dart';
import 'bearer.dart';
import 'contracts.dart';
import 'hashing.dart';

/// Extracts the `Authorization: Bearer <token>` value, if any.
String? bearerTokenOf(Request request) {
  final header = request.headers['authorization'];
  return header == null ? null : bearerTokenFromHeader(header);
}

/// A row of `personal_access_tokens` (Sanctum-compatible schema).
final class PersonalAccessToken {
  /// A personal access token row.
  const PersonalAccessToken({
    required this.id,
    required this.tokenableType,
    required this.tokenableId,
    required this.name,
    required this.tokenHash,
    required this.abilities,
    this.lastUsedAt,
    this.expiresAt,
    this.createdAt,
  });

  /// The token in a `personal_access_tokens` row.
  factory PersonalAccessToken.fromRow(Map<String, Object?> row) {
    return PersonalAccessToken(
      id: row['id']!,
      tokenableType: row['tokenable_type'] as String? ?? '',
      tokenableId: row['tokenable_id'] ?? '',
      name: row['name'] as String? ?? '',
      // No hash matches no secret.
      tokenHash: row['token'] as String? ?? '',
      abilities: abilitiesOf(row['abilities']),
      lastUsedAt: parseDbDateTime(row['last_used_at']),
      expiresAt: _limitOf(row['expires_at']),
      createdAt: _limitOf(row['created_at']),
    );
  }

  /// A date the life of a token hangs on, failing closed: null, for no
  /// limit, only for `NULL` and PostgreSQL's `infinity`. Any other value that
  /// is no date, `-infinity` among them, is the year 1, past any lifetime.
  static DateTime? _limitOf(Object? raw) => raw == null || raw == 'infinity'
      ? null
      : parseDbDateTime(raw) ?? DateTime.utc(1);

  /// The abilities in a token row's `abilities` column, failing closed: a
  /// JSON list of strings as Daravel and Sanctum write it (`["*"]` for a
  /// token with every ability); anything else (`NULL`, empty, not JSON,
  /// not a list) is none at all, and elements that are not strings are
  /// left out. Before, `NULL` or an empty value read as `["*"]`. Sanctum
  /// throws on `NULL`; neither ever writes it.
  static List<String> abilitiesOf(Object? raw) {
    // What nearly every token has. Only a text says it: what merely equals
    // one, by an `==` of its own, is of no known kind.
    if (raw is String && raw == '["*"]') {
      return const ['*'];
    }
    final text = switch (raw) {
      final String s => s,
      final Uint8List bytes => utf8.decode(bytes, allowMalformed: true),
      _ => null,
    };
    Object? decoded = raw is List<Object?> && raw is! Uint8List ? raw : null;
    if (text != null && text.isNotEmpty) {
      try {
        decoded = jsonDecode(text);
      } on FormatException {
        decoded = null;
      }
    }
    return decoded is List
        ? List<String>.unmodifiable([
            for (final ability in decoded)
              if (ability is String) ability,
          ])
        : const <String>[];
  }

  /// The row id, the number before `|` in the plain text token.
  final Object id;

  /// The morph class of the token's owner.
  final String tokenableType;

  /// The owner's key.
  final Object tokenableId;

  /// The name the token was created with.
  final String name;

  /// SHA-256 (hex) of the secret part of the plain-text token.
  final String tokenHash;

  /// The abilities granted; `*` for every one.
  final List<String> abilities;

  /// When the token was last used.
  final DateTime? lastUsedAt;

  /// When the token expires; null for never. An `expires_at` that is there
  /// and is no date counts as expired: the year 1.
  final DateTime? expiresAt;

  /// When the token was created: the year 1 for a `created_at` that is there
  /// and is no date.
  final DateTime? createdAt;

  /// Whether the token grants [ability] (`*` grants everything).
  bool can(String ability) =>
      abilities.contains('*') || abilities.contains(ability);

  /// Whether the token lacks [ability].
  bool cant(String ability) => !can(ability);

  /// Whether the token has expired at [now] (`Clock.now()`).
  bool isExpired([DateTime? now]) {
    final at = expiresAt;
    return at != null && !at.isAfter(now ?? Clock.now().toUtc());
  }

  /// The token as JSON, without its hash.
  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'name': name,
    'abilities': abilities,
    'last_used_at': lastUsedAt?.toIso8601String(),
    'expires_at': expiresAt?.toIso8601String(),
    'created_at': createdAt?.toIso8601String(),
  };
}

/// Result of [TokenGuard.issue]: the plain-text token is only available
/// here, never again (only its hash is stored).
final class NewAccessToken {
  /// A new [accessToken] and its [plainTextToken], shown once.
  const NewAccessToken(this.accessToken, this.plainTextToken);

  /// The stored token.
  final PersonalAccessToken accessToken;

  /// `<id>|<secret>` — send as `Authorization: Bearer`.
  final String plainTextToken;

  /// The token as JSON, the plain text included.
  Map<String, Object?> toJson() => <String, Object?>{
    'accessToken': accessToken.toJson(),
    'plainTextToken': plainTextToken,
  };
}

/// Sanctum-style personal access token guard (BLUEPRINT_V2 §7.6.2).
///
/// Token format `id|secret`: the id gives an O(1) lookup, the secret is
/// compared as `sha256(secret)` in constant time. Tokens issued by a Laravel
/// app sharing the database are accepted and vice versa.
final class TokenGuard<T extends Authenticatable> extends RequestGuard<T> {
  /// A guard reading `Authorization: Bearer <id>|<secret>` tokens from the
  /// table Sanctum uses.
  TokenGuard({
    required super.name,
    required UserProvider<T> provider,
    this.table = 'personal_access_tokens',
    Duration? expiration,
    this.lastUsedDebounce = const Duration(minutes: 1),
    this.tokenPrefix = '',
    this._db,
    DateTime Function()? clock,
    this.keyType = KeyType.autoInt,
  }) : expiration = expiration != null && expiration > Duration.zero
           ? expiration
           : null,
       _clock = clock ?? _utcNow,
       super(provider: provider) {
    if (!_supportedKeyTypes.contains(keyType)) {
      throw ArgumentError.value(
        keyType,
        'keyType',
        'A token table key is KeyType.autoInt (Sanctum\'s default), '
            'KeyType.uuid or KeyType.ulid (a PersonalAccessToken model with '
            'HasUuids or HasUlids)',
      );
    }
  }

  static const Set<KeyType> _supportedKeyTypes = {
    KeyType.autoInt,
    KeyType.uuid,
    KeyType.ulid,
  };

  /// The tokens table (`personal_access_tokens`).
  final String table;

  /// The type of the table's `id`: [KeyType.autoInt] (Sanctum's migration),
  /// or [KeyType.uuid] / [KeyType.ulid] when the application's
  /// `PersonalAccessToken` model uses `HasUuids` / `HasUlids`. It decides
  /// which `<id>|` a token may start with (any other is refused before the
  /// database is asked, so a text id never reaches an integer column) and
  /// how [issue] makes the id of a new token.
  final KeyType keyType;

  /// Global lifetime measured from `created_at` (Sanctum `expiration`);
  /// `null` means tokens live until revoked unless they carry `expires_at`.
  /// A lifetime of zero or less is none, as 0 in Sanctum: it is `null` here.
  final Duration? expiration;

  /// Minimum interval between `last_used_at` writes for one token.
  final Duration lastUsedDebounce;

  /// Prepended to new secrets (Sanctum `token_prefix`, e.g. `myapp_`).
  final String tokenPrefix;

  final DatabaseManager? _db;
  final DateTime Function() _clock;

  /// The user provider.
  UserProvider<T> get users => provider!;

  /// The database holding the tokens.
  DatabaseManager get db => _db ?? Container.current.make<DatabaseManager>();

  QueryBuilder _query() => db.table(table);

  @override
  Future<T?> resolveUser(Request request) async {
    final bearer = bearerTokenOf(request);
    if (bearer == null || bearer.isEmpty) {
      return null;
    }
    final token = await findToken(bearer);
    if (token == null || !_isValid(token)) {
      return null;
    }
    if (token.tokenableType != users.morphClass) {
      return null;
    }
    final user = await users.retrieveById(token.tokenableId);
    if (user == null) {
      return null;
    }
    final now = _clock();
    final last = token.lastUsedAt;
    if (last == null || now.difference(last) >= lastUsedDebounce) {
      await _query().where('id', token.id).update(<String, Object?>{
        'last_used_at': now,
      });
    }
    AuthScope.state().setToken(name, token);
    return user;
  }

  /// Finds the token row for a plain-text token (`id|secret` or legacy
  /// secret-only) without checking expiry.
  Future<PersonalAccessToken?> findToken(String plainText) async {
    final separator = plainText.indexOf('|');
    if (separator == -1) {
      final row = await _query().where('token', _hash(plainText)).first();
      return row == null ? null : PersonalAccessToken.fromRow(row);
    }
    final id = _tokenId(plainText.substring(0, separator));
    final secret = plainText.substring(separator + 1);
    if (id == null || secret.isEmpty) {
      return null;
    }
    final rows = await _rowsOf(id);
    if (rows.isEmpty) {
      return null;
    }
    final token = PersonalAccessToken.fromRow(rows.first);
    return constantTimeEquals(token.tokenHash, _hash(secret)) ? token : null;
  }

  /// The SQL that reads the row of one id, for each dialect: the query compiles
  /// to the same each time.
  final List<String?> _rowSql = List.filled(SqlDialect.values.length, null);

  /// The row of the token [id], if there is one. It is asked for on every
  /// request, so without `limit 1`, which says nothing beside the key of the
  /// table: SQLite plans a statement whose limit is bound a second time.
  Future<List<Map<String, Object?>>> _rowsOf(Object id) {
    final db = this.db;
    final executor = db.readyExecutor();
    return executor == null
        ? db.executor().then((executor) => _rowsIn(executor, id))
        : _rowsIn(executor, id);
  }

  Future<List<Map<String, Object?>>> _rowsIn(
    QueryExecutor executor,
    Object id,
  ) {
    final at = executor.dialect.index;
    if (_rowSql[at] case final sql?) {
      return ColumnSelect.run(executor, sql, <Object?>[id]);
    }
    final compiled = QueryGrammar.forDialect(executor.dialect)
        .compileSelect(_query().where('id', id).ast);
    if (compiled.bindings case [final only] when identical(only, id)) {
      _rowSql[at] = compiled.sql;
    }
    return ColumnSelect.run(executor, compiled.sql, compiled.bindings);
  }

  /// The `<id>` of an `<id>|<secret>` token as the table's key, or null
  /// when it cannot be one: an integer for [KeyType.autoInt], a UUID or a
  /// ULID string for the others (Laravel's `Str::isUuid`/`Str::isUlid`).
  /// Checked before the query, so a text id never goes to an integer
  /// column (which PostgreSQL refuses with an error, not a miss).
  Object? _tokenId(String raw) => switch (keyType) {
    KeyType.uuid => _uuidPattern.hasMatch(raw) ? raw : null,
    KeyType.ulid => _ulidPattern.hasMatch(raw) ? raw : null,
    _ => _digits(raw) ? int.tryParse(raw) : null,
  };

  /// Whether [raw] is 1 to 19 digits and nothing else.
  static bool _digits(String raw) {
    for (var i = 0; i < raw.length; i++) {
      final unit = raw.codeUnitAt(i);
      if (unit < 0x30 || unit > 0x39 || i == 19) {
        return false;
      }
    }
    return raw.isNotEmpty;
  }

  static final RegExp _uuidPattern = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
    r'[0-9a-fA-F]{12}$',
  );
  static final RegExp _ulidPattern = RegExp(
    r'^[0-7][0-9A-HJKMNP-TV-Za-hjkmnp-tv-z]{25}$',
  );

  /// The token this guard authenticated the current request with, or null:
  /// a request this guard did not authenticate has none here, whatever
  /// token another guard authenticated it with.
  Future<PersonalAccessToken?> currentAccessToken() async {
    await user();
    final token = AuthScope.state().tokenOf(name);
    return token is PersonalAccessToken ? token : null;
  }

  /// Whether the token this guard authenticated the current request with
  /// grants [ability]; `false` without one ([currentAccessToken]).
  Future<bool> tokenCan(String ability) async =>
      (await currentAccessToken())?.can(ability) ?? false;

  /// Issues a token for [user] (`$user->createToken()` in Sanctum). A user
  /// whose key is a text gets none while `tokenable_id` is a column of whole
  /// numbers, which takes `0007` for 7, another user: an [ArgumentError].
  Future<NewAccessToken> issue(
    Authenticatable user,
    String name, {
    List<String> abilities = const <String>['*'],
    DateTime? expiresAt,
  }) async {
    // Read once, as in [_ownedBy].
    final owner = user.authIdentifier;
    if (!await _canHold(owner)) {
      throw ArgumentError(
        '$table.tokenable_id is a column of whole numbers, which would take '
        "the text that is this user's key for the key of another one. Make "
        "it a text: table.string('tokenable_id', length: 36).change().",
      );
    }
    // Sanctum 4: prefix + 40 random chars + crc32b(entropy).
    final entropy = secureRandomString(40);
    final secret = '$tokenPrefix$entropy${crc32b(utf8.encode(entropy))}';
    final now = _clock();
    final effectiveExpiry =
        expiresAt ?? (expiration == null ? null : now.add(expiration!));
    final hash = _hash(secret);
    final row = <String, Object?>{
      'tokenable_type': users.morphClass,
      'tokenable_id': owner,
      'name': name,
      'token': hash,
      'abilities': jsonEncode(abilities),
      'expires_at': effectiveExpiry,
      'created_at': now,
      'updated_at': now,
    };
    final Object id;
    switch (keyType) {
      case KeyType.uuid || KeyType.ulid:
        // HasUuids / HasUlids: the key is made before the insert.
        id = keyType == KeyType.uuid
            ? KeyGenerator.uuid()
            : KeyGenerator.ulid(now);
        await _query().insert(<String, Object?>{'id': id, ...row});
      default:
        id = (await _query().insertGetId(row))!;
    }
    final token = PersonalAccessToken(
      id: id,
      tokenableType: users.morphClass,
      tokenableId: owner,
      name: name,
      tokenHash: hash,
      abilities: abilities,
      expiresAt: effectiveExpiry,
      createdAt: now,
    );
    return NewAccessToken(token, '$id|$secret');
  }

  /// Deletes the token this guard authenticated the current request with
  /// ([currentAccessToken]); without one it deletes nothing. Returns rows
  /// deleted. As [revokeAll] and [revoke], it runs to its end also when the
  /// request is cancelled meanwhile.
  Future<int> revokeCurrent() => CancellationToken.uncancellable(() async {
    final token = await currentAccessToken();
    if (token == null) {
      return 0;
    }
    final deleted = await _query().where('id', token.id).delete();
    forgetUser();
    return deleted;
  });

  /// Deletes every token of [user].
  Future<int> revokeAll(Authenticatable user) =>
      CancellationToken.uncancellable(
        () async => await (await _ownedBy(user))?.delete() ?? 0,
      );

  /// Deletes one token of [user] by id.
  Future<int> revoke(Authenticatable user, Object tokenId) =>
      CancellationToken.uncancellable(
        () async =>
            await (await _ownedBy(user))?.where('id', tokenId).delete() ?? 0,
      );

  /// Lists the tokens of [user] (newest first).
  Future<List<PersonalAccessToken>> tokens(Authenticatable user) async {
    final rows = await (await _ownedBy(user))?.orderBy('id', 'desc').get();
    return [...?rows?.map(PersonalAccessToken.fromRow)];
  }

  /// Deletes tokens expired for longer than [olderThan]
  /// (`sanctum:prune-expired --hours=`): by their `expires_at` or, as in
  /// Sanctum, by the global lifetime ([expiration]) since `created_at`. That
  /// lifetime is the one of this guard, so it counts for the tokens of this
  /// guard's users only. Where several guards share the users and the table,
  /// prune with the one whose lifetime is the longest.
  Future<int> pruneExpired({Duration olderThan = Duration.zero}) {
    final since = _clock().subtract(olderThan);
    final query = _query().where('expires_at', '<', since);
    final lifetime = expiration;
    if (lifetime != null) {
      query.orWhere(
        (QueryBuilder own) => own
            .where('tokenable_type', users.morphClass)
            .where('created_at', '<', since.subtract(lifetime)),
      );
    }
    return query.delete();
  }

  /// The tokens of [user]; null when the table can hold none of theirs.
  Future<QueryBuilder?> _ownedBy(Authenticatable user) async {
    // Read once: the caller may change the model meanwhile.
    final id = user.authIdentifier;
    return await _canHold(id)
        ? _query()
              .where('tokenable_type', users.morphClass)
              .where('tokenable_id', id)
        : null;
  }

  /// A whole number as its column writes it: `007` is another text.
  static final RegExp _whole = RegExp(r'^(?:0|-?[1-9][0-9]*)$');

  /// A text that SQLite keeps as a number in a column of numbers; every
  /// other one it keeps as it is.
  static final RegExp _numeric = RegExp(
    r'^\s*[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\s*$',
  );

  static final RegExp _numberType = RegExp(
    'int|serial|num|dec|real|double|float',
  );

  /// The tables of each database whose `tokenable_id` is known to be a text.
  static final Expando<Set<String>> _texts = Expando<Set<String>>();

  /// Whether `tokenable_id`, a column of whole numbers unless the
  /// application made it a text, holds [id] as it is.
  Future<bool> _canHold(Object id) async {
    if (id is! String) {
      return true;
    }
    final db = this.db;
    final isSqlite = db.dialectOf() == .sqlite;
    // SQLite keeps a number of more than 64 bits as a double, which is that of
    // its neighbours too.
    if (_whole.hasMatch(id) && (!isSqlite || int.tryParse(id) != null)) {
      return true;
    }
    if (isSqlite && !_numeric.hasMatch(id)) {
      return true;
    }
    final texts = _texts[db] ??= <String>{};
    if (texts.contains(table)) {
      return true;
    }
    final schema = SchemaBuilder(await db.executor());
    for (final column in await schema.getColumns(table)) {
      if (column.name.toLowerCase() == 'tokenable_id') {
        if (_numberType.hasMatch(column.type.toLowerCase())) {
          return false;
        }
        texts.add(table);
      }
    }
    return true;
  }

  bool _isValid(PersonalAccessToken token) {
    final now = _clock();
    if (token.isExpired(now)) {
      return false;
    }
    final lifetime = expiration;
    final created = token.createdAt;
    if (lifetime != null && created != null) {
      return created.add(lifetime).isAfter(now);
    }
    return true;
  }

  static String _hash(String secret) => sha256Hex(secret);

  static DateTime _utcNow() => Clock.now().toUtc();
}

/// Parses a timestamp column value (driver-specific: `DateTime`, ISO string
/// or epoch milliseconds). Text without a zone, such as MySQL's
/// `Y-m-d H:i:s`, is UTC, the zone the framework writes in, whatever the
/// zone of the process.
DateTime? parseDbDateTime(Object? value) => switch (value) {
  DateTime() => value.toUtc(),
  _ => parseDateTime(value)?.toUtc(),
};

/// Creates `personal_access_tokens` with the exact Sanctum schema. Named
/// like Sanctum's migration so a shared `migrations` table stays consistent.
///
/// A table that is there is kept: since Laravel 11 `php artisan install:api`
/// gives Sanctum's migration the date of that day. Sanctum 2 made it without
/// `expires_at`; `migrate` then prints the statement that adds it.
final class CreatePersonalAccessTokensTable extends Migration
    implements KeepsTables {
  /// The migration creating `personal_access_tokens`, as Sanctum's.
  const CreatePersonalAccessTokensTable();

  @override
  String get name => '2019_12_14_000001_create_personal_access_tokens_table';

  static const _table = 'personal_access_tokens';

  static void _define(Blueprint table) {
    table.id();
    table.string('tokenable_type');
    table.unsignedBigInteger('tokenable_id');
    table.index(const ['tokenable_type', 'tokenable_id']);
    table.text('name');
    table.string('token', length: 64).unique();
    table.text('abilities').nullable();
    table.timestamp('last_used_at').nullable();
    table.timestamp('expires_at').nullable().index();
    table.timestamps();
  }

  @override
  Future<void> up(SchemaBuilder schema) =>
      schema.createIfNotExists(_table, _define);

  @internal
  @override
  Future<List<String>> lacking(SchemaBuilder schema) =>
      schema.lacking(_table, _define);

  /// Drops the table only when it has no rows and no migration of Laravel's is
  /// recorded to have made it: [up] keeps one it finds, and with it would go
  /// the logins of everybody in the Laravel application.
  @override
  Future<void> down(SchemaBuilder schema) =>
      schema.dropUnlessFilled(_table, by: name, signIn: true);
}
