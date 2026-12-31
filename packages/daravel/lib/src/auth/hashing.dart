import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' as cg;
import 'package:cryptography/dart.dart' as cgd;
import 'package:meta/meta.dart';

import '../concurrency/compute_pool.dart';
import '../concurrency/concurrency.dart';
import '../foundation/config.dart';
import '../foundation/config_validator.dart';
import 'bcrypt.dart';
import '../foundation/env.dart';
import '../foundation/exceptions.dart';
import '../foundation/processors.dart';
import '../foundation/retry_after.dart';
import '../http/http_exceptions.dart';
import '../http/server_engine.dart';

/// Password hashing drivers (ADR-008). Every driver produces a self-describing
/// string so that [HashManager.check] can detect the driver from its prefix.
enum HashDriver {
  /// `$argon2id$v=19$m=65536,t=3,p=1$<salt>$<hash>` (PHC string format).
  argon2id,

  /// `$2y$12$...` — identical to PHP's `password_hash()`, so Laravel and
  /// Daravel can verify each other's hashes.
  bcrypt,

  /// `$pbkdf2-sha256$i=600000$<salt>$<hash>` (legacy / FIPS environments).
  pbkdf2,
}

/// Parsed metadata of a hash string.
final class HashInfo {
  /// A hash made with [driver] and [options].
  const HashInfo({required this.driver, required this.options});

  /// `null` when the string is not a recognised hash.
  final HashDriver? driver;

  /// Driver-specific cost parameters (`memory`, `time`, `threads`, `rounds`,
  /// `iterations`).
  final Map<String, int> options;

  @override
  String toString() => 'HashInfo($driver, $options)';
}

/// `HASH_DRIVER` / `BCRYPT_ROUNDS` / `ARGON_*` configuration
/// (`config/hashing.php` parity).
final class HashConfig implements ConfigSection {
  /// Hash settings; usually from `.env` (`HASH_DRIVER`, `BCRYPT_ROUNDS`...).
  const HashConfig({
    this.driver = .bcrypt,
    this.bcryptRounds = 12,
    this.argonMemory = 65536,
    this.argonTime = 3,
    this.argonThreads = 1,
    this.pbkdf2Iterations = 600000,
    this.verify = true,
    this.concurrency,
    this.maxQueue = defaultMaxQueue,
    this.queueTimeout = defaultQueueTimeout,
    this.serverIsolates = 1,
    this.embeddedIsolates = 0,
  });

  /// Hashes waiting for a busy hashing isolate before more are refused.
  static const int defaultMaxQueue = 1024;

  /// How long a hash waits for a hashing isolate before it is refused.
  static const Duration defaultQueueTimeout = Duration(seconds: 30);

  /// Reads the environment; `APP_ENV=testing` lowers every cost so test
  /// suites stay fast (Laravel does the same in `phpunit.xml`).
  factory HashConfig.fromEnv(Env env) {
    final testing = env.string('APP_ENV', 'production') == 'testing';
    // Laravel's default driver (ADR-024), so a shared users table works.
    final driverName = env.string('HASH_DRIVER', 'bcrypt');
    final driver = HashDriver.values.firstWhere(
      (d) => d.name == driverName,
      orElse: () => throw ConfigException(
        'HASH_DRIVER must be one of argon2id, bcrypt, pbkdf2; '
        'got [$driverName].',
      ),
    );
    return HashConfig(
      driver: driver,
      bcryptRounds: env.integer('BCRYPT_ROUNDS', testing ? 4 : 12),
      argonMemory: env.integer('ARGON_MEMORY', testing ? 1024 : 65536),
      argonTime: env.integer('ARGON_TIME', testing ? 1 : 3),
      argonThreads: env.integer('ARGON_THREADS', 1),
      pbkdf2Iterations: env.integer(
        'PBKDF2_ITERATIONS',
        testing ? 1000 : 600000,
      ),
      verify: env.boolean('HASH_VERIFY', true),
      concurrency: switch (env.integer('HASH_CONCURRENCY', 0)) {
        < 0 => throw const ConfigException(
          'HASH_CONCURRENCY must be a positive number of isolates, or 0 for '
          'the default (Deployment guide, "Concurrency").',
        ),
        0 => null,
        final int n => n,
      },
      maxQueue: switch (env.integer('HASH_QUEUE', defaultMaxQueue)) {
        < 0 => throw const ConfigException(
          'HASH_QUEUE must be a positive number of waiting hashes, or 0 for '
          'no limit.',
        ),
        0 => null,
        final int n => n,
      },
      queueTimeout: env.duration('HASH_QUEUE_TIMEOUT', defaultQueueTimeout),
      // Read as ServeOptions.fromEnv reads them, but a value it would refuse
      // counts as unset here: `serve` refuses it, and every other command
      // boots as it did before the default counted these isolates.
      serverIsolates: _lenient(() => env.integer('APP_ISOLATES', 1), 1),
      embeddedIsolates:
          (_lenient(() => env.boolean('SERVER_EMBED_QUEUE'), false)
              ? _embeddedQueueIsolates(env)
              : 0) +
          (_lenient(() => env.boolean('SERVER_EMBED_SCHEDULER'), false)
              ? 1
              : 0) +
          env.list('SERVER_EMBED_WORKERS', const <String>[]).length,
    );
  }

