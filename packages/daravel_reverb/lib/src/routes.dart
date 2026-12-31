import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

import 'apps.dart';
import 'config.dart';
import 'report.dart';
import 'server.dart';
import 'ui.dart';

/// The `/reverb` dashboard (Blueprint #135 §3.6, R3b): a page and its JSON
/// API, with `reverb.*` route names.
///
/// Its numbers are a [ReverbReport] of `/metrics`: this process's own
/// ([AppMetrics.render], every isolate merged), or, with
/// `REVERB_METRICS_URL`, those of the `reverb:start` server it names.
///
/// Every request is authorized after the route middleware, the way the
/// Horizon dashboard is ([DashboardGate]): `APP_ENV=local` passes;
/// otherwise the [auth] callback decides, or without one the `viewReverb`
/// gate; anything else is a 403 (`APP_ENV=testing` too). Middleware is
/// never taken as authorization. No secret is ever sent.
abstract final class ReverbDashboard {
  static FutureOr<bool> Function(Request request)? _authUsing;

  /// Who may see the dashboard outside `APP_ENV=local`, before the
  /// `viewReverb` gate; null forgets it. Kept per isolate: call it inside
  /// `createApp`, so that every worker isolate has it; an isolate without
  /// it asks the gate.
  static void auth(FutureOr<bool> Function(Request request)? callback) =>
      _authUsing = callback;

  /// Registers the page and the API under [path] behind [middleware].
  static void routes(
    Router router, {
    required String path,
    List<Object> middleware = const [],
  }) {
    Future<Response> guard(FutureOr<Object?> Function(Request r) body) =>
        _guard(body);
    final prefix = path == '/' ? '' : path;
    final api = '$prefix/api';
    router.group((r) {
      r
        ..get(
          '$api/stats',
          (Request q) => guard((_) => _stats()),
        ).name('reverb.stats')
        ..get(
          '$api/apps',
          (Request q) => guard((_) => apps()),
        ).name('reverb.apps')
        ..get(
          '$api/stream',
          (Request q) => guard(_stream),
        ).name('reverb.stream')
        ..post(
          '$api/restart',
          (Request q) => guard(_restart),
        ).name('reverb.restart')
        ..get(
          path,
          (Request q) => guard(
            (r) =>
                DashboardGate.htmxFullPageLoad(r) ??
                _page(prefix, reverbTabs.first),
          ),
        ).name('reverb.index')
        ..get(
          '$prefix/{view}',
          (Request q) => guard(
            (r) =>
                DashboardGate.htmxFullPageLoad(r) ??
                _page(prefix, r.param<String>('view')),
          ),
        ).whereIn('view', reverbTabs).name('reverb.view');
    }, middleware: middleware);
  }

  static final Random _random = Random.secure();

  static Container get _container => Container.current;

  /// How long the dashboard waits for `REVERB_METRICS_URL`.
  static const Duration metricsTimeout = Duration(seconds: 2);

  /// The most bytes of `REVERB_METRICS_URL` it keeps: far above the series
  /// of a server with thousands of applications.
  static const int _maxMetrics = 16 << 20;

  /// The report the dashboard shows: of `REVERB_METRICS_URL` when set,
  /// else of this process. A server that cannot be read is a
  /// [MetricsUnreachable], whose message names neither the URL nor the
  /// token.
  ///
  /// Read at most once a second per application ([Clock] time), however
  /// many pages and streams ask: one request to `REVERB_METRICS_URL` a
  /// second, not one per open tab. A failure is kept for that second too,
  /// and a read in progress is shared.
  static Future<ReverbReport> report() async {
    final app = _container.make<Application>();
    final now = Clock.now();
    var sample = _samples[app];
    if (sample == null ||
        now.difference(sample.at) >= const Duration(seconds: 1)) {
      // Shared by requests: a SharedResult, so a failure reaches each
      // request in its own zone (a failing future shared across request
      // zones would leave the others hanging).
      final container = app.container;
      sample = (
        at: now,
        result: SharedResult.detached(
          () => _read(container),
          name: 'reverb report',
        ),
      );
      _samples[app] = sample;
    }
    return sample.result.value;
  }

