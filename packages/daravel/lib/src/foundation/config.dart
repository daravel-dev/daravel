import 'container.dart';
import 'env.dart';
import 'exceptions.dart';

/// A typed configuration section (ADR-007). Each section is registered once
/// and projected into the dot-notation map used by `Config.get('app.name')`.
abstract interface class ConfigSection {
  /// Top-level key of the section, e.g. `app` or `database`.
  String get key;

  /// Plain-map projection used for dot-notation access.
  Map<String, Object?> toMap();
}

/// Holds typed configuration sections and their dot-notation projection.
///
/// The repository is frozen once the application has booted: mutations after
/// that point throw, which prevents cross-request state leaks (principle P3).
final class ConfigRepository {
  final Map<String, Object?> _items = <String, Object?>{};
  final Map<Type, ConfigSection> _sections = <Type, ConfigSection>{};
  final Set<String> _missesSeen = <String>{};
  bool _limitReported = false;
  bool _frozen = false;

  /// Called once per key the first time [get] is asked for a key (dotted
  /// or not) that no registered section and no [set] defines, so the
  /// fallback was returned (`Config.get('app.demo_password', 'password')`
  /// when nothing reads `DEMO_PASSWORD`). A key that is defined with a
  /// `null` value is not reported, nor is [has]. A booted application logs
  /// a warning through its logger here.
  ///
  /// At most [undefinedKeyLimit] keys are tracked, so keys built at run
  /// time cannot grow the repository without bound: the first undefined
  /// key read after that is reported with `limitReached` true, and no key
  /// is reported after it.
  void Function(String key, bool limitReached)? onUndefinedKey;

  /// How many distinct missing keys [get] tracks for [onUndefinedKey].
  static const int undefinedKeyLimit = 256;

  /// Whether the repository is frozen (read-only).
  bool get frozen => _frozen;

  /// Registers a typed [section] and merges its map projection.
  void register<T extends ConfigSection>(T section) {
    _ensureMutable();
    _sections[T] = section;
    _items[section.key] = section.toMap();
  }

  /// Returns the typed section [T]; throws [ConfigException] if missing.
  T section<T extends ConfigSection>() {
    final section = _sections[T];
    if (section == null) {
      throw ConfigException('Config section [$T] is not registered.');
    }
    return section as T;
  }

  /// Whether a typed section [T] is registered.
  bool hasSection<T extends ConfigSection>() => _sections.containsKey(T);

  /// Dot-notation lookup. Returns [fallback] when the key is missing; throws
  /// [ConfigException] when the key is missing without fallback (for a
  /// non-nullable [T]) or when the value has the wrong type.
  T get<T>(String key, [T? fallback]) {
    final value = _lookup(key);
    if (value == null) {
      // Only on a miss, and once per key: the hit path is unchanged.
      if (onUndefinedKey case final report? when !_limitReported) {
        _reportMiss(key, report);
      }
      if (fallback != null) {
        return fallback;
      }
      if (null is T) {
        return null as T;
      }
      throw ConfigException('Config key [$key] is not defined.');
    }
    if (value is T) {
      return value as T;
    }
    throw ConfigException(
      'Config key [$key] has type ${value.runtimeType}, expected $T.',
    );
  }

  /// Whether [key] resolves to a non-null value.
  bool has(String key) => _lookup(key) != null;

  /// Sets a dot-notation [key] (only before the repository is frozen).
  void set(String key, Object? value) {
    _ensureMutable();
    final segments = key.split('.');
    var target = _items;
    for (var i = 0; i < segments.length - 1; i++) {
      final segment = segments[i];
      final next = target[segment];
      if (next is Map<String, Object?>) {
        target = next;
      } else {
        final created = <String, Object?>{};
        target[segment] = created;
        target = created;
      }
    }
    target[segments.last] = value;
  }

  /// Freezes the repository; further [register]/[set] calls throw.
  void freeze() => _frozen = true;

  /// A read-only view of the dot-notation projection.
  Map<String, Object?> all() => Map.unmodifiable(_items);

  Object? _lookup(String key) {
    Object? current = _items;
    for (final segment in key.split('.')) {
      if (current is Map<String, Object?>) {
        current = current[segment];
      } else if (current is Map<Object?, Object?>) {
        current = current[segment];
      } else {
        return null;
      }
    }
    return current;
  }

