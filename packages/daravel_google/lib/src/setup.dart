import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';

import 'calendar.dart';
import 'credentials.dart';
import 'oauth.dart';
import 'service_account.dart';
import 'token.dart';

/// Google settings from `.env`, under Laravel's and Google's names:
/// `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET` and `GOOGLE_REDIRECT_URI`
/// (OAuth, as Socialite names them), `GOOGLE_APPLICATION_CREDENTIALS` (a
/// service account key file, Google's own name), and `GOOGLE_CALENDAR_ID`
/// and `GOOGLE_CALENDAR_IMPERSONATE` (as spatie/laravel-google-calendar).
final class GoogleConfig implements ConfigSection {
  /// Google settings; usually from `.env` (`GOOGLE_*`).
  const GoogleConfig({
    this.clientId = '',
    this.clientSecret = '',
    this.redirectUri,
    this.credentials,
    this.calendarId = 'primary',
    this.impersonate,
    this.timeZone = 'UTC',
  });

  /// The settings in `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET` and
  /// `GOOGLE_REDIRECT_URI`.
  factory GoogleConfig.fromEnv(Env env) {
    // `GOOGLE_CALENDAR_IMPERSONATE=` in a copied .env names nobody.
    String? read(String key) {
      final value = env.maybeString(key);
      return value == null || value.trim().isEmpty ? null : value;
    }

    return GoogleConfig(
      clientId: env.string('GOOGLE_CLIENT_ID', ''),
      clientSecret: env.string('GOOGLE_CLIENT_SECRET', ''),
      redirectUri: read('GOOGLE_REDIRECT_URI'),
      credentials: read('GOOGLE_APPLICATION_CREDENTIALS'),
      calendarId: read('GOOGLE_CALENDAR_ID') ?? 'primary',
      impersonate: read('GOOGLE_CALENDAR_IMPERSONATE'),
      timeZone: env.string('APP_TIMEZONE', 'UTC'),
    );
  }

  /// The OAuth client id.
  final String clientId;

  /// The OAuth client secret.
  final String clientSecret;

  /// Where Google sends the user back after sign-in.
  final String? redirectUri;

  /// The path of a service account's JSON key.
  final String? credentials;

  /// The calendar [Google.calendar] uses.
  final String calendarId;

  /// The Workspace user a service account acts as (domain-wide delegation).
  final String? impersonate;

  /// Of wall clock event times (`APP_TIMEZONE`).
  final String timeZone;

  /// Warns when the service account key file named does not exist.
  static Iterable<ConfigIssue> check(Env env, ConfigRepository config) {
    final path = config.section<GoogleConfig>().credentials;
    return [
      if (path != null && !File(path).existsSync())
        ConfigIssue(
          ConfigIssueLevel.warning,
          'Google: GOOGLE_APPLICATION_CREDENTIALS names $path, which does '
          'not exist.',
        ),
    ];
  }

  @override
  String get key => 'google';

  @override
  Map<String, Object?> toMap() => {
    'client_id': clientId,
    'client_secret': clientSecret.isEmpty ? '' : '********',
    'redirect_uri': redirectUri,
    'credentials': credentials,
    'calendar_id': calendarId,
    'impersonate': impersonate,
    'time_zone': timeZone,
  };
}

/// `withGoogle()` on the application builder.
extension GoogleApplicationBuilder on ApplicationBuilder {
  /// Adds Google: [GoogleConfig] from `.env` and the [Google] facade, whose
  /// clients send through the application's HTTP client.
  ApplicationBuilder
  withGoogle() => withConfig<GoogleConfig>(GoogleConfig.fromEnv)
      .withConfigCheck(GoogleConfig.check)
      .withBindings(
        (container) => container
          ..singleton<GoogleOAuth>((c) {
            final config = c.make<ConfigRepository>().section<GoogleConfig>();
            return GoogleOAuth(
              clientId: config.clientId,
              clientSecret: config.clientSecret,
              redirectUri: config.redirectUri,
              http: c.make<HttpClientFactory>(),
            );
          })
          ..singleton<GoogleServiceAccount>((c) {
            final config = c.make<ConfigRepository>().section<GoogleConfig>();
            final path = config.credentials;
            if (path == null) {
              throw const ConfigException(
                'Google: set GOOGLE_APPLICATION_CREDENTIALS to a service '
                'account key file.',
              );
            }
            return GoogleServiceAccount.fromFile(
              path,
              http: c.make<HttpClientFactory>(),
            );
          })
          ..singleton<ServiceAccountCredentialsCache>(
            (c) =>
                ServiceAccountCredentialsCache(c.make<GoogleServiceAccount>()),
          ),
      );
}

/// Google from anywhere in a request, job or command.
abstract final class Google {
  /// The Google settings of the current container.
  static GoogleConfig get config =>
      Container.current.make<ConfigRepository>().section<GoogleConfig>();

  /// OAuth with `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET` and
  /// `GOOGLE_REDIRECT_URI`.
  static GoogleOAuth get oauth => Container.current.make<GoogleOAuth>();

  /// The service account of `GOOGLE_APPLICATION_CREDENTIALS`.
  static GoogleServiceAccount get serviceAccount =>
      Container.current.make<GoogleServiceAccount>();

  /// A calendar with [credentials] ([calendarId] defaults to
  /// `GOOGLE_CALENDAR_ID`, wall clock times are in `APP_TIMEZONE`).
  static GoogleCalendar calendar(
    GoogleCredentials credentials, {
    String? calendarId,
  }) {
    final config = Google.config;
    return GoogleCalendar(
      credentials,
      calendarId: calendarId ?? config.calendarId,
      timeZone: config.timeZone,
      http: Container.current.make<HttpClientFactory>(),
    );
  }

  /// A user's calendar with their stored [token], refreshed when needed;
  /// [onRefresh] receives each new token to store ([GoogleToken.encode]).
  static GoogleCalendar calendarFor(
    GoogleToken token, {
    FutureOr<void> Function(GoogleToken token)? onRefresh,
    String calendarId = 'primary',
  }) => calendar(
    UserCredentials(token, oauth: oauth, onRefresh: onRefresh),
    calendarId: calendarId,
  );

  /// The service account's credentials for [scopes] (acting as [subject]),
  /// one per isolate and combination: their token is fetched once and
  /// shared by every call until a minute before it expires.
  static ServiceAccountCredentials serviceCredentials({
    required List<String> scopes,
    String? subject,
  }) => Container.current.make<ServiceAccountCredentialsCache>().of(
    scopes: scopes,
    subject: subject,
  );

  /// The calendar of `GOOGLE_CALENDAR_ID` as the service account, acting
  /// as [subject] (default `GOOGLE_CALENDAR_IMPERSONATE`) when set.
  static GoogleCalendar serviceCalendar({
    String? subject,
    String? calendarId,
  }) => calendar(
    serviceCredentials(
      scopes: const [GoogleScopes.calendar],
      subject: subject ?? config.impersonate,
    ),
    calendarId: calendarId,
  );
}
