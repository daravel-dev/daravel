import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/file_owner.dart';
import 'package:test/test.dart';

import '../support/growth.dart';

void main() {
  late Directory base;
  late MaintenanceMode mode;
  late Application app;

  // Of each application here: a test without one has nothing to shut down.
  Application stopped(Application created) {
    addTearDown(created.shutdown);
    return created;
  }

  Future<Application> boot() async {
    final created = stopped(
      Application.configure(basePath: base.path)
          .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withRouting(
            apiPrefix: '/api',
            health: '/up',
            api: (r) => r.get('/ping', (_) => {'ok': true}),
          )
          .create(),
    );
    await created.boot();
    return created;
  }

  setUp(() {
    base = Directory.systemTemp.createTempSync('daravel_down');
    mode = MaintenanceMode.at(base.path);
  });
  tearDown(() {
    Clock.restore();
    base.deleteSync(recursive: true);
  });

  test('a live application is unaffected', () async {
    app = await boot();
    expect((await app.handle(Request.fake(path: '/api/ping'))).status, 200);
  });

  test('down answers 503 with Retry-After; health and except pass', () async {
    mode.activate(retry: 60, refresh: 15, except: ['/api/status']);
    app = await boot();
    final response = await app.handle(Request.fake(path: '/api/ping'));
    expect(response.status, 503);
    expect(response.headers.first('retry-after'), '60');
    expect(response.headers.first('refresh'), '15');
    expect(jsonDecode(await response.bodyText()), {
      'message': 'Service Unavailable',
    });
    expect((await app.handle(Request.fake(path: '/up'))).status, 200);
    expect((await app.handle(Request.fake(path: '/up/ready'))).status, 200);
    expect(
      (await app.handle(Request.fake(path: '/api/status'))).status,
      isNot(503),
    );
  });

  test(
    'except: `/` is the root alone, and an empty entry is no path',
    () async {
      for (final (entry, path, status) in [
        ('api/ping/', '/api/ping', 200),
        ('/', '/api/ping', 503),
        ('/', '/', 404),
        ('', '/', 503),
      ]) {
        mode.activate(except: [entry]);
        app = await boot();
        final response = await app.handle(Request.fake(path: path));
        expect(response.status, status, reason: '"$entry" for $path');
      }
    },
  );

  test('a request answered 503 is not logged; an error during it is, and a '
      'reporter hears of both', () async {
    final log = MemoryHandler();
    final reported = <Object>[];
    Application create() =>
        Application.configure(basePath: base.path)
            .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
            .withExceptions(
              (e) => e.report<Object>((error, _, _) {
                reported.add(error);
              }),
            )
            .withRouting(
              apiPrefix: '/api',
              api: (r) => r
                ..get('/ping', (_) => {'ok': true})
                ..get('/fails', (_) => throw HttpException(503, 'Gone')),
            )
            .create();
    // An application each: one reads the state at most once a second.
    for (final status in [503, 599]) {
      mode.activate(status: status, except: ['/api/fails']);
      app = stopped(create());
      await app.boot();
      app.exceptions.logger = Logger(handlers: [log]);
      final response = await app.handle(Request.fake(path: '/api/ping'));
      expect(response.status, status);
    }
    expect(log.records, isEmpty);
    expect(reported, hasLength(2));
    await app.handle(Request.fake(path: '/api/fails'));
    expect(log.matching(LogLevel.error, 'GET /api/fails'), hasLength(1));
  });

  test('the secret path sets a bypass cookie that lets requests in', () async {
    mode.activate(secret: 'preview-123');
    app = await boot();
    final bypass = await app.handle(Request.fake(path: '/preview-123'));
    expect(bypass.status, 302);
    expect(bypass.headers.first('location'), '/');
    final cookie = bypass.headers.first('set-cookie')!;
    expect(cookie, startsWith('daravel_maintenance='));
    expect(cookie, contains('HttpOnly'));
    final pair = cookie.split(';').first;

    final allowed = await app.handle(
      Request.fake(path: '/api/ping', headers: {'cookie': 'a=b; $pair'}),
    );
    expect(allowed.status, 200);

    final forged = await app.handle(
      Request.fake(
        path: '/api/ping',
        headers: {
          'cookie':
              'daravel_maintenance=${base64.encode(utf8.encode('{"expires_at":9999999999,"mac":"x"}'))}',
        },
      ),
    );
    expect(forged.status, 503);

    Clock.travel(const Duration(hours: 13));
    final expired = await app.handle(
      Request.fake(path: '/api/ping', headers: {'cookie': pair}),
    );
    expect(expired.status, 503, reason: 'the cookie lasts 12 hours');
  });

  test('malformed bypass cookie behaves like no bypass cookie', () async {
    mode.activate(secret: 'preview-123');
    app = await boot();
    final logs = await app.run(() async => Log.spy());
    final normal = await app.handle(Request.fake(path: '/api/ping'));
    final normalLogs = [
      for (final r in logs.records) (r.level, r.message, '${r.error}'),
    ];
    logs.clear();
    final response = await app.handle(
      Request.fake(
        path: '/api/ping',
        headers: {'cookie': 'daravel_maintenance=%zz'},
      ),
    );
    expect(response.status, normal.status);
    expect(response.status, 503);
    expect(await response.bodyText(), await normal.bodyText());
    expect(
      response.headers.toSingleValueMap(),
      normal.headers.toSingleValueMap(),
    );
    expect([
      for (final r in logs.records) (r.level, r.message, '${r.error}'),
    ], normalLogs);
  });

  test('malformed percent encodings never grant a bypass', () async {
    mode.activate(secret: 'preview-123');
    app = await boot();
    for (var seed = 0; seed < 500; seed++) {
      final random = Random(seed);
      const digits = '0123456789abcdef';
      final prefix = List.generate(
        random.nextInt(8),
        (_) => digits[random.nextInt(digits.length)],
      ).join();
      final bad = switch (random.nextInt(5)) {
        0 => '%z${digits[random.nextInt(digits.length)]}',
        1 => '%',
        2 => '%ff',
        3 => '%c3',
        _ => '%ed%a0%80',
      };
      final request = Request.fake(
        headers: {'cookie': 'a=b; daravel_maintenance=$prefix$bad'},
      );
      expect(
        PreventRequestsDuringMaintenance.hasValidBypassCookie(
          request,
          'preview-123',
        ),
        isFalse,
        reason: 'seed $seed',
      );
    }
  });

  test('invalid cookie encodings do not hide a later valid bypass', () async {
    mode.activate(secret: 'preview-123');
    app = await boot();
    final valid = PreventRequestsDuringMaintenance.bypassCookie('preview-123')
        .split(';')
        .first;
    for (final bad in ['%ff', '%c3', '%ed%a0%80', '%zz']) {
      final invalid = 'daravel_maintenance=$bad';
      for (final cookie in ['$invalid; $valid', '$valid; $invalid']) {
        final response = await app.handle(
          Request.fake(path: '/api/ping', headers: {'cookie': cookie}),
        );
        expect(response.status, 200, reason: cookie);
      }
      expect(
        PreventRequestsDuringMaintenance.hasValidBypassCookie(
          Request.fake(headers: {'cookie': invalid}),
          'preview-123',
        ),
        isFalse,
      );
    }
  });

  test('malformed first cookie does not hide a valid bypass', () async {
    mode.activate(secret: 'preview-123');
    app = await boot();
    final valid = PreventRequestsDuringMaintenance.bypassCookie('preview-123')
        .split(';')
        .first;
    final response = await app.handle(
      Request.fake(
        path: '/api/ping',
        headers: {'cookie': 'daravel_maintenance=%zz; $valid'},
      ),
    );
    expect(response.status, 200);
  });

  test(
    'decoder distinguishes malformed percent encoding and malformed UTF-8',
    () {
      expect(() => Uri.decodeComponent('%zz'), throwsArgumentError);
      for (final value in ['%ff', '%c3', '%ed%a0%80']) {
        expect(
          () => Uri.decodeComponent(value),
          throwsFormatException,
          reason: value,
        );
      }
    },
  );

  test('CI reports cookie parsing costs', () async {
    app = await boot();
    final cases = <String, String>{
      'long-value': 'daravel_maintenance=${'a' * (1024 * 1024)}%zz',
      'distinct-values':
          '${List.generate(10000, (i) => 'k$i=$i').join(';')}; daravel_maintenance=%zz',
      'many-items':
          '${List.filled(10000, 'a=b').join(';')}; daravel_maintenance=%zz',
    };
    for (final entry in cases.entries) {
      final request = Request.fake(headers: {'cookie': entry.value});
      final timer = Stopwatch()..start();
      for (var i = 0; i < 20; i++) {
        expect(
          PreventRequestsDuringMaintenance.hasValidBypassCookie(
            request,
            'secret',
          ),
          isFalse,
        );
      }
      timer.stop();
      print(
        'cookie ${entry.key}: ${entry.value.length} bytes, 20 runs, ${timer.elapsedMicroseconds} us',
      );
    }
  }, skip: Platform.environment['CI'] != 'true' ? 'CI timing only' : false);

  test('up is noticed after the check interval', () async {
    app = await boot();
    final middleware = PreventRequestsDuringMaintenance(
      mode,
      checkInterval: Duration.zero,
    );
    Future<Response> send() => middleware.handle(
      Request.fake(path: '/x'),
      (_) async => Response.text('ok'),
    );
    expect((await send()).status, 200);
    mode.activate();
    await expectLater(send(), throwsA(isA<HttpException>()));
    expect(mode.deactivate(), isTrue);
    expect((await send()).status, 200);
    expect(mode.deactivate(), isFalse);
  });

  test('a long path is looked up in time that grows with its length', () async {
    mode.activate(except: ['/api/status']);
    final middleware = PreventRequestsDuringMaintenance(mode);
    await expectLinear(16 * 1024, (n) {
      final request = Request.fake(path: '/a${'/' * n}b');
      return () => expectLater(
        middleware.handle(request, (_) async => Response.text('ok')),
        throwsA(isA<HttpException>()),
      );
    });
  });

  test('the down file has the shape Laravel writes', () async {
    mode.activate(secret: 's', retry: 5);
    expect(jsonDecode(File(mode.path).readAsStringSync()), {
      'except': <Object?>[],
      'redirect': null,
      'retry': 5,
      'refresh': null,
      'secret': 's',
      'status': 503,
      'template': null,
    });
  });

  test('who reads while the options are written gets the old or the new '
      'ones, never none', () async {
    mode.activate(secret: 's0', except: ['/api/status']);
    final path = mode.path;
    final writing = Isolate.run(_writing(path));
    var done = false;
    unawaited(writing.whenComplete(() => done = true));
    var reads = 0;
    while (!done) {
      final options = mode.read();
      expect(options?['secret'], startsWith('s'), reason: 'read $reads');
      reads++;
      await Future<void>.delayed(const Duration(microseconds: 100));
    }
    await writing;
    expect(mode.read()!['secret'], 's100');
    // Nothing is left beside it.
    expect(File(path).parent.listSync().map((e) => e.path), [path]);
  });

  test(
    'down that cannot replace the options says so and keeps the old ones',
    () {
      mode.activate(secret: 's0', except: ['/api/status']);
      // Windows replaces no file that somebody has open.
      final reader = File(mode.path).openSync();
      addTearDown(reader.closeSync);
      expect(
        () => mode.activate(secret: 's1'),
        throwsA(
          isA<FileSystemException>().having((e) => e.path, 'path', mode.path),
        ),
      );
      expect(mode.read()!['secret'], 's0');
      expect(File(mode.path).parent.listSync().map((e) => e.path), [mode.path]);
    },
    testOn: 'windows',
  );

  test('a file that may not be read is no reason to wait', () {
    for (final (code, tries) in [
      (5, 1),
      // Only Windows has it: somebody replaces the file at this moment.
      (32, Platform.isWindows ? 50 : 1),
    ]) {
      final refused = _Refused(code);
      expect(
        () => IOOverrides.runZoned(mode.read, createFile: (_) => refused),
        throwsA(isA<FileSystemException>()),
      );
      expect(refused.tries, tries, reason: 'error $code');
    }
  });

  test('a file that cannot be read fails no health check', () async {
    final middleware = PreventRequestsDuringMaintenance(mode, except: {'/up'});
    Future<Response> ask(String path) => IOOverrides.runZoned(
      () => middleware.handle(
        Request.fake(path: path),
        (_) async => Response.text('ok'),
      ),
      createFile: (_) => _Refused(13),
    );
    expect((await ask('/up')).status, 200);
    // Nobody knows what it says: neither served nor let through.
    await expectLater(ask('/x'), throwsA(isA<FileSystemException>()));
  });

  test('the options keep the permissions that the file had', () {
    int permissions() => File(mode.path).statSync().mode & 0x1ff;
    mode.activate(secret: 's0');
    final plain = File('${mode.path}.plain')..createSync();
    // One that is new is as open as any file: the server may be another user.
    expect(permissions(), plain.statSync().mode & 0x1ff);
    // Two, as one of them may be what a new file has here.
    for (final (text, bits) in [('600', 0x180), ('640', 0x1a0)]) {
      _run('chmod', [text, mode.path]);
      mode.activate(secret: 's$text');
      expect(permissions(), bits);
      expect(mode.read()!['secret'], 's$text');
    }
  }, testOn: '!windows');

  group('the options stay with the owner that the file had:', () {
    String owner() => _run('stat', [
      ...Platform.isMacOS ? ['-f', '%u:%g'] : ['-c', '%u:%g'],
      mode.path,
    ]);

    test('who that is', () {
      mode.activate(secret: 's0');
      final own = fileOwner(mode.path)!;
      expect('${own.user}:${own.group}', owner());
      final root = fileOwner('/etc/passwd')!;
      expect((root.user, root.group), (0, 0));
      expect(fileOwner('${mode.path}.none'), isNull);
    });

    test('a user who may not give it back writes it in place', () {
      if (_run('id', ['-u']) == '0') {
        markTestSkipped('root may');
        return;
      }
      String inode() => _run('ls', ['-i', mode.path]).split(' ').first;
      debugFileOwner = (path) => path == mode.path ? (user: 0, group: 0) : null;
      addTearDown(() => debugFileOwner = null);
      mode.activate(secret: 's0');
      _run('chmod', ['660', mode.path]);
      // Held, so that no new file gets the number of this one.
      final held = File(mode.path).openSync();
      addTearDown(held.closeSync);
      final before = inode();
      mode.activate(secret: 's1');
      expect(inode(), before);
      expect(mode.read()!['secret'], 's1');
      expect(File(mode.path).parent.listSync().map((e) => e.path), [mode.path]);
      // Whom it belongs to matters to nobody when all may read it.
      _run('chmod', ['644', mode.path]);
      mode.activate(secret: 's2');
      expect(inode(), isNot(before));
      expect(mode.read()!['secret'], 's2');
    });

    test('its group', () {
      final own = _run('id', ['-g']);
      final other = _run('id', [
        '-G',
      ]).split(' ').where((group) => group != own).firstOrNull;
      if (other == null) {
        markTestSkipped('this user has one group');
        return;
      }
      mode.activate(secret: 's0');
      _run('chgrp', [other, mode.path]);
      _run('chmod', ['640', mode.path]);
      final before = owner();
      mode.activate(secret: 's1');
      expect(owner(), before);
      expect(File(mode.path).statSync().mode & 0x1ff, 0x1a0);
      expect(mode.read()!['secret'], 's1');
    });

    test('its user, when root takes the application down again', () {
      if (_run('id', ['-u']) != '0') {
        markTestSkipped('only root gives a file to another user');
        return;
      }
      mode.activate(secret: 's0');
      _run('chown', ['12345:12346', mode.path]);
      _run('chmod', ['600', mode.path]);
      mode.activate(secret: 's1');
      expect(owner(), '12345:12346');
      expect(File(mode.path).statSync().mode & 0x1ff, 0x180);
      expect(mode.read()!['secret'], 's1');
    });
  }, testOn: '!windows');

  test('up is no error when another one was faster', () async {
    // Of two that see the file, one deletes it.
    final deleted = IOOverrides.runZoned(
      mode.deactivate,
      createFile: (path) => _Gone(),
    );
    expect(deleted, isFalse);
  });
}

void Function() _writing(String path) => () {
  for (var i = 1; i <= 100; i++) {
    MaintenanceMode(path).activate(secret: 's$i', except: ['/api/status']);
  }
};

/// What the program [name] prints; it has to succeed.
String _run(String name, List<String> arguments) {
  final result = Process.runSync(name, arguments);
  expect(result.exitCode, 0, reason: '$name: ${result.stderr}');
  return '${result.stdout}'.trim();
}

/// A file that cannot be read, because of the error [code].
final class _Refused implements File {
  _Refused(this.code);

  final int code;
  int tries = 0;

  @override
  String readAsStringSync({Encoding encoding = utf8}) {
    tries++;
    throw FileSystemException('Cannot open file', 'down', OSError('', code));
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A file that another process deletes once it was seen.
final class _Gone implements File {
  @override
  bool existsSync() => true;

  @override
  void deleteSync({bool recursive = false}) =>
      throw const PathNotFoundException(
        'down',
        OSError('No such file or directory', 2),
      );

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
