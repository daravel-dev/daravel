import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart' hide HttpException;
import 'package:daravel/daravel.dart' as daravel show HttpException;
import 'package:test/test.dart';

import 'support/engine.dart';
import 'support/raw_judge.dart';

/// Whoever goes on reading gets the whole answer that the handler gave, or can
/// see that it is not whole, whatever the client sends or still sends; nobody
/// waits longer than a documented limit, and an answer that broke stands in
/// the log once.
///
/// The cases are an answer, what the handler reads of the body, what the client
/// sends and how it ends. Some of them run, drawn with a seed that the name of
/// the test tells: `ANSWER_SEED=<n>` draws them again, `ANSWER_CASES=<n>` more
/// of them, and `ANSWER_CASES=all` runs each once. `ANSWER_ONLY=<text>` runs
/// those whose name holds the text.
void main() {
  final env = Platform.environment;
  final seed =
      int.tryParse(env['ANSWER_SEED'] ?? '') ?? Random().nextInt(1 << 20);
  final only = env['ANSWER_ONLY'];
  final all = _cases();
  final wanted = switch (env['ANSWER_CASES']) {
    _ when only != null => all.length,
    'all' => all.length,
    final n => int.tryParse(n ?? '') ?? 120,
  };
  final drawn =
      (only == null
              ? (all.toList()..shuffle(Random(seed)))
              : all.where((c) => '$c'.contains(only)))
          .take(wanted)
          .toList();

  test('an answer is whole, or seen not to be: ${drawn.length} of '
      '${all.length} cases, ANSWER_SEED=$seed', () async {
    final server = await _Server.start();
    final wrong = <String>[];
    final left = drawn.reversed.toList();
    Future<void> work() async {
      while (left.isNotEmpty) {
        final one = left.removeLast();
        if (await server.judge(one) case final said?) {
          wrong.add('$one: $said');
        }
      }
    }

    await Future.wait([for (var i = 0; i < 12; i++) work()]);
    wrong.addAll(await server.judgeLog());
    if (env['ANSWER_TELL'] != null) {
      server.tell(wrong);
    }
    expect(wrong, isEmpty, reason: 'ANSWER_SEED=$seed');
  }, timeout: const Timeout(Duration(minutes: 5)));
}

/// How a route answers.
enum _Answer {
  text,
  large,
  empty,
  noContent,
  notModified,
  stream,
  sized,
  streamLarge,
  file,
  range,
  events,
  gzip,
  missing,
  badMethod,
  tooLarge,
  expired,
  headers,
  late,
  throws,
  webSocket,
  shed,
  cut,
  cutBySocket,
  short,
  long;

  /// Whether what the handler gives stops before its end.
  bool get breaks => switch (this) {
    cut || cutBySocket || short || long => true,
    _ => false,
  };

  /// Whether a handler of ours gives it, which may read the body before.
  bool get reads => switch (this) {
    missing || badMethod || tooLarge || headers || webSocket || shed => false,
    _ => true,
  };
}

/// What a handler reads of the body before it answers.
enum _Reads { nothing, some, all }

/// What a client sends behind the head.
enum _Body {
  none,
  small,
  underDrain,
  atDrain,
  overDrain,
  mega,
  chunked,
  chunkedLarge,
  expectSent,
  expectHeld,
  slow,
  stalled,
  excess,
  pipelined,
  pipelinedLarge;

  /// Whether all that was announced comes, while the client is heard.
  bool get isWhole => switch (this) {
    expectHeld || slow || stalled => false,
    _ => true,
  };
}

/// What a client does with its side once it has sent all.
enum _Side { stays, closes, closesAtOnce }

final class _Case {
  const _Case(
    this.answer,
    this.reads,
    this.body,
    this.side, {
    this.method = 'POST',
    this.version = '1.1',
    this.readsLate = false,
  });

  final _Answer answer;
  final _Reads reads;
  final _Body body;
  final _Side side;
  final String method;
  final String version;
  final bool readsLate;

  /// Whether it is a GET: what nothing is sent with, where the route has one.
  bool get isGet =>
      answer == .webSocket ||
      method == 'POST' &&
          (body == .none || body == .pipelined) &&
          answer != .badMethod &&
          answer != .tooLarge;

  /// Whether the client broke off what it had announced.
  bool get isBrokenOff =>
      side == .closesAtOnce && body != .none ||
      side == .closes && !body.isWhole;

