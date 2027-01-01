import 'dart:async';
import 'dart:math';

import 'package:meta/meta.dart';
import 'package:daravel/daravel.dart';

import 'config.dart';
import 'model_ids.dart';
import 'morph_types.dart';
import 'wildcard.dart';

/// A model's roles and permissions of one guard.
typedef Access = ({Set<String> roles, Set<String> permissions});

/// A role a model holds: its id and its name ([PermissionRegistrar.heldRoles]).
typedef HeldRole = ({int id, String name});

/// What the cache keeps of a model: its [Access], and the roles behind its
/// names, by id.
typedef _Held = ({Access access, List<HeldRole> roles});

/// A model's entry in the cache: its type, its key, the guard, and the team
/// (null with teams off, or none set). A record, so that no value of one
/// part can pass for another: the team id `'null'` (text, which SQLite
/// keeps in an integer column) is not the absence of a team.
typedef _CacheKey = (String type, Object id, String guard, Object? team);

/// [PermissionRegistrar.currentTeam]: no team given.
final class _CurrentTeam {
  const _CurrentTeam();
}

/// The team set in a request's or a job's scope ([Scope]), null included.
final class _ScopedTeam {
  const _ScopedTeam(this.id);
  final Object? id;
}

/// Keeps every model's roles and permissions in this isolate's memory, so a
/// check is a set lookup instead of a join per request.
///
/// A version in a shared cache store invalidates them: the default store
/// when it spans servers (`database`, `redis`), else the `file` store,
/// which every process of the machine reads (a `dartisan permission:*`
/// command included). Any change made through Daravel gives it a value it
/// never had: this isolate reloads at once, the others within
/// [versionCheck]. A version that is missing (`cache:clear`, an eviction, a
/// restart of the store) gets a new value too. Entries also
/// expire after [PermissionConfig.cacheTtl], which bounds how long a change
/// made by a Laravel application sharing the tables takes to show.
final class PermissionRegistrar {
  /// Loads and caches the roles and permissions.
  ///
  /// [wallClock] is what [versionCheck] and the retry of a failed
  /// [checkGuard] measure time with, `DateTime.now` unless a test passes its
  /// own: the wall clock, so a frozen `Clock` does not stop them.
  PermissionRegistrar(
    this.config,
    this._shared, {
    this.versionCheck = const Duration(seconds: 1),
    DateTime Function()? wallClock,
  }) : _wallClock = wallClock ?? DateTime.now;

  final DateTime Function() _wallClock;

  /// How often this isolate reads the shared version: a check stays a
  /// memory lookup.
  final Duration versionCheck;
  int? _knownVersion;
  DateTime _checkedAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// The permission settings.
  final PermissionConfig config;
  final CacheRepository Function() _shared;

  /// Whether roles and their assignments belong to teams
  /// ([PermissionConfig.teams]).
  bool get teams => config.teams;

  /// The team column ([PermissionConfig.teamForeignKey]).
  String get teamsKey => config.teamForeignKey;

  /// The team of this isolate, set outside any request or job (a command).
  Object? _isolateTeam;

  /// Sets the current team (Spatie's `setPermissionsTeamId`): a team's key,
  /// or the team [Model] itself, whose key is taken; null for none. Checks
  /// and assignments then see the roles given in that team, and the global
  /// roles (a null team) given in it.
  ///
  /// It belongs to the current request, job or command scope
  /// ([Container.runScoped]), so concurrent requests and jobs never see
  /// each other's (a queued job sets its own); outside any scope, to this
  /// isolate, which no scope sees. Set it in a middleware once the tenant is known, before the
  /// `role:` and `permission:` middleware. Without
  /// [PermissionConfig.teams] it changes nothing.
  ///
  /// A key is a whole number of 0 or more, as the team columns hold
  /// (unsigned big integers, as Spatie's): a text of decimal digits is read
  /// as one, and any other value throws [ArgumentError] rather than reach
  /// the database, which may cut `7-west` to `7`, or write -1 as 0.
  void setPermissionsTeamId(Object? id) {
    final team = teamKey(id);
    final scope = Container.currentOrNull?.currentScope;
    if (scope != null) {
      scope.put<_ScopedTeam>(_ScopedTeam(team));
      // An `.idempotent()` route must not show one team's answer to the
      // same user in another.
      if (teams) {
        if (AuthScope.request() case final request?) {
          IdempotentMiddleware.tellApart(request, 'permission.team', team);
        }
      }
    } else {
      // ignore: invalid_use_of_internal_member (as the framework's own setters)
      Scope.ensureNotLeftBySingleton('setPermissionsTeamId');
      _isolateTeam = team;
    }
  }

