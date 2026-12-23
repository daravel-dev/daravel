// The same bytes on a raw socket to the same application, served by dart:io
// and by the native core, and what each made of them.
// ignore_for_file: experimental_member_use
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';
import 'package:daravel_native/native_core.dart';

import 'backend.dart';

/// One request as the application got it.
final class Got {
  Got(Request request, int listenerPort)
    : method = request.originalMethod,
      protocol = request.protocolVersion,
      // A request without a `Host` has the address of the listener, whose
      // port is another for each engine.
      uri = '${request.uri}'.replaceFirst(
        '127.0.0.1:$listenerPort',
        'LISTENER',
      ),
      path = request.uri.path,
      query = request.uri.query,
      headers = {
        for (final MapEntry(:key, :value) in request.headers.entries)
          key: List.of(value),
      };

  final String method, protocol, uri, path, query;

  /// Each name with its values in order. dart:io keeps its names in a hash
  /// map, so their order among each other is compared with what was sent
  /// (for the core), not between the engines.
  final Map<String, List<String>> headers;

  /// The body, once it is whole.
  String? body;

  /// Why the body did not come whole. With neither, it is waited for.
  String? broken;

  bool get isWhole => body != null;

  @override
  String toString() =>
      '$method $uri $protocol $headers '
      '${isWhole
          ? 'body ${jsonEncode(body)}'
          : broken != null
          ? 'broken body ($broken)'
          : 'waits for its body'}';
}

/// One answer on the wire.
final class Answer {
  Answer(
    this.version,
    this.status,
    this.headers,
    this.body, {
    this.isCutOff = false,
  });

  /// `1.0` or `1.1`; empty for bytes that are no answer.
  final String version;
  final int status;
  final Map<String, List<String>> headers;
  final String body;

  /// Whether the connection ended inside it.
  final bool isCutOff;

  bool get closes => headers['connection']?.contains('close') ?? false;

  /// Whether the engine in Dart refused what the parser of the core had let
  /// through: it says what was wrong, the parser only `Bad Request`.
  bool get isEngineRefusal =>
      status == 400 && body.contains('"message":"Malformed request');

  @override
  String toString() =>
      '$status $version${closes ? ' (close)' : ''}'
      '${isCutOff ? ' (cut off)' : ''} $body';
}

/// What came of one connection.
final class Seen {
  Seen(this.got, this.answers, this.wire, {required this.closed});

  final List<Got> got;
  final List<Answer> answers;

  /// What the server sent, byte for byte.
  final List<int> wire;

  /// Whether the server had closed the connection when nothing more came.
  final bool closed;

  @override
  String toString() => [
    for (final (i, one) in got.indexed) '  application got ${i + 1}: $one',
    if (got.isEmpty) '  application got nothing',
    for (final (i, one) in answers.indexed) '  answer ${i + 1}: $one',
    if (answers.isEmpty) '  no answer',
    '  then ${closed ? 'closed' : 'open'}',
  ].join('\n');
}

/// Limits low enough that a request at each of them is cut at every byte.
const int maxHeadBytes = 400, maxLineBytes = 160, maxFields = 12, maxBody = 48;

/// The application on one engine.
final class Side {
  Side._(this.name, this._app, this._server);

  final String name;
  final Application _app;
  final ServerEngine _server;

  /// What the application got, by the address the client came from.
  final Map<String, List<Got>> _got = {};
  final Map<String, void Function()> _moved = {};

  static Future<Side> start({
    required bool core,
    int? headBytes = maxHeadBytes,
    int? lineBytes = maxLineBytes,
    int? fields = maxFields,
    int? body = maxBody,
  }) async {
    late final Side side;
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withNativeEngine()
        .withEnv({
          'APP_ENV': 'testing',
          'DB_DATABASE': ':memory:',
          'DARAVEL_ENGINE': core ? 'native' : 'io',
          'HTTP_NATIVE_BACKEND': 'core',
        })
        .withLogLevel(LogLevel.critical)
        .withMiddleware(
          (m) => m.use([
            FunctionalMiddleware((request, next) => side._take(request, next)),
          ]),
        )
        .withRouting(
          apiPrefix: '',
          api: (router) => router.ws('/ws', (socket, request) async {
            await for (final message in socket) {
              socket.add('echo $message');
            }
          }),
        )
        .create();
    await app.boot();
    final server = ServerEngine(
      app,
      ServeOptions(
        host: '127.0.0.1',
        port: 0,
        handleSignals: false,
        engine: core ? 'native' : 'io',
        maxHeaderBytes: headBytes,
        maxHeaderLineBytes: lineBytes,
        maxHeaders: fields,
        maxBodyBytes: body,
        drainGrace: Duration.zero,
        shutdownTimeout: const Duration(seconds: 1),
      ),
      kernel: app.kernel,
      logger: Logger(handlers: [MemoryHandler()]),
    );
    await server.start();
    // Never dart:io against itself, nor against relic.
    if (server.engineName != (core ? 'native' : 'io') ||
        (core && NativeCore.instance?.http == null)) {
      throw StateError('Served by ${server.engineName}, not the native core.');
    }
    return side = Side._(core ? 'core' : 'dart:io', app, server);
  }