  /// What the native core, as it is published, may cut short by a reset: once
  /// the client has closed its side and the answer is with the system, it
  /// closes the connection, though a part of the body lies there unread.
  bool get isCutByCore =>
      side == .closes &&
      const <_Body>{
        .overDrain,
        .mega,
        .chunkedLarge,
        .expectSent,
        .pipelinedLarge,
      }.contains(body) &&
      const <_Answer>{.large, .streamLarge, .file, .range}.contains(answer);

  @override
  String toString() =>
      '$method/$version ${answer.name}, reads ${reads.name}, '
      'body ${body.name}, ${side.name}${readsLate ? ', reads late' : ''}';
}

List<_Case> _cases() => [
  for (final answer in _Answer.values)
    for (final body in _Body.values)
      for (final side in _Side.values)
        // Nothing to send is nothing to leave out.
        if (body != .none || side != .closesAtOnce)
          for (final reads in _Reads.values)
            if (reads == .nothing || answer.reads && body != .none)
              // It waits for the limit of the request, and is the same for all.
              if (reads != .all || body.isWhole || answer == .text)
                for (final late in const [false, true])
                  if (!late || body.isWhole && side == .stays)
                    _Case(answer, reads, body, side, readsLate: late),
  for (final answer in const <_Answer>[
    .text,
    .large,
    .empty,
    .stream,
    .sized,
    .streamLarge,
    .file,
    .range,
    .cut,
    .short,
  ])
    for (final side in const <_Side>[.stays, .closes])
      for (final body in const <_Body>[.none, .pipelined, .mega]) ...[
        _Case(answer, .nothing, body, side, method: 'HEAD'),
        _Case(answer, .nothing, body, side, version: '1.0'),
      ],
];

const int _largeSize = 300 << 10;
final Uint8List _large = Uint8List.fromList([
  for (var i = 0; i < _largeSize; i++) i * 7 + (i >> 8) & 0xff,
]);
final Uint8List _mega = Uint8List(600 << 10);

/// How long the server reads on behind its answer; less what it took to come.
const Duration _linger = Duration(milliseconds: 900);

final class _Server {
  _Server._(this._engine, this._busy, this._log);

  final ServerEngine _engine;

  /// One that has no place left: each answer is its own `503`.
  final ServerEngine _busy;
  final MemoryHandler _log;

  /// The answers that broke, with the id of their request, by case.
  static final Map<String, String> _given = {};
  int _number = 0;
  int _ran = 0;
  Duration _slowest = Duration.zero;
  String _slowestCase = '';
  final Map<String, _Case> _byNumber = {};

  static Future<_Server> start() async {
    _given.clear();
    final file = File(
      '${Directory.systemTemp.createTempSync('answers').path}/large.bin',
    )..writeAsBytesSync(_large);
    final hold = Completer<void>();
    final log = MemoryHandler();
    Future<ServerEngine> serve({int? maxInFlight}) async {
      final app = Application.configure(basePath: Directory.systemTemp.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.emergency)
          .withRouting(
            apiPrefix: '',
            api: (router) {
              router
                ..get('/hold', (_) => hold.future.then((_) => 'held'))
                ..get('/after', (_) => 'after')
                ..get('/only-get', (_) => 'got')
                ..post('/limited', (request) async {
                  await request.bytes();
                  return 'limited';
                }).bodyLimit(4)
                ..ws('/socket', (_, _) {});
              for (final answer in _Answer.values.where((a) => a.reads)) {
                Future<Response> handle(Request request) =>
                    _handle(request, answer, file);
                final post = router.post('/${answer.name}', handle);
                final get = router.get('/${answer.name}', handle);
                if (answer == .gzip) {
                  for (final route in [post, get]) {
                    route.middleware([const CompressResponseMiddleware()]);
                  }
                }
              }
            },
          )
          .create();
      await app.boot();
      addTearDown(app.shutdown);
      final engine = ServerEngine(
        app,
        ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
          maxInFlight: maxInFlight,
          maxHeaderLineBytes: 1000,
          // The one that is held has none.
          requestTimeout: maxInFlight == null
              ? const Duration(seconds: 5)
              : null,
        ),
        kernel: app.kernel,
        logger: Logger(minimumLevel: LogLevel.warning, handlers: [log]),
      );
      await engine.start();
      addTearDown(() => engine.stop(force: true));
      return engine;
    }