  /// The current team ([setPermissionsTeamId]); null when none is set.
  ///
  /// Inside a request, job or command scope, only the scope's own: a scope
  /// that set none has none, and never sees the isolate's, so no team
  /// leaks into it. The isolate's only outside any scope.
  Object? getPermissionsTeamId() {
    final scope = Container.currentOrNull?.currentScope;
    return scope == null ? _isolateTeam : scope.get<_ScopedTeam>()?.id;
  }

  /// [key] as a team key: null, a whole number of 0 or more, or a text of
  /// decimal digits read as one, or a team [Model], whose key is taken;
  /// anything else throws [ArgumentError], as does a model without a key (it
  /// was not saved): read as null it would mean no team, so a role made for
  /// it would be global. Every team a check, lookup or
  /// new role is given goes through it, as [setPermissionsTeamId]'s does.
  /// A negative key is refused: the team columns are unsigned, and MySQL's
  /// `INSERT IGNORE` writes -1 as 0, strict mode or not.
  static int? teamKey(Object? key) => switch (key) {
    null => null,
    final int id when id >= 0 => id,
    final Model team when team.key == null => throw ArgumentError.value(
      team.runtimeType,
      'team',
      'Save the ${team.runtimeType} before giving it as a team: it has no key',
    ),
    final Model team => teamKey(team.key),
    final String text when RegExp(r'^[0-9]{1,18}$').hasMatch(text) => int.parse(
      text,
    ),
    _ => throw ArgumentError.value(
      key,
      'team',
      'A team key is a non-negative integer, as the team columns hold',
    ),
  };

  /// The current team for a change of the pivots, which hold a team on
  /// every row: a [StateError] when none is set.
  Object assignmentTeam() =>
      getPermissionsTeamId() ??
      (throw StateError(
        'PERMISSION_TEAMS is on: call setPermissionsTeamId with the team '
        'before giving or taking roles and permissions.',
      ));

  /// The registrar of the current application.
  static PermissionRegistrar get current =>
      Container.current.make<PermissionRegistrar>();

  static const String _versionKey = 'daravel_permission:version';

  /// The most models whose roles and permissions this isolate caches
  /// before stale entries are swept.
  static const int maxCachedModels = 10000;

  /// Models cached on this isolate.
  int get cachedModels => _local.length;

  final Map<_CacheKey, ({int version, DateTime expires, _Held held})> _local =
      {};
  final Map<String, ({int version, DateTime expires, Set<String> names})>
  _allPermissions = {};

  /// The smallest version. A version is random, as a count starts over when
  /// the store is cleared. It is a number, as a server of an earlier
  /// release, which adds one for each change, goes on with it during a
  /// rolling deploy; its sum is a new value as well. Anything smaller is a
  /// count such a server started from nothing.
  static const int _firstVersion = 1 << 52;

  static final Random _random = Random.secure();

  /// A version no server had before.
  static int _newVersion() =>
      _firstVersion +
      (_random.nextInt(1 << 26) << 26) +
      _random.nextInt(1 << 26);

  /// The versions this isolate saw replaced, oldest first, at most
  /// [_maxReplaced]. One that is read again comes from a store that lost its
  /// last writes (Redis restarted from a snapshot), and is replaced too.
  final Set<int> _replaced = {};
  static const int _maxReplaced = 1000;

  /// Counts the changes this isolate made or was told of.
  int _changes = 0;

  /// The last of them that the shared store was not told of, as it could
  /// not be reached; 0 for none. Until it is, [_version] writes a new
  /// version instead of reading the one there.
  int _unannounced = 0;

  /// The last change that Laravel's list ([_laravelKey]) may be from before;
  /// 0 when it was dropped since.
  int _listed = 0;

