import '../foundation/config.dart';
import '../foundation/config_validator.dart';
import '../foundation/env.dart';
import 'message.dart';

/// Mail configuration, from the keys of Laravel 12's `config/mail.php`.
final class MailConfig implements ConfigSection {
  /// Boot check: warns of a `MAIL_SCHEME` or `MAIL_ENCRYPTION` that is none,
  /// which counts as `smtp`: the mail may go out without TLS. Laravel refuses
  /// such a scheme when it sends.
  static Iterable<ConfigIssue> check(Env env, ConfigRepository config) {
    if (!config.hasSection<MailConfig>() ||
        config.section<MailConfig>().mailer != 'smtp') {
      return const [];
    }
    final scheme = _orNull(env, 'MAIL_SCHEME');
    final encryption = _orNull(env, 'MAIL_ENCRYPTION');
    final unknown = switch ((
      scheme?.toLowerCase(),
      encryption?.toLowerCase(),
    )) {
      (null, null || 'ssl' || 'tls') || ('smtp' || 'smtps', _) => null,
      (null, _) => 'MAIL_ENCRYPTION=$encryption',
      _ => 'MAIL_SCHEME=$scheme',
    };
    return [
      if (unknown != null)
        ConfigIssue(
          ConfigIssueLevel.warning,
          '$unknown is not known and counts as smtp. Set MAIL_SCHEME to smtp '
          '(STARTTLS when the server offers it) or smtps (TLS from the '
          'start, port 465); MAIL_ENCRYPTION=tls requires STARTTLS.',
        ),
    ];
  }

  /// Mail settings; usually from `.env` (`MAIL_*`).
  const MailConfig({
    required this.mailer,
    required this.from,
    this.host = '127.0.0.1',
    this.port = 2525,
    this.username,
    this.password,
    this.implicitTls = false,
    this.requireTls = false,
    this.localDomain = 'localhost',
    this.timeout = const Duration(seconds: 30),
    this.appName = 'Daravel',
    this.appUrl = 'http://localhost',
  });

  /// `MAIL_MAILER` (`smtp`, `log`, `array` or a registered transport):
  /// `log` by default as in Laravel, `array` with `APP_ENV=testing`.
  ///
  /// SMTP: `MAIL_SCHEME=smtps` (TLS from the start, port 465) or `smtp`
  /// (STARTTLS when the server offers it). Laravel 10's
  /// `MAIL_ENCRYPTION=ssl` / `tls` is read too; `tls` requires STARTTLS.
  factory MailConfig.fromEnv(Env env) {
    final port = env.integer('MAIL_PORT', 2525);
    final scheme = _orNull(env, 'MAIL_SCHEME')?.toLowerCase();
    final encryption = _orNull(env, 'MAIL_ENCRYPTION')?.toLowerCase();
    final implicit =
        scheme == 'smtps' ||
        (scheme == null &&
            (encryption == 'ssl' || (encryption == null && port == 465)));
    final appName = env.string('APP_NAME', 'Daravel');
    final appUrl = env.string('APP_URL', 'http://localhost');
    return MailConfig(
      mailer: env.string(
        'MAIL_MAILER',
        env.string('APP_ENV', 'production') == 'testing' ? 'array' : 'log',
      ),
      from: MailAddress(
        env.filled('MAIL_FROM_ADDRESS') ?? 'hello@example.com',
        env.string('MAIL_FROM_NAME', appName),
      ),
      host: env.filled('MAIL_HOST') ?? '127.0.0.1',
      port: port,
      username: _orNull(env, 'MAIL_USERNAME'),
      password: _orNull(env, 'MAIL_PASSWORD'),
      implicitTls: implicit,
      requireTls: !implicit && encryption == 'tls',
      localDomain:
          _orNull(env, 'MAIL_EHLO_DOMAIN') ??
          (Uri.tryParse(appUrl)?.host.isNotEmpty ?? false
              ? Uri.parse(appUrl).host
              : 'localhost'),
      timeout: env.duration('MAIL_TIMEOUT', const Duration(seconds: 30)),
      appName: appName,
      appUrl: appUrl,
    );
  }

  /// The transport: `smtp`, `log` or `array` (`MAIL_MAILER`).
  final String mailer;

  /// The default sender (`MAIL_FROM_ADDRESS`, `MAIL_FROM_NAME`).
  final MailAddress from;

  /// The SMTP host (`MAIL_HOST`).
  final String host;

  /// The SMTP port (`MAIL_PORT`).
  final int port;

  /// The SMTP user name (`MAIL_USERNAME`).
  final String? username;

  /// The SMTP password (`MAIL_PASSWORD`).
  final String? password;

  /// TLS from the first byte (smtps).
  final bool implicitTls;

  /// Refuse to send without STARTTLS.
  final bool requireTls;

  /// The EHLO name (`MAIL_EHLO_DOMAIN`, else the host of `APP_URL`).
  final String localDomain;

  /// How long to wait for the SMTP server.
  final Duration timeout;

  /// `APP_NAME` and `APP_URL`: the header and footer of themed mail.
  final String appName;

  /// The application URL, for links in mail (`APP_URL`).
  final String appUrl;

  @override
  String get key => 'mail';

  @override
  Map<String, Object?> toMap() => <String, Object?>{
    'mailer': mailer,
    'from': {'address': from.email, 'name': from.name},
    'host': host,
    'port': port,
    'username': username,
    'password': password == null ? null : '********',
    'scheme': implicitTls ? 'smtps' : 'smtp',
  };
}

/// The value of [key], or null where `env()` of Laravel reads none: its
/// `.env.example` has `MAIL_USERNAME=null`.
String? _orNull(Env env, String key) => switch (env.maybeString(key)) {
  final value? when !_nulls.contains(value.toLowerCase()) => value,
  _ => null,
};

const _nulls = {'null', '(null)'};
