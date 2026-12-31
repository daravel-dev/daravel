// ignore_for_file: invalid_use_of_internal_member (which fake is in place)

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
    required void Function() body,
    required void Function() after,
    void Function()? before,
  }) => group(description, () {
    late void Function() putDisksBack;
    var ran = false;
    setUpAll(
      () => db.app.run(() {
        putDisksBack = Storage.manager.hold();
        before?.call();
      }),
    );
    tearDownAll(
      () => db.app.run(() {
        try {
          expect(ran, isTrue);
          after();
        } finally {
          Mail.restore();
          putDisksBack();
        }
      }),
    );
    db.test('in the test', () {
      body();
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
