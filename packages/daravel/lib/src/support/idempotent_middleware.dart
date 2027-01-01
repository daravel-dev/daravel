import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import '../auth/auth_manager.dart';
import '../auth/contracts.dart';
import '../cache/cache.dart';
import '../cache/stores.dart';
import '../database/database_manager.dart';
import '../database/query_executor.dart';
import '../database/saved_apart.dart';
import '../foundation/cancellation.dart';
import '../foundation/container.dart';
import '../foundation/lock_extensions.dart';
import '../http/headers.dart';
import '../http/http_exceptions.dart';
import '../http/kernel.dart';
import '../http/middleware.dart';
import '../http/multipart.dart';
import '../http/request.dart';
import '../http/response.dart';
import '../http/uploaded_file.dart';
import '../logging/logger.dart';

/// Answers a request that comes again with the same `Idempotency-Key` with
/// what the first one answered, instead of running it again (the model is
/// the IETF draft `draft-ietf-httpapi-idempotency-key-header`). A route has
/// it through `RouteEntry.idempotent`, which places it after every other
/// middleware of the route.
///
/// One key runs the handler at most once, whatever it answers but a 4xx: a
/// handler that failed may have written before it did, so its 5xx is kept
/// and repeated as well. What failed before the handler gives the key back.
/// A record that is damaged says that there was a run and no more: a repeat
/// gets a 409 and does not run.
///
/// The record is written after the handler, not in the transaction of its
/// database writes: when the process dies between the two, the lock of the
/// key expires after [lockFor] and a repeat runs the handler again. Inside a
/// transaction that a middleware opened around the route, it is written, and
/// the key given back, once that has committed; after a rollback there is no
/// record, and a repeat runs the handler. When nobody knows whether it
/// committed ([UnknownCommitException]), or whether a write of the handler
/// outside of it happened ([UnknownWriteException]), the record says that, and
/// a repeat gets a 409.
final class IdempotentMiddleware implements Middleware {
  /// See `RouteEntry.idempotent` for the arguments.
  const IdempotentMiddleware({
    this.required = false,
    this.ttl = const Duration(hours: 24),
    this.lockFor = const Duration(seconds: 30),
    this.store,
    this.scope,
  });

  /// Whether a request without the header is refused with a 400.
  final bool required;

  /// How long an answer is kept.
  final Duration ttl;

  /// How long the key stays locked after the process that ran the handler
  /// died. A running handler extends its lock, for 30 times this at most, or
  /// for the timeout of its request when that is longer.
  final Duration lockFor;

  /// The cache store of the locks and the answers; the default one
  /// (`CACHE_STORE`) when null.
  final String? store;

  /// What else tells two requests apart, such as a tenant named by a header.
  final FutureOr<String?> Function(Request request)? scope;

  /// The largest body kept: 256 KiB. A larger one, or a stream, is not:
  /// a repeat of that request gets a 409 and does not run.
  static const int maxStoredBytes = 256 * 1024;

  /// The request header.
  static const String header = 'Idempotency-Key';

  /// The header of an answer that is the stored one.
  static const String replayedHeader = 'Idempotency-Replayed';

  /// `true` in [Request.attributes] while the handler runs and its answer is
  /// about to be kept: a package whose work a stored answer cannot repeat
  /// (a login) can say so.
  static const String runningAttribute = 'daravel.idempotent.running';

  /// 1 to 255 visible ASCII characters without a quote, a backslash (the
  /// draft's string would escape them) or a comma (two headers in one),
  /// with or without the quotes of the draft.
  static final RegExp _form = RegExp(
    r'^(?:"([!#-+\--\[\]-~]{1,255})"|([!#-+\--\[\]-~]{1,255}))$',
  );

  /// Not part of an answer: they belong to one connection or one client.
  static const Set<String> _neverStored = {
    'set-cookie',
    'connection',
    'keep-alive',
    'proxy-authenticate',
    'proxy-authorization',
    'proxy-connection',
    'te',
    'trailer',
    'transfer-encoding',
    'upgrade',
    'content-length',
    'date',
  };

  /// Of which record the try before this one was undone, in which scope.
  static const String _undoneAttribute = 'daravel.idempotent.undone';

  static const String _apartAttribute = 'daravel.idempotent.apart';

