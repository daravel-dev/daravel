@Tags(['security'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// What a client can send before it is authorized, and what the server
/// and its observers do with it: frames past the rate limit or the size
/// limit are counted but not shown to observers (the `--debug` log decodes
/// them), and no frame can overflow the log's masking.
void main() {
  late Coordinator coordinator;
  late Broadcaster broadcaster;
  late HttpServer http;
  late _Recorder recorder;
  late PusherServer pusher;
  final lines = <String>[];
  final handlerErrors = <Object>[];

  Future<void> serve(
    BroadcastConfig config, {
    BroadcastAppProvider? apps,
    void Function(String line)? log,
  }) async {
    recorder = _Recorder();
    pusher = PusherServer(
      config,
      broadcaster,
      LocalCoordinatorChannel(coordinator),
      apps: apps,
      observer: PusherObservers([recorder, PusherFrameLog(log ?? lines.add)]),
    );
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
      // As the server's WebSocket handler: an error is logged and the
      // socket closed with 1011.
      unawaited(
        pusher
            .connect(socket, Request.fake(path: '/app/key'), 'key')
            .catchError((Object error) {
              handlerErrors.add(error);
              return socket.close(1011);
            }),
      );
    });
  }

  setUp(() {
    lines.clear();
    handlerErrors.clear();
    coordinator = createStandardCoordinator();
    broadcaster = Broadcaster(LocalCoordinatorChannel(coordinator));
  });

  tearDown(() async {
    await http.close(force: true);
    await broadcaster.close();
  });

  /// Connects, and waits for the server to close: the close code and the
  /// frames it sent.
  Future<(int?, List<Map<String, Object?>>)> connectAndEnd() async {
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:${http.port}/app/key',
    );
    final frames = <Map<String, Object?>>[];
    await socket
        .listen(
          (message) =>
              frames.add(jsonDecode(message as String) as Map<String, Object?>),
        )
        .asFuture<void>();
    await socket.close();
    return (socket.closeCode, frames);
  }

  Future<_Client> connect() async {
    final client = _Client(
      await WebSocket.connect('ws://127.0.0.1:${http.port}/app/key'),
    );
    expect((await client.next())['event'], 'pusher:connection_established');
    return client;
  }

  test('a frame over the rate limit or the size limit is counted, and not '
      'shown to observers', () async {
    await serve(
      const BroadcastConfig(
        appId: '1',
        appKey: 'key',
        appSecret: 'secret',
        maxMessageSize: 200,
        rateLimiting: true,
        rateLimitMaxAttempts: 2,
      ),
    );
    final client = await connect();
    final big = jsonEncode({'event': 'client-x', 'data': 'a' * 400});
    client.socket.add(big);
    expect(_code(await client.next()), 4200);
    client.ping();
    expect((await client.next())['event'], 'pusher:pong');
    // Past the limit of two.
    client.socket.add(jsonEncode({'event': 'pusher:ping', 'data': 'third'}));
    expect(_code(await client.next()), 4301);
    expect(recorder.arrived, 3);
    expect(recorder.framesIn, hasLength(1), reason: 'only the ping');
    expect(lines.where((l) => l.contains('aaaa')), isEmpty);
    expect(lines.where((l) => l.contains('third')), isEmpty);
    await client.socket.close();
  });

  test('a deeply nested frame: refused, the connection stays, and the log '
      'masks without overflowing the stack', () async {
    await serve(
      const BroadcastConfig(appId: '1', appKey: 'key', appSecret: 'secret'),
    );
    final client = await connect();
    // 4 900 nested arrays, under 10 000 bytes: the log's walk overflowed.
    client.socket.add('${'[' * 4900}${']' * 4900}');
    expect(_code(await client.next()), 4200);
    client.ping();
    expect((await client.next())['event'], 'pusher:pong');
    expect(
      lines.where((l) => l.contains('[deeper than 32 levels]')),
      hasLength(1),
    );
    await client.socket.close();
  });

  test('a number JSON cannot write (1e999) is logged as text, and the '
      'client gets its pong', () async {
    await serve(
      const BroadcastConfig(appId: '1', appKey: 'key', appSecret: 'secret'),
    );
    final client = await connect();
    client.socket.add('{"event":"pusher:ping","data":1e999}');
    expect((await client.next())['event'], 'pusher:pong');
    expect(lines.where((l) => l.contains('"data":"Infinity"')), hasLength(1));
    await client.socket.close();
  });

  test('a frame log whose log throws does not close the connection', () async {
    await serve(
      const BroadcastConfig(appId: '1', appKey: 'key', appSecret: 'secret'),
      log: (_) => throw StateError('log down'),
    );
    final client = await connect();
    client.ping();
    expect((await client.next())['event'], 'pusher:pong');
    client.ping();
    expect((await client.next())['event'], 'pusher:pong');
    await client.socket.close();
  });

  test('an application whose settings are refused: the client is closed with '
      '4100, the HTTP API answers 403, and nothing is logged', () async {
    await serve(
      const BroadcastConfig(appId: '1', appKey: 'key', appSecret: 'secret'),
      apps: const _Refusing(),
    );
    final (closeCode, frames) = await connectAndEnd();
    expect(closeCode, 4100, reason: 'it reconnects after a backoff');
    expect(frames, hasLength(1));
    expect(_code(frames.single), 4100);
    final response = await pusher.events(
      Request.fake(method: 'POST', path: '/apps/1/events', json: {}),
      '1',
    );
    expect(response.status, 403);
    expect(
      utf8.decode(await response.bodyBytes()),
      contains('settings are refused'),
    );
    expect(handlerErrors, isEmpty);
  });

  test('a provider that fails otherwise (its database connection missing) is '
      'an error of the server, not a refused application', () async {
    await serve(
      const BroadcastConfig(appId: '1', appKey: 'key', appSecret: 'secret'),
      apps: const _Failing(),
    );
    final (closeCode, frames) = await connectAndEnd();
    expect(closeCode, 1011);
    expect(frames, isEmpty);
    expect(handlerErrors, [isA<ConfigException>()]);
    await expectLater(
      pusher.events(
        Request.fake(method: 'POST', path: '/apps/1/events', json: {}),
        '1',
      ),
      throwsA(isA<ConfigException>()),
    );
  });

  group('PusherFrameLog.mask', () {
    test('never throws, and shows what it cannot read as a placeholder', () {
      expect(
        PusherFrameLog.mask(
          '{"data":[1e999,-1e999],"deep":${'[' * 40}1e999'
          '${']' * 40}}',
        ),
        allOf(
          contains('"Infinity"'),
          contains('"-Infinity"'),
          contains('[deeper than 32 levels]'),
        ),
      );
      expect(
        PusherFrameLog.mask(jsonEncode({'data': '[1e999]'})),
        contains('Infinity'),
      );
      // Not JSON: its length, never its text (it could hold a secret).
      expect(
        PusherFrameLog.mask('{"auth":"s3cret" oops'),
        '[not JSON, 21 characters]',
      );
      expect(
        PusherFrameLog.mask(
          jsonEncode({'event': 'client-x', 'data': '{"auth":"s3cret"'}),
        ),
        allOf(isNot(contains('s3cret')), contains('[not JSON, 16 characters]')),
      );
      expect(PusherFrameLog.mask([1, 2, 3]), '[binary frame, 3 bytes]');
    });

    test('presence members and sign-in user data are masked', () {
      final shown = [
        jsonEncode({
          'event': 'pusher_internal:subscription_succeeded',
          'channel': 'presence-chat.1',
          'data': jsonEncode({
            'presence': {
              'ids': ['1'],
              'hash': {
                '1': {'email': 'teo-s3cret@example.com'},
              },
              'count': 1,
            },
          }),
        }),
        jsonEncode({
          'event': 'pusher_internal:member_added',
          'channel': 'presence-chat.1',
          'data': jsonEncode({
            'user_id': '2',
            'user_info': {'email': 'ana-s3cret@example.com'},
          }),
        }),
        jsonEncode({
          'event': 'pusher:signin',
          'data': {'auth': 'k:sig', 'user_data': '{"id":"s3cret"}'},
        }),
      ].map(PusherFrameLog.mask);
      for (final line in shown) {
        expect(line, isNot(contains('s3cret')));
        expect(line, contains('***'));
      }
    });

    test('a secret inside data that is JSON text after white space, or an '
        'array, is masked', () {
      for (final data in [
        ' {"auth":"s3cret-1"}',
        '\n\t{"channel_data":"s3cret-2"}',
        '[{"secret":"s3cret-3"}]',
        ' [ {"app_secret":"s3cret-4"} ]',
      ]) {
        final shown = PusherFrameLog.mask(
          jsonEncode({'event': 'client-x', 'data': data}),
        );
        expect(shown, isNot(contains('s3cret')), reason: data);
        expect(shown, contains('***'), reason: data);
      }
    });

    test('deeper than 32 levels is not shown, a secret there neither', () {
      var value = <String, Object?>{'secret': 'deep-s3cret'};
      for (var i = 0; i < 40; i++) {
        value = {'n': value};
      }
      final shown = PusherFrameLog.mask(jsonEncode(value));
      expect(shown, contains('[deeper than 32 levels]'));
      expect(shown, isNot(contains('deep-s3cret')));
      expect(
        PusherFrameLog.mask('${'[' * 20000}${']' * 20000}'),
        contains('[deeper than 32 levels]'),
      );
    });
  });
}

