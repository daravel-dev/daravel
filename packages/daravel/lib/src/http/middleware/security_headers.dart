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
    final current = response.headers;
    // Copied for the first header that is missing, once for all of them;
    // changed in place in a response of the framework's own.
    Headers? changed;
    void setIfAbsent(String name, String value, {bool isOwn = false}) {
      if (current.valuesOfLower(name) != null) {
        return;
      }
      final headers = changed ??= response.isOwn ? current : current.copy();
      isOwn ? headers.setOwn(name, value) : headers.set(name, value);
    }

    setIfAbsent('x-content-type-options', 'nosniff', isOwn: true);
    setIfAbsent(
      'referrer-policy',
      referrerPolicy,
      isOwn: identical(referrerPolicy, _referrerPolicy),
    );
    final contentType = current.contentType;
    if (contentType != null &&
        contentType != 'application/json' &&
        contentType.toLowerCase().contains('text/html')) {
      setIfAbsent('x-frame-options', frameOptions);
      final csp = contentSecurityPolicy;
      if (csp != null) {
        setIfAbsent(
          csp.headerName,
          csp.render(nonce: csp.usesNonce ? request.cspNonce : null),
        );
      }
    }
    if (request.isSecure) {
      setIfAbsent(
        'strict-transport-security',
        'max-age=${hstsMaxAge.inSeconds}; includeSubDomains',
        isOwn: true,
      );
    }
    if (noStoreWhenAuthenticated && request.headers.has('authorization')) {
      setIfAbsent('cache-control', 'no-store', isOwn: true);
    }
    final headers = changed;
    return headers == null || identical(headers, current)
        ? response
        : response.withOwnHeaders(headers);
  }
}
