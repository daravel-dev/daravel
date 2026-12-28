import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A target sent as the bytes of its text, not percent-encoded, as a script
/// with a plain socket or an old client does: it is read as UTF-8, as PHP
/// gives it to Laravel.
void main() {
  late ServerEngine engine;

  setUp(() async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          apiPrefix: '',
          api: (router) {
            Map<String, Object?> seen(Request request) => {
              'z': request.query['z'],
              'name': request.routeParams['name'],
              'uri': '${request.uri}'.replaceFirst(RegExp('^http://x'), ''),
            };
            router
              ..get('/', seen)
              ..post('/', seen)
              ..get('/k/{name}', seen)
              ..get('/kafé', seen);
          },
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(handlers: []),
    );
    await engine.start();
    addTearDown(engine.stop);
  });

  /// The JSON answers to [parts], each written on its own.
  Future<List<Map<String, Object?>>> send(List<List<int>> parts) async {
    final socket = await Socket.connect('127.0.0.1', engine.port!);
    addTearDown(socket.destroy);
    socket.setOption(SocketOption.tcpNoDelay, true);
    for (final (i, part) in parts.indexed) {
      if (i > 0) await Future<void>.delayed(const Duration(milliseconds: 40));
      socket.add(part);
      await socket.flush();
    }
    final all = BytesBuilder(copy: false);
    await socket.forEach(all.add).timeout(const Duration(seconds: 30));
    return [
      for (final match in RegExp(
        r'^\{.*?\}(?=HTTP/1\.1|$)',
        multiLine: true,
      ).allMatches(utf8.decode(all.takeBytes())))
        jsonDecode(match[0]!) as Map<String, Object?>,
    ];
  }

  List<int> get(List<int> target, {bool last = true}) => [
    ...ascii.encode('GET '),
    ...target,
    ...ascii.encode(
      ' HTTP/1.1\r\nhost: x\r\n${last ? 'connection: close\r\n' : ''}\r\n',
    ),
  ];

  test('in the query', () async {
    final [answer] = await send([get(utf8.encode('/?z=é€😀+a%20b'))]);
    expect(answer['z'], 'é€😀 a b');
    expect(answer['uri'], '/?z=%C3%A9%E2%82%AC%F0%9F%98%80+a%20b');
  });

  test('in the path, of a parameter and of a route', () async {
    final [answer] = await send([get(utf8.encode('/k/é'))]);
    expect(answer['name'], 'é');
    final [fixed] = await send([get(utf8.encode('/kafé?z=ü'))]);
    expect(fixed['z'], 'ü');
  });

  test('percent-encoded, it is what it was', () async {
    final [answer] = await send([get(ascii.encode('/?z=%C3%83%C2%A9'))]);
    expect(answer['z'], 'Ã©');
  });

  test('bytes that are not UTF-8 are what %E9 is', () async {
    final [raw] = await send([get(latin1.encode('/?z=é'))]);
    final [escaped] = await send([get(ascii.encode('/?z=%E9'))]);
    expect(raw['z'], escaped['z']);
  });

  test('cut anywhere, and with requests before and after it', () async {
    final one = get(utf8.encode('/k/né?z=é'), last: false);
    final body = utf8.encode('é');
    final post = [
      ...ascii.encode(
        'POST /?z=1 HTTP/1.1\r\nhost: x\r\ncontent-length: ${body.length}\r\n\r\n',
      ),
      ...body,
    ];
    final all = [...post, ...one, ...get(utf8.encode('/?z=ü'))];
    for (final cut in [0, post.length + 8, post.length + 14, all.length - 30]) {
      final answers = await send(
        cut == 0 ? [all] : [all.sublist(0, cut), all.sublist(cut)],
      );
      expect(
        [for (final a in answers) a['z']],
        ['1', 'é', 'ü'],
        reason: '$cut',
      );
      expect(answers[1]['name'], 'né', reason: '$cut');
    }
  });
}