    final busy = await serve(maxInFlight: 1);
    unawaited(
      RawPeer.run(
        busy.port!,
        [Send(ascii.encode('GET /hold HTTP/1.1\r\nHost: x\r\n\r\n'))],
        isEnough: (_) => false,
        patience: const Duration(minutes: 4),
      ),
    );
    while (busy.inFlight == 0) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    addTearDown(() {
      hold.complete();
      file.parent.deleteSync(recursive: true);
    });
    return _Server._(await serve(), busy, log);
  }

  static Future<Response> _handle(
    Request request,
    _Answer answer,
    File file,
  ) async {
    switch (request.header('x-reads')) {
      case 'some':
        await for (final _ in request.bodyStream()) {
          break;
        }
      case 'all':
        await request.bytes();
    }
    Stream<List<int>> chunks(Object? error, {int parts = 3}) async* {
      for (var i = 0; i < parts; i++) {
        yield utf8.encode('part$i');
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      if (error != null) {
        throw error;
      }
    }

    if (answer.breaks) {
      _given[request.header('x-case')!] = request.id;
    }
    const type = 'text/plain';
    return switch (answer) {
      .text => Response.text('whole'),
      .large || .gzip => Response.bytes(_large, contentType: 'text/css'),
      .empty => Response(),
      .noContent => Response.noContent(),
      .notModified => Response(status: 304),
      .stream => Response.stream(chunks(null), contentType: type),
      .sized => Response.stream(
        chunks(null),
        contentType: type,
        contentLength: 15,
      ),
      .streamLarge => Response.stream(
        Stream.fromIterable([
          for (var at = 0; at < _largeSize; at += 50 << 10)
            Uint8List.sublistView(_large, at, min(at + (50 << 10), _largeSize)),
        ]),
        contentType: type,
      ),
      .file || .range => await Response.file(file, request: request),
      .events => Response.sse(
        Stream.fromIterable(const ['one', 'two', 'three']),
      ),
      .expired => throw const daravel.HttpException(419, 'Page Expired'),
      .late => throw const daravel.HttpException(408, 'Request Timeout'),
      .throws => throw StateError('thrown'),
      .cut => Response.stream(chunks(StateError('broke')), contentType: type),
      .cutBySocket => Response.stream(
        chunks(const SocketException('upstream broke')),
        contentType: type,
      ),
      .short => Response.stream(
        chunks(null),
        contentType: type,
        contentLength: 100,
      ),
      .long => Response.stream(
        chunks(null),
        contentType: type,
        contentLength: 8,
      ),
      _ => throw StateError('no route'),
    };
  }

  /// What the answer to [one] must be: its status, and its body where the
  /// handler said it.
  static (int, List<int>?) _expected(_Case one) => switch (one.answer) {
    .text => (200, utf8.encode('whole')),
    .large || .streamLarge || .file => (200, _large),
    // Only a GET may ask for a part, and a HEAD for what it would get.
    .range when one.isGet || one.method == 'HEAD' => (
      206,
      _large.sublist(100, 200001),
    ),
    .range => (200, _large),
    .gzip => (200, _large),
    .empty => (200, const []),
    .noContent => (204, const []),
    .notModified => (304, const []),
    .stream || .sized => (200, utf8.encode('part0part1part2')),
    .events => (200, null),
    .missing => (404, null),
    .badMethod => (405, null),
    .tooLarge => (
      one.body == .none || one.body == .pipelined ? 200 : 413,
      null,
    ),
    .expired => (419, null),
    .headers => (431, null),
    .late => (408, null),
    .throws => (500, null),
    .webSocket => (426, null),
    .shed => (503, null),
    .cut || .cutBySocket || .short || .long => (200, null),
  };

  /// Runs [one]; what is wrong with what came back, or `null`.
  Future<String?> judge(_Case one) async {
    final number = '${_number++}';
    _byNumber[number] = one;
    final path = switch (one.answer) {
      .missing => '/nowhere',
      .badMethod => '/only-get',
      .tooLarge => '/limited',
      .webSocket => '/socket',
      .headers || .shed => '/text',
      final answer => '/${answer.name}',
    };
    final method = one.isGet ? 'GET' : one.method;
    final (head, steps) = _sent(one.body);
    final request = ascii.encode(
      '$method $path HTTP/${one.version}\r\nHost: localhost\r\n'
      'Accept: application/json\r\nX-Case: $number\r\n'
      'X-Reads: ${one.reads.name}\r\n'
      '${one.answer == .range ? 'Range: bytes=100-200000\r\n' : ''}'
      '${one.answer == .gzip ? 'Accept-Encoding: gzip\r\n' : ''}'
      '${one.answer == .headers ? 'X-Long: ${'a' * 2000}\r\n' : ''}'
      '$head\r\n',
    );
    final isHead = method == 'HEAD';
    final pipelines = one.body == .pipelined || one.body == .pipelinedLarge;
    Told? first(Uint8List got, {bool isOver = false}) =>
        Told.read(got, 0, head: isHead, isOver: isOver);
    final heard = await RawPeer.run(
      (one.answer == .shed ? _busy : _engine).port!,
      [Send(request), if (one.side != .closesAtOnce) ...steps],
      closes: one.side != .stays,
      readsLate: one.readsLate,
      // Whoever was told that the connection ends waits for that.
      isEnough: (got) {
        final told = first(got);
        if (told == null || !told.isWhole || told.isLast) {
          return false;
        }
        return !pipelines ||
            (Told.read(got, told.next, head: false, isOver: false)?.isWhole ??
                false);
      },
    );
    _ran++;
    if (Platform.environment['ANSWER_TELL'] != null &&
        heard.took > const Duration(seconds: 3)) {
      stdout.writeln(
        '  slow: $one: ${heard.end.name} ${heard.took.inMilliseconds} ms',
      );
    }
    if (heard.took > _slowest) {
      _slowest = heard.took;
      _slowestCase = '$one';
    }
    final told = first(heard.bytes, isOver: heard.end == .closed);
    final seen = told == null
        ? 'nothing of ${heard.bytes.length} bytes'
        : '${told.status}, ${told.body.length} bytes'
              '${told.isWhole ? '' : ', not whole'}';
    // A client that reads only once it has sent all is given a second for that.
    final isTooLate =
        one.readsLate && heard.end == .reset && heard.wrote > _linger;
    final what =
        '$seen, ${heard.end.name} after ${heard.took.inMilliseconds} ms';
    if (heard.end == .timedOut) {
      if (testEngine != 'io' &&
          !onNativeCore &&
          one.answer == .shed &&
          !one.body.isWhole) {
        // relic_native waits for the body before it has a request to send away,
        // and this server sets no limit.
        return null;
      }
      return 'the client waited for nothing: $what';
    }
    if (one.answer.breaks && !isHead) {
      if (one.version == '1.0' && (testEngine != 'io' || Platform.isWindows)) {
        return null; // They can only close the connection in order.
      }
      return told != null && told.isWhole && told.status == 200
          ? 'a broken answer looks whole: $what'
          : null;
    }
    if (told == null || !told.isWhole) {
      if (testEngine != 'io' &&
          !onNativeCore &&
          (!one.body.isWhole || one.answer == .headers)) {
        // relic_native closes a request that does not come, and may reset one
        // whose head it refused while the rest is still on its way.
        return null;
      }
      if (onNativeCore && heard.end == .reset && one.isCutByCore) {
        return null;
      }
      // The client broke off its own request, and can see that.
      return one.isBrokenOff || isTooLate ? null : 'lost: $what';
    }
    final (status, body) = _expected(one);
    if (told.status != status) {
      // The body did not come, which the handler waited for; or was broken off.
      // relic_native reads it before there is a request.
      final isRefused =
          (one.reads != .nothing || testEngine != 'io' && !onNativeCore) &&
          (!one.body.isWhole || one.isBrokenOff) &&
          const {400, 408, 503, 504}.contains(told.status);
      return isRefused ? null : 'expected $status: $what';
    }
    if (body != null && !isHead) {
      final came = told.headers['content-encoding'] == 'gzip'
          ? gzip.decode(told.body)
          : told.body;
      if (!_same(came, body)) {
        return 'another body than the handler gave: $what';
      }
    }
    if (pipelines &&
        !told.isLast &&
        one.version != '1.0' &&
        one.side != .closesAtOnce) {
      final second = Told.read(
        heard.bytes,
        told.next,
        head: false,
        isOver: heard.end == .closed,
      );
      if (second == null || !second.isWhole) {
        return 'the next request was lost, and nothing said that the first '
            'answer was the last: $what';
      }
    }
    return null;
  }

  static bool _same(List<int> a, List<int> b) {
    if (a.length != b.length) {
      return false;
    }
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) {
        return false;
      }
    }
    return true;
  }

  static (String, List<Step>) _sent(_Body body) {
    (String, List<Step>) sized(int size) => (
      'Content-Length: $size\r\n',
      [Send(Uint8List.sublistView(_mega, 0, size))],
    );
    List<Step> inChunks(int size) => [
      for (var at = 0; at < size; at += 60000)
        Send([
          ...ascii.encode('${min(60000, size - at).toRadixString(16)}\r\n'),
          ...Uint8List(min(60000, size - at)),
          13,
          10,
        ]),
      Send(ascii.encode('0\r\n\r\n')),
    ];
    final next = Send(ascii.encode('GET /after HTTP/1.1\r\nHost: x\r\n\r\n'));
    const chunked = 'Transfer-Encoding: chunked\r\n';
    const drain = ServerEngine.unreadBodyDrainLimit;
    return switch (body) {
      .none => ('', const []),
      .small => sized(10),
      .underDrain => sized(drain - 1),
      .atDrain => sized(drain),
      .overDrain => sized(drain + 1),
      .mega => sized(600 << 10),
      .chunked => (chunked, inChunks(100)),
      .chunkedLarge => (chunked, inChunks(600 << 10)),
      .expectSent => (
        'Expect: 100-continue\r\n${sized(300 << 10).$1}',
        sized(300 << 10).$2,
      ),
      // It waits for the word of the server, which is the answer.
      .expectHeld => (
        'Expect: 100-continue\r\n${sized(300 << 10).$1}',
        const [AwaitWord()],
      ),
      .slow => (
        sized(600 << 10).$1,
        [
          for (var i = 0; i < 60; i++) ...[
            Send(Uint8List(4000)),
            const Rest(Duration(milliseconds: 25)),
          ],
        ],
      ),
      .stalled => (sized(600 << 10).$1, [Send(Uint8List(10))]),
      .excess => ('Content-Length: 100\r\n', [Send(Uint8List(5000))]),
      .pipelined => ('', [next]),
      .pipelinedLarge => (sized(600 << 10).$1, [...sized(600 << 10).$2, next]),
    };
  }

  /// What the log should not say, or does not: each answer that broke stands
  /// in it once, and no other unless its client broke off.
  Future<List<String>> judgeLog() async {
    for (var i = 0; i < 400 && _engine.inFlight > 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final wrong = <String>[
      if (_engine.inFlight > 0) '${_engine.inFlight} requests have no end',
    ];
    final told = <String, int>{};
    for (final record in _log.records) {
      if (RegExp(r'^Failed to write response for request (\w+):')
              .firstMatch(record.message)
          case final match?) {
        told.update(match[1]!, (n) => n + 1, ifAbsent: () => 1);
      } else if (record.level.index >= LogLevel.error.index) {
        wrong.add('the log says: ${record.message} ${record.error ?? ''}');
      }
    }
    for (final MapEntry(key: number, value: id) in _given.entries) {
      final one = _byNumber[number]!;
      final lines = told.remove(id) ?? 0;
      if (lines != 1 && one.method != 'HEAD' && !one.isBrokenOff) {
        wrong.add('$one: the log tells $lines times that it broke');
      }
    }
    _unasked = told.length;
    return wrong;
  }

  int _unasked = 0;

  /// For who runs them by hand.
  void tell(List<String> wrong) {
    final kinds = <String, int>{};
    for (final one in wrong) {
      kinds.update(
        one.replaceAll(RegExp(r'\d+ (ms|bytes)'), 'N').split(': ').last,
        (n) => n + 1,
        ifAbsent: () => 1,
      );
    }
    stdout.writeln(
      'engine $testEngine on ${Platform.operatingSystem}: $_ran cases, '
      '${wrong.length} wrong, $_unasked other failed writes, slowest '
      '${_slowest.inMilliseconds} ms ($_slowestCase)',
    );
    kinds.forEach((kind, n) => stdout.writeln('  $n × $kind'));
    File(Platform.environment['ANSWER_TELL']!)
        .writeAsStringSync(wrong.join('\n'));
  }
}
