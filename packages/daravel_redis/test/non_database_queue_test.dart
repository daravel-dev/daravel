import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// Pulse's dashboard keeps its deadline for a read of a queue that keeps
/// its jobs outside the application's database.
void main() {
  test('RedisQueue keeps its jobs outside the database', () {
    NonDatabaseQueueDriver marked(RedisQueue queue) => queue;
    expect(marked, isNotNull);
  });
}