  /// Takes [version] for the current one, and drops what is cached under
  /// another.
  void _know(int version) {
    final known = _knownVersion;
    if (known == version) {
      return;
    }
    _local.clear();
    _allPermissions.clear();
    if (known != null) {
      _replaced.add(known);
      if (_replaced.length > _maxReplaced) {
        _replaced.remove(_replaced.first);
      }
    }
    _knownVersion = version;
  }

  /// Whether less than [bound] has passed since [then], by the wall clock: a
  /// polling interval, not domain time. Not when [then] is still to come: the
  /// clock was set back, and would hold up the next poll by as much.
  bool _isWithin(Duration bound, DateTime then) {
    final passed = _wallClock().difference(then);
    return !passed.isNegative && passed < bound;
  }

  /// Whether what expires at [expires] can be used [now]. It was kept for
  /// [PermissionConfig.cacheTtl], so one that expires later than that from
  /// now is from before the clock was set back.
  bool _isFresh(DateTime expires, DateTime now) =>
      expires.isAfter(now) && !expires.isAfter(now.add(config.cacheTtl));

  /// Where spatie/laravel-permission keeps its roles and permissions, for a
  /// day (`permission.cache.key`). A Laravel application on the same store and
  /// prefix reads them again after a change made here.
  static const String _laravelKey = 'spatie.permission.cache';

  Future<int> _version() async {
    final known = _knownVersion;
    if (known != null && _isWithin(versionCheck, _checkedAt)) {
      return known;
    }
    _checkedAt = _wallClock();
    final change = _changes;
    final version = await _sharedVersion();
    // A change made meanwhile has set a later one.
    if (change == _changes) {
      _know(version);
    }
    return _knownVersion!;
  }

  /// The version in the shared store, or a new one, written there, when it
  /// has none (the first of several servers to add one sets it for all),
  /// when what it has may have been used before, and when it was not told of
  /// a change yet.
  ///
  /// When the store does not answer, a new one as well: what is cached
  /// cannot be told from what another server has changed meanwhile, so it is
  /// read again. The next read of the version tries the store again.
  Future<int> _sharedVersion() async {
    final store = _shared();
    final change = _changes;
    final fresh = _newVersion();
    try {
      if (_unannounced == 0) {
        var found = await store.get<int>(_versionKey);
        if (found == null) {
          if (await store.add(_versionKey, fresh)) {
            return fresh;
          }
          found = await store.get<int>(_versionKey);
        }
        if (found != null && _usable(found)) {
          return found;
        }
      }
      await _write(store, fresh, change);
    } on Object {
      // Down. The Redis store reads as one without the key then, and fails
      // the write. That write may still arrive, after one of another server
      // that it then replaces, so its version is not the one to know.
      return _newVersion();
    }
    return fresh;
  }

  bool _usable(int version) =>
      version >= _firstVersion && !_replaced.contains(version);

  /// Writes [version], which tells the other servers of every change up to
  /// [change].
  Future<void> _write(CacheRepository store, int version, int change) async {
    await store.forever(_versionKey, version);
    if (_unannounced <= change) {
      _unannounced = 0;
    }
  }

  Detached<Timer>? _listAgain;

  /// The change that [_listAgain] is for.
  int _listAgainFor = 0;
  bool _closed = false;

