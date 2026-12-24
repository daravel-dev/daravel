import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha1;
import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;

import 'guard.dart';
import 'migration.dart';
import 'session.dart';
import 'session_file.dart';

/// Where sessions are kept (PHP's `SessionHandlerInterface`, as Laravel's
/// handlers implement it). [read] returns the serialized payload, or
/// `null` for a missing or expired session.
abstract interface class SessionHandler {
  /// The payload of session [id], or null when there is none.
  ///
  /// A handler whose store cannot be reached must not answer null: the
  /// request would run as a guest's, and its empty session would be saved
  /// over the stored one. One that throws a
  /// [ServiceUnavailableHttpException] lets [StartSessionMiddleware] serve
  /// the pages that never touch the session and answer 503 for the rest;
  /// any other error fails the request.
  Future<String?> read(String id);

  /// Stores [payload] as session [id]. A [ServiceUnavailableHttpException]
  /// says that the store is gone: a request that did not change its session
  /// is answered all the same, any other gets the 503.
  Future<void> write(String id, String payload, {Request? request});

  /// Deletes session [id].
  Future<void> destroy(String id);

  /// Deletes sessions idle for longer than [lifetime]. The session
  /// middleware awaits it in the request that wins the lottery, inside that
  /// request's zone and transaction, as Laravel's `StartSession` does; a
  /// handler that is also [SweepsInRounds] is swept outside the request
  /// instead ([SessionGarbageCollector]).
  Future<void> gc(Duration lifetime);
}

/// A [SessionHandler] that stores a session only where one still is, in one
/// step, and says whether there was one to delete. A session that ended while
/// a request ran (a logout, a login that gave it a new id) then stays ended
/// when that request saves. Every handler of the framework is one; for any
/// other [Session.save] and [Session.migrate] read the session first, which
/// leaves the moment between the two.
abstract interface class ReplacingSessionHandler implements SessionHandler {
  /// Stores [payload] as session [id] if the store still holds that session,
  /// also one past its lifetime that was not swept yet; `false`, and nothing
  /// stored, when it does not.
  Future<bool> replace(String id, String payload, {Request? request});

  /// Deletes session [id] as [destroy] does; whether the store held it.
  Future<bool> remove(String id);
}

/// A [ReplacingSessionHandler] that can give a session its whole life again
/// without its payload, for a request that changed nothing in it.
abstract interface class RenewingSessionHandler
    implements ReplacingSessionHandler {
  /// Does for session [id] what [replace] with the payload it holds would do:
  /// it lives for its lifetime from now, and the answer is whether the store
  /// still held it. Null, and nothing done, when this store cannot: the
  /// session is then written.
  Future<bool?> renew(String id);
}

/// A [SessionHandler] whose [SessionHandler.gc] does a bounded part of the
/// sweep per call and holds no database connection, so the session
/// middleware runs it detached from the request ([SessionGarbageCollector])
/// instead of making the request wait.
///
/// A handler whose sweep is one query (the `database`, `cache` and `redis`
/// drivers) is not one: run detached, its `DELETE` would leave the request's
/// transaction, which under `refreshDatabase` deletes rows committed
/// outside the test and, on MySQL, waits for the test's row locks.
abstract interface class SweepsInRounds implements SessionHandler {}

