// ignore_for_file: invalid_use_of_internal_member (which fake is in place)

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

final Directory _dir = Directory.systemTemp.createTempSync('daravel_fakes_');

Application _create() =>
    Application.configure(basePath: _dir.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withLogLevel(LogLevel.warning)
        .create();

/// What a test fakes is taken out after it; what a `setUpAll` has faked for
/// the tests of the file stays.
///
/// Each group has one test, and looks in its `tearDownAll` at what is there
/// after it: no order of the tests puts the look before it.
void main() {
  tearDownAll(() => _dir.deleteSync(recursive: true));
  final db = refreshDatabase(_create);

  Mailer mailer() => App.make<Mailer>();
  bool isFaked(Object? fake) => fake != null;

  /// Declares [body] as the one test of a group, and [after] as what is so
  /// when it is over. [before] is the `setUpAll` of the group.
  void testThen(
    String description, {
    required FutureOr<void> Function() body,
    required FutureOr<void> Function() after,
    FutureOr<void> Function()? before,
  }) => group(description, () {
    late void Function() putDisksBack;
    var ran = false;
    setUpAll(
      () => db.app.run(() async {
        putDisksBack = Storage.manager.hold();
        await before?.call();
      }),
    );
    tearDownAll(
      () => db.app.run(() async {
        try {
          expect(ran, isTrue);
          await after();
        } finally {
          Mail.restore();
          Http.factory.restore();
          putDisksBack();
        }
      }),
    );
    db.test('in the test', () async {
      await body();
      ran = true;
    });
  });

  testThen(
    'the fakes of a test are gone after it',
    body: () {
      expect(Storage.disk('local'), isA<LocalDisk>());
      Mail.fake();
      Notifications.fake();
      Broadcast.fake();
      Storage.fake();
      expect(Storage.disk('local'), isA<MemoryDisk>());
    },
    after: () {
      expect(isFaked(mailer().faked), isFalse, reason: 'Mail');
      expect(isFaked(Notifications.manager.faked), isFalse, reason: 'Notif.');
      expect(isFaked(Broadcast.manager.faked), isFalse, reason: 'Broadcast');
      expect(Storage.disk('local'), isA<LocalDisk>());
    },
  );

  group('a server', () {
    late HttpServer server;
    Future<String> asked() async =>
        (await Http.get('http://127.0.0.1:${server.port}/')).body;

    setUpAll(() async {
      server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((request) async {
        request.response.write('real');
        await request.response.close();
      });
    });
    tearDownAll(() => server.close(force: true));

    testThen(
      'Http.fake() of a test is gone after it',
      body: () async {
        Http.fake({'*': Http.response('faked')});
        Http.preventStrayRequests();
        expect(await asked(), 'faked');
      },
      after: () async => expect(await asked(), 'real'),
    );
  });

  late HttpFake shared;
  testThen(
    'Http.fake() of a setUpAll stays, without what a test added',
    before: () async {
      shared = Http.fake({'*a.test/*': Http.response('shared')});
      await Http.get('http://a.test/before');
    },
    body: () async {
      expect((await Http.get('http://a.test/')).body, 'shared');
      Http.fake({
        '*a.test/*': Http.response('own'),
        '*b.test/*': Http.response('own'),
      });
      Http.preventStrayRequests();
      expect((await Http.get('http://a.test/')).body, 'own');
    },
    after: () async {
      expect(
        [for (final sent in shared.sent()) '${sent.url}'],
        ['http://a.test/before'],
      );
      expect((await Http.get('http://a.test/')).body, 'shared');
      expect((await Http.get('http://b.test/')).body, isEmpty);
    },
  );

  testThen(
    'Http.sequence() of a setUpAll begins anew behind a test',
    before: () => Http.fake({
      '*a.test/*': Http.sequence([Http.response('one'), Http.response('two')])
          .whenEmpty(Http.response('none')),
    }),
    body: () async {
      for (final body in ['one', 'two', 'none']) {
        expect((await Http.get('http://a.test/')).body, body);
      }
    },
    after: () async {
      for (final body in ['one', 'two', 'none']) {
        expect((await Http.get('http://a.test/')).body, body);
      }
    },
  );

  group('faked once for a group:', () {
    late MemoryDisk shared;
    late MailFake mail;

    void fakes() {
      mail = Mail.fake();
      shared = Storage.fake('public');
    }

    void areThere() {
      expect(Storage.disk('public'), same(shared));
      expect(mailer().faked, same(mail));
    }

    testThen(
      'a test may put its own in their place',
      before: fakes,
      body: () {
        areThere();
        Mail.fake();
        Storage.fake('public');
        expect(Storage.disk('public'), isNot(same(shared)));
      },
      after: areThere,
    );

    testThen(
      'a test may register disks',
      before: fakes,
      body: () {
        areThere();
        Storage.manager
          ..extend('public', () => MemoryDisk('public'))
          ..extend('extra', () => MemoryDisk('extra'));
        expect(Storage.disk('public'), isNot(same(shared)));
      },
      after: () {
        areThere();
        expect(Storage.manager.diskNames, isNot(contains('extra')));
      },
    );
  });

  group('a disk registered once for a group:', () {
    MemoryDisk make() => MemoryDisk('public');
    late Disk shared;

    testThen(
      'a test may register it again as it was',
      before: () {
        Storage.manager.extend('public', make);
        shared = Storage.disk('public');
      },
      body: () {
        Storage.manager.extend('public', make);
        expect(Storage.disk('public'), isNot(same(shared)));
      },
      after: () => expect(Storage.disk('public'), same(shared)),
    );
  });
}