  // The isolates of the embedded queue worker: one per worker of
  // SERVER_EMBED_QUEUE_WORKERS, else 1; 1 too for a value `serve` refuses.
  static int _embeddedQueueIsolates(Env env) {
    try {
      final groups = EmbeddedQueueWorkers.parse(
        env.maybeString(EmbeddedQueueWorkers.variable) ?? '',
      );
      return groups.isEmpty
          ? 1
          : groups.fold(0, (sum, group) => sum + group.processes);
    } on ArgumentError {
      return 1;
    }
  }

  static T _lenient<T>(T Function() read, T fallback) {
    try {
      return read();
    } on EnvException {
      return fallback;
    }
  }

  /// The driver new hashes use (`bcrypt`).
  final HashDriver driver;

  /// The bcrypt cost (12).
  final int bcryptRounds;

  /// Argon2id memory in KiB.
  final int argonMemory;

  /// The argon2id iterations.
  final int argonTime;

  /// The argon2id parallelism.
  final int argonThreads;

  /// The PBKDF2 iterations.
  final int pbkdf2Iterations;

  /// When true, [HashManager.check] refuses hashes of a different driver
  /// unless they belong to the strong family ({bcrypt, argon2id}, ADR-024):
  /// legacy or weak formats (pbkdf2) cannot be injected as a downgrade, while
  /// a bcrypt ⇄ argon2id switch still verifies old hashes so
  /// `rehashPasswordIfRequired` can upgrade them at login.
  final bool verify;

  /// How many hashes run at once, each in its own warm isolate
  /// (`HASH_CONCURRENCY`); null (unset or `0`) means the default,
  /// [defaultConcurrency]. A login burst waits for these isolates instead
  /// of spawning one per attempt, which with argon2id (64 MiB each) could
  /// exhaust memory.
  final int? concurrency;

  /// The most hashes waiting for an isolate (`HASH_QUEUE`, 1024); null
  /// means no limit. Past it [HashManager.make] and [HashManager.check]
  /// throw [HashingSaturatedException] at once.
  final int? maxQueue;

  /// How long a hash waits for an isolate before [HashingSaturatedException]
  /// (`HASH_QUEUE_TIMEOUT`, 30 s).
  final Duration queueTimeout;

  /// The HTTP isolates the server runs (`APP_ISOLATES`, 1), for
  /// [defaultConcurrency]. `serve --isolates` sets `APP_ISOLATES` in the
  /// environment of the application of the main isolate and of every HTTP
  /// isolate.
  final int serverIsolates;

  /// The isolates the server runs beside the HTTP isolates
  /// (`SERVER_EMBED_QUEUE`, one for each worker of
  /// `SERVER_EMBED_QUEUE_WORKERS`, `SERVER_EMBED_SCHEDULER`, one for each
  /// of `SERVER_EMBED_WORKERS`), for [defaultConcurrency].
  final int embeddedIsolates;

  /// [concurrency], or [defaultConcurrency] for this process: its
  /// processors ([usableProcessors]), the number of isolates its VM runs at a time
  /// ([isolateRunBudget]), [serverIsolates], [embeddedIsolates] and
  /// `Concurrency.maxWorkers`.
  int get effectiveConcurrency => effectiveConcurrencyFor();

  /// [effectiveConcurrency] of a server whose VM is started with
  /// [vmArguments] (those of this process when null), as
  /// [isolateRunBudget] reads them: `dartisan doctor` passes the flags of
  /// `DART_VM_OPTIONS` in its environment.
  int effectiveConcurrencyFor([List<String>? vmArguments]) =>
      concurrency ??
      defaultConcurrency(
        processors: usableProcessors,
        budget: isolateRunBudget(vmArguments),
        isolates: serverIsolates,
        concurrency: Concurrency.maxWorkers,
        embedded: embeddedIsolates,
      );

