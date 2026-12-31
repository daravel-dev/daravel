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
void main() {
  tearDownAll(() => _dir.deleteSync(recursive: true));
  final db = refreshDatabase(_create);
  late MemoryDisk shared;
  late MailFake mail;

  Mailer mailer() => App.make<Mailer>();
  bool isFaked(Object? fake) => fake != null;

  db.test('nothing is faked before a test asks for it', () {
    expect(Storage.disk('local'), isA<LocalDisk>());
    Mail.fake();
    Notifications.fake();
    Broadcast.fake();
    Storage.fake();
    expect(Storage.disk('local'), isA<MemoryDisk>());
  });

  db.test('the fakes of the test before are gone', () {
    expect(isFaked(mailer().faked), isFalse, reason: 'Mail');
    expect(isFaked(Notifications.manager.faked), isFalse, reason: 'Notif.');
    expect(isFaked(Broadcast.manager.faked), isFalse, reason: 'Broadcast');
    expect(Storage.disk('local'), isA<LocalDisk>());
  });

  group('faked once for a group', () {
    late void Function() putDisksBack;
    setUpAll(
      () => db.app.run(() {
        putDisksBack = Storage.manager.hold();
        mail = Mail.fake();
        shared = Storage.fake('public');
      }),
    );
    // The tests outside the group may come after it.
    tearDownAll(
      () => db.app.run(() {
        Mail.restore();
        putDisksBack();
      }),
    );

    db.test('a test may put its own in their place', () async {
      expect(Storage.disk('public'), same(shared));
      expect(mailer().faked, same(mail));
      Mail.fake();
      Storage.fake('public');
      expect(Storage.disk('public'), isNot(same(shared)));
    });

    db.test('those of the group are there again', () {
      expect(Storage.disk('public'), same(shared));
      expect(mailer().faked, same(mail));
    });

    db.test('a test may register disks', () {
      expect(Storage.disk('public'), same(shared));
      Storage.manager
        ..extend('public', () => MemoryDisk('public'))
        ..extend('extra', () => MemoryDisk('extra'));
      expect(Storage.disk('public'), isNot(same(shared)));
    });

    db.test('and after it they are what they were', () {
      expect(Storage.disk('public'), same(shared));
      expect(Storage.manager.diskNames, isNot(contains('extra')));
    });
  });
}
