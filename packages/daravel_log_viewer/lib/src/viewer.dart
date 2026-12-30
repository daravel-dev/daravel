import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;

import 'config.dart';
import 'reader.dart';
import 'security.dart';
import 'ui.dart';

/// `withLogViewer()` on the application builder.
extension LogViewerApplicationBuilder on ApplicationBuilder {
  /// Serves the log viewer at [path] (`LOG_VIEWER_PATH`, `/log-viewer`).
  ///
  /// Who may open it, every route included (download, delete, tail):
  /// `APP_ENV=local` passes; otherwise [LogViewer.auth] when set, else the
  /// `viewLogViewer` gate (opcodesio/log-viewer's `LogViewer::auth` and
  /// gate); anything else is a 403, `APP_ENV=testing` too. [middleware]
  /// only runs before that decision: without it, the `web` group when the
  /// application registers it, else none; middleware the application does
  /// not register is a ConfigException.
  ApplicationBuilder withLogViewer({String? path, List<Object>? middleware}) =>
      withConfig<LogViewerConfig>(LogViewerConfig.fromEnv)
          .withProviders([_LogViewerProvider(path, middleware)]);
}

final class _LogViewerProvider extends ServiceProvider {
  _LogViewerProvider(this.path, this.given);
  final String? path;
  final List<Object>? given;

  @override
  void boot(Container container) {
    final config = container.make<ConfigRepository>();
    LogViewer.routes(
      container.make<Router>(),
      path: path ?? config.get<String>('log_viewer.path', '/log-viewer'),
      middleware: DashboardGate.middleware(
        container.make<MiddlewareRegistry>(),
        given,
        setup: 'withLogViewer',
        authHint: 'LogViewer.auth',
      ),
    );
  }
}

/// The log viewer's routes and API.
abstract final class LogViewer {
  static FutureOr<bool> Function(Request request)? _authUsing;

  /// Who may use the viewer outside `APP_ENV=local`, before the
  /// `viewLogViewer` gate (opcodesio/log-viewer's `LogViewer::auth`); null
  /// forgets it. Kept per isolate: call it inside `createApp`, so that
  /// every worker isolate has it; an isolate without it asks the gate.
  static void auth(FutureOr<bool> Function(Request request)? callback) =>
      _authUsing = callback;

  /// Registers the page and its API under [path].
  static void routes(
    Router router, {
    String path = '/log-viewer',
    List<Object> middleware = const [],
  }) {
    final base = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    router.group((r) {
      r
          .get(
            base,
            (Request request) => _guard(
              request,
              () => DashboardGate.htmxFullPageLoad(request) ?? _page(base),
            ),
          )
          .name('log-viewer');
      r.get('$base/api/files', (Request request) => _guard(request, _files));
      r.get(
        '$base/api/entries',
        (Request request) => _guard(request, () => _entries(request)),
      );
      r.get(
        '$base/api/tail',
        (Request request) => _guard(request, () => _tail(request)),
      );
      r.get(
        '$base/api/download',
        (Request request) => _guard(request, () => _download(request)),
      );
      r.delete(
        '$base/api/files',
        (Request request) => _guard(request, () => _delete(request)),
      );
    }, middleware: middleware);
  }

  static LogViewerConfig get _config {
    final repository = Container.current.make<ConfigRepository>();
    return repository.hasSection<LogViewerConfig>()
        ? repository.section<LogViewerConfig>()
        : const LogViewerConfig();
  }

  /// The folder of the log files: `LOG_VIEWER_DIRECTORY`, else the
  /// logger's `LOG_PATH`, relative to the application.
  static String get directory {
    final configured = _config.directory;
    final logging = Container.current.make<ConfigRepository>();
    final path =
        configured ??
        (logging.hasSection<LoggingConfig>()
            ? logging.section<LoggingConfig>().path
            : 'storage/logs');
    return p.isAbsolute(path) ? path : p.join(App.instance.basePath, path);
  }

  static Future<Response> _guard(
    Request request,
    FutureOr<Response> Function() handler,
  ) async {
    final config = _config;
    if (!config.enabled) {
      throw NotFoundHttpException();
    }
    if (!await DashboardGate.allows(
      request,
      ability: 'viewLogViewer',
      name: 'Log viewer',
      callback: _authUsing,
    )) {
      throw const ForbiddenHttpException(
        'The log viewer is closed outside local: with sessions, sign in as '
        'a user the viewLogViewer gate allows; without, LogViewer.auth '
        'decides.',
      );
    }
    try {
      return await handler();
    } on LogFileRefused {
      throw NotFoundHttpException();
    } on FileSystemException catch (error) {
      // Rotated or deleted since it was found: as if it had not been there.
      if (error is PathNotFoundException || error.osError?.errorCode == 2) {
        throw NotFoundHttpException();
      }
      rethrow;
    }
  }

  static Response _page(String base) {
    final nonce = base64Url
        .encode(List<int>.generate(18, (_) => _random.nextInt(256)))
        .replaceAll('=', '');
    return Response.html(
      logViewerPage(base: base, nonce: nonce, config: _config),
      headers: {
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
        'referrer-policy': 'no-referrer',
        'x-frame-options': 'DENY',
        'content-security-policy':
            "default-src 'none'; script-src 'nonce-$nonce'; "
            "style-src 'nonce-$nonce'; connect-src 'self'; img-src data:; "
            "frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
      },
    );
  }