  /// Keeps the answers of [request] apart from those to requests with
  /// another [value] under [name], on every idempotent route it reaches; a
  /// null [value] takes the name out. For the middleware that finds the
  /// tenant: user 7 of two tenants is one user to the framework. The
  /// form request and the handler are too late, they run after the answer
  /// was looked for. `setPermissionsTeamId` of `daravel_permission` calls it
  /// for the team.
  ///
  /// A [value] is a [String], a [num] or a [BigInt], such as an id. Anything
  /// else throws an [ArgumentError]: the text of an object may be the same
  /// for all.
  static void tellApart(Request request, String name, Object? value) {
    if (value is! String? && value is! num && value is! BigInt) {
      throw ArgumentError.value(
        value,
        'value',
        'What tells answers apart is a text or a number, such as an id',
      );
    }
    final apart =
        (request.attributes[_apartAttribute] ??= <String, String>{})
            as Map<String, String>;
    if (value == null) {
      apart.remove(name);
    } else {
      apart[name] = '$value';
    }
  }

  static const String _bodyAttribute = 'daravel.idempotent.body';

  /// Before the fingerprint of a request whose body a middleware streamed
  /// away: it tells the path and the query, not the body.
  static const String _unread = 'unread:';

  /// Compares [request] with a repeat by [body] instead of by the bytes that
  /// came. For a middleware that opens a sealed body: a client seals it anew
  /// for each try, so the bytes differ and what is in them does not. [body]
  /// is all the handler gets, made of what JSON has and uploaded files,
  /// without what differs in each try (a nonce).
  static void compareBody(Request request, Object body) =>
      request.attributes[_bodyAttribute] = body;

  /// Takes the place of a damaged record that has ended: nothing has run
  /// under the key since. A
  /// reader takes it for no record, and [_write] replaces it, so it never
  /// stands for a run nor hides one. Not an empty text: a record that was
  /// cut off can be that.
  static const String _ended = 'ended';

