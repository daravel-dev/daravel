import 'dart:convert';

import 'config.dart';
import 'env.dart';
import 'exceptions.dart';

/// Severity of a [ConfigIssue].
enum ConfigIssueLevel {
  /// Reported; the application still boots.
  warning,

  /// Stops the boot.
  error,
}

/// A problem found by [ConfigValidator].
final class ConfigIssue {
  /// A configuration problem of [level] described by [message].
  const ConfigIssue(this.level, this.message);

  /// Whether it stops the boot.
  final ConfigIssueLevel level;

  /// What is wrong and how to fix it.
  final String message;

  /// Whether it stops the boot.
  bool get isError => level == .error;

  @override
  String toString() => '${level.name.toUpperCase()}: $message';
}

/// A reusable configuration check.
typedef ConfigCheck = Iterable<ConfigIssue> Function(
  Env env,
  ConfigRepository config,
);

/// Validates configuration at boot (BLUEPRINT_V2 §5.3 step 3, §9.2).
///
/// Errors abort the boot with a [ConfigException] listing every problem;
/// warnings are logged. Applications can add their own checks through
/// `ApplicationBuilder.withConfigCheck`.
final class ConfigValidator {
  /// A validator running the built-in checks and the extra checks given.
  ConfigValidator({List<ConfigCheck> extraChecks = const []})
    : _checks = [...defaultChecks, ...extraChecks];

  final List<ConfigCheck> _checks;

  /// The framework's built-in checks.
  static final List<ConfigCheck> defaultChecks = [
    _debugInProduction,
    _appKey,
    _previousKeys,
    _coordinatorLag,
  ];

  /// Runs every check and returns all issues (errors first).
  List<ConfigIssue> validate(Env env, ConfigRepository config) {
    final issues = <ConfigIssue>[
      for (final check in _checks) ...check(env, config),
    ];
    issues.sort((a, b) => b.level.index.compareTo(a.level.index));
    return issues;
  }

  /// Runs [validate] and throws a [ConfigException] when any error exists.
  List<ConfigIssue> validateOrThrow(Env env, ConfigRepository config) {
    final issues = validate(env, config);
    final errors = issues.where((issue) => issue.isError).toList();
    if (errors.isNotEmpty) {
      throw ConfigException(
        'Invalid configuration:\n${errors.map((e) => '  - ${e.message}').join('\n')}',
      );
    }
    return issues;
  }

  static Iterable<ConfigIssue> _debugInProduction(
    Env env,
    ConfigRepository config,
  ) {
    final app = config.section<AppConfig>();
    if (!app.isProduction || !app.debug) {
      return const [];
    }
    if (env.boolean('APP_ALLOW_DEBUG_IN_PRODUCTION', false)) {
      return const [
        ConfigIssue(
          ConfigIssueLevel.warning,
          'APP_DEBUG=true in production is allowed by '
          'APP_ALLOW_DEBUG_IN_PRODUCTION; error responses will include stack traces.',
        ),
      ];
    }
    return const [
      ConfigIssue(
        ConfigIssueLevel.error,
        'APP_DEBUG=true while APP_ENV=production. Set APP_DEBUG=false, or set '
        'APP_ALLOW_DEBUG_IN_PRODUCTION=true to override explicitly.',
      ),
    ];
  }

  /// From a lag of 0 the coordinator is always saturated, and refuses each
  /// broadcast between the isolates of a server.
  static Iterable<ConfigIssue> _coordinatorLag(
    Env env,
    ConfigRepository config,
  ) {
    const name = 'COORDINATOR_LAG_SHED_MS';
    final given = env.maybeString(name) ?? '';
    return [
      if (given.isNotEmpty && (int.tryParse(given.trim()) ?? 0) < 1)
        ConfigIssue(
          ConfigIssueLevel.error,
          '$name must be a whole number of milliseconds, 1 or more, got '
          '$given.',
        ),
    ];
  }

  static Iterable<ConfigIssue> _appKey(Env env, ConfigRepository config) {
    final key = env.maybeString('APP_KEY');
    if (key == null || key.isEmpty) {
      // A warning here: in production, Application.serve refuses to start
      // without a key, while a command that boots without serving, such
      // as `migrate` in a deploy pipeline, still runs.
      return [
        if (config.section<AppConfig>().isProduction)
          const ConfigIssue(
            ConfigIssueLevel.warning,
            'APP_KEY is not set while APP_ENV=production: `serve` does not '
            'start until it is. Run `dartisan key:generate`.',
          )
        else
          const ConfigIssue(
            ConfigIssueLevel.warning,
            'APP_KEY is not set. Run `dartisan key:generate` before using '
            'encryption, signed URLs or tokens.',
          ),
      ];
    }
    const prefix = 'base64:';
    if (!key.startsWith(prefix)) {
      return const [
        ConfigIssue(
          ConfigIssueLevel.error,
          'APP_KEY must be a base64 encoded 32-byte key in the form '
          '"base64:..." (run `dartisan key:generate --force`).',
        ),
      ];
    }
    try {
      final bytes = base64.decode(key.substring(prefix.length));
      if (bytes.length != 32) {
        return [
          ConfigIssue(
            ConfigIssueLevel.error,
            'APP_KEY must decode to 32 bytes, got ${bytes.length} (run '
            '`dartisan key:generate --force`).',
          ),
        ];
      }
      if (_isPlaceholder(bytes)) {
        // A test suite writes such a key on purpose and serves nobody.
        return [
          ConfigIssue(
            config.section<AppConfig>().isTesting
                ? ConfigIssueLevel.warning
                : ConfigIssueLevel.error,
            'APP_KEY is one byte repeated 32 times, a placeholder and not a '
            'secret; only APP_ENV=testing boots with it. If stored data was '
            'encrypted with it, first copy it to APP_PREVIOUS_KEYS, until '
            'that data is encrypted again. Then run `dartisan key:generate '
            '--force`, which replaces it.',
          ),
        ];
      }
    } on FormatException {
      return const [
        ConfigIssue(
          ConfigIssueLevel.error,
          'APP_KEY is not valid base64 (run `dartisan key:generate --force`).',
        ),
      ];
    }
    return const [];
  }

  /// A warning, never an error: a previous key is what still decrypts the
  /// data written with it.
  static Iterable<ConfigIssue> _previousKeys(
    Env env,
    ConfigRepository config,
  ) sync* {
    final keys = (env.maybeString('APP_PREVIOUS_KEYS') ?? '').split(',');
    for (final (index, key) in keys.indexed) {
      // As `Encrypter.parseKey` reads it: the prefix may be left out.
      final List<int> bytes;
      try {
        bytes = base64.decode(key.trim().replaceFirst('base64:', '').trim());
      } on FormatException {
        continue; // `Crypt` refuses it when it is used.
      }
      if (bytes.length == 32 && _isPlaceholder(bytes)) {
        // The position as written, never the value.
        yield ConfigIssue(
          ConfigIssueLevel.warning,
          'APP_PREVIOUS_KEYS: key ${index + 1} is one byte repeated 32 times, '
          'a placeholder and not a secret. It still decrypts; encrypt the '
          'data written with it again, then remove it.',
        );
      }
    }
  }

  /// Whether [bytes] are one byte repeated, as in `base64:AAAA...A=`: a
  /// random 32-byte key is that with odds of 2^-248.
  static bool _isPlaceholder(List<int> bytes) =>
      bytes.every((byte) => byte == bytes.first);
}