  static final math.Random _random = math.Random.secure();

  static Response _json(Object? data, {int status = 200}) => Response.json(
    data,
    status: status,
    headers: {'cache-control': 'no-store'},
  );

  static Response _files() {
    final config = _config;
    return _json({
      'files': [
        for (final file in PathGuard(directory).files())
          // One look, which never throws: it may be gone by now.
          if (file.statSync() case final stat
              when stat.type != FileSystemEntityType.notFound)
            {
              'name': p.basename(file.path),
              'size': stat.size,
              'modified': stat.modified.toUtc().toIso8601String(),
            },
      ],
      'allow_download': config.allowDownload,
      'allow_delete': config.allowDelete,
      'per_page': config.perPage,
    });
  }

  static File _file(Request request) {
    final guard = PathGuard(directory);
    final name = request.query['file'];
    if (name == null || name.isEmpty) {
      final newest = guard.files().firstOrNull;
      if (newest == null) {
        throw const LogFileRefused('');
      }
      return newest;
    }
    return guard.resolve(name);
  }

  static Future<Response> _entries(Request request) async {
    final config = _config;
    final file = _file(request);
    final masker = Masker(config.maskKeys);
    final perPage =
        (int.tryParse(request.query['per_page'] ?? '') ?? config.perPage).clamp(
          1,
          500,
        );
    final levels = {
      for (final level in (request.query['levels'] ?? '').split(','))
        if (level.trim().isNotEmpty) level.trim().toLowerCase(),
    };
    final search = request.query['search'];
    // The first page ends here, and the live tail goes on from here.
    final size = file.lengthSync();
    final page = await ReverseLogReader(file.path).page(
      before: int.tryParse(request.query['before'] ?? '') ?? size,
      limit: perPage,
      filter: LogFilter(levels: levels, search: search, masker: masker),
      maxScanBytes: config.maxScanBytes,
    );
    return _json({
      'file': p.basename(file.path),
      'size': size,
      'entries': [for (final entry in page.entries) masker.entry(entry)],
      'next': page.next,
      'scanned_bytes': page.scannedBytes,
    });
  }

  static Response _tail(Request request) {
    final file = _file(request);
    final masker = Masker(_config.maskKeys);
    // An EventSource that lost its connection asks for the same URL, and says
    // with this header what it had last.
    final from =
        int.tryParse(request.header('last-event-id') ?? '') ??
        int.tryParse(request.query['from'] ?? '') ??
        file.lengthSync();
    final levels = {
      for (final level in (request.query['levels'] ?? '').split(','))
        if (level.trim().isNotEmpty) level.trim().toLowerCase(),
    };
    final filter = LogFilter(
      levels: levels,
      search: request.query['search'],
      masker: masker,
    );
    return Response.sse(
      ReverseLogReader(file.path)
          .tail(from: from)
          .where(filter.matches)
          .map(
            (entry) => SseEvent(
              jsonEncode(masker.entry(entry)),
              event: 'entry',
              id: '${entry.offset + entry.length}',
            ),
          ),
      endStreamWith: null,
    );
  }

  static Future<Response> _download(Request request) async {
    if (!_config.allowDownload) {
      return _json({'message': 'Downloads are disabled.'}, status: 403);
    }
    final file = _file(request);
    final name = p.basename(file.path);
    // Opened before the answer begins: a file that is gone is a 404, and one
    // that takes its place later is another file. As long as it is now: what
    // is written to it meanwhile would be more than the length that was
    // announced, and break the download off.
    final handle = await file.open();
    var closed = false;
    Future<void> close() async {
      if (!closed) {
        closed = true;
        await handle.close();
      }
    }

    // Closed with the answer, when nobody has read its body: a client that
    // is gone, or a middleware that answers something else.
    request.defer(close);
    final int length;
    var sends = false;
    try {
      length = await handle.length();
      // Nobody reads the body of a HEAD.
      sends = request.originalMethod != 'HEAD';
    } finally {
      if (!sends) {
        await close();
      }
    }
    return Response.stream(
      sends ? _read(handle, length, close) : const Stream.empty(),
      contentType: 'text/plain; charset=utf-8',
      contentLength: length,
      headers: {
        'content-disposition': 'attachment; filename="$name"',
        'cache-control': 'no-store',
        'x-content-type-options': 'nosniff',
      },
    );
  }

  /// The first [length] bytes of [handle], and then [close].
  static Stream<List<int>> _read(
    RandomAccessFile handle,
    int length,
    Future<void> Function() close,
  ) async* {
    try {
      for (var left = length; left > 0;) {
        final chunk = await handle.read(math.min(left, 64 * 1024));
        if (chunk.isEmpty) {
          return;
        }
        left -= chunk.length;
        yield chunk;
      }
    } finally {
      await close();
    }
  }

  static Future<Response> _delete(Request request) async {
    if (!_config.allowDelete) {
      return _json({'message': 'Deleting log files is disabled.'}, status: 403);
    }
    // Named, always: without a name the others take the newest file.
    final file = PathGuard(directory).resolve(request.query['file'] ?? '');
    await file.delete();
    return Response(status: 204);
  }
}