  /// The hashing isolates of each HTTP isolate when `HASH_CONCURRENCY` is
  /// unset or `0`: what is left of the [budget] of isolates the VM runs at
  /// a time once the [isolates] that serve HTTP, the main isolate next to
  /// several of them, the [embedded] isolates and the [concurrency] workers
  /// of each HTTP isolate are counted, shared out between the HTTP
  /// isolates; at most each one's share of the [processors], but 2 for
  /// each of several HTTP isolates when the share is less (never more than
  /// the processors), and at least 1. The hashing isolates of one HTTP
  /// isolate do not take another's logins, and connections do not spread
  /// evenly between them, so with 1 each logins wait in one while
  /// another's hashing isolate is idle: measured on 2 processors, two HTTP
  /// isolates of 1 hashed 87% of what one HTTP isolate did, of 2 each 100%.
  ///
  /// With the default flags (a budget of 16) and four `Concurrency`
  /// workers (their default from four processors on), that is 11 for one
  /// HTTP isolate on eleven processors or more, 2 for each of two HTTP
  /// isolates on two or more, and 1 for each of three or more. Within it, the count of
  /// `isolateBudgetAdvice` stays within the budget, so the HTTP isolates
  /// and the main isolate keep running while every hashing isolate is
  /// busy. Only 1 for each of many HTTP isolates goes past it, and the
  /// advice says so.
  static int defaultConcurrency({
    required int processors,
    required int budget,
    required int isolates,
    required int concurrency,
    int embedded = 0,
  }) {
    final serving = isolates < 1 ? 1 : isolates;
    final others =
        (serving > 1 ? 1 : 0) + serving * (1 + concurrency) + embedded;
    final share = serving > 1
        ? min(processors, max(2, processors ~/ serving))
        : processors;
    return max(1, min(share, (budget - others) ~/ serving));
  }

  /// What keeps [driver] (the configured one when null) from hashing with
  /// these settings, naming the settings; null when it can. A driver runs
  /// with bcrypt rounds of 4 to 31, with an argon2id time and threads of 1
  /// or more and a memory of 8 times the threads or more, with 1 pbkdf2
  /// iteration or more.
  String? costProblem([HashDriver? driver]) => switch (driver ?? this.driver) {
    .bcrypt =>
      bcryptRounds < 4 || bcryptRounds > 31
          ? 'BCRYPT_ROUNDS must be between 4 and 31; got $bcryptRounds.'
          : null,
    .argon2id =>
      // `argonMemory >= 8 * argonThreads`, without a product that could
      // wrap.
      argonTime < 1 || argonThreads < 1 || argonThreads > argonMemory ~/ 8
          ? 'ARGON_TIME and ARGON_THREADS must be 1 or more, and '
                'ARGON_MEMORY 8 times ARGON_THREADS or more; got '
                'ARGON_MEMORY=$argonMemory, ARGON_TIME=$argonTime, '
                'ARGON_THREADS=$argonThreads.'
          : null,
    .pbkdf2 =>
      pbkdf2Iterations < 1
          ? 'PBKDF2_ITERATIONS must be 1 or more; got $pbkdf2Iterations.'
          : null,
  };

  /// Stops the boot when the configured driver cannot hash with its
  /// settings ([costProblem]). The settings of the other drivers are not
  /// looked at: an application on bcrypt boots whatever `ARGON_*` and
  /// `PBKDF2_ITERATIONS` hold, and [HashManager.make] refuses such a driver
  /// when it is asked for.
  static Iterable<ConfigIssue> check(Env env, ConfigRepository config) {
    final problem = config.section<HashConfig>().costProblem();
    return [if (problem != null) ConfigIssue(ConfigIssueLevel.error, problem)];
  }

  @override
  String get key => 'hashing';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'driver': driver.name,
    'bcrypt': {'rounds': bcryptRounds},
    'argon': {
      'memory': argonMemory,
      'time': argonTime,
      'threads': argonThreads,
    },
    'pbkdf2': {'iterations': pbkdf2Iterations},
    'verify': verify,
  };
}

