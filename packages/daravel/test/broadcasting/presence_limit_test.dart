import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../database/support/test_databases.dart';

/// #152: a presence channel holds at most `max_members` users
/// (`REVERB_APP_MAX_PRESENCE_MEMBERS`). The join of a new user past it is
/// refused (`full`) and changes nothing; another connection of a member,
/// and a subscription without a user, always join. The same in every
/// shared state: the coordinator's and the database's (Redis has its own
/// test in daravel_redis).
void main() {
  Map<String, Object?> join(String socket, String? user, {int max = 2}) => {
    'channel': 'presence-room',
    'socket': socket,
    'user_id': user,
    'user_info': user == null ? null : {'name': 'u$user'},
    'max_members': max,
  };

  Future<void> contract(
    Future<Object?> Function(String op, Map<String, Object?> args) call,
  ) async {
    Future<Map<Object?, Object?>> joined(
      String socket,
      String? user, {
      int max = 2,
    }) async => (await call('join', join(socket, user, max: max)))! as Map;
    Future<int> users() async =>
        ((await call('channel', {'channel': 'presence-room'}))!
                as Map)['user_count']!
            as int;

    expect((await joined('s1', '1'))['added'], isTrue);
    expect((await joined('s2', '2'))['added'], isTrue);
    final refused = await joined('s3', '3');
    expect(refused['full'], isTrue);
    expect(refused['added'], isFalse);
    expect(await users(), 2, reason: 'the refused user is not a member');
    // Another connection of a member is not a new member.
    final again = await joined('s4', '1');
    expect(again['full'], isNot(isTrue));
    expect((again['members']! as Map).keys, ['1', '2']);
    // The same connection subscribing again stays.
    expect((await joined('s2', '2'))['full'], isNot(isTrue));
    // 0: no limit.
    expect((await joined('s5', '5', max: 0))['added'], isTrue);
    expect(await users(), 3);
    // A member leaving makes room.
    await call('leave', {'channel': 'presence-room', 'socket': 's5'});
    await call('leave', {'channel': 'presence-room', 'socket': 's2'});
    expect((await joined('s3', '3'))['added'], isTrue);
  }

  test("the coordinator's channel state", () async {
    final service = ChannelMembershipService();
    await contract((op, args) async => service.handle(op, args));
  });

  test("the database's channel state", () async {
    final dir = Directory.systemTemp.createTempSync('daravel_presence_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final app = Application.configure(basePath: dir.path).withEnv({
      'APP_ENV': 'testing',
      'DB_DATABASE': '${dir.path}/presence.sqlite',
    }).create();
    await app.boot();
    addTearDown(app.shutdown);
    await app.run(() async {
      final db = App.make<DatabaseManager>();
      final schema = await freshSchema(db, const [
        'broadcast_messages',
        'broadcast_members',
        'broadcast_servers',
        'broadcast_cache',
      ]);
      await const CreateBroadcastingTables().up(schema);
      final state = DatabaseChannelState(db, server: 'a');
      await contract(state.call);
    });
  });

  // Joins at once: each reads the members, then writes. Without a lock
  // two of them both see room for one more.
  group('joins at once never pass the limit', () {
    final pg = Platform.environment['DARAVEL_TEST_PG'];
    for (final (name, open) in [
      ('sqlite', sqliteInMemory),
      if (pg != null && pg.isNotEmpty)
        ('pgsql', () => postgresFromUrl(pg, pool: 8)),
    ]) {
      test('in the database ($name)', () async {
        final db = open();
        addTearDown(db.closeAll);
        final schema = await freshSchema(db, const [
          'broadcast_messages',
          'broadcast_members',
          'broadcast_servers',
          'broadcast_cache',
        ]);
        await const CreateBroadcastingTables().up(schema);
        final state = DatabaseChannelState(db, server: 'a');
        final results = await Future.wait([
          for (var i = 0; i < 40; i++)
            state.call('join', join('s$i', '$i', max: 4)),
        ]);
        final full = results.where((r) => (r! as Map)['full'] == true);
        expect(full, hasLength(36));
        final channel =
            (await state.call('channel', {'channel': 'presence-room'}))! as Map;
        expect(channel['user_count'], 4);
      }, tags: name == 'pgsql' ? 'integration' : null);
    }
  });
}