  /// Drops the list that a Laravel application keeps, unless that is done.
  /// Apart from [_write], so that neither holds up the other. When it fails,
  /// it is tried again after [wait], then after twice as long, up to a minute,
  /// until the list is gone, this registrar is closed, or an hour has passed
  /// since it failed first ([since], with the change it failed for): a program
  /// that does not close it ends then too. A newer change that fails has its
  /// own hour, which a try for an older one does not take away.
  Future<void> _forgetList([
    Duration wait = const Duration(seconds: 1),
    (int, DateTime)? since,
  ]) async {
    final change = _listed;
    if (change == 0) {
      return;
    }
    try {
      await _shared().forget(_laravelKey);
      if (_listed == change) {
        _listed = 0;
      }
    } on Object catch (error) {
      final (failed, first) = since ?? (change, _wallClock());
      if (_closed || failed < _listAgainFor) {
        rethrow;
      }
      if (_wallClock().difference(first) >= const Duration(hours: 1)) {
        Container.currentOrNull?.tryMake<Logger>()?.warning(
          'Permission: the list that Laravel keeps in the cache '
          '($_laravelKey) could not be dropped for an hour, and is not tried '
          'again: $error. Laravel goes by it until it expires, or until '
          '`php artisan permission:cache-reset`.',
        );
        rethrow;
      }
      final next = wait * 2;
      unawaited(_listAgain?.cancel());
      _listAgainFor = failed;
      _listAgain = runDetached(
        () => Timer(
          wait,
          () => _forgetList(
            next > const Duration(minutes: 1)
                ? const Duration(minutes: 1)
                : next,
            (failed, first),
          ).ignore(),
        ),
        name: "Laravel's list of permissions",
      );
      rethrow;
    }
  }

  /// Whether a transaction is open on the default connection: a change
  /// is not committed yet.
  static bool _inTransaction() {
    try {
      return DB.inTransaction;
    } on Object {
      return false;
    }
  }

  /// Forgets every cached role and permission, on every isolate: this one
  /// at once, the others as soon as the coordinator relays the
  /// invalidation ([listen]), and in any case within [versionCheck].
  ///
  /// When the shared store cannot be reached, its error is thrown: the other
  /// servers do not know of the change yet. This server's isolates do, and
  /// the first of them to check a role or permission once the store is back
  /// tells the others.
  ///
  /// Inside a transaction, this isolate's cache is dropped at once, and the
  /// others are told once it commits: told before, they would read what is
  /// committed then, without the change, and keep it. A rollback tells
  /// nobody. When nobody knows whether it committed
  /// ([UnknownCommitException]), they are told as after a commit, and again
  /// for some minutes, as the change may appear only then.
  Future<void> forgetCachedPermissions() async {
    if (Container.currentOrNull?.bound<DatabaseManager>() != true) {
      // A standalone registrar has no transaction to wait for.
      return _forget();
    }
    _local.clear();
    _allPermissions.clear();
    DB.manager.afterRollback(() async {
      // ignore: invalid_use_of_internal_member (asked for this)
      if (DatabaseManager.isRollbackUnknown) {
        _forgetAgain(const Duration(seconds: 1));
        await _forget();
      }
    });
    // The body may have ended while COMMIT is still pending.
    // ignore: invalid_use_of_internal_member (the rows are on this one)
    await DB.manager.afterCommitOn(null, _forget);
  }

  Detached<Timer>? _again;

  /// Forgets everything after [wait], and again after twice as long, for
  /// about four minutes: the server may still be at its COMMIT, and whoever
  /// checks a role before that is over keeps what was there before. So a
  /// change that takes a while to appear is not known for about as long
  /// again. After that [PermissionConfig.cacheTtl] ends what was kept.
  ///
  /// Not kept out of the cache for that long instead: every server would have
  /// to know of it, those of an earlier release too, and each check would be a
  /// query.
  void _forgetAgain(Duration wait) {
    unawaited(_again?.cancel());
    _again = wait > const Duration(minutes: 3)
        ? null
        : runDetached(
            () => Timer(wait, () {
              _forgetAgain(wait * 2);
              unawaited(_forget());
            }),
            name: 'permission cache after an unknown COMMIT',
          );
  }

  /// Also in cancelled work: the change is in the database already, and
  /// without a new version the other isolates would not hear of it.
  Future<void> _forget() => CancellationToken.uncancellable(() async {
    final change = _unannounced = _listed = ++_changes;
    final version = _newVersion();
    _know(version);
    _checkedAt = _wallClock();
    // Both at once: neither waits for an answer to the other.
    final list = _forgetList()..ignore();
    var written = false;
    try {
      await _write(_shared(), version, change);
      written = true;
    } finally {
      await _publish(written ? version : null);
      // Of two failures that of the version is told: every server goes by it.
      await (written ? list : list.catchError((Object _) {}));
    }
  });

