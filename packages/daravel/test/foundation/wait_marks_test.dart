import 'package:daravel/daravel.dart';
import 'package:daravel/src/foundation/wait_marks.dart';
import 'package:test/test.dart';

void main() {
  Future<void> inScope(void Function() body) =>
      Container().runScoped<void>('request', (_) => body());

  String? telling() => WaitMark.telling(Scope.current)?.name;

  test('nothing is kept outside a scope', () {
    expect(WaitMark.enter(WaitKind.query, 'pgsql'), isNull);
    expect(WaitMark.telling(null), isNull);
  });

  test('waits end in any order: what is left is what is told', () async {
    await inScope(() {
      final a = WaitMark.enter(WaitKind.query, 'a')!;
      final b = WaitMark.enter(WaitKind.query, 'b')!;
      final c = WaitMark.enter(WaitKind.query, 'c')!;
      expect(telling(), 'a', reason: 'the oldest');
      b.leave();
      expect(telling(), 'a');
      a.leave();
      expect(telling(), 'c');
      final d = WaitMark.enter(WaitKind.query, 'd')!;
      expect(telling(), 'c');
      c.leave();
      expect(telling(), 'd');
      d.leave();
      expect(telling(), isNull);
    });
  });

  test('the kind that says most is told, however old the others', () async {
    await inScope(() {
      final marks = [
        for (final kind in WaitKind.values.reversed)
          WaitMark.enter(kind, kind.label)!,
      ];
      for (final (index, kind) in WaitKind.values.indexed) {
        expect(telling(), kind.label);
        marks[marks.length - 1 - index].leave();
      }
      expect(telling(), isNull);
    });
  });

  test("one scope's waits are not another's", () async {
    await inScope(() {
      WaitMark.enter(WaitKind.syncJob, 'job');
    });
    await inScope(() => expect(telling(), isNull));
  });
}
