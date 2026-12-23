import 'dart:async';

import 'package:daravel/daravel.dart' show SharedResult;

import 'client.dart';
import 'oauth.dart';
import 'service_account.dart';
import 'token.dart';

/// Where a Google client gets its access token.
abstract interface class GoogleCredentials {
  /// A plain access token, used as it is (a caller that refreshes on its
  /// own, as google/apiclient's middleware does in Laravel).
  const factory GoogleCredentials.token(String accessToken) = _StaticToken;

  /// A valid access token, refreshed first when needed.
  Future<String> accessToken();
}

final class _StaticToken implements GoogleCredentials {
  const _StaticToken(this._token);

  final String _token;

  @override
  Future<String> accessToken() async => _token;
}

/// A user's token, refreshed with [oauth] a minute before it expires.
/// [onRefresh] receives each new token, to store it (in google/apiclient's
/// JSON: [GoogleToken.encode]); calls at the same time share one refresh.
final class UserCredentials implements GoogleCredentials {
  /// A user's OAuth token, refreshed through [oauth] when it expires.
  UserCredentials(this._token, {required this.oauth, this.onRefresh});

  GoogleToken _token;

  /// The OAuth client refreshing the token.
  final GoogleOAuth oauth;

  /// Called with each refreshed token, to store it.
  final FutureOr<void> Function(GoogleToken token)? onRefresh;

  /// The refresh in flight, shared by the requests and jobs that ask
  /// meanwhile (each in a zone of its own): a SharedResult, so its error
  /// reaches all of them.
  SharedResult<GoogleToken>? _refreshing;
  GoogleException? _revoked;

  /// The current token (the refreshed one after a refresh).
  GoogleToken get token => _token;

  /// Set once Google answered `invalid_grant`: the refresh token is
  /// revoked or expired, the user must consent again, and asking Google
  /// again on every call would only hammer its token endpoint. Cleared by
  /// [replace].
  GoogleException? get revoked => _revoked;

  /// Uses [token] from now on (after the user consented again). A refresh
  /// of the old token still in flight is ignored when it lands.
  void replace(GoogleToken token) {
    _token = token;
    _revoked = null;
    _generation++;
    _refreshing = null;
  }

  int _generation = 0;

  @override
  Future<String> accessToken() async {
    if (!_token.expired()) {
      return _token.accessToken;
    }
    if (_revoked case final GoogleException error) {
      throw error;
    }
    final generation = _generation;
    final refreshing = _refreshing ??= SharedResult(() async {
      try {
        final GoogleToken fresh;
        try {
          fresh = await oauth.refresh(_token);
        } on GoogleException catch (error) {
          if (error.reason == 'invalid_grant' && generation == _generation) {
            _revoked = error;
          }
          rethrow;
        }
        if (generation != _generation) {
          // replace() ran meanwhile: the token it installed wins.
          return _token;
        }
        // Stored first: if the store fails, the token in memory stays the
        // old one, so the next call refreshes and stores again instead of
        // serving a token the database never saw (and, had Google rotated
        // the refresh token, one the next process could not refresh).
        await onRefresh?.call(fresh);
        if (generation == _generation) {
          _token = fresh;
        }
        return _token;
      } finally {
        if (generation == _generation) {
          _refreshing = null;
        }
      }
    });
    return (await refreshing.value).accessToken;
  }
}

/// The [ServiceAccountCredentials] of this isolate by scopes and subject,
/// so repeated `Google.serviceCalendar()` calls share one token (and one
/// in-flight fetch) instead of signing an assertion and calling Google's
/// token endpoint each. Per isolate: worker isolates share no memory, so
/// each holds its own token, like a PHP-FPM worker's APCu cache. Past
/// [maxCredentials] the credentials unused for the longest are dropped, and
/// fetch a token again when they are asked for.
final class ServiceAccountCredentialsCache {
  /// Caches the access tokens of [account] by scopes and subject.
  ServiceAccountCredentialsCache(this.account);

  /// How many credentials are held at most.
  static const int maxCredentials = 1000;

  /// The service account.
  final GoogleServiceAccount account;

  /// In the order of their last use.
  final Map<String, ServiceAccountCredentials> _credentials = {};

  /// Credentials held for this isolate.
  int get size => _credentials.length;

  /// The credentials for the given scopes, acting as a user when given.
  ServiceAccountCredentials of({
    required List<String> scopes,
    String? subject,
  }) {
    final key = '${subject ?? ''}|${(List.of(scopes)..sort()).join(' ')}';
    final credentials =
        _credentials.remove(key) ??
        ServiceAccountCredentials(account, scopes: scopes, subject: subject);
    if (_credentials.length >= maxCredentials) {
      _credentials.remove(_credentials.keys.first);
    }
    return _credentials[key] = credentials;
  }
}

/// A service account's token for [scopes] (acting as [subject] when
/// given), fetched when first needed and again a minute before it expires;
/// calls at the same time share one fetch.
final class ServiceAccountCredentials implements GoogleCredentials {
  /// The service [account] with [scopes], acting as [subject] when set
  /// (domain-wide delegation).
  ServiceAccountCredentials(this.account, {required this.scopes, this.subject});

  /// The service account.
  final GoogleServiceAccount account;

  /// The OAuth scopes asked for.
  final List<String> scopes;

  /// The Workspace user acted as, or null.
  final String? subject;
  GoogleToken? _token;

  /// The fetch in flight, shared by the callers meanwhile (each in a zone
  /// of its own): a SharedResult, so its error reaches all of them.
  SharedResult<GoogleToken>? _fetching;

  @override
  Future<String> accessToken() async {
    final current = _token;
    if (current != null && !current.expired()) {
      return current.accessToken;
    }
    final fetching = _fetching ??= SharedResult.detached(() async {
      try {
        return _token = await account.token(scopes: scopes, subject: subject);
      } finally {
        _fetching = null;
      }
    }, name: 'google token');
    return (await fetching.value).accessToken;
  }
}
