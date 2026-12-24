import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// When a client of server-sent events counts as slow, over sockets whose
/// writes end late, as on Windows and on a slow network: until one has
/// ended, the response takes nothing more.
void main() {
  late StreamController<Object?> source;
  late Completer<void> cancelled;

  setUp(() {
    cancelled = Completer<void>();
    source = StreamController<Object?>(onCancel: cancelled.complete);
  });

  const kib = 1024;

  /// The answer to a request whose stream may be 64 KiB behind. Each write
  /// of the server ends [writeTakes] after it began.
  Future<StreamIterator<String>> open(
    Duration writeTakes, {
    SlowClients? slow,
  }) async {
    final app = Container();
    if (slow != null) {
      app.instance<SlowClients>(slow);
    }
    final server = HttpServer.listenOn(
      _LateServerSocket(
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
        writeTakes,
      ),
    );
    addTearDown(() => server.close(force: true));
    server.listen(
      (request) => app.runBound(
        () => Response.sse(
          source.stream,
          heartbeat: null,
          maxBufferedBytes: 64 * kib,
        ).writeTo(request.response).ignore(),
      ),
    );
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.get('127.0.0.1', server.port, '/');
    final response = await request.close();
    final chunks = StreamIterator(response.transform(utf8.decoder));
    expect(await chunks.moveNext(), isTrue);
    expect(chunks.current, ':\n\n');
    return chunks;
  }

  Future<String> rest(StreamIterator<String> chunks) async {
    final text = StringBuffer();
    while (await chunks.moveNext()) {
      text.write(chunks.current);
    }
    return text.toString();
  }

  test('several events at once, larger together than the limit, reach a '
      'client that reads', () async {
    final slow = SlowClients();
    final chunks = await open(const Duration(milliseconds: 100), slow: slow);
    source
      ..add('${'a' * 100000}-one')
      ..add('b' * 40000)
      ..add('c' * 40000)
      ..add('d' * 40000)
      ..add('last')
      ..close().ignore();
    final text = await rest(chunks);
    expect(text, contains('-one\n\n'));
    expect(text, endsWith('data: last\n\nevent: update\ndata: </stream>\n\n'));
    expect(slow.count(SlowClients.sse), 0);
  });

  test(
    'a client that catches up, however long that takes, is no slow one',
    () async {
      final slow = SlowClients();
      final chunks = await open(const Duration(milliseconds: 60), slow: slow);
      for (var i = 0; i < 12; i++) {
        source.add('$i ${'x' * 16 * kib}');
      }
      // 720 ms and more, most of it past the limit.
      source.close().ignore();
      final text = await rest(chunks);
      expect('data: '.allMatches(text), hasLength(13));
      expect(text, endsWith('data: </stream>\n\n'));
      expect(slow.count(SlowClients.sse), 0);
    },
  );

  test(
    'a turn of the event loop that takes long makes no client slow',
    () async {
      final slow = SlowClients();
      final chunks = await open(const Duration(milliseconds: 20), slow: slow);
      source
        ..add('a' * 60000)
        ..add('b' * 60000)
        ..add('c' * 60000);
      await Future<void>.delayed(Duration.zero);
      sleep(const Duration(milliseconds: 600));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      source.close().ignore();
      expect(await rest(chunks), endsWith('data: </stream>\n\n'));
      expect(slow.count(SlowClients.sse), 0);
    },
  );

  test('one that takes nothing for a while is ended with retry:', () async {
    final slow = SlowClients();
    final chunks = await open(const Duration(seconds: 2), slow: slow);
    source
      ..add('first')
      ..add('b' * 40000)
      ..add('c' * 40000);
    final watch = Stopwatch()..start();
    await cancelled.future.timeout(const Duration(seconds: 10));
    // Not at once, and before the first write has ended.
    expect(watch.elapsedMilliseconds, allOf(greaterThan(100), lessThan(1900)));
    expect(slow.count(SlowClients.sse), 1);
    // What waited is still sent, and no end event.
    expect(await rest(chunks), endsWith('c\n\nretry: 1000\n\n'));
  });

  test('one that takes less than comes is ended', () async {
    final slow = SlowClients();
    final chunks = await open(const Duration(milliseconds: 400), slow: slow);
    final read = rest(chunks);
    final timer = Timer.periodic(
      const Duration(milliseconds: 20),
      (_) => source.add('x' * 4 * kib),
    );
    addTearDown(timer.cancel);
    await cancelled.future.timeout(const Duration(seconds: 10));
    timer.cancel();
    expect(slow.count(SlowClients.sse), 1);
    expect(await read, endsWith('retry: 1000\n\n'));
  });

  test('what waits is bounded, however fast it comes', () async {
    final slow = SlowClients();
    await open(const Duration(seconds: 2), slow: slow);
    // Its write does not end meanwhile.
    source.add('first');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    var added = 0;
    final watch = Stopwatch()..start();
    while (!cancelled.isCompleted && added < 1000) {
      source.add('x' * kib);
      added++;
      await null;
    }
    // Four times the limit, and no wait for what the client may do.
    expect(added, inInclusiveRange(65, 4 * 64 + 8));
    expect(watch.elapsedMilliseconds, lessThan(200));
    expect(slow.count(SlowClients.sse), 1);
  });
}

/// A server socket whose connections end their writes late.
final class _LateServerSocket extends StreamView<Socket>
    implements ServerSocket {
  _LateServerSocket(this._inner, Duration takes)
    : super(_inner.map((socket) => _LateSocket(socket, takes)));

  final ServerSocket _inner;

  @override
  InternetAddress get address => _inner.address;

  @override
  int get port => _inner.port;

  @override
  Future<ServerSocket> close() => _inner.close();
}

final class _LateSocket extends StreamView<Uint8List> implements Socket {
  _LateSocket(this._inner, this._takes) : super(_inner);

  final Socket _inner;
  final Duration _takes;

  /// [stream] is paused from each chunk until its write has ended, as by
  /// the socket of `dart:io`.
  @override
  Future<void> addStream(Stream<List<int>> stream) =>
      _inner.addStream(() async* {
        await for (final chunk in stream) {
          yield chunk;
          await Future<void>.delayed(_takes);
        }
      }());

  @override
  Future<void> get done => _inner.done;

  @override
  void add(List<int> data) => _inner.add(data);

  @override
  Future<void> flush() => _inner.flush();

  @override
  Future<void> close() => _inner.close();

  @override
  void destroy() => _inner.destroy();

  @override
  InternetAddress get address => _inner.address;

  @override
  int get port => _inner.port;

  @override
  InternetAddress get remoteAddress => _inner.remoteAddress;

  @override
  int get remotePort => _inner.remotePort;

  @override
  bool setOption(SocketOption option, bool enabled) =>
      _inner.setOption(option, enabled);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