  /// Tells the other isolates of this server of a change: its [version], or
  /// null when it is not in the shared store, which each of them then
  /// writes too.
  Future<void> _publish(int? version) async {
    try {
      await _broadcaster?.publish(invalidationChannel, '${version ?? ''}');
    } on Object {
      // The version in the shared store still reaches every isolate
      // within versionCheck.
    }
  }

  /// The coordinator channel a revocation is announced on, so the other
  /// worker isolates drop their caches at once instead of at their next
  /// read of the shared version.
  static const String invalidationChannel = 'daravel_permission:invalidate';

  Broadcaster? _broadcaster;
  BroadcastSubscription? _subscription;

  /// Announces this isolate's revocations on [broadcaster] and drops this
  /// isolate's caches when another announces one. Called at boot.
  Future<void> listen(Broadcaster broadcaster) async {
    _broadcaster = broadcaster;
    final subscription = await broadcaster.subscribe(invalidationChannel);
    if (!identical(_broadcaster, broadcaster)) {
      await subscription.cancel(); // closed meanwhile, or listens elsewhere
      return;
    }
    final replaced = _subscription;
    _subscription = subscription;
    subscription.messages.listen((message) {
      final version = int.tryParse(message);
      if (version != null &&
          (version == _knownVersion || _replaced.contains(version))) {
        return; // its own, or one this isolate has read already
      }
      _changes++;
      if (version == null) {
        _unannounced = _listed = _changes;
        _forgetList().ignore();
      }
      _know(version ?? _newVersion());
      _checkedAt = _wallClock();
    });
    await replaced?.cancel();
  }

  /// The check in flight, or done; null before it and after a failure.
  Future<void>? _guardCheck;

  /// When the last check failed (no tables yet, no database).
  DateTime? _guardCheckFailedAt;

  /// The most guards a [checkGuard] warning names.
  static const int maxGuardsNamed = 10;

  // How long after a failed check startGuardCheck waits to try again.
  static const Duration _guardCheckRetry = Duration(minutes: 1);

  /// Warns, once for this registrar (so once per isolate), when `roles` or
  /// `permissions` has rows and none of them is of the configured guard
  /// ([PermissionConfig.guard]): every check of that guard then fails, and
  /// nothing else says why. The usual cause is a Laravel application
  /// sharing the tables under another `guard_name` (`api`, `jwt`). The
  /// warning names the guards found (at most [maxGuardsNamed], quoted and
  /// cut to 64 characters), and when one of them is the auth default guard
  /// (`AUTH_GUARD`), the `PERMISSION_GUARD` to set.
  ///
  /// Checks and lookups of the configured guard start it in the background
  /// ([startGuardCheck]) and never wait for it. It runs detached
  /// ([runDetachedAsync]), so its queries never join the caller's
  /// transaction or request. Do not await it inside a transaction: on
  /// SQLite its queries wait for that transaction, so it stalls until the
  /// connection's busy timeout (5 seconds by default) and gives up with
  /// `SQLITE_BUSY`, logged at debug level, with no warning.
  /// Per table, one `exists` query on the configured guard and, when that
  /// finds none, one `GROUP BY guard_name` query of at most
  /// [maxGuardsNamed] + 1 rows. When the tables do not exist yet or the
  /// database cannot be reached, it logs at debug level, never throws, and
  /// runs again at the next call. With [PermissionConfig.guardCheck] off
  /// it does nothing. The returned future is the one check in flight, or
  /// the one that ran.
  Future<void> checkGuard() {
    if (!config.guardCheck) {
      return Future<void>.value();
    }
    final running = _guardCheck;
    if (running != null) {
      return running;
    }
    late final Future<void> check;
    void failed() {
      _guardCheckFailedAt = _wallClock();
      if (identical(_guardCheck, check)) {
        _guardCheck = null;
      }
    }

    // Detached: its transaction, its request scope and its query capture
    // stay the caller's; a stray error goes to the application's logger.
    check = runDetachedAsync(_checkGuard, name: 'permission guard check').value
        .then<void>(
          (passed) => passed ? null : failed(),
          onError: (Object _) => failed(),
        );
    return _guardCheck = check;
  }