int _code(Map<String, Object?> frame) {
  expect(frame['event'], 'pusher:error');
  return (jsonDecode(frame['data']! as String) as Map)['code']! as int;
}

/// Finds every application and refuses its settings.
final class _Refusing implements BroadcastAppProvider {
  const _Refusing();

  @override
  BroadcastApp? byKey(String key) =>
      throw const BroadcastAppRefused('reverb_apps row 1: refused');

  @override
  BroadcastApp? byId(String id) =>
      throw const BroadcastAppRefused('reverb_apps row 1: refused');
}

/// Fails as a provider whose database connection is not configured does.
final class _Failing implements BroadcastAppProvider {
  const _Failing();

  @override
  Future<BroadcastApp?> byKey(String key) async => throw const ConfigException(
    'Database connection [tenants] not configured.',
  );

  @override
  Future<BroadcastApp?> byId(String id) async => throw const ConfigException(
    'Database connection [tenants] not configured.',
  );
}

final class _Recorder extends PusherObserver {
  int arrived = 0;
  final List<Object?> framesIn = [];

  @override
  void received(String app) => arrived++;

  @override
  void frame(String app, String socketId, String direction, Object? payload) {
    if (direction == 'in') {
      framesIn.add(payload);
    }
  }
}

final class _Client {
  _Client(this.socket) {
    socket.listen((message) {
      final frame = jsonDecode(message as String) as Map<String, Object?>;
      if (_waiting.isNotEmpty) {
        _waiting.removeAt(0).complete(frame);
      } else {
        _frames.add(frame);
      }
    });
  }

  final WebSocket socket;
  final List<Map<String, Object?>> _frames = [];
  final List<Completer<Map<String, Object?>>> _waiting = [];

  Future<Map<String, Object?>> next() {
    if (_frames.isNotEmpty) {
      return Future.value(_frames.removeAt(0));
    }
    final waiting = Completer<Map<String, Object?>>();
    _waiting.add(waiting);
    return waiting.future.timeout(const Duration(seconds: 5));
  }

  void ping() => socket.add(
    jsonEncode({'event': 'pusher:ping', 'data': <String, Object?>{}}),
  );
}