/// What a password check runs with: the driver, parameters and salt of a
/// stored hash (bcrypt reads its own salt).
typedef _Stored = ({
  HashDriver driver,
  Map<String, int> options,
  Uint8List? salt,
});

/// Drivers whose hashes [HashManager.check] accepts across a driver switch
/// even with `verify` enabled (ADR-024).
const Set<HashDriver> strongDrivers = {HashDriver.bcrypt, HashDriver.argon2id};

/// Creates and verifies password hashes off the event loop.
///
/// Both [make] and [check] run in warm compute isolates, so a 100 ms
/// Argon2id derivation never stalls other requests on the HTTP isolate
/// (ADR-004/ADR-008). At most [HashConfig.concurrency] run at once; others
/// wait, up to [HashConfig.maxQueue] of them for [HashConfig.queueTimeout],
/// and past that fail with [HashingSaturatedException] (a `503`), so a
/// login burst queues instead of spawning an isolate per attempt.
final class HashManager {
  /// A manager hashing with [config].
  HashManager(this.config);

  /// The hash settings.
  final HashConfig config;

  late final ComputePool _pool = ComputePool(
    () => config.effectiveConcurrency,
    maxQueue: () => config.maxQueue,
  );

  /// Hashing isolates alive right now.
  int get isolates => _pool.size;

  /// Hashes waiting for an isolate right now.
  int get waiting => _pool.waiting;

  /// Hashes [plain] with the configured driver (or [driver]). A driver
  /// whose configured cost it does not run ([HashConfig.costProblem])
  /// throws [ConfigException], naming the setting: no hash is made that
  /// [check] would not read.
  Future<String> make(String plain, {HashDriver? driver}) async {
    final problem = config.costProblem(driver);
    if (problem != null) {
      throw ConfigException(problem);
    }
    final hashed = await _run(
      _makeTask(plain, driver ?? config.driver, config),
    );
    _makes++;
    return hashed;
  }

  /// The most memory, in KiB, a stored argon2id hash may name and still be
  /// checked: 256 MiB. See [check].
  static const int maxArgonMemory = 262144;

  int _checks = 0;
  int _makes = 0;
  ({HashDriver driver, Map<String, int> options, bool dummy, int plainLength})?
  _lastCheck;

  /// How many password checks this manager ran: a test counts the checks an
  /// operation costs.
  @visibleForTesting
  int get checks => _checks;

  /// How many hashes [make] made.
  @visibleForTesting
  int get makes => _makes;

  /// Whether [lastCheck] is kept. Off unless a test turns it on: a manager
  /// keeps nothing about the passwords it checks.
  @visibleForTesting
  bool get recordChecks => _recordChecks;

  @visibleForTesting
  set recordChecks(bool record) {
    _recordChecks = record;
    if (!record) {
      _lastCheck = null;
    }
  }

  bool _recordChecks = false;

  /// What the last password check ran with, while [recordChecks] is on:
  /// the driver and parameters of the hash it ran against, whether that
  /// was the dummy hash, and the length of the password it was given.
  /// Null while [recordChecks] is off, as it is unless a test turned it on.
  @visibleForTesting
  ({HashDriver driver, Map<String, int> options, bool dummy, int plainLength})?
  get lastCheck => _lastCheck;

  /// Told when [checkLogin] meets a stored hash that `HASH_VERIFY` refuses,
  /// with the driver of the stored hash and the configured one: the login
  /// is answered `false` like any failed one, so this is where an operator
  /// learns of it. The application logs a warning, at most one a minute;
  /// a manager made elsewhere has no listener until one is set. The
  /// listener runs in a zone of its own: what it throws, at once or later
  /// from a future it started, is dropped and does not reach the login.
  void Function(HashDriver stored, HashDriver configured)? onRefusedHash;

  /// Told when [checkLogin] meets a stored argon2id hash that is not read
  /// only because it names more memory than the bound given at [check],
  /// with the memory it names and the bound, both in KiB. As for
  /// [onRefusedHash]: the login is answered `false`, the application logs
  /// a warning, at most one a minute, and the listener runs in a zone of
  /// its own. A hash that is not read for another reason is not told, and
  /// [check] tells nothing.
  void Function(int storedMemory, int bound)? onHashAboveMemoryBound;

  /// Stops the hashing isolates (`Application.shutdown`); the next hash
  /// starts them again.
  Future<void> close() => _pool.shutdown();

  Future<T> _run<T>(FutureOr<T> Function() task) async {
    try {
      return await _pool.run(task, queueTimeout: config.queueTimeout);
    } on ComputePoolSaturatedError catch (error) {
      throw HashingSaturatedException(error.message);
    }
  }