  static final Expando<({DateTime at, SharedResult<ReverbReport> result})>
  _samples = Expando('reverb dashboard sample');

  static Future<ReverbReport> _read(Container container) async {
    final config = container.make<ConfigRepository>();
    final url = config.section<ReverbConfig>().metricsUrl;
    if (url == null || url.isEmpty) {
      return ReverbReport.parse(await container.make<AppMetrics>().render());
    }
    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw const MetricsUnreachable('REVERB_METRICS_URL is not http(s)');
    }
    final token = config.section<MetricsConfig>().token;
    // dart:io directly, redirects not followed: the token goes to the
    // host named, and to no other one a redirect points at.
    final client = HttpClient()..connectionTimeout = metricsTimeout;
    // One deadline for the connection, the head and the whole body.
    final elapsed = Stopwatch()..start();
    Duration left() {
      final left = metricsTimeout - elapsed.elapsed;
      return left > Duration.zero ? left : Duration.zero;
    }

    final String body;
    try {
      final request = await client.getUrl(uri).timeout(left());
      request.followRedirects = false;
      if (token != null && token.isNotEmpty) {
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      }
      final response = await request.close().timeout(left());
      final status = response.statusCode;
      if (status < 200 || status >= 300) {
        throw MetricsUnreachable('REVERB_METRICS_URL answered $status');
      }
      final bytes = BytesBuilder(copy: false);
      await response
          .forEach((chunk) {
            bytes.add(chunk);
            if (bytes.length > _maxMetrics) {
              throw const MetricsUnreachable('REVERB_METRICS_URL is too long');
            }
          })
          .timeout(left());
      body = utf8.decode(bytes.takeBytes());
    } on MetricsUnreachable {
      rethrow;
    } on Object {
      throw const MetricsUnreachable('no answer from REVERB_METRICS_URL');
    } finally {
      client.close(force: true);
    }
    return ReverbReport.parse(body);
  }

  /// The most rows of the `reverb_apps` table [apps] lists.
  static const int _maxRows = 500;

  /// The applications of the provider the Pusher server asks, without
  /// their secrets: those of `REVERB_APP_*` and `REVERB_APPS`, or of the
  /// `reverb_apps` table. A row whose settings are refused is listed by its
  /// id and key with the reason (`refused`), and the others still are.
  /// `note` says when there are more, or when the provider is the
  /// application's own, which finds applications but cannot list them.
  static Future<Map<String, Object?>> apps() async {
    final config = _container.make<ConfigRepository>();
    final listed = config.section<ReverbConfig>().apps;
    final settings = config.section<BroadcastConfig>();
    Map<String, Object?> public(BroadcastApp app) => {
      ...app.toPublicMap(),
      if (settings.serves &&
          app.id == settings.appId &&
          !listed.any((other) => identical(other, app)))
        'settings': true,
    };
    final provider = _container.make<BroadcastManager>().server?.apps;
    if (provider is DatabaseAppProvider) {
      return _table(provider, public);
    }
    final served = switch (provider) {
      ListAppProvider(:final apps) => apps,
      SingleAppProvider(:final app) => [?app],
      null => const <BroadcastApp>[],
      _ => null,
    };
    return {
      'provider': served == null ? 'custom' : 'config',
      'apps': [...?served?.map(public)],
      if (served == null)
        'note': "The application's own provider cannot list its applications.",
    };
  }

  static Future<Map<String, Object?>> _table(
    DatabaseAppProvider provider,
    Map<String, Object?> Function(BroadcastApp app) public,
  ) async {
    final own = provider.settings;
    final rows = await provider.database
        .table(provider.table, connection: provider.connection)
        .orderBy('app_id')
        .limit(_maxRows + 1)
        .get();
    final listed = <Map<String, Object?>>[if (own != null) public(own)];
    for (final row in rows.take(_maxRows)) {
      final where = '${provider.table} row ${row['app_id']}';
      String refused;
      try {
        final app = ReverbConfig.appFromMap({
          for (final MapEntry(:key, :value) in row.entries)
            key:
                (key == 'allowed_origins' || key == 'rate_limiting') &&
                    value is String &&
                    value.isNotEmpty
                ? jsonDecode(value)
                : value,
        }, where);
        // A row with only the id, or the key, of the settings app is still
        // found by the other.
        if (app.id != own?.id || app.key != own?.key) {
          listed.add(app.toPublicMap());
        }
        continue;
      } on ConfigException catch (error) {
        refused = error.message;
      } on FormatException catch (error) {
        refused = '$where: a JSON column is not JSON: ${error.message}.';
      }
      listed.add({
        'id': '${row['app_id']}',
        'key': '${row['key']}',
        'refused': refused,
      });
    }
    return {
      'provider': 'database',
      'apps': listed,
      if (rows.length > _maxRows)
        'note': 'The first $_maxRows rows of the table; it has more.',
    };
  }

  /// The stats every second, with a random `retry:` (1 to 5 s) so clients
  /// do not all reconnect at once; it ends when the server drains.
  static Future<Object?> _stream(Request request) async =>
      Response.sse(() async* {
        yield SseEvent(
          'connected',
          event: 'hello',
          retry: Duration(milliseconds: 1000 + _random.nextInt(4001)),
        );
        while (true) {
          Object? stats;
          try {
            stats = (await report()).toJson();
          } on MetricsUnreachable catch (error) {
            stats = {'error': 'Metrics unreachable: ${error.reason}.'};
          }
          yield SseEvent({
            'stats': stats,
            'at': DateTime.now().millisecondsSinceEpoch,
          }, event: 'update');
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      }(), heartbeat: null);

  /// `GET /api/stats`: the report, or `503` with "Metrics unreachable"
  /// when `REVERB_METRICS_URL` cannot be read.
  static Future<Object?> _stats() async {
    try {
      return (await report()).toJson();
    } on MetricsUnreachable catch (error) {
      return Response.json(
        {'message': '$error'},
        status: 503,
        headers: const {'cache-control': 'no-store'},
      );
    }
  }

  /// `reverb:restart` from the page.
  static Future<Object?> _restart(Request request) async {
    final app = _container.make<Application>();
    if (!await requestReverbRestart(app)) {
      return Response.json({
        'message':
            'The queue has no signal store (QUEUE_SIGNAL_STORE): nothing '
            'to tell the servers through.',
      }, status: 409);
    }
    return {'restarting': true};
  }

  /// The page, with a fresh CSP nonce for its inline style and script;
  /// an unknown tab is a 404.
  static Response _page(String base, String tab) {
    if (!reverbTabs.contains(tab)) {
      throw NotFoundHttpException();
    }
    final nonce = base64Url
        .encode(List<int>.generate(18, (_) => _random.nextInt(256)))
        .replaceAll('=', '');
    return Response.html(
      reverbPage(base: base, nonce: nonce, tab: tab).render(),
      headers: {
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
        'referrer-policy': 'no-referrer',
        'x-frame-options': 'DENY',
        'x-robots-tag': 'noindex, nofollow',
        'content-security-policy':
            "default-src 'none'; script-src 'nonce-$nonce'; "
            "style-src 'nonce-$nonce'; connect-src 'self'; img-src data:; "
            "frame-ancestors 'none'; base-uri 'none'; form-action 'self'",
      },
    );
  }

  static Future<Response> _guard(
    FutureOr<Object?> Function(Request request) body,
  ) async {
    final request = _container.make<Request>();
    if (!await DashboardGate.allows(
      request,
      ability: 'viewReverb',
      name: 'Reverb dashboard',
      callback: _authUsing,
    )) {
      throw const ForbiddenHttpException(
        'The Reverb dashboard is closed outside local: with sessions, sign '
        'in as a user the viewReverb gate allows; without, '
        'ReverbDashboard.auth decides.',
      );
    }
    final result = await body(request);
    return switch (result) {
      final Response response => response,
      _ => Response.json(result, headers: const {'cache-control': 'no-store'}),
    };
  }
}

/// The dashboard could not read the metrics of `REVERB_METRICS_URL`.
final class MetricsUnreachable implements Exception {
  /// Why, without the URL or the token.
  const MetricsUnreachable(this.reason);

  /// Why.
  final String reason;

  @override
  String toString() => 'Metrics unreachable: $reason.';
}