  @override
  Future<Response> handle(Request request, Next next) async {
    // Of the try before, in a transaction with `attempts:`.
    request.lostWithRefusal = null;
    if (const {'GET', 'HEAD', 'OPTIONS'}.contains(request.method)) {
      return next(request);
    }
    final key = _keyOf(request);
    if (key == null) {
      return next(request);
    }
    final container = Container.current;
    final logger = container.tryMake<Logger>();
    // Past the copy each isolate may keep of the `process` store: a record
    // another isolate wrote must be seen at once.
    final named = container.make<CacheManager>().store(store);
    final cache = named.withoutNearCache();
    final locks = cache.lockStore ?? cache.store;
    if (locks is! LockRefreshingCacheStore) {
      throw UnsupportedError(
        'RouteEntry.idempotent() needs a cache store whose locks can be '
        'extended: ${locks.runtimeType} does not implement '
        'LockRefreshingCacheStore.',
      );
    }
    final id = await _identify(request, key, container);
    final fingerprint = await _fingerprint(request);
    final record = 'idempotency:$id';
    // Now: one that is lost counts as none.
    final within = switch (cache.store) {
      final DatabaseStore store => store.db.inTransactionOn(store.connection),
      _ => false,
    };

    // Not the transaction a test runs in, which no request ends.
    final around = switch (cache.store) {
      final DatabaseStore store
          when store.db.applicationTransactionLevel(
                connection: store.connection,
              ) >
              0 =>
        store.db,
      _ => null,
    };

    /// The refusal of a request that may come again at once. The transaction
    /// around it may fail when it ends, with an error of any driver or
    /// client; one that was lost before has an error of its own. What the
    /// application throws, in the transaction or after it, is its own.
    HttpException refusal({
      int status = 503,
      String message = 'Service Unavailable',
      Object? cause,
    }) {
      request.lostWithRefusal = (error) =>
          error is LostTransaction ||
          (around?.isEndOfTransaction(error) ?? false);
      return cause == null
          ? HttpException(status, message, headers: const {'retry-after': '1'})
          : ServiceUnavailableHttpException(message, cause);
    }

    Future<T> reach<T>(Future<T> Function() call) async {
      try {
        return await call();
      } on OperationCancelledException {
        rethrow; // The request ran past its timeout: not the store's fault.
      } on Object catch (error, stackTrace) {
        // The exception handler logs the cause: once a second, for every
        // request of an outage has it.
        if (!DatabaseManager.isUnknownCommit(error)) {
          Error.throwWithStackTrace(refusal(cause: error), stackTrace);
        }
        // It would take that for a write of this request, which has not run.
        logger?.error(
          'Idempotency: the cache store could not be reached; the request '
          'was refused before it ran.',
          error: error,
          stackTrace: stackTrace,
        );
        throw refusal();
      }
    }

    // Strictly, both times: a store may take an error for a miss (Redis
    // does), and here a miss runs the handler. What is there and is no
    // record is `damage`: it was written after a run. `empty`: no row.
    Future<({Map<String, Object?>? stored, String? damage, bool empty})> look({
      bool lock = false,
    }) => reach(() async {
      final Object? value;
      try {
        value = await cache.getIntact(record, lock: lock);
      } on DamagedCacheEntryException catch (error) {
        return (stored: null, damage: '$error', empty: false);
      }
      final stored = _decode(value);
      return (
        stored: stored,
        damage: value != null && value != _ended && stored == null
            ? 'it is no record of an answer'
            : null,
        empty: value == null,
      );
    });

    // A transaction around the route that was rolled back is tried again, by
    // the server and with this very request: what [settle] wrote for the try
    // before is for others. It stays until this try has its answer.
    final own = (record, Scope.current);
    bool isForOthers(Map<String, Object?> stored) =>
        stored['u'] == true && request.attributes[_undoneAttribute] == own;
    if ((await look()).stored case final known? when !isForOthers(known)) {
      return _replay(request, known, fingerprint);
    }
    // A name of its own: Redis keeps locks and values in one key space.
    final lock = cache.lock('idempotency:lock:$id', ttl: lockFor);
    final held = Stopwatch()..start();
    if (!await reach(lock.acquire)) {
      throw refusal(
        status: 409,
        message: 'A request with this Idempotency-Key is still running.',
      );
    }
    var settled = false;
    var running = false;
    // From here on: the read below may take longer than the lock lasts.
    final timeout =
        request.route?.timeoutDuration ??
        container.tryMake<HttpKernel>()?.defaultTimeout ??
        Duration.zero;
    final longest = timeout > lockFor * 30 ? timeout : lockFor * 30;
    Timer extend({bool atOnce = false}) =>
        _keepAlive(lock, held, longest, atOnce: atOnce, (why) {
          if (running) {
            logger?.warning(
              'Idempotency: the lock of a running request expired$why; a '
              'repeat of it can run beside it.',
            );
          }
        });
    var heartbeat = extend();
    Future<void> giveBack() async {
      heartbeat.cancel();
      try {
        await lock.release();
      } on Object {
        // It expires after [lockFor].
      }
    }

    try {
      // The holder before this one may have finished since the first look. A
      // read in a transaction may not see that; an insert does. It is taken
      // out again at once: a server of 1.31 would read it as a record. Not
      // written as one that has ended instead: MySQL lets each prune wait
      // for such a row until this transaction is over.
      final free =
          within &&
          await reach(() async {
            final free = await cache.add(record, _ended, ttl: ttl);
            if (free) {
              await cache.forget(record);
            }
            return free;
          });
      final (:stored, :damage, :empty) = free
          ? (stored: null, damage: null, empty: true)
          : await look(lock: within);
      if (stored != null && !isForOthers(stored)) {
        return await _replay(request, stored, fingerprint);
      }
      if (within && !free && empty) {
        // There is a record, and this transaction cannot see it (PostgreSQL
        // at REPEATABLE READ). The next one does.
        throw refusal();
      }
      if (damage != null) {
        // A file that was cut off may not tell when it ends. `add` goes by
        // its age then, and takes the place of one older than [ttl].
        if (!await reach(() => cache.add(record, _ended, ttl: ttl))) {
          // Another request may have run since the look.
          if ((await look()).stored case final known?) {
            return await _replay(request, known, fingerprint);
          }
          logger?.error(
            'Idempotency: what was kept of a finished ${request.method} '
            '${request.route?.path ?? request.path} cannot be read ($damage). '
            'A repeat gets a 409 and does not run, until the entry ends. To '
            'let it run, once you know that the first one did nothing, forget '
            "'$record' in the cache store [${named.name}].",
          );
          throw const HttpException(
            409,
            'This Idempotency-Key was used before, and what was answered can '
            'no longer be read. Find out whether the request was carried out '
            'before you send it again with a new key.',
            headers: {replayedHeader: 'true'},
          );
        }
        // Not without the lock: another request may be running. [_ended]
        // stays in each case. A delete that comes late would take the answer
        // of the request that ran meanwhile.
        if (!await reach(lock.refresh)) {
          throw refusal();
        }
      }
      // After a slow read the lock may be gone all the same (the isolate
      // stood still, or the locks could not be reached). Nothing has run
      // yet, so refuse. Not a 409: whether another request holds the key
      // now is not known.
      if (held.elapsed >= _beat && !await reach(lock.refresh)) {
        logger?.warning(
          'Idempotency: the cache store was so slow that the lock of a '
          'request expired before it ran; it was refused.',
        );
        throw refusal();
      }
      running = true;
      // A transaction around the route may try it again: what the handler
      // of the try before did is undone.
      request.handlerBegan = false;
      request.attributes[runningAttribute] = true;
      Future<void> settle(Response response, [Object? error]) async {
        request.attributes.remove(runningAttribute);
        // Of the handler's own transaction: no refusal, whatever it is shown
        // as, also when the handler caught the error.
        final scope = Scope.current;
        final isUnknown =
            request.handlerBegan &&
            (DatabaseManager.isUnknownCommit(error ?? response.exception) ||
                (SavedApart.of(scope)?.isUnknown ?? false));
        if (!isUnknown && !_isFinal(request, response)) {
          return;
        }
        // From here a second run would be a second order: until the record
        // is written, the lock stays and only time ends it.
        // The same when the request was cancelled at its timeout meanwhile.
        final value = _encode(response, fingerprint);
        settled = true;
        Future<void> keep(String value) async {
          running = false;
          // How long it is tried is another matter ([_storeLater]): until then
          // the lock is extended, however long the handler took.
          held
            ..stop()
            ..reset();
          if (!heartbeat.isActive) {
            // It took longer than that. The lock may not have run out yet.
            heartbeat = extend(atOnce: true);
          }
          Future<void> write() =>
              _write(cache, record, value, replaces: isForOthers);
          if (await _store(write, longest, logger)) {
            await giveBack();
          } else {
            _storeLater(write, heartbeat, giveBack, longest, logger);
          }
        }

        // Once no transaction is left around it, whatever becomes of them:
        // one that rolls back would take the record with it.
        Future<void> keepUnknown({required bool isUndone}) =>
            DatabaseManager.afterOutcome(
              committed: () {
                if (isUndone) {
                  request.attributes[_undoneAttribute] = own;
                } else {
                  // The order may be there: not for this request either.
                  request.attributes.remove(_undoneAttribute);
                }
                return keep(_unknown(fingerprint));
              },
              rolledBack: () => keepUnknown(isUndone: isUndone),
            );

        await CancellationToken.uncancellable(
          () => DatabaseManager.afterOutcome(
            committed: () => keep(value),
            // The order is gone with the transaction, so a repeat must run;
            // unless it may be there, or something of it is on another
            // connection.
            rolledBack: () => isUnknown || DatabaseManager.isRollbackUnknown
                ? keepUnknown(isUndone: false)
                : SavedApart.of(scope)?.outlastsRollback ?? false
                ? keepUnknown(isUndone: true)
                : giveBack(),
          ),
        );
      }

      final Response response;
      try {
        response = await next(request);
      } on Object catch (error) {
        // The exception handler failed itself (a reporter that writes to the
        // database that went away), or does not render (`rethrowAttribute`).
        await settle(
          Response.json(const {
            'message': 'Server Error',
          }, status: error is HttpException ? error.status : 500),
          error,
        );
        rethrow;
      }
      await settle(response);
      return response;
    } finally {
      if (!settled) {
        await giveBack();
      }
    }
  }