/// One file per session under `storage/framework/sessions`, named by the
/// id and holding the `serialize()` payload: Laravel's `file` driver, so
/// both frameworks on one machine can read each other's files.
///
/// Expiry compares the file's modification time, which the file system
/// stamps with the wall clock, with `Clock.now()`, as Laravel compares it
/// with `Carbon::now()`: in tests `travel()` forward ages the files without
/// waiting, and a clock moved back makes them younger, never expired.
final class FileSessionHandler
    implements SweepsInRounds, ReplacingSessionHandler {
  /// Sessions as files in [directory]. Each [gc] call examines at most
  /// [gcBatch] files or runs for at most [gcBudget], then stops; the next
  /// call resumes where it stopped. [gcBatch] must be at least 1.
  FileSessionHandler(
    this.directory, {
    required this.lifetime,
    this.gcBatch = 2000,
    this.gcBudget = const Duration(milliseconds: 250),
  }) {
    if (gcBatch < 1) {
      throw ArgumentError.value(gcBatch, 'gcBatch', 'must be at least 1');
    }
  }

  /// The directory of the session files.
  final String directory;

  /// How long a session lasts.
  final Duration lifetime;

  /// The files one [gc] call examines at most.
  final int gcBatch;

  /// How long one [gc] call examines files at most (wall clock).
  final Duration gcBudget;

  /// Where the next [gc] call resumes: the number of directory entries it
  /// skips first. Back to 0 once a call reached the end.
  int get gcPosition => _gcPosition;
  int _gcPosition = 0;

  File _file(String id) => File(p.join(directory, id));

  /// The session, or null when its file is missing, expired, or deleted
  /// while being read (a sweep in another isolate or process, or Laravel's).
  /// Access refused on a file that stays is an error.
  @override
  Future<String?> read(String id) async {
    final file = _file(id);
    try {
      return await whileBusy(() async {
        final modified = await file.lastModified();
        return Clock.now().difference(modified) > lifetime
            ? null
            : await file.readAsString();
      });
    } on PathNotFoundException {
      return null;
    }
  }

  /// Writes a file beside the session's and renames it over that one: a
  /// request that reads meanwhile gets the old session or the new one, not an
  /// empty file.
  @override
  Future<void> write(String id, String payload, {Request? request}) async {
    final file = _file(id);
    file.parent.createSync(recursive: true);
    await replaceFile(file, payload);
  }

  /// As [write], where the session's file still is. The look and the rename
  /// have nothing of this isolate between them.
  @override
  Future<bool> replace(String id, String payload, {Request? request}) =>
      replaceFile(_file(id), payload, replacing: true);

  /// Deletes the session's file; one that is gone already, or being deleted
  /// by a sweep elsewhere, is done (as Laravel's `Filesystem::delete`).
  @override
  Future<void> destroy(String id) async {
    await remove(id);
  }

  @override
  Future<bool> remove(String id) async {
    final file = _file(id);
    if (Platform.isWindows) {
      return _removeInTurn(file, id);
    }
    return deleteOnce(file, turns: File(p.join(directory, _turnsName)));
  }

  /// [remove] on Windows, where two deletes of one file at the same moment
  /// can both succeed: they go one after the other, also from other isolates
  /// and processes of Daravel, so one alone answers true.
  ///
  /// Each holds the byte of its session in one lock file for all sessions.
  /// Windows locks bytes past the end of a file, per handle, and releases them
  /// when a process ends. The lock file is a dotfile, which neither [gc] nor
  /// Laravel's sweep takes for a session.
  ///
  /// A file that another request has open cannot be deleted for that moment,
  /// so that is tried again. The whole call gives up after [_busyTimeout].
  ///
  /// Where the lock file cannot be opened (another user made it), the deletes
  /// of this isolate alone go one after the other: a logout that two requests
  /// take for theirs is better than one that never succeeds.
  Future<bool> _removeInTurn(File file, String id) async {
    if (!await file.exists()) {
      return false;
    }
    final turns = File(p.join(directory, _turnsName));
    // Two ids that differ in case name one file on Windows.
    final hash = sha1.convert(utf8.encode(id.toLowerCase())).bytes;
    final byte = hash.take(4).fold(0, (byte, next) => byte << 8 | next);
    final RandomAccessFile handle;
    try {
      handle = await turns.open(mode: FileMode.append);
    } on PathNotFoundException {
      return false; // The directory went meanwhile.
    } on FileSystemException {
      return deleteOnce(file, turns: turns, inTurn: true);
    }
    try {
      final waited = Stopwatch()..start();
      while (true) {
        try {
          await handle.lock(FileLock.exclusive, byte, byte + 1);
          break;
        } on FileSystemException {
          if (!await file.exists()) {
            return false; // The one before deleted it.
          }
          if (waited.elapsed > _busyTimeout) {
            rethrow;
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      while (true) {
        try {
          await file.delete();
          return true;
        } on PathNotFoundException {
          return false;
        } on PathAccessException {
          if (!await file.exists()) {
            return false;
          }
          if (waited.elapsed > _busyTimeout) {
            rethrow;
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    } finally {
      await handle.close();
    }
  }

  static const String _turnsName = '.daravel-remove.lock';

  /// How long a session's file may stay open elsewhere, or refuse the delete
  /// for another reason, before that is an error.
  static const Duration _busyTimeout = Duration(seconds: 5);

  /// One bounded round: skips the [gcPosition] entries examined before,
  /// then deletes the expired files among the next [gcBatch] (or as many as
  /// [gcBudget] allows), all asynchronously, so a directory of many files
  /// never holds the event loop. A round that reaches the end of the
  /// listing starts the next one from the beginning; files deleted meanwhile
  /// by another process or isolate are skipped. Files that others delete
  /// ahead of the resume position move the listing up, so some expired
  /// files are reached only on the next pass. Names starting with `.`
  /// (`.gitignore`, `.gitkeep`) are never deleted, as Laravel's
  /// `ignoreDotFiles(true)`, but for a file that [write] was writing when its
  /// process died an hour ago or more.
  @override
  Future<void> gc(Duration lifetime) async {
    final dir = Directory(directory);
    if (!await dir.exists()) {
      _gcPosition = 0;
      return;
    }
    final cutoff = Clock.now().subtract(lifetime);
    final watch = Stopwatch();
    var skipped = 0;
    var examined = 0;
    var deleted = 0;
    var reachedEnd = true;
    // Breaking out of `await for` cancels the listing, which releases the
    // directory handle (Windows refuses to delete a directory being read).
    await for (final entry in dir.list(followLinks: false)) {
      if (skipped < _gcPosition) {
        skipped++;
        continue;
      }
      watch.start();
      if (examined >= gcBatch || (examined > 0 && watch.elapsed >= gcBudget)) {
        reachedEnd = false;
        break;
      }
      examined++;
      if (entry is! File) {
        continue;
      }
      final name = p.basename(entry.path);
      try {
        final stat = await entry.stat();
        if (stat.type == FileSystemEntityType.file &&
            (name.startsWith('.')
                ? isLeftBehind(name, stat.modified)
                : stat.modified.isBefore(cutoff))) {
          await entry.delete();
          deleted++;
        }
      } on FileSystemException {
        // Gone already (another isolate or Laravel swept it) or locked.
      }
    }
    // The deleted files left the listing: the entries after them moved up.
    _gcPosition = reachedEnd ? 0 : skipped + examined - deleted;
  }
}

/// Laravel's `sessions` table (`id`, `user_id`, `ip_address`,
/// `user_agent`, `payload`, `last_activity`): the payload is the
/// `serialize()` text in base64 and `last_activity` a Unix timestamp, so
/// a Laravel application on the same database shares the sessions.
final class DatabaseSessionHandler implements ReplacingSessionHandler {
  /// Sessions in the `sessions` table, shared with Laravel.
  DatabaseSessionHandler({
    this.table = 'sessions',
    this.connection,
    required this.lifetime,
  });

  /// The sessions table.
  final String table;

  /// The connection of the table; the default one when null.
  final String? connection;

  /// How long a session lasts.
  final Duration lifetime;

  QueryBuilder get _query => DB.table(table, connection: connection);

  int get _now => Clock.now().millisecondsSinceEpoch ~/ 1000;

  @override
  Future<String?> read(String id) async {
    final Map<String, Object?>? row;
    try {
      row = await _query.where('id', id).first();
    } on QueryException catch (error) {
      _sayMissingTable(error);
      rethrow;
    }
    if (row == null) {
      return null;
    }
    // One that is there and is no number counts as over.
    final lastActivity = _int(row['last_activity']);
    if (lastActivity == null
        ? row['last_activity'] != null
        : lastActivity < _now - lifetime.inSeconds) {
      return null;
    }
    final payload = row['payload'];
    if (payload == null) {
      return null;
    }
    return utf8.decode(base64.decode('$payload'));
  }

  bool _said = false;

  /// Logs, once, what to do when [error] is the table missing on a
  /// [connection] of its own.
  void _sayMissingTable(QueryException error) {
    final container = Container.current;
    final db = container.tryMake<DatabaseManager>();
    // CreateSessionsTable makes the table of this name.
    if (_said || db == null || table != 'sessions') {
      return;
    }
    final advice = const CreateSessionsTable()
        // ignore: invalid_use_of_internal_member (the framework's own)
        .whenMissing(error, db, connection);
    if (advice != null) {
      _said = true;
      container.tryMake<Logger>()?.error(advice);
    }
  }

  /// Inserts the row, or updates the one with this id, and never another
  /// row: MySQL's `ON DUPLICATE KEY UPDATE` answers to every unique index of
  /// the table (one an application added on `user_id`, say), so there it is
  /// an INSERT, and an UPDATE by the id when that is refused. A new session
  /// that such an index refuses is not stored; inside a transaction of
  /// PostgreSQL the refusal ends the transaction and is thrown.
  @override
  Future<void> write(String id, String payload, {Request? request}) async {
    final values = await _values(id, payload, request);
    final row = {'id': id, ...values};
    // Of the connection itself: its driver may have a name of its own.
    final db = App.make<DatabaseManager>();
    try {
      if ((await db.executor(connection)).dialect.isMySqlFamily) {
        await _query.insert(row);
      } else {
        await _query.upsert(row, ['id']);
      }
    } on UniqueConstraintViolationException {
      await _query.where('id', id).update(values);
    } on QueryException {
      // A driver that does not name its errors ([QueryErrors]): if the row
      // is there, that is why.
      if (await db.connection(connection) is QueryErrors ||
          !await _exists(id)) {
        rethrow;
      }
      await _query.where('id', id).update(values);
    }
  }

  Future<bool> _exists(String id) async {
    try {
      return await _query.where('id', id).exists();
    } on QueryException {
      return false;
    }
  }

  /// One UPDATE, so a row deleted before it stays deleted. MySQL and MariaDB
  /// count the rows they changed: the same payload in the same second counts
  /// none, and the row is looked up.
  @override
  Future<bool> replace(String id, String payload, {Request? request}) async {
    final row = _query.where('id', id);
    return await row.update(await _values(id, payload, request)) > 0 ||
        await _query.where('id', id).exists();
  }

  Future<Map<String, Object?>> _values(
    String id,
    String payload,
    Request? request,
  ) async {
    final session = Session.current;
    return {
      'payload': base64.encode(utf8.encode(payload)),
      'last_activity': _now,
      // What a session leaves at its old id is nobody's session.
      if (session == null || session.id == id)
        ...await _user()
      else
        'user_id': null,
      if (request != null) ...{
        'ip_address': request.ip,
        'user_agent': _cut(request.header('user-agent'), 500),
      },
    };
  }

  @override
  Future<void> destroy(String id) async {
    await remove(id);
  }

  @override
  Future<bool> remove(String id) async =>
      await _query.where('id', id).delete() > 0;

  @override
  Future<void> gc(Duration lifetime) async {
    await _query
        .where('last_activity', '<=', _now - lifetime.inSeconds)
        .delete();
  }

  /// `user_id`, the authenticated user's id (Laravel's `Guard::id()`), null
  /// for a guest: the default guard's, or when that is no session guard, the
  /// one a session guard logged in to this session. Nothing without a guard,
  /// or when the guard cannot read the user: the response is made by now, so
  /// that is no reason to fail it, and the row keeps the user it has.
  Future<Map<String, Object?>> _user() async {
    try {
      final auth = Container.current.tryMake<AuthManager>();
      return {
        if (auth != null)
          'user_id':
              await auth.id() ??
              (auth.guard() is SessionGuard ? null : _loggedIn()),
      };
    } on Object {
      return const {};
    }
  }

  static Object? _loggedIn() {
    final session = Session.current;
    if (session != null) {
      for (final MapEntry(:key, :value) in session.all.entries) {
        if (SessionGuard.isSessionKey(key)) {
          return value;
        }
      }
    }
    return null;
  }

  static int? _int(Object? value) => switch (value) {
    final int v => v,
    final num v => v.toInt(),
    final String v => int.tryParse(v),
    _ => null,
  };

  static String? _cut(String? value, int length) =>
      value == null || value.length <= length
      ? value
      : value.substring(0, length);
}

/// Sessions in a cache store, Laravel's `CacheBasedSessionHandler`: the
/// payload is the value under the session id (after the store's and the
/// repository's prefixes) and expires after [lifetime], renewed by every
/// write, and by [renew] for a request that changed nothing. The `cache`
/// driver uses the store `SESSION_STORE` names; `daravel_redis` builds the
/// `redis` driver on it with Laravel's key layout.
final class CacheSessionHandler implements RenewingSessionHandler {
  /// Sessions in [cache], each kept for [lifetime] after its last write.
  CacheSessionHandler(this.cache, {required this.lifetime});

  /// The cache holding the sessions.
  final CacheRepository cache;

  /// How long a session lasts (the entry's TTL).
  final Duration lifetime;

  /// The session, read strictly ([CacheRepository.getStrict]): a cache that
  /// cannot be read is a [ServiceUnavailableHttpException], not a missing
  /// session. An entry that is damaged is one: what it held is lost, and an
  /// error would refuse its visitor for as long as the cookie lives. The
  /// visitor gets a session with a new id.
  @override
  Future<String?> read(String id) async {
    try {
      return await cache.getStrict<String>(id);
    } on DamagedCacheEntryException {
      return null;
    } on ServiceUnavailableHttpException {
      rethrow;
    } on Exception catch (error, stack) {
      _unavailable(error, stack);
    }
  }

  /// What [ServiceUnavailableHttpException.guard] makes of [error].
  static Never _unavailable(Exception error, StackTrace stack) =>
      Error.throwWithStackTrace(
        ServiceUnavailableHttpException('Service Unavailable', error),
        stack,
      );

  /// Stores the session; a [ServiceUnavailableHttpException] when the cache
  /// does not take it, as from [destroy].
  @override
  Future<void> write(String id, String payload, {Request? request}) =>
      ServiceUnavailableHttpException.guard(
        () => cache.put(id, payload, ttl: lifetime),
      );

  /// As [write], where the cache still holds the session
  /// ([CacheRepository.replace]).
  @override
  Future<bool> replace(String id, String payload, {Request? request}) =>
      ServiceUnavailableHttpException.guard(
        () => cache.replace(id, payload, ttl: lifetime),
      );

  /// Whether [cache] may not extend the life of an entry ([_forbidden]).
  bool _writesOnly = false;

  /// What Redis answers when the user may not run a command, or it has none
  /// of that name. Any other error (`BUSY`, `MISCONF`) passes.
  static final RegExp _forbidden = RegExp(r'\bNOPERM\b|unknown command');

  /// As [replace], with [CacheRepository.touch], in a store that other servers
  /// share and that does it in one step (Redis): there it spares the payload
  /// its way. The table of the `database` store has to be written either way,
  /// and MySQL does not count a row that keeps its expiry of whole seconds.
  @override
  Future<bool?> renew(String id) async {
    final store = cache.store;
    if (_writesOnly ||
        store is! TouchableCacheStore ||
        store is DatabaseStore ||
        store.scope != StateScope.cluster ||
        lifetime <= Duration.zero) {
      return null;
    }
    try {
      return await cache.touch(id, lifetime);
    } on CacheUnreachableException catch (error, stack) {
      _unavailable(error, stack);
    } on Exception catch (error) {
      // 1.32 did not need `PEXPIRE` here: a user without it gets the session
      // written, from now on without asking first.
      if (_forbidden.hasMatch('$error')) {
        _writesOnly = true;
      }
      return null;
    }
  }

  @override
  Future<void> destroy(String id) async {
    await remove(id);
  }

  @override
  Future<bool> remove(String id) =>
      ServiceUnavailableHttpException.guard(() => cache.forget(id));

  /// Nothing to do: the store expires sessions (Laravel returns 0).
  @override
  Future<void> gc(Duration lifetime) async {}
}

/// Sessions in this isolate's memory: tests and tools. Laravel's `array`
/// driver, which likewise forgets everything when the process ends.
final class ArraySessionHandler implements RenewingSessionHandler {
  /// Sessions in memory, for tests.
  ArraySessionHandler({required this.lifetime});

  /// How long a session lasts.
  final Duration lifetime;
  final Map<String, (String, DateTime)> _sessions = {};

  /// The payloads held right now, by id (for assertions).
  Map<String, String> get payloads => {
    for (final entry in _sessions.entries) entry.key: entry.value.$1,
  };

  @override
  Future<String?> read(String id) async {
    final entry = _sessions[id];
    if (entry == null) {
      return null;
    }
    if (Clock.now().difference(entry.$2) > lifetime) {
      _sessions.remove(id);
      return null;
    }
    return entry.$1;
  }

  @override
  Future<void> write(String id, String payload, {Request? request}) async {
    _sessions[id] = (payload, Clock.now());
  }

  @override
  Future<bool> replace(String id, String payload, {Request? request}) async {
    if (!_sessions.containsKey(id)) {
      return false;
    }
    _sessions[id] = (payload, Clock.now());
    return true;
  }

  @override
  Future<bool> renew(String id) async {
    final held = _sessions[id];
    if (held == null) {
      return false;
    }
    _sessions[id] = (held.$1, Clock.now());
    return true;
  }

  @override
  Future<void> destroy(String id) async {
    await remove(id);
  }

  @override
  Future<bool> remove(String id) async => _sessions.remove(id) != null;

  @override
  Future<void> gc(Duration lifetime) async {
    final cutoff = Clock.now().subtract(lifetime);
    _sessions.removeWhere((_, entry) => entry.$2.isBefore(cutoff));
  }
}