  // Built in static functions, so a task captures its arguments alone.
  static FutureOr<String> Function() _makeTask(
    String plain,
    HashDriver driver,
    HashConfig cfg,
  ) =>
      () => _make(plain, driver, cfg);

  static FutureOr<bool> Function() _checkTask(
    String plain,
    String hashed,
    _Stored stored,
  ) =>
      () => _check(plain, hashed, stored);

  /// Verifies [plain] against [hashed]; the driver is detected from the
  /// hash prefix. Unknown or malformed hashes never match, and neither does
  /// a hash whose parameters are not run: a bcrypt cost outside 4 to 31;
  /// argon2id with `t` or `p` below 1, with `m` below 8 times `p`, or with
  /// `m` above [maxArgonMemory] KiB (above the configured `ARGON_MEMORY`,
  /// when that is more); pbkdf2 without an iteration. Such a hash is
  /// answered `false` before anything is derived. A driver `HASH_VERIFY`
  /// refuses throws [HashException].
  ///
  /// A check allocates the memory the stored hash names, up to that bound,
  /// and [HashConfig.concurrency] checks may run at once. A stored argon2id
  /// hash above the bound is not read: its account cannot log in until the
  /// hash is made again or `ARGON_MEMORY` is raised.
  Future<bool> check(String plain, String hashed) {
    final parsed = info(hashed);
    final detected = parsed.driver;
    if (detected == null) {
      return Future<bool>.value(false);
    }
    if (_refuses(detected)) {
      throw HashException(
        'This password does not use the ${config.driver.name} algorithm. '
        'Set HASH_VERIFY=false to accept ${detected.name} hashes.',
      );
    }
    final stored = _read(hashed, parsed);
    if (stored == null) {
      return Future<bool>.value(false);
    }
    return _verify(plain, hashed, stored, dummy: false);
  }

  /// Checks the password of a login: [check], where every answer costs one
  /// password check and none throws [HashException]. When [plain] is not a
  /// string, or [hashed] is not a hash [check] runs against (see there) or
  /// is one `HASH_VERIFY` refuses, the check runs against the dummy hash
  /// (see [checkAgainstDummy]) and the answer is `false`; a refused hash is
  /// also told to [onRefusedHash], and an argon2id hash that is not read
  /// only because of the memory it names to [onHashAboveMemoryBound].
  ///
  /// Limits: a check against [hashed] costs what the parameters stored in
  /// it cost. An account whose hash was made with another cost than the
  /// configured one is therefore answered in another time, until a
  /// successful login rehashes it (`rehashPasswordIfRequired`). The check
  /// allocates the memory the stored hash names, up to the bound given at
  /// [check], and [HashConfig.concurrency] checks may run at once. The
  /// stored time parameters are run as they are: bcrypt's cost, argon2id's
  /// `t` and pbkdf2's `i` have no upper bound here, and a check has no run
  /// timeout, so a stored hash with a very high cost holds one hashing
  /// isolate for as long as it takes.
  Future<bool> checkLogin(Object? plain, String? hashed) async {
    if (hashed != null) {
      final parsed = info(hashed);
      final detected = parsed.driver;
      if (detected != null && _refuses(detected)) {
        final listener = onRefusedHash;
        if (listener != null) {
          _tell(() => listener(detected, config.driver));
        }
      } else {
        final stored = _read(hashed, parsed);
        if (stored == null) {
          final memory = _memoryAboveBound(hashed, parsed);
          final listener = onHashAboveMemoryBound;
          if (memory != null && listener != null) {
            _tell(() => listener(memory, _memoryBound));
          }
        } else if (plain is String) {
          return _verify(plain, hashed, stored, dummy: false);
        }
      }
    }
    await checkAgainstDummy(plain is String ? plain : '');
    return false;
  }

  /// The most memory, in KiB, a stored argon2id hash may name and still be
  /// checked by this manager: [maxArgonMemory], or the configured
  /// `ARGON_MEMORY` when that is more.
  int get _memoryBound => max(maxArgonMemory, config.argonMemory);

  /// The memory [hashed] names when that alone keeps it from being read:
  /// an argon2id hash above [_memoryBound] that a higher bound would read.
  /// Null for every other hash.
  int? _memoryAboveBound(String hashed, HashInfo parsed) {
    final memory = parsed.options['memory'];
    return parsed.driver == HashDriver.argon2id &&
            memory != null &&
            memory > _memoryBound &&
            _read(hashed, parsed, memoryBound: memory) != null
        ? memory
        : null;
  }