  /// The key of [request], `null` without one.
  String? _keyOf(Request request) {
    final values = request.headers.all(header);
    if (values.isEmpty) {
      if (required) {
        throw const BadRequestHttpException('The $header header is required.');
      }
      return null;
    }
    final match = values.length == 1 ? _form.firstMatch(values.single) : null;
    if (match == null) {
      throw const BadRequestHttpException(
        'The $header header must be one key of 1 to 255 visible ASCII '
        'characters.',
      );
    }
    return match[1] ?? match[2];
  }

  /// What the record and the lock are kept under: the route, the host (it may
  /// be the tenant, and users of two tenants can share an id), the method,
  /// what [tellApart] was given and [scope], who asks and the key. The cache
  /// store adds the prefix of the application.
  Future<String> _identify(
    Request request,
    String key,
    Container container,
  ) async {
    final route = request.route;
    final scoped = await scope?.call(request);
    final who = await _who(request, container.tryMake<AuthManager>());
    // Last: [scope] and the guard that finds the user may call [tellApart].
    final apart =
        request.attributes[_apartAttribute] as Map<String, String>? ?? const {};
    return _hash(
      utf8.encode(
        jsonEncode([
          route?.path ?? request.path,
          request.host.toLowerCase(),
          request.method,
          [
            for (final name in apart.keys.toList()..sort()) [name, apart[name]],
          ],
          scoped,
          ...who,
          key,
        ]),
      ),
    );
  }