  void _reportMiss(String key, void Function(String, bool) report) {
    if (_missesSeen.contains(key)) {
      return;
    }
    if (_missesSeen.length >= undefinedKeyLimit) {
      if (!_defines(key)) {
        _limitReported = true;
        report(key, true);
      }
      return;
    }
    _missesSeen.add(key);
    if (!_defines(key)) {
      report(key, false);
    }
  }

  /// Whether every segment of [key] exists, the last one perhaps `null`.
  bool _defines(String key) {
    Object? current = _items;
    for (final segment in key.split('.')) {
      if (current is Map<Object?, Object?> && current.containsKey(segment)) {
        current = current[segment];
      } else {
        return false;
      }
    }
    return true;
  }

  void _ensureMutable() {
    if (_frozen) {
      throw ConfigException(
        'The configuration repository is frozen after boot; '
        'use Config.fake() in tests or configure before boot.',
      );
    }
  }
}

/// Core application settings (`config/app.php` parity).
final class AppConfig implements ConfigSection {
  /// The `APP_*` settings.
  const AppConfig({
    required this.name,
    required this.env,
    required this.debug,
    required this.url,
    required this.timezone,
    required this.locale,
    this.laravelCompat = defaultLaravelCompat,
    this.appKey = '',
    this.previousKeys = const <String>[],
    this.maintenanceDriver = 'file',
    this.maintenanceStore,
  });

  /// Reads `APP_*` variables with Laravel-compatible defaults.
  factory AppConfig.fromEnv(Env env) => AppConfig(
    name: env.string('APP_NAME', 'Daravel'),
    env: env.string('APP_ENV', 'production'),
    debug: env.boolean('APP_DEBUG', false),
    url: env.string('APP_URL', 'http://localhost:8000'),
    timezone: env.string('APP_TIMEZONE', 'UTC'),
    locale: env.string('APP_LOCALE', 'en'),
    laravelCompat: parseLaravelCompat(
      env.maybeString('COMPAT_LARAVEL_VERSION'),
    ),
    appKey: env.string('APP_KEY', ''),
    previousKeys: List<String>.unmodifiable(env.list('APP_PREVIOUS_KEYS')),
    maintenanceDriver: parseMaintenanceDriver(
      env.maybeString('APP_MAINTENANCE_DRIVER'),
    ),
    maintenanceStore: switch (env
        .maybeString('APP_MAINTENANCE_STORE')
        ?.trim()) {
      null || '' => null,
      final store => store,
    },
  );

  /// The drivers of [maintenanceDriver], as Laravel's
  /// `MaintenanceModeManager` has them.
  static const List<String> maintenanceDrivers = <String>['file', 'cache'];

  /// Parses `APP_MAINTENANCE_DRIVER`: `file` when it is not set or empty,
  /// else one of [maintenanceDrivers]; any other value is a
  /// [ConfigException].
  static String parseMaintenanceDriver(String? value) {
    final driver = value?.trim() ?? '';
    if (driver.isEmpty) {
      return 'file';
    }
    if (!maintenanceDrivers.contains(driver)) {
      throw ConfigException(
        'APP_MAINTENANCE_DRIVER=$driver is not supported: use '
        '${maintenanceDrivers.join(' or ')}.',
      );
    }
    return driver;
  }

  /// The application name (`APP_NAME`).
  final String name;

  /// The environment: `local`, `testing` or `production` (`APP_ENV`).
  final String env;

  /// Whether errors show their details (`APP_DEBUG`).
  final bool debug;

  /// The public URL (`APP_URL`).
  final String url;

  /// The time zone (`APP_TIMEZONE`).
  final String timezone;

  /// The locale (`APP_LOCALE`).
  final String locale;

  /// The Laravel major version whose wire formats the application answers
  /// with (`COMPAT_LARAVEL_VERSION`, 8 to 13, default 12). 10 to 13 share
  /// them. 9 uses the older validation messages (`The email must be ...`);
  /// 8 also answers `The given data was invalid.` for every 422, an empty
  /// 404 message and `... not supported for this route.` for a 405.
  final int laravelCompat;

