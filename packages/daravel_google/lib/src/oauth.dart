import 'package:daravel/daravel.dart';

import 'client.dart';
import 'token.dart';

/// Google's OAuth 2.0 for web server applications (RFC 6749): the consent
/// URL, the code exchange, refreshing and revoking.
///
/// ```dart
/// final oauth = GoogleOAuth(clientId: id, clientSecret: secret,
///     redirectUri: 'https://app.test/google/callback');
/// final url = oauth.authorizationUrl(scopes: [GoogleScopes.calendar],
///     state: csrf);
/// // ... Google redirects back with ?code=
/// final token = await oauth.exchangeCode(code); // store token.encode()
/// ```
final class GoogleOAuth {
  /// An OAuth client with [clientId] and [clientSecret].
  GoogleOAuth({
    required this.clientId,
    required this.clientSecret,
    this.redirectUri,
    HttpClientFactory? http,
    this.timeout = const Duration(seconds: 10),
  }) : _http = GoogleHttp(http);

  /// The client id.
  final String clientId;

  /// The client secret.
  final String clientSecret;

  /// Where Google sends the user back.
  final String? redirectUri;

  /// How long a call may take.
  final Duration timeout;
  final GoogleHttp _http;

  /// Google's authorization URL.
  static const String authorizationEndpoint =
      'https://accounts.google.com/o/oauth2/v2/auth';

  /// Google's token URL.
  static const String tokenEndpoint = 'https://oauth2.googleapis.com/token';

  /// Google's token revocation URL.
  static const String revocationEndpoint =
      'https://oauth2.googleapis.com/revoke';

  /// The consent page to send the user to. `access_type=offline` and
  /// `prompt=consent` (the defaults) return a refresh token, as
  /// google/apiclient's `setAccessType('offline')` and
  /// `setApprovalPrompt('force')` do. Pass a random [state] and check it
  /// on the callback.
  Uri authorizationUrl({
    required List<String> scopes,
    String? state,
    bool offline = true,
    String? prompt = 'consent',
    bool includeGrantedScopes = true,
    String? loginHint,
    String? codeChallenge,
  }) => Uri.parse(authorizationEndpoint).replace(
    queryParameters: {
      'client_id': clientId,
      'redirect_uri': ?redirectUri,
      'response_type': 'code',
      'scope': scopes.join(' '),
      'state': ?state,
      if (offline) 'access_type': 'offline',
      'prompt': ?prompt,
      if (includeGrantedScopes) 'include_granted_scopes': 'true',
      'login_hint': ?loginHint,
      if (codeChallenge != null) ...{
        'code_challenge': codeChallenge,
        'code_challenge_method': 'S256',
      },
    },
  );

  /// Exchanges the authorization [code] of the callback for a token.
  Future<GoogleToken> exchangeCode(String code, {String? codeVerifier}) =>
      _token('Exchange the authorization code', {
        'grant_type': 'authorization_code',
        'code': code,
        'redirect_uri': ?redirectUri,
        'code_verifier': ?codeVerifier,
      });

  /// A new access token for [token], keeping its refresh token when Google
  /// does not send a new one. [GoogleException] with reason `invalid_grant`
  /// when the user revoked access or the refresh token expired. Calls at the
  /// same time for one refresh token share one request to Google, in this
  /// isolate.
  Future<GoogleToken> refresh(GoogleToken token) async {
    final refreshToken = token.refreshToken;
    if (refreshToken == null) {
      throw const GoogleException(
        'Refresh the access token: it has no refresh token (ask for offline '
        'access)',
        status: 0,
        reason: 'no_refresh_token',
      );
    }
    if (_revoked[refreshToken] case final GoogleException revoked) {
      throw revoked;
    }
    final refreshing = _refreshing[refreshToken] ??= SharedResult.detached(
      () => _token('Refresh the access token', {
        'grant_type': 'refresh_token',
        'refresh_token': refreshToken,
      }),
      name: 'google token',
    );
    final GoogleToken fresh;
    try {
      fresh = await refreshing.value;
    } on GoogleException catch (error) {
      if (error.reason == 'invalid_grant') {
        // Revoked or expired: the user must consent again, which brings a
        // new refresh token. Remembered here, on the client every
        // UserCredentials shares, so a token loaded afresh for each request
        // does not ask Google again each time.
        if (_revoked.length >= maxRevoked) {
          _revoked.remove(_revoked.keys.first);
        }
        _revoked[refreshToken] = error;
      }
      rethrow;
    } finally {
      if (identical(_refreshing[refreshToken], refreshing)) {
        // Not kept, whether it failed or not.
        _refreshing.remove(refreshToken);
      }
    }
    return token.renewedBy(fresh);
  }

  /// The refreshes in flight, by refresh token: credentials made for each
  /// request (`Google.calendarFor`) share nothing else.
  final Map<String, SharedResult<GoogleToken>> _refreshing = {};

  /// Refresh tokens Google answered `invalid_grant` for, on this isolate.
  final Map<String, GoogleException> _revoked = {};

  /// How many revoked refresh tokens are remembered.
  static const int maxRevoked = 1000;

  /// Whether [token]'s refresh token is known to be revoked.
  bool isRevoked(GoogleToken token) => _revoked.containsKey(token.refreshToken);

  /// Revokes [token] (its refresh token when it has one, which also ends
  /// its access tokens). One that has expired or that the user has revoked
  /// already is fine.
  Future<void> revoke(GoogleToken token) async {
    final response = await _http.factory
        .request()
        .timeout(timeout)
        .post(
          revocationEndpoint,
          form: {'token': token.refreshToken ?? token.accessToken},
        );
    if (!response.successful) {
      final error = GoogleException.from('Revoke the token', response);
      if (error.status != 400 || error.reason != 'invalid_token') {
        throw error;
      }
    }
  }

  Future<GoogleToken> _token(String action, Map<String, String> form) async {
    final response = await _http.factory
        .request()
        .acceptJson()
        .timeout(timeout)
        .post(
          tokenEndpoint,
          form: {...form, 'client_id': clientId, 'client_secret': clientSecret},
        );
    if (!response.successful) {
      throw GoogleException.from(action, response);
    }
    return GoogleToken.fromResponse(response.jsonMap());
  }
}

/// Scopes the clients of this package use.
abstract final class GoogleScopes {
  /// Read and write every calendar of the user.
  static const String calendar = 'https://www.googleapis.com/auth/calendar';

  /// Events only, on calendars the user can edit.
  static const String calendarEvents =
      'https://www.googleapis.com/auth/calendar.events';

  /// Read access to calendars.
  static const String calendarReadonly =
      'https://www.googleapis.com/auth/calendar.readonly';

  /// OpenID Connect sign-in.
  static const String openid = 'openid';

  /// The user's email address.
  static const String email = 'https://www.googleapis.com/auth/userinfo.email';

  /// The user's basic profile.
  static const String profile =
      'https://www.googleapis.com/auth/userinfo.profile';
}
