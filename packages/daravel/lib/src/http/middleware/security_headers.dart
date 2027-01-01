import 'package:meta/meta.dart';

import '../csp.dart';
import '../headers.dart';
import '../middleware.dart';
import '../middleware_chain.dart';
import '../request.dart';
import '../response.dart';

/// Conservative security headers for API responses (BLUEPRINT_V2 §9.2).
/// Headers already set by the handler are preserved.
final class SecurityHeadersMiddleware implements MiddlewareStep {
  /// Adds `X-Content-Type-Options`, `X-Frame-Options`, `Referrer-Policy`
  /// and, over HTTPS, `Strict-Transport-Security`; with
  /// [contentSecurityPolicy], also `Content-Security-Policy` on HTML
  /// responses.
  const SecurityHeadersMiddleware({
    this.frameOptions = 'DENY',
    this.referrerPolicy = 'strict-origin-when-cross-origin',
    this.hstsMaxAge = const Duration(days: 365),
    this.noStoreWhenAuthenticated = true,
    this.contentSecurityPolicy,
  });

  /// The default of [referrerPolicy].
  static const String _referrerPolicy = 'strict-origin-when-cross-origin';

  /// `X-Frame-Options` applied to HTML responses.
  final String frameOptions;

  /// The `Referrer-Policy` value.
  final String referrerPolicy;

  /// `Strict-Transport-Security` max-age, sent only on HTTPS requests.
  final Duration hstsMaxAge;

  /// Adds `Cache-Control: no-store` when an `Authorization` header is present.
  final bool noStoreWhenAuthenticated;

  /// The `Content-Security-Policy` (or, with `Csp(reportOnly: true)`,
  /// `Content-Security-Policy-Report-Only`) of HTML responses; `null`, the
  /// default, sends none. A policy that lists `Csp.nonce` is sent with the
  /// request's [Request.cspNonce], so the inline scripts and styles of the
  /// page that carry it run. A handler that sets the header itself keeps
  /// its own.
  final Csp? contentSecurityPolicy;

  @override
  Future<Response> handle(Request request, Next next) =>
      runStep(this, request, next);

  @internal
  @override
  Response? before(Request request) => null;

  @internal
  @override
  Response after(Request request, Response response) {
    final given = response.headers;
    var headers = _add(response, given, 'x-content-type-options', 'nosniff');
    headers = _add(
      response,
      headers,
      'referrer-policy',
      referrerPolicy,
      isOurs: identical(referrerPolicy, _referrerPolicy),
    );
    final contentType = headers.contentType;
    if (contentType != null &&
        contentType != 'application/json' &&
        contentType.toLowerCase().contains('text/html')) {
      headers = _add(
        response,
        headers,
        'x-frame-options',
        frameOptions,
        isOurs: false,
      );
      final csp = contentSecurityPolicy;
      if (csp != null && headers.valuesOfLower(csp.headerName) == null) {
        headers = _add(
          response,
          headers,
          csp.headerName,
          csp.render(nonce: csp.usesNonce ? request.cspNonce : null),
          isOurs: false,
        );
      }
    }
    if (request.isSecure) {
      headers = _add(
        response,
        headers,
        'strict-transport-security',
        'max-age=${hstsMaxAge.inSeconds}; includeSubDomains',
      );
    }
    if (noStoreWhenAuthenticated && request.headers.has('authorization')) {
      headers = _add(response, headers, 'cache-control', 'no-store');
    }
    return identical(headers, given)
        ? response
        : response.withOwnHeaders(headers);
  }

  /// [headers] with [name] where it is not there yet: changed in place in a
  /// [response] of the framework's own. Any other gets a copy, once, for the
  /// first that is missing. The [value] is checked unless it [isOurs].
  @pragma('vm:prefer-inline')
  static Headers _add(
    Response response,
    Headers headers,
    String name,
    String value, {
    bool isOurs = true,
  }) {
    final isShared = !response.isOwn && identical(headers, response.headers);
    if (isOurs && !isShared) {
      return headers..setOwnIfAbsent(name, value);
    }
    if (headers.valuesOfLower(name) != null) {
      return headers;
    }
    final changed = isShared ? headers.copy() : headers;
    return isOurs
        ? (changed..setOwn(name, value))
        : (changed..set(name, value));
  }
}