  Future<void> stop() async {
    await _server.stop(force: true);
    await _app.shutdown();
  }

  Future<Response> _take(Request request, Next next) async {
    final got = Got(request, _server.port!);
    final from = request.remoteAddress;
    (_got[from] ??= []).add(got);
    _moved[from]?.call();
    final path = request.uri.path;
    if (path != '/ignore') {
      try {
        got.body = latin1.decode(await request.bytes());
        // An application that works on what it read; `/now` answers in the
        // turn in which the body ended.
        if (path != '/now') await Future<void>.delayed(Duration.zero);
      } on Object catch (error) {
        got.broken = error is PayloadTooLargeHttpException
            ? 'too large'
            : '${error.runtimeType}';
        rethrow;
      } finally {
        _moved[from]?.call();
      }
    } else {
      got.body = '(not read)';
    }
    if (path == '/ws') return next(request);
    final headers = {'x-app': request.method};
    return switch (path) {
      '/204' => Response.noContent(headers: headers),
      '/304' => Response(status: 304, headers: Headers(headers)),
      '/100' || '/103' || '/199' => Response(
        status: int.parse(path.substring(1)),
        headers: Headers(headers),
      ),
      '/103-text' => Response.text('ok', status: 103, headers: headers),
      '/500' => throw StateError('for the test'),
      '/stream' => Response.stream(
        Stream.fromIterable([utf8.encode('str'), utf8.encode('eam')]),
        contentType: 'text/plain',
        headers: headers,
      ),
      _ => Response.text('ok ${got.path}', headers: headers),
    };
  }

  static int _clients = 0;

  /// How many connections these tests opened.
  static int get connections => _clients;

  /// Writes [parts] one after the other on a connection of its own, and
  /// waits until the server closes it or nothing happened for [quiet]. A
  /// part after [untilQuiet] parts waits for that quiet first.
  Future<Seen> talk(
    List<List<int>> parts, {
    Duration quiet = const Duration(milliseconds: 60),
    int? untilQuiet,
  }) async {
    if (_clients >= _mostOnSharedNetwork) needsOwnNetwork();
    // An address of its own: what the application got is told apart also
    // where nothing in the request can say whose it is.
    final n = _clients = (_clients + 1) % (200 << 16);
    final from = '127.${20 + (n >> 16)}.${(n >> 8) & 255}.${n & 255}';
    final socket = await Socket.connect(
      '127.0.0.1',
      _server.port!,
      sourceAddress: from,
    );
    socket.setOption(SocketOption.tcpNoDelay, true);
    final bytes = BytesBuilder(copy: false);
    final closed = Completer<void>();
    var moves = 0;
    void end() {
      if (!closed.isCompleted) closed.complete();
    }

    _moved[from] = () => moves++;
    socket.done.ignore();
    socket.listen(
      (data) {
        moves++;
        bytes.add(data);
      },
      onError: (Object _) => end(),
      onDone: end,
    );
    Future<void> settle() async {
      while (!closed.isCompleted) {
        final before = moves;
        await Future.any([closed.future, Future<void>.delayed(quiet)]);
        if (moves == before) return;
      }
    }

    for (final (i, part) in parts.indexed) {
      if (i > 0) {
        if (untilQuiet == i) {
          await settle();
        } else {
          // Long enough for the server to read what came before.
          await Future<void>.delayed(const Duration(milliseconds: 3));
        }
      }
      if (closed.isCompleted) break;
      try {
        socket.add(part);
        await socket.flush();
      } on Object {
        break; // Refused already.
      }
    }
    await settle();
    final wasClosed = closed.isCompleted;
    final got = _got.remove(from) ?? const [];
    _moved.remove(from);
    socket.destroy();
    final wire = bytes.takeBytes();
    return Seen(
      got,
      readAnswers(wire, [for (final one in got) one.method]),
      wire,
      closed: wasClosed,
    );
  }
}