  /// The application key (`APP_KEY`, `base64:` and 32 bytes), empty when
  /// it is not set: Laravel's `config('app.key')`, read as
  /// `Config.get<String>('app.key')`. The encrypter, the URL signer and
  /// the session guards are keyed by it. Not [key], which is the name of
  /// this section (`app`), as for every [ConfigSection]. [toString] does
  /// not show it.
  final String appKey;

  /// The keys before [appKey] (`APP_PREVIOUS_KEYS`, comma separated, empty
  /// entries left out): Laravel's `config('app.previous_keys')`. The
  /// encrypter still decrypts what they encrypted, so a key can be rotated
  /// without losing data. [toString] does not show them. Unmodifiable when
  /// read by [AppConfig.fromEnv], and in [toMap].
  final List<String> previousKeys;

  /// Where maintenance mode is kept (`APP_MAINTENANCE_DRIVER`, Laravel's
  /// `app.maintenance.driver`): `file`, the default, is the
  /// `storage/framework/down` file of this machine; `cache` is the
  /// [maintenanceStore] cache store, which several machines can share.
  final String maintenanceDriver;

  /// The cache store of the `cache` [maintenanceDriver]
  /// (`APP_MAINTENANCE_STORE`, Laravel's `app.maintenance.store`); `null`
  /// when it is not set or empty, which is the default store
  /// (`CACHE_STORE`), as Laravel's manager falls back to `cache.default`.
  /// Laravel's skeleton `config/app.php` gives an unset variable the
  /// `database` store instead; Daravel has no such file, so an unset
  /// variable is the default store too.
  final String? maintenanceStore;

  /// The default of [laravelCompat]: the Laravel the conformance suite pins.
  static const int defaultLaravelCompat = 12;

  /// Parses `COMPAT_LARAVEL_VERSION`: a major version (`8`), optionally
  /// as `8.x` or a full version (`8.83.27`).
  static int parseLaravelCompat(String? value) {
    if (value == null || value.trim().isEmpty) {
      return defaultLaravelCompat;
    }
    final major = int.tryParse(value.trim().split('.').first);
    if (major == null || major < 8 || major > 13) {
      throw ConfigException(
        'COMPAT_LARAVEL_VERSION=$value is not supported: use 8 to 13.',
      );
    }
    return major;
  }

  /// Whether [env] is `production`.
  bool get isProduction => env == 'production';

  /// Whether [env] is `testing`.
  bool get isTesting => env == 'testing';

  /// Whether [env] is `local`.
  bool get isLocal => env == 'local';

  /// The name of this section, `app`; the application key is [appKey].
  @override
  String get key => 'app';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'name': name,
    'env': env,
    'debug': debug,
    'url': url,
    'timezone': timezone,
    'locale': locale,
    'laravel_compat': laravelCompat,
    'key': appKey,
    'previous_keys': List<String>.unmodifiable(previousKeys),
    'maintenance': <String, Object?>{
      'driver': maintenanceDriver,
      'store': maintenanceStore,
    },
  };

  /// The settings, with [appKey] and [previousKeys] redacted: `[redacted]`,
  /// or `[empty]` for a key that is not set, and how many previous keys
  /// there are.
  @override
  String toString() =>
      'AppConfig(name: $name, env: $env, debug: $debug, url: $url, '
      'timezone: $timezone, locale: $locale, laravel_compat: $laravelCompat, '
      'key: ${appKey.isEmpty ? '[empty]' : '[redacted]'}, '
      'previous_keys: '
      '${previousKeys.isEmpty ? '[]' : '[${previousKeys.length} redacted]'}, '
      'maintenance: {driver: $maintenanceDriver, store: $maintenanceStore})';
}

/// The `COMPAT_LARAVEL_VERSION` of the active application, or
/// [AppConfig.defaultLaravelCompat] outside one (a unit test of a
/// validator, a script).
int currentLaravelCompat() {
  final config = Container.currentOrNull?.tryMake<ConfigRepository>();
  if (config == null) {
    return AppConfig.defaultLaravelCompat;
  }
  try {
    return config.section<AppConfig>().laravelCompat;
  } on ConfigException {
    return AppConfig.defaultLaravelCompat;
  }
}