  /// Starts [checkGuard] in the background when [guard] is the configured
  /// one, unless it ran or runs already, the current zone is inside a
  /// database transaction (a later call starts it), or it failed less than
  /// a minute ago. What the checks and lookups of [HasRoles],
  /// `Role` and `Permission` call; it never waits.
  void startGuardCheck(String guard) {
    if (!config.guardCheck || _guardCheck != null || guard != config.guard) {
      return;
    }
    final failedAt = _guardCheckFailedAt;
    if (failedAt != null && _isWithin(_guardCheckRetry, failedAt)) {
      return;
    }
    try {
      if (DB.inTransaction) {
        return;
      }
    } on Object {
      return;
    }
    unawaited(checkGuard());
  }

  /// Whether the check ran (whatever it found), not failed.
  Future<bool> _checkGuard() async {
    String? authGuard;
    try {
      authGuard = Container.current
          .make<ConfigRepository>()
          .section<AuthConfig>()
          .defaultGuard;
    } on Object {
      // No application around this registrar: the warning names no guard
      // to set.
    }
    try {
      for (final (table, noun) in const [
        ('roles', 'role'),
        ('permissions', 'permission'),
      ]) {
        if (await DB.table(table).where('guard_name', config.guard).exists()) {
          continue;
        }
        final rows = await DB
            .table(table)
            .select(['guard_name'])
            .selectRaw('count(*) as aggregate')
            .groupBy(['guard_name'])
            .orderBy('guard_name')
            .limit(maxGuardsNamed + 1)
            .get();
        if (rows.isEmpty) {
          continue;
        }
        final count = rows.fold<int>(
          0,
          // An int, or a string from a driver that reads a bigint so.
          (sum, row) => sum + (int.tryParse('${row['aggregate']}') ?? 0),
        );
        final more = rows.length > maxGuardsNamed;
        final named = [
          for (final row in rows.take(maxGuardsNamed)) row['guard_name'],
        ];
        final exist = count == 1
            ? '1 $noun exists'
            : '${more ? 'at least ' : ''}$count ${noun}s exist';
        final found = [
          for (final name in named) _quoteGuardName(name),
          if (more) 'and more',
        ].join(', ');
        final auth =
            authGuard != null &&
                RegExp(r'^[\w.:-]{1,64}$').hasMatch(authGuard) &&
                named.contains(authGuard)
            ? authGuard
            : null;
        final advice = auth == null
            ? '(found: $found). Set PERMISSION_GUARD to the guard_name your '
                  '${noun}s use'
            : '(found: $found, ${named.length == 1 ? 'which' : 'of which '
                            '${_quoteGuardName(auth)}'} is AUTH_GUARD). Set '
                  'PERMISSION_GUARD=$auth';
        Log.warning(
          'Permission: $exist, none for guard '
          '${_quoteGuardName(config.guard)} $advice, or every $noun check of '
          'this guard fails.',
        );
      }
      return true;
    } on Object catch (error) {
      // Before the migrations, or without a database: not this check's
      // to report.
      try {
        Log.debug('Permission: the guard check was skipped: $error');
      } on Object {
        // No logger in this container.
      }
      return false;
    }
  }

  /// [name], a `guard_name` read from the database, for a log line: quoted,
  /// with quotes, backslashes, control characters, line separators and
  /// bidirectional controls escaped, cut to 64
  /// characters (`...` then marks the cut); `NULL` for a null.
  static String _quoteGuardName(Object? name) {
    if (name == null) {
      return 'NULL';
    }
    final runes = '$name'.runes.toList();
    final buffer = StringBuffer("'");
    for (final rune in runes.take(64)) {
      buffer.write(switch (rune) {
        0x5c => r'\\',
        0x27 => r"\'",
        0x0a => r'\n',
        0x0d => r'\r',
        0x09 => r'\t',
        < 0x20 ||
        0x7f ||
        (>= 0x80 && <= 0x9f) => '\\x${rune.toRadixString(16).padLeft(2, '0')}',
        0x2028 ||
        0x2029 ||
        (>= 0x202a && <= 0x202e) ||
        (>= 0x2066 && <= 0x2069) => '\\u{${rune.toRadixString(16)}}',
        _ => String.fromCharCode(rune),
      });
    }
    buffer.write(runes.length > 64 ? "...'" : "'");
    return buffer.toString();
  }

  /// Stops listening (at shutdown).
  Future<void> close() async {
    _closed = true;
    await _again?.cancel();
    _again = null;
    await _listAgain?.cancel();
    _listAgain = null;
    _broadcaster = null;
    final subscription = _subscription;
    _subscription = null;
    await subscription?.cancel();
  }

  /// The roles and permissions (direct and through roles) of the model
  /// [type] (its morph class or its alias) / [id] for [guard], in [team]
  /// (the current one unless given; null for none). Its sets cannot be
  /// changed: they are what the cache holds.
  Future<Access> accessOf(
    String type,
    Object id,
    String guard, {
    Object? team = currentTeam,
  }) async => (await _heldOf(type, id, guard, team)).access;

  /// The default team of a lookup ([accessOf], [heldRoles]): the current
  /// one, read when it is called.
  static const Object currentTeam = _CurrentTeam();

  /// The roles the model [type] / [id] holds for [guard], with their ids:
  /// with `PERMISSION_TEAMS` on, those given in the current team, of that
  /// team or global. A [Role] given to a check is matched by its id among
  /// them, so that another team's role of the same name, or a global one
  /// that a team's role of its name shadows, is not taken for it.
  /// The list cannot be changed: it is what the cache holds.
  Future<List<HeldRole>> heldRoles(
    String type,
    Object id,
    String guard, {
    Object? team = currentTeam,
  }) async => (await _heldOf(type, id, guard, team)).roles;

  Future<_Held> _heldOf(
    String type,
    Object id,
    String guard,
    Object? given,
  ) async {
    startGuardCheck(guard);
    final team = !teams
        ? null
        : identical(given, currentTeam)
        ? getPermissionsTeamId()
        : teamKey(given);
    if (_inTransaction()) {
      // What the transaction wrote, and may still roll back, is neither
      // cached nor read from the cache.
      return _load(type, id, guard, team);
    }
    final _CacheKey key = (type, id, guard, team);
    final version = await _version();
    final now = Clock.now();
    final cached = _local[key];
    if (cached != null &&
        cached.version == version &&
        _isFresh(cached.expires, now)) {
      // Most recently used last, so the sweep below drops cold entries.
      _local.remove(key);
      _local[key] = cached;
      return cached.held;
    }
    final held = await _load(type, id, guard, team);
    if (_local.length >= maxCachedModels) {
      // One entry per model ever checked on this isolate: bounded by
      // dropping what a newer version or the TTL has already retired, and
      // when that is not enough, the oldest half.
      _local.removeWhere(
        (_, entry) => entry.version != version || !_isFresh(entry.expires, now),
      );
      if (_local.length >= maxCachedModels) {
        for (final old in _local.keys.take(_local.length ~/ 2).toList()) {
          _local.remove(old);
        }
      }
    }
    _local.remove(key);
    _local[key] = (
      version: version,
      expires: now.add(config.cacheTtl),
      held: held,
    );
    return held;
  }

  /// Every permission name of [guard] (to tell an unknown permission from
  /// one the model lacks).
  Future<Set<String>> permissionNames(String guard) async {
    startGuardCheck(guard);
    Future<Set<String>> load() async => Set.unmodifiable({
      for (final row
          in await DB.table('permissions').where('guard_name', guard).select([
            'name',
          ]).get())
        '${row['name']}',
    });
    if (_inTransaction()) {
      return load();
    }
    final version = await _version();
    final now = Clock.now();
    final cached = _allPermissions[guard];
    if (cached != null &&
        cached.version == version &&
        _isFresh(cached.expires, now)) {
      return cached.names;
    }
    final names = await load();
    _allPermissions[guard] = (
      version: version,
      expires: now.add(config.cacheTtl),
      names: names,
    );
    return names;
  }

  /// Runs right before the statement that reads a model's roles and
  /// permissions, in tests: another transaction committed there is seen
  /// whole or not at all, as that statement reads everything at once.
  @visibleForTesting
  static Future<void> Function()? debugBetweenQueries;

  Future<_Held> _load(
    String type,
    Object id,
    String guard,
    Object? team,
  ) async {
    final types = morphTypesOf(type);
    final rolesHeld = await canHoldModelId('model_has_roles', id);
    final permissionsHeld = await canHoldModelId('model_has_permissions', id);
    // The rows of the model; none of a table that cannot hold its key.
    QueryBuilder ofModel(QueryBuilder query, String table) {
      query.whereIn('$table.model_type', types);
      final held = table == 'model_has_roles' ? rolesHeld : permissionsHeld;
      return held
          ? query.where('$table.model_id', id)
          : query.whereIn('$table.model_id', const <Object?>[]);
    }

    // The roles, the permissions given directly and those the roles give,
    // in one statement (UNION ALL), so that all three are read at one
    // moment. Role names and permission names are in columns of their own
    // (null in the other's rows): a Laravel application's tables may give
    // them different collations, which MySQL refuses to mix in one UNION
    // column (1271). separately, a transaction committed in between (a permission
    // taken from the model and another given to its role, a role taken
    // away and then given a permission) would combine permissions the
    // model never held together. A writer that bumps no cache version, as
    // Laravel's own does not, cannot be told from here.
    final roleQuery =
        ofModel(
          DB
              .table('model_has_roles')
              .join('roles', 'roles.id', '=', 'model_has_roles.role_id'),
          'model_has_roles',
        ).where('roles.guard_name', guard).select([
          DB.raw("'r' AS kind"),
          'roles.id',
          'roles.name as role_name',
          DB.raw('NULL AS permission_name'),
        ]);
    final directQuery =
        ofModel(
          DB
              .table('model_has_permissions')
              .join(
                'permissions',
                'permissions.id',
                '=',
                'model_has_permissions.permission_id',
              ),
          'model_has_permissions',
        ).where('permissions.guard_name', guard).select([
          DB.raw("'p' AS kind"),
          DB.raw('NULL AS id'),
          DB.raw('NULL AS role_name'),
          'permissions.name as permission_name',
        ]);
    final viaRolesQuery =
        ofModel(
              DB
                  .table('role_has_permissions')
                  .join(
                    'permissions',
                    'permissions.id',
                    '=',
                    'role_has_permissions.permission_id',
                  )
                  .join(
                    'roles',
                    'roles.id',
                    '=',
                    'role_has_permissions.role_id',
                  )
                  .join(
                    'model_has_roles',
                    'model_has_roles.role_id',
                    '=',
                    'role_has_permissions.role_id',
                  ),
              'model_has_roles',
            )
            .where('roles.guard_name', guard)
            .where('permissions.guard_name', guard)
            .select([
              DB.raw("'p' AS kind"),
              DB.raw('NULL AS id'),
              DB.raw('NULL AS role_name'),
              'permissions.name as permission_name',
            ]);
    if (teams) {
      // As Spatie's relations: given in this team, and a role of this team
      // or a global one. No team: none (every pivot row has one).
      for (final query in [roleQuery, viaRolesQuery]) {
        query
          ..where('model_has_roles.$teamsKey', team)
          ..whereNested(
            (q) =>
                q.whereNull('roles.$teamsKey').orWhere('roles.$teamsKey', team),
          );
      }
      directQuery.where('model_has_permissions.$teamsKey', team);
    }
    await debugBetweenQueries?.call();
    final rows = await roleQuery
        .unionAll(directQuery)
        .unionAll(viaRolesQuery)
        .get();
    final roles = [
      for (final row in rows)
        if (row['kind'] == 'r') row,
    ];
    return (
      access: (
        roles: Set.unmodifiable({
          for (final row in roles) '${row['role_name']}',
        }),
        permissions: Set.unmodifiable({
          for (final row in rows)
            if (row['kind'] != 'r') '${row['permission_name']}',
        }),
      ),
      // A set: a role can be held under the alias and under the class.
      roles: List<HeldRole>.unmodifiable({
        for (final row in roles)
          (id: int.parse('${row['id']}'), name: '${row['role_name']}'),
      }),
    );
  }

  /// Whether [granted] imply [permission] with wildcards ([wildcardImplies]).
  static bool implies(Iterable<String> granted, String permission) =>
      wildcardImplies(granted, permission);
}