  /// The user, with the guard that knows it and its class (a teacher and a
  /// student can share an id, and both be rows of one class), or for a guest
  /// the client's address, as the `throttle` middleware counts.
  static Future<List<String>> _who(Request request, AuthManager? auth) async {
    final Guard<Authenticatable>? guard;
    try {
      guard = auth?.guard();
    } on StateError {
      return ['guest', request.ip]; // No guard is registered.
    }
    final user = await guard?.user();
    return user == null
        ? ['guest', request.ip]
        : [
            'user',
            guard!.name,
            '${user.runtimeType}',
            '${user.authIdentifier}',
          ];
  }

  /// A hash of the path, the query and the body. A multipart body is
  /// hashed by its fields and files: its boundary differs in each attempt
  /// of most clients. What [compareBody] was given goes before both. A body
  /// that a middleware streamed away is not in it: see [_unread].
  static Future<String> _fingerprint(Request request) async {
    final type = request.headers.contentType;
    final opened = request.attributes[_bodyAttribute];
    final Object body;
    final unread = opened == null && request.bodyStreamedAway;
    if (unread) {
      body = '';
    } else if (opened != null) {
      body = {
        'opened': await _parts(opened),
        // The handler has them, whether [compareBody] was given them or not;
        // not those of a body that a middleware streamed away.
        if (!request.bodyStreamedAway)
          'files': await _parts(await request.uploadedFiles()),
      };
    } else if (multipartBoundary(type) != null) {
      body = await _parts(await request.body()) ?? '';
    } else {
      body = _hash(await request.bytes());
    }
    final hash = _hash(
      utf8.encode(
        jsonEncode([
          request.path,
          request.uri.query,
          type?.split(';').first.trim().toLowerCase(),
          body,
        ]),
      ),
    );
    return unread ? '$_unread$hash' : hash;
  }

  static Future<Object?> _parts(Object? value) async => switch (value) {
    Map<Object?, Object?>() => [
      for (final MapEntry(:key, value: item) in value.entries)
        ['$key', await _parts(item)],
    ],
    List<Object?>() => {
      'list': [for (final item in value) await _parts(item)],
    },
    UploadedFile() => {
      'file': value.clientName,
      'type': value.clientMimeType,
      'hash': '${await sha256.bind(value.openRead()).first}',
    },
    _ => value,
  };

  static String _hash(List<int> bytes) => '${sha256.convert(bytes)}';

  /// How often a held lock is extended: three times per [lockFor].
  Duration get _beat => lockFor ~/ 3;

  /// Extends [lock] at each [_beat] until it is cancelled, or [held] is at
  /// [longest]: a handler that never ends must not keep its key for ever. An
  /// error is tried again at the next one; a lock that is gone (the isolate
  /// stood still for longer than [lockFor]) cannot be taken back, and
  /// [onLost] is told why. A no that comes after the next beat has asked is
  /// none yet: the store may have taken so long that it could not say yes any
  /// more, and that beat is told. Two of them are one, unless a beat after the
  /// first was told yes. Not cancelled with the request: its handler runs on.
  /// [atOnce]: the first time now, and not after a [_beat].
  Timer _keepAlive(
    Lock lock,
    Stopwatch held,
    Duration longest,
    void Function(String why) onLost, {
    bool atOnce = false,
  }) {
    // The last beats that were told so.
    var yes = -1;
    var no = -1;
    Future<void> extend(Timer timer) async {
      final beat = timer.tick;
      if (held.elapsed >= longest) {
        timer.cancel();
        onLost(
          ', since it has run for longer than '
          '${longest.inSeconds} s',
        );
        return;
      }
      try {
        // The transaction the lock was taken in may be over by now.
        final extended = await DatabaseManager.outsideEndedTransactions.run(
          () => CancellationToken.uncancellable(lock.refresh),
        );
        if (extended) {
          yes = math.max(yes, beat);
        } else if (beat < timer.tick && math.min(beat, no) <= yes) {
          no = math.max(no, beat);
        } else if (timer.isActive) {
          timer.cancel();
          onLost('');
        }
      } on Object {
        // The next beat.
      }
    }

    final timer = LockExtensions.periodic(_beat, extend);
    if (atOnce) {
      unawaited(extend(timer));
    }
    return timer;
  }

