import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:daravel_session/daravel_session.dart';
import 'package:daravel_session/src/session_file.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';
import 'fixtures/file_session_replacer.dart';

/// `replace` and `remove` of one session come one after the other in the
/// drivers that keep it in a file, whoever calls them: a session that ended
/// is not there afterwards.
void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('daravel_replace_remove_');
  });
  tearDown(() => deleteTempDirectory(temp));

  group('the file driver', () {
    late String directory;
    late FileSessionHandler handler;

    setUp(() async {
      directory = p.join(temp.path, 'sessions');
      handler = handlerOf(directory);
      for (var i = 0; i < sessions; i++) {
        await handler.write('s$i', 'old');
      }
    });

    void expectRemoved() => expect(
      Directory(directory).listSync().map((file) => p.basename(file.path)),
      // One for all sessions, and none of a session.
      ['.daravel-remove.lock'],
    );

    test('in one isolate', () async {
      final other = handlerOf(directory);
      addTearDown(pause());
      for (var i = 0; i < sessions; i++) {
        final replaced = handler.replace('s$i', 'late');
        final removed = (i.isEven ? handler : other).remove('s$i');
        expect(await removed, isTrue, reason: 's$i');
        await replaced;
        expect(await handler.read('s$i'), isNull, reason: 's$i');
      }
      expectRemoved();
    });

    test('in two isolates', () async {
      final path = directory;
      final start = DateTime.now().add(const Duration(seconds: 1));
      final [_, removed] = await Future.wait([
        Isolate.run(() => replaceAll(path, start)),
        Isolate.run(() => removeAll(path, start)),
      ]);
      expect(removed, sessions);
      expectRemoved();
    }, timeout: const Timeout(Duration(minutes: 2)));

    group('in two processes', () {
      late String kernel;

      setUp(() async {
        kernel = p.join(temp.path, 'replacer.dill');
        final compiled = await Process.run(Platform.resolvedExecutable, [
          'compile',
          'kernel',
          p.join('test', 'fixtures', 'file_session_replacer.dart'),
          '-o',
          kernel,
        ]);
        expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
      });

      test('at the same moments', () async {
        final start = DateTime.now().add(const Duration(seconds: 3));
        final [_, removed] = await Future.wait([
          for (final what in ['replace', 'remove'])
            Process.run(Platform.resolvedExecutable, [
              kernel,
              what,
              directory,
              '${start.microsecondsSinceEpoch}',
            ]),
        ]);
        expect(removed.exitCode, 0, reason: '${removed.stderr}');
        expect(int.parse('${removed.stdout}'.trim()), sessions);
        expectRemoved();
      });

      test('one that is killed before its write keeps nobody '
          'waiting', () async {
        final writing = File(p.join(temp.path, 'writing'));
        final holder = await Process.start(Platform.resolvedExecutable, [
          kernel,
          'hold',
          directory,
          writing.path,
        ]);
        addTearDown(holder.kill);
        final waited = Stopwatch()..start();
        while (!writing.existsSync()) {
          expect(waited.elapsed, lessThan(const Duration(minutes: 1)));
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        var done = false;
        final removed = handler.remove('s0').whenComplete(() => done = true);
        // Another session has a turn of its own.
        expect(
          await handler.remove('s1').timeout(const Duration(seconds: 5)),
          isTrue,
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(done, isFalse);
        holder.kill(ProcessSignal.sigkill);
        expect(await removed.timeout(const Duration(seconds: 5)), isTrue);
        expect(await handler.read('s0'), isNull);
        // What it was writing is swept once it is an hour old.
        expect(
          Directory(directory)
              .listSync()
              .map((file) => p.basename(file.path))
              .where((name) => name.endsWith('.tmp')),
          hasLength(1),
        );
      });
    }, timeout: const Timeout(Duration(minutes: 4)));

    for (final inPlace in [false, true]) {
      test('a replace looks once it has its turn'
          '${inPlace ? ', also when it writes in place' : ''}', () async {
        if (inPlace) {
          debugKeepOwnerAndMode = (old, created) => !old.existsSync();
          addTearDown(() => debugKeepOwnerAndMode = keepOwnerAndMode);
        }
        final began = Completer<void>();
        final end = Completer<void>();
        addTearDown(() => debugDelete = deleteNow);
        debugDelete = (file) async {
          began.complete();
          await end.future;
          await deleteNow(file);
        };
        final removed = handler.remove('s0');
        await began.future;
        final replaced = handler.replace('s0', 'late');
        await Future<void>.delayed(const Duration(milliseconds: 100));
        end.complete();
        expect(await removed, isTrue);
        expect(await replaced, isFalse);
        expect(await handler.read('s0'), isNull);
      });
    }
  });

  for (final (name, env) in [
    ('the file driver', {'SESSION_DRIVER': 'file'}),
    (
      'the cache driver on a file store',
      {'SESSION_DRIVER': 'cache', 'SESSION_STORE': 'file'},
    ),
  ]) {
    for (final mode in ['observe', 'enforce']) {
      for (final path in ['/slow', '/timed']) {
        test('$name: $path and /end in two isolates '
            '(HTTP_CANCEL_ON_TIMEOUT=$mode)', () async {
          final all = {...env, 'HTTP_CANCEL_ON_TIMEOUT': mode};
          final base = temp.path;
          final app = _app(base, all);
          await app.boot();
          addTearDown(app.shutdown);

          final login = await _send(app, '/login', null);
          final cookie = login.headers
              .all('set-cookie')
              .singleWhere((line) => line.startsWith('$_cookie='))
              .split(';')
              .first;
          expect(_text(await _send(app, '/who', cookie)), 'Ann');

          final port = ReceivePort();
          addTearDown(port.close);
          final messages = StreamIterator<Object?>(port);
          await Isolate.spawn(_endSession, (port.sendPort, base, all, cookie));
          await messages.moveNext();
          final go = messages.current! as SendPort;

          // The request has looked for its session and now writes it: the
          // other one ends it.
          final written = Completer<void>();
          const time = Duration(milliseconds: 300);
          final rename = FileStore.debugRenameFile;
          void noPause() {
            debugRename = renameNow;
            FileStore.debugRenameFile = rename;
          }

          addTearDown(noPause);
          debugRename = (file, path) {
            noPause();
            go.send(null);
            sleep(time);
            renameNow(file, path);
            written.complete();
          };
          FileStore.debugRenameFile = (file, path) async {
            noPause();
            go.send(null);
            await Future<void>.delayed(time);
            await rename(file, path);
            written.complete();
          };
          final late = await _send(app, path, cookie);
          expect(late.status, path == '/timed' ? 503 : 200);
          await written.future.timeout(const Duration(seconds: 10));
          await messages.moveNext();
          expect(messages.current, 'out');

          expect(_text(await _send(app, '/who', cookie)), 'guest');
        }, timeout: const Timeout(Duration(minutes: 2)));
      }
    }
  }
}

/// Ends the session once told to, in an application of its own.
Future<void> _endSession(
  (SendPort, String, Map<String, String>, String) message,
) async {
  final (answer, base, env, cookie) = message;
  final app = _app(base, env);
  await app.boot();
  final go = ReceivePort();
  answer.send(go.sendPort);
  await go.first;
  answer.send(_text(await _send(app, '/end', cookie)));
  await app.shutdown();
}

const String _cookie = 'my_app_session';

String _text(Response response) =>
    utf8.decode((response.body as BytesBody).bytes);

Future<Response> _send(Application app, String path, String? cookie) async =>
    app.handle(Request.fake(path: path, headers: {'cookie': ?cookie}));

Application _app(String base, Map<String, String> env) =>
    Application.configure(basePath: base)
        .withEnv({
          'APP_ENV': 'testing',
          'APP_NAME': 'My App',
          'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
          'DB_DATABASE': ':memory:',
          ...env,
        })
        .withLogLevel(LogLevel.emergency)
        .withSession()
        .withRouting(
          webMiddleware: const ['session'],
          web: (router) {
            router
              ..get('/login', (Request request) {
                request.session.put('user', 'Ann');
                return 'in';
              })
              ..get('/end', (Request request) async {
                await request.session.invalidate();
                return 'out';
              })
              ..get(
                '/who',
                (Request request) =>
                    request.session.get<String>('user') ?? 'guest',
              )
              ..get('/slow', (Request request) {
                request.session.put('slow', 1);
                return 'done';
              })
              ..get('/timed', (Request request) async {
                await Future<void>.delayed(const Duration(milliseconds: 250));
                request.session.put('slow', 1);
                return 'late';
              }).timeout(const Duration(milliseconds: 100));
          },
        )
        .create();
