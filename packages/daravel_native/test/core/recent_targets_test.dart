import 'dart:math';
import 'dart:typed_data';

import 'package:daravel_native/src/core/recent_targets.dart';
import 'package:daravel_native/src/core/transport.dart';
import 'package:test/test.dart';

/// The targets that are not read again: whatever came before, each is what
/// [coreTarget] makes of its own bytes.
void main() {
  late RecentTargets targets;
  late List<String> read;

  setUp(() {
    read = [];
    targets = RecentTargets((target) {
      read.add(target);
      return coreTarget(target);
    });
  });

  /// [target] behind other bytes, as it lies in a batch.
  Uri of(String target, [int before = 7]) {
    final batch = Uint8List.fromList([
      ...List.filled(before, 0x2f),
      ...target.codeUnits,
      0x61,
    ]);
    return targets.read(
      batch,
      ByteData.sublistView(batch),
      before,
      target.length,
    );
  }

  test('a target that comes again and again is read twice', () {
    for (var i = 0; i < 5; i++) {
      expect('${of('/api/hello', i)}', '/api/hello');
    }
    expect(read, ['/api/hello', '/api/hello']);
  });

  test('targets that differ in one byte are told apart', () {
    // Every place in the target, so also those that the search does not look
    // at before it compares.
    const target = '/api/users/12345/posts/67890/comments';
    for (var i = 0; i < 3; i++) {
      expect(of(target).path, target);
    }
    for (var at = 1; at < target.length; at++) {
      final other = target.replaceRange(
        at,
        at + 1,
        target[at] == 'x' ? 'y' : 'x',
      );
      expect(of(other).path, other);
      expect(of(target).path, target);
    }
    for (var length = 1; length < target.length; length++) {
      final start = target.substring(0, length);
      expect(of(start).path, start);
    }
  });

  test('targets which come once push none out, wherever they differ', () {
    const target = '/api/users/12345/posts/67890/comments';
    final kept = [for (var i = 0; i < 3; i++) of(target)].last;
    for (var at = 1; at < target.length; at++) {
      of(target.replaceRange(at, at + 1, target[at] == 'x' ? 'y' : 'x'));
      expect(of(target), same(kept), reason: 'another at $at');
    }
  });

  test('one with a query keeps none of its place from being kept', () {
    // Alike in length and in the bytes that the search looks at.
    for (var i = 0; i < 4; i++) {
      expect('${of('/abcde12')}', '/abcde12');
      expect('${of('/a?cde12')}', '/a?cde12');
    }
    expect(read.where((target) => target == '/abcde12'), hasLength(2));
    expect(read.where((target) => target == '/a?cde12'), hasLength(4));
  });

  test('any order of any targets gives each its own', () {
    final random = Random(38);
    final all = [
      for (var i = 0; i < 400; i++)
        '/${String.fromCharCodes([for (var n = random.nextInt(9); n > 0; n--) 0x61 + random.nextInt(3)])}',
    ];
    for (var i = 0; i < 40000; i++) {
      final target = all[random.nextInt(all.length)];
      expect(of(target).path, target);
    }
    expect(read.length, lessThan(40000));
  });

  test('a target that is refused is refused each time', () {
    for (var i = 0; i < 4; i++) {
      expect(() => of('/a/../b'), throwsFormatException);
      expect(() => of(r'/a\b'), throwsFormatException);
    }
  });

  test('what may hold a secret, and what is long, is not kept', () {
    final long = '/${'a' * RecentTargets.longest}';
    for (var i = 0; i < 3; i++) {
      expect(of('/reset?token=abc').query, 'token=abc');
      expect(of(long).path, long);
      expect(of('').path, '');
    }
    expect(read.where((target) => target == '/reset?token=abc'), hasLength(3));
    expect(read.where((target) => target == long), hasLength(3));
  });
}