  /// Whether [response] ends the matter. A refusal (4xx, also one rendered
  /// as something else: the redirect of a validation error) does not:
  /// nothing was done, and a corrected request must be able to succeed.
  /// Neither does a failure before the handler. One after it began does,
  /// whatever it is rendered as: a handler that committed an order and then
  /// lost the cache must not run again.
  static bool _isFinal(Request request, Response response) {
    if (response.webSocket != null ||
        response.status >= 400 && response.status < 500) {
      return false;
    }
    return switch (response.exception) {
      HttpException(:final status) when status < 500 && response.status < 400 =>
        false,
      null when response.status < 400 => true,
      _ => request.handlerBegan,
    };
  }

  /// Writes the record, unless a request that ran after this one lost its
  /// lock was first. [_ended] is no record, nor is an entry that has ended
  /// since `add` found it. No store writes only where it holds what was read,
  /// so a record that comes between the last look and `put` is replaced.
  ///
  /// Fails after [lockFor]: a store that hangs says nothing, and the write
  /// has to be tried again. A database stops the statement then, and no
  /// other step follows, so that a try given up replaces nothing later.
  Future<void> _write(
    CacheRepository cache,
    String record,
    String value, {
    required bool Function(Map<String, Object?> stored) replaces,
  }) async {
    final limit = CancellationToken()
      ..expireIn(lockFor, 'the answer was not stored in time');
    final overdue = Completer<void>();
    final timer = LockExtensions.periodic(lockFor, (timer) {
      timer.cancel();
      limit.cancel('the answer was not stored in time');
      overdue.completeError(
        TimeoutException('The cache store did not answer', lockFor),
      );
    });
    Future<void> write() async {
      for (var isAgain = false; ; isAgain = true) {
        if (await cache.add(record, value, ttl: ttl)) {
          return;
        }
        limit.throwIfCancelled();
        final Object? there;
        try {
          there = await cache.getIntact(record);
        } on DamagedCacheEntryException {
          return; // Of a run too.
        }
        limit.throwIfCancelled();
        if (there == null && !isAgain) {
          // It has ended since. Not `put` yet: a request that ran meanwhile
          // may have written its own record by now, which stays.
          continue;
        }
        final stored = _decode(there);
        if (there == null ||
            there == _ended ||
            stored != null && replaces(stored)) {
          await cache.put(record, value, ttl: ttl);
        }
        return;
      }
    }

    try {
      await Future.any([limit.run(write), overdue.future]);
    } finally {
      timer.cancel();
    }
  }

  /// Calls [write]. Whether it is written; three tries, since the handler
  /// is done and nothing else keeps it from running again.
  Future<bool> _store(
    Future<void> Function() write,
    Duration longest,
    Logger? logger,
  ) async {
    for (final wait in const [200, 1000, null]) {
      try {
        await write();
        return true;
      } on Object catch (error, stackTrace) {
        if (wait == null) {
          logger?.error(
            'Idempotency: the answer of a finished request could not be '
            'stored yet. It is tried again for ${longest.inSeconds} s; a '
            'repeat is refused meanwhile.',
            error: error,
            stackTrace: stackTrace,
          );
          break;
        }
        await Future<void>.delayed(Duration(milliseconds: wait));
      }
    }
    return false;
  }

