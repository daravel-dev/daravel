import 'package:daravel/daravel.dart';

/// `SESSION_*` settings (Laravel's `config/session.php`).
final class SessionConfig implements ConfigSection {
  /// Session settings; usually from `.env` (`SESSION_*`).
  const SessionConfig({
    this.driver = 'database',
    this.lifetime = const Duration(minutes: 120),
    this.expireOnClose = false,
    this.files = 'storage/framework/sessions',
    this.connection,
    this.store,
    this.table = 'sessions',
    this.cookie = 'daravel_session',
    this.path = '/',
    this.domain,
    this.secure = false,
    this.httpOnly = true,
    this.sameSite = 'lax',
    this.lottery = (2, 100),
    this.encrypt = false,
    this.partitioned = false,
    this.serialization = 'php',
  });

  /// Reads the `SESSION_*` variables with Laravel's defaults; the cookie
  /// name is `<app name as a slug>_session`, as Laravel derives it.
  /// `SESSION_SERIALIZATION` defaults to `json` from
  /// `COMPAT_LARAVEL_VERSION=13`: only the laravel/laravel 13 skeleton sets
  /// `'serialization' => 'json'`, the framework's own default stays `php`.
  /// `SESSION_SECURE_COOKIE`, when it is not set, is `true` for an `https`
  /// `APP_URL` and `false` for any other. It, `SESSION_HTTP_ONLY`,
  /// `SESSION_DOMAIN`, and the driver, directory, table, name and path count as
  /// not set when they are empty or `null`.
  factory SessionConfig.fromEnv(Env env) {
    final appName = env.string('APP_NAME', 'daravel');
    // In any case, as Symfony's cookie takes it.
    final sameSite = env
        .string('SESSION_SAME_SITE', 'lax')
        .trim()
        .toLowerCase();
    // Blank, and what env() of Laravel reads as null, is not set.
    // Env.boolean takes null for false.
    bool unset(String key) => const {
      '',
      'null',
      '(null)',
    }.contains((env.maybeString(key) ?? '').trim().toLowerCase());
    String text(String key, String fallback) =>
        unset(key) ? fallback : env.string(key);
    bool flag(String key, bool fallback) =>
        unset(key) ? fallback : env.boolean(key);
    return SessionConfig(
      driver: text('SESSION_DRIVER', 'database'),
      lifetime: Duration(minutes: env.integer('SESSION_LIFETIME', 120)),
      expireOnClose: env.boolean('SESSION_EXPIRE_ON_CLOSE', false),
      files: text('SESSION_FILES', 'storage/framework/sessions'),
      connection: switch (env.maybeString('SESSION_CONNECTION')) {
        null || '' => null,
        final name => name,
      },
      store: switch (env.maybeString('SESSION_STORE')) {
        null || '' => null,
        final store => store,
      },
      table: text('SESSION_TABLE', 'sessions'),
      cookie: text('SESSION_COOKIE', '${slug(appName)}_session'),
      path: text('SESSION_PATH', '/'),
      domain: unset('SESSION_DOMAIN') ? null : env.string('SESSION_DOMAIN'),
      secure: flag(
        'SESSION_SECURE_COOKIE',
        _isHttps(env.string('APP_URL', '')),
      ),
      httpOnly: flag('SESSION_HTTP_ONLY', true),
      sameSite: const {'', 'null', '(null)'}.contains(sameSite)
          ? null
          : sameSite,
      encrypt: env.boolean('SESSION_ENCRYPT', false),
      partitioned: env.boolean('SESSION_PARTITIONED_COOKIE', false),
      serialization: env.string(
        'SESSION_SERIALIZATION',
        AppConfig.parseLaravelCompat(
                  env.maybeString('COMPAT_LARAVEL_VERSION'),
                ) >=
                13
            ? 'json'
            : 'php',
      ),
    );
  }

  /// `file`, `database`, `cache` (the store [store] names), `array`
  /// (tests) or a driver registered with [SessionManager.extend]
  /// (`redis` with `daravel_redis`).
  final String driver;

  /// How long an idle session lasts (`SESSION_LIFETIME`).
  final Duration lifetime;

  /// Whether the session ends when the browser closes.
  final bool expireOnClose;

  /// Directory of the `file` driver, relative to the application's base
  /// path.
  final String files;

  /// `SESSION_CONNECTION`: the database connection of the `database`
  /// driver, or the Redis connection of the `redis` driver (the default
  /// connection when `null`, as in Laravel).
  final String? connection;