  /// Whether [check] runs a derivation against [hashed]: the text of a
  /// known driver with parameters inside the range given at [check]. It
  /// says nothing of `HASH_VERIFY`, and derives nothing.
  bool isReadable(String hashed) => _read(hashed, info(hashed)) != null;

  /// Whether `HASH_VERIFY` keeps hashes of [detected] from being checked.
  bool _refuses(HashDriver detected) =>
      config.verify &&
      detected != config.driver &&
      !strongDrivers.contains(detected);

  /// Calls a listener of [checkLogin] in a zone of its own: whatever it
  /// throws, at once or from a future it started, ends there, and the
  /// login is answered like any failed one.
  void _tell(void Function() listener) {
    runZonedGuarded<void>(listener, (_, _) {});
  }

  /// What a check against [hashed] runs with, or null when none can run:
  /// decided here, from the text alone, so that the hashing isolate is
  /// handed nothing it could fail to read or to run. [memoryBound] stands
  /// in for [_memoryBound].
  _Stored? _read(String hashed, HashInfo parsed, {int? memoryBound}) {
    final options = parsed.options;
    switch (parsed.driver) {
      case null:
        return null;
      case .bcrypt:
        return Bcrypt.reads(hashed)
            ? (driver: HashDriver.bcrypt, options: options, salt: null)
            : null;
      case .argon2id:
        final memory = options['memory'];
        final time = options['time'];
        final threads = options['threads'];
        if (memory == null ||
            time == null ||
            threads == null ||
            time < 1 ||
            threads < 1 ||
            // `memory >= 8 * threads`, without a product that could wrap.
            threads > memory ~/ 8 ||
            memory > (memoryBound ?? _memoryBound)) {
          return null;
        }
        final salt = _salt(hashed.split(r'$')[4]);
        return salt == null
            ? null
            : (driver: HashDriver.argon2id, options: options, salt: salt);
      case .pbkdf2:
        final iterations = options['iterations'];
        if (iterations == null || iterations < 1) {
          return null;
        }
        final salt = _salt(hashed.split(r'$')[3]);
        return salt == null
            ? null
            : (driver: HashDriver.pbkdf2, options: options, salt: salt);
    }
  }

  static Uint8List? _salt(String text) {
    try {
      return _b64decodeNoPad(text);
    } on FormatException {
      return null;
    }
  }

  /// One password check in a hashing isolate.
  Future<bool> _verify(
    String plain,
    String hashed,
    _Stored stored, {
    required bool dummy,
  }) async {
    final matched = await _run(_checkTask(plain, hashed, stored));
    _checks++;
    if (_recordChecks) {
      _lastCheck = (
        driver: stored.driver,
        options: Map<String, int>.unmodifiable(stored.options),
        dummy: dummy,
        plainLength: plain.length,
      );
    }
    return matched;
  }

  // A well-formed hash of the configured driver and cost that matches no
  // password: random characters where the salt and the digest go, so making
  // it derives nothing and a check against it costs what a real one does.
  late final ({String hashed, _Stored stored}) _dummy = _makeDummy();

  ({String hashed, _Stored stored}) _makeDummy() {
    final hashed = _dummyHash(config);
    final stored = _read(hashed, info(hashed));
    if (stored == null) {
      // Its own driver does not run it. The application's boot refuses such
      // settings ([HashConfig.check]); this is for a manager made by hand.
      throw ConfigException(
        config.costProblem() ??
            'The configured ${config.driver.name} cost is not one the '
                'driver runs.',
      );
    }
    return (hashed: hashed, stored: stored);
  }

  /// Checks [plain] against a dummy hash of the configured driver and cost,
  /// for a login that has no stored hash to check: it then costs a password
  /// check, as a login with a hash of that driver and cost does
  /// (BLUEPRINT_V2 §9.2 item 9). Completes normally, whatever [plain] is,
  /// unless hashing itself fails ([HashingSaturatedException]) or the
  /// configured cost is one the driver does not run ([ConfigException],
  /// naming the setting).
  Future<void> checkAgainstDummy(String plain) async {
    final dummy = _dummy;
    await _verify(plain, dummy.hashed, dummy.stored, dummy: true);
  }