  /// Goes on where [_store] gave up, once a second for [longest], while
  /// [heartbeat] extends the lock, and then calls [giveBack]. An outage longer than [lockFor] ends the
  /// lock, so the record must be there soon after the store is.
  void _storeLater(
    Future<void> Function() write,
    Timer heartbeat,
    Future<void> Function() giveBack,
    Duration longest,
    Logger? logger,
  ) {
    final since = Stopwatch()..start();
    var busy = false;
    LockExtensions.periodic(const Duration(seconds: 1), (timer) async {
      if (busy) {
        return;
      }
      busy = true;
      try {
        await CancellationToken.uncancellable(write);
      } on Object catch (error, stackTrace) {
        busy = false;
        if (since.elapsed >= longest) {
          timer.cancel();
          heartbeat.cancel();
          logger?.error(
            'Idempotency: the answer of a finished request could not be '
            'stored for ${longest.inSeconds} s; a repeat of it runs again.',
            error: error,
            stackTrace: stackTrace,
          );
        }
        return;
      }
      timer.cancel();
      await giveBack();
    });
  }

  /// The record of [response] as one JSON string, which every store keeps
  /// alike. Without a body (`b`) when it is a stream or too large, and
  /// without the `Retry-After` of a failure: under this key coming back
  /// changes nothing.
  static String _encode(Response response, String fingerprint) {
    final headers = response.headers;
    final left = {
      ..._neverStored,
      if (response.status >= 500) 'retry-after',
      for (final value in headers.all('connection'))
        for (final name in value.split(',')) name.trim().toLowerCase(),
    };
    final bytes = switch (response.body) {
      EmptyBody() => const <int>[],
      BytesBody(:final bytes) => bytes,
      StreamBody() => null,
    };
    return jsonEncode({
      'f': fingerprint,
      's': response.status,
      if (bytes != null && bytes.length <= maxStoredBytes) ...{
        'h': {
          for (final name in headers.names)
            if (!left.contains(name)) name: headers.all(name),
        },
        'b': base64.encode(bytes),
      },
    });
  }

  /// The record of a request that may have been carried out or not (`u`).
  /// A server of an older version reads it as an answer that was not stored.
  static String _unknown(String fingerprint) =>
      jsonEncode({'f': fingerprint, 's': 500, 'u': true});

  /// The record that [value] is, null when it is none (any more).
  static Map<String, Object?>? _decode(Object? value) {
    try {
      return switch (value is String ? jsonDecode(value) : null) {
        final Map<String, Object?> record
            when record['f'] is String && record['s'] is int =>
          record,
        _ => null,
      };
    } on FormatException {
      return null; // Not logged: it quotes the answer.
    }
  }

  /// The answer of [stored], for a [request] that is the same and is still
  /// allowed. The middleware of the route have asked already, its form
  /// request has not: it runs with the validation, after this.
  static Future<Response> _replay(
    Request request,
    Map<String, Object?> stored,
    String fingerprint,
  ) async {
    if (stored['f'] != fingerprint) {
      throw const HttpException(
        422,
        'This Idempotency-Key was used for another request.',
      );
    }
    final form = request.route?.formRequest;
    if (form != null && !await form.authorize(request)) {
      throw ForbiddenHttpException(form.forbiddenMessage);
    }
    if (fingerprint.startsWith(_unread)) {
      Container.current.tryMake<Logger>()?.warning(
        'Idempotency: a repeat of ${request.method} ${request.path} was '
        'refused, since a middleware read its body with request.bodyStream() '
        'and it cannot be compared. Give what was read to '
        'IdempotentMiddleware.compareBody in that middleware.',
      );
      throw const HttpException(
        409,
        'This Idempotency-Key was used before, and the body of this request '
        'cannot be compared.',
        headers: {replayedHeader: 'true'},
      );
    }
    final body = stored['b'] as String?;
    if (body == null) {
      // Without Retry-After: coming back later changes nothing.
      throw HttpException(
        409,
        stored['u'] == true
            ? 'This Idempotency-Key was used before, and it is not known '
                  'whether the request was carried out. Find out before you '
                  'send it again with a new key.'
            : 'This request was completed before; its answer was not stored.',
        headers: const {replayedHeader: 'true'},
      );
    }
    final headers = Headers({
      for (final MapEntry(:key, :value)
          in (stored['h']! as Map<String, Object?>).entries)
        key: (value! as List<Object?>).cast<String>().toList(),
    })..set(replayedHeader, 'true');
    return Response(
      status: stored['s']! as int,
      headers: headers,
      body: body.isEmpty ? const EmptyBody() : BytesBody(base64.decode(body)),
    );
  }
}