  /// `SESSION_STORE`: the cache store of the `cache` driver (the default
  /// store, `CACHE_STORE`, when `null`). Laravel's `session.store`.
  final String? store;

  /// The sessions table (`sessions`).
  final String table;

  /// The cookie's name.
  final String cookie;

  /// The cookie's path.
  final String path;

  /// The cookie's domain.
  final String? domain;

  /// Whether the session, `XSRF-TOKEN` and remember-me cookies are sent over
  /// HTTPS only (`SESSION_SECURE_COOKIE`). [SessionConfig.fromEnv] sets it for an
  /// `https` `APP_URL`; a site also reached over plain `http` needs
  /// `SESSION_SECURE_COOKIE=false`, or a browser there never sends the
  /// session back.
  final bool secure;

  /// Whether scripts cannot read the cookie.
  final bool httpOnly;

  /// `lax`, `strict`, `none` or `null` (no attribute).
  final String? sameSite;

  /// Garbage-collection odds, `(2, 100)`: 2 requests in 100 sweep expired
  /// sessions.
  final (int, int) lottery;

  /// `SESSION_ENCRYPT`: the payload is stored encrypted with `Crypt`, as
  /// Laravel's `EncryptedStore` (`Crypt::encrypt(serialize())`).
  final bool encrypt;

  /// `SESSION_PARTITIONED_COOKIE`: the session and `XSRF-TOKEN` cookies
  /// get the `Partitioned` attribute (CHIPS).
  final bool partitioned;

  /// `SESSION_SERIALIZATION`: `php` or `json`, Laravel's
  /// `session.serialization`. Sets the format of new sessions; a stored
  /// session keeps the format it has (`Session`).
  final String serialization;

  /// Laravel's `Str::slug($name, '_')`.
  static String slug(String value) => Str.slug(value, separator: '_');

  static bool _isHttps(String url) => url.toLowerCase().startsWith('https://');

  @override
  String get key => 'session';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'driver': driver,
    'lifetime': lifetime.inMinutes,
    'expire_on_close': expireOnClose,
    'files': files,
    'connection': connection,
    'store': store,
    'table': table,
    'cookie': cookie,
    'path': path,
    'domain': domain,
    'secure': secure,
    'http_only': httpOnly,
    'same_site': sameSite,
    'lottery': [lottery.$1, lottery.$2],
    'encrypt': encrypt,
    'partitioned': partitioned,
    'serialization': serialization,
  };

  /// Rejects an unknown `SESSION_SAME_SITE` or `SESSION_SERIALIZATION` and
  /// a non-positive lifetime. Warns, at boot and in `dartisan doctor`, when
  /// `SameSite=None` lacks `Secure`, and in production when `APP_URL` is
  /// `https` while the cookie is not Secure (`SESSION_SECURE_COOKIE=false`):
  /// the session cookie would also be sent over plain `http`.
  static Iterable<ConfigIssue> check(Env env, ConfigRepository config) sync* {
    final session = config.section<SessionConfig>();
    if (!const {'php', 'json'}.contains(session.serialization)) {
      yield ConfigIssue(
        ConfigIssueLevel.error,
        'SESSION_SERIALIZATION=${session.serialization} is not php or json.',
      );
    }
    if (session.sameSite case final value?
        when !const {'lax', 'strict', 'none'}.contains(value)) {
      yield ConfigIssue(
        ConfigIssueLevel.error,
        'SESSION_SAME_SITE=$value is not lax, strict, none or null.',
      );
    }
    if (session.lifetime <= Duration.zero) {
      yield const ConfigIssue(
        ConfigIssueLevel.error,
        'SESSION_LIFETIME must be a positive number of minutes.',
      );
    }
    if (session.sameSite == 'none' && !session.secure) {
      yield const ConfigIssue(
        ConfigIssueLevel.warning,
        'SESSION_SAME_SITE=none needs SESSION_SECURE_COOKIE=true: browsers '
        'drop a SameSite=None cookie without Secure.',
      );
    }
    final app = config.section<AppConfig>();
    if (app.isProduction && !session.secure && _isHttps(app.url)) {
      yield ConfigIssue(
        ConfigIssueLevel.warning,
        'APP_URL=${app.url} is https, but the session cookie is not Secure: '
        'browsers also send it over plain http. Set '
        'SESSION_SECURE_COOKIE=true.',
      );
    }
  }
}