  /// Whether [hashed] was produced by a different driver or cost than the
  /// current configuration (call after a successful login to upgrade).
  bool needsRehash(String hashed) {
    final parsed = info(hashed);
    if (parsed.driver != config.driver) {
      return true;
    }
    final o = parsed.options;
    return switch (config.driver) {
      .bcrypt => o['rounds'] != config.bcryptRounds,
      .argon2id =>
        o['memory'] != config.argonMemory ||
            o['time'] != config.argonTime ||
            o['threads'] != config.argonThreads,
      .pbkdf2 => o['iterations'] != config.pbkdf2Iterations,
    };
  }

  /// Parses the driver and cost parameters out of [hashed]. It never
  /// throws: a parameter whose digits do not fit an integer is left out of
  /// [HashInfo.options].
  HashInfo info(String hashed) {
    if (RegExp(r'^\$2[aby]\$\d{2}\$.{53}$').hasMatch(hashed)) {
      return HashInfo(
        driver: .bcrypt,
        options: {'rounds': ?int.tryParse(hashed.substring(4, 6))},
      );
    }
    final argon = RegExp(
      r'^\$argon2id\$v=19\$m=(\d+),t=(\d+),p=(\d+)\$[A-Za-z0-9+/]+\$[A-Za-z0-9+/]+$',
    ).firstMatch(hashed);
    if (argon != null) {
      return HashInfo(
        driver: .argon2id,
        options: {
          'memory': ?int.tryParse(argon[1]!),
          'time': ?int.tryParse(argon[2]!),
          'threads': ?int.tryParse(argon[3]!),
        },
      );
    }
    final pbkdf2 = RegExp(
      r'^\$pbkdf2-sha256\$i=(\d+)\$[A-Za-z0-9+/]+\$[A-Za-z0-9+/]+$',
    ).firstMatch(hashed);
    if (pbkdf2 != null) {
      return HashInfo(
        driver: .pbkdf2,
        options: {'iterations': ?int.tryParse(pbkdf2[1]!)},
      );
    }
    return const HashInfo(driver: null, options: {});
  }

  /// Whether [hashed] looks like a hash produced by any known driver.
  bool isHashed(String hashed) => info(hashed).driver != null;

  // ---------------------------------------------------------------------------
  // Isolate workers: static, capturing only sendable values.
  // ---------------------------------------------------------------------------

  static Future<String> _make(
    String plain,
    HashDriver driver,
    HashConfig cfg,
  ) async => switch (driver) {
    .bcrypt => Bcrypt.hash(plain, cost: cfg.bcryptRounds),
    .argon2id => await _argon2(
      plain,
      _randomBytes(16),
      memory: cfg.argonMemory,
      time: cfg.argonTime,
      threads: cfg.argonThreads,
    ),
    .pbkdf2 => await _pbkdf2(
      plain,
      _randomBytes(16),
      iterations: cfg.pbkdf2Iterations,
    ),
  };

  // [stored] is what `_read` made of [hashed] on the calling isolate: there
  // is nothing left to parse here, and nothing to refuse.
  static Future<bool> _check(
    String plain,
    String hashed,
    _Stored stored,
  ) async {
    final options = stored.options;
    switch (stored.driver) {
      case .bcrypt:
        return Bcrypt.verify(plain, hashed);
      case .argon2id:
        final recomputed = await _argon2(
          plain,
          stored.salt!,
          memory: options['memory']!,
          time: options['time']!,
          threads: options['threads']!,
        );
        return constantTimeEquals(recomputed, hashed);
      case .pbkdf2:
        final recomputed = await _pbkdf2(
          plain,
          stored.salt!,
          iterations: options['iterations']!,
        );
        return constantTimeEquals(recomputed, hashed);
    }
  }

  static String _dummyHash(HashConfig cfg) {
    String filler(int bytes) => _b64encodeNoPad(_randomBytes(bytes));
    return switch (cfg.driver) {
      .bcrypt =>
        '\$2y\$${cfg.bcryptRounds.toString().padLeft(2, '0')}\$'
            '${Bcrypt.filler()}',
      .argon2id =>
        '\$argon2id\$v=19\$m=${cfg.argonMemory},t=${cfg.argonTime},'
            'p=${cfg.argonThreads}\$${filler(16)}\$${filler(32)}',
      .pbkdf2 =>
        '\$pbkdf2-sha256\$i=${cfg.pbkdf2Iterations}\$'
            '${filler(16)}\$${filler(32)}',
    };
  }