/// The answers in [bytes], as a strict client reads them that sent requests
/// with these [methods].
List<Answer> readAnswers(Uint8List bytes, List<String> methods) {
  final text = latin1.decode(bytes);
  final answers = <Answer>[];
  var at = 0, requests = 0;
  while (at < text.length) {
    final end = text.indexOf('\r\n\r\n', at);
    final line = RegExp(r'HTTP/(1\.[01]) (\d{3}) ').matchAsPrefix(text, at);
    if (end < 0 || line == null) {
      answers.add(
        Answer('', 0, const {}, 'not an answer: ${text.substring(at)}'),
      );
      break;
    }
    final headers = <String, List<String>>{};
    for (final field in text.substring(at, end).split('\r\n').skip(1)) {
      final colon = field.indexOf(':');
      (headers[field.substring(0, colon).toLowerCase()] ??= []).add(
        field.substring(colon + 1).trim(),
      );
    }
    final status = int.parse(line[2]!);
    at = end + 4;
    final String body;
    var isCutOff = false;
    if (status == 101) {
      body = text.substring(at);
      at = text.length;
    } else if (status < 200 ||
        status == 204 ||
        status == 304 ||
        methods.elementAtOrNull(requests) == 'HEAD') {
      body = '';
    } else if (headers['content-length'] case [final length]) {
      final to = at + int.parse(length);
      if (to > text.length) {
        // To a HEAD that was refused, or cut off.
        body = text.substring(at);
        at = text.length;
        isCutOff = true;
      } else {
        body = text.substring(at, to);
        at = to;
      }
    } else if (headers['transfer-encoding'] case ['chunked']) {
      final all = StringBuffer();
      while (true) {
        final lineEnd = text.indexOf('\r\n', at);
        final size = lineEnd < 0
            ? null
            : int.tryParse(text.substring(at, lineEnd), radix: 16);
        if (size == null || lineEnd + 4 + size > text.length) {
          isCutOff = true;
          at = text.length;
          break;
        }
        all.write(text.substring(lineEnd + 2, lineEnd + 2 + size));
        at = lineEnd + 4 + size;
        if (size == 0) break;
      }
      body = '$all';
    } else {
      body = text.substring(at);
      at = text.length;
    }
    if (status >= 200) requests++;
    answers.add(Answer(line[1]!, status, headers, body, isCutOff: isCutOff));
  }
  return answers;
}

/// Why these tests cannot run here. Where CI asks for the core, a build
/// without its library is a failure, not a skip: the test would compare
/// nothing.
String? differentialUnavailable() {
  if (!Platform.isLinux) return 'needs the addresses 127.x.y.z of Linux';
  if (testCore() != null) return null;
  if (Platform.environment['HTTP_NATIVE_BACKEND'] == 'core') {
    throw StateError(
      'HTTP_NATIVE_BACKEND=core without the library of the core',
    );
  }
  return 'no library of the core';
}

/// What one file of these tests may open where other programs of the
/// machine use the network too.
const int _mostOnSharedNetwork = 2500;

/// Whether no way leads out of the network these tests see.
final bool _hasOwnNetwork = !File('/proc/net/route')
    .readAsLinesSync()
    .skip(1)
    .any((line) => line.split('\t').elementAtOrNull(1) == '00000000');

/// Throws where the network has a way out. A long run opens connections by
/// the hundred thousand; the kernel keeps each for minutes in a table
/// (nf_conntrack) that all programs of the machine share, and drops the
/// packets of the others once it is full.
void needsOwnNetwork() {
  if (_hasOwnNetwork) return;
  throw StateError(
    'So many connections need a network of their own. Run it as\n'
    "unshare -n -- bash -c 'ip link set lo up && exec \"\$@\"' own dart test …",
  );
}

/// [bytes] for a message: printable, one line for each line sent.
String shown(List<int> bytes) {
  final out = StringBuffer();
  for (final byte in bytes) {
    out.write(switch (byte) {
      13 => r'\r',
      10 => r'\n',
      9 => r'\t',
      92 => r'\\',
      < 32 || > 126 => '\\x${byte.toRadixString(16).padLeft(2, '0')}',
      _ => String.fromCharCode(byte),
    });
  }
  return '$out';
}