  static Future<String> _argon2(
    String plain,
    List<int> salt, {
    required int memory,
    required int time,
    required int threads,
  }) async {
    // Lanes run in this isolate (maxIsolates: 0): hashing already runs in a
    // compute isolate, and the default helper isolates (one per lane,
    // sharing raw memory) could stall indefinitely when many isolates are
    // busy.
    final algorithm = cgd.DartArgon2id(
      parallelism: threads,
      memory: memory,
      iterations: time,
      hashLength: 32,
      maxIsolates: 0,
    );
    final key = await algorithm.deriveKeyFromPassword(
      password: plain,
      nonce: salt,
    );
    final bytes = await key.extractBytes();
    return r'$argon2id$v=19$m='
        '$memory,t=$time,p=$threads'
        r'$'
        '${_b64encodeNoPad(salt)}'
        r'$'
        '${_b64encodeNoPad(bytes)}';
  }

  static Future<String> _pbkdf2(
    String plain,
    List<int> salt, {
    required int iterations,
  }) async {
    final algorithm = cg.Pbkdf2.hmacSha256(iterations: iterations, bits: 256);
    final key = await algorithm.deriveKeyFromPassword(
      password: plain,
      nonce: salt,
    );
    final bytes = await key.extractBytes();
    return r'$pbkdf2-sha256$i='
        '$iterations'
        r'$'
        '${_b64encodeNoPad(salt)}'
        r'$'
        '${_b64encodeNoPad(bytes)}';
  }

  static Uint8List _randomBytes(int length) {
    final random = Random.secure();
    return Uint8List.fromList(
      List<int>.generate(length, (_) => random.nextInt(256)),
    );
  }

  static String _b64encodeNoPad(List<int> bytes) =>
      base64.encode(bytes).replaceAll('=', '');

  static Uint8List _b64decodeNoPad(String value) =>
      base64.decode(value.padRight((value.length + 3) ~/ 4 * 4, '='));
}

/// Raised for driver mismatches and malformed hashes.
final class HashException extends DaravelException {
  /// A hash that cannot be made or read.
  const HashException(super.message);
}

/// Every hashing isolate is busy and the wait queue is full, or a hash
/// waited longer than `HASH_QUEUE_TIMEOUT` ([HashConfig]): answered as
/// `503 Service Unavailable` with a `Retry-After` of 1 to 3 seconds.
final class HashingSaturatedException extends HttpException {
  /// Hashing refused a password; [reason] says why (logged, not sent).
  const HashingSaturatedException(this.reason)
    : super(503, 'Service Unavailable');

  @override
  Map<String, String> get headers => RetryAfterSpread.headersFor(this);

  /// Why the hash was refused.
  final String reason;

  @override
  String toString() => 'HashingSaturatedException: $reason';
}

/// Compares two strings without leaking their common-prefix length through
/// timing (BLUEPRINT_V2 §7.6.5).
bool constantTimeEquals(String a, String b) {
  var diff = a.length ^ b.length;
  for (var i = 0; i < a.length && i < b.length; i++) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return diff == 0;
}

/// Byte-wise constant-time comparison.
bool constantTimeBytesEquals(List<int> x, List<int> y) {
  var diff = x.length ^ y.length;
  for (var i = 0; i < x.length && i < y.length; i++) {
    diff |= x[i] ^ y[i];
  }
  return diff == 0;
}

/// Cryptographically random token of [length] URL-safe alphanumeric chars
/// (Laravel `Str::random`).
String secureRandomString(int length) {
  const alphabet =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
  final random = Random.secure();
  return String.fromCharCodes(
    List<int>.generate(
      length,
      (_) => alphabet.codeUnitAt(random.nextInt(alphabet.length)),
    ),
  );
}

/// PHP `hash('crc32b', $data)`: CRC-32 (IEEE 802.3, as zlib) as 8 lowercase
/// hex digits. Sanctum appends it to token secrets so leaked tokens can be
/// recognised by secret scanners.
String crc32b(List<int> bytes) {
  var crc = 0xFFFFFFFF;
  for (final byte in bytes) {
    crc ^= byte;
    for (var bit = 0; bit < 8; bit++) {
      crc = (crc & 1) != 0 ? (crc >>> 1) ^ 0xEDB88320 : crc >>> 1;
    }
  }
  return ((crc ^ 0xFFFFFFFF) & 0xFFFFFFFF).toRadixString(16).padLeft(8, '0');
}
