import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

DatabaseNotification _row(Object? createdAt, [Object? readAt]) =>
    DatabaseNotification.fromRow({
      'id': '9b2f0f5e-5f0a-4a3e-9d1e-0c6a1d2b3c4d',
      'type': r'App\Notifications\InvoicePaid',
      'data': '{}',
      'read_at': readAt,
      'created_at': createdAt,
    });

/// The dates of a `notifications` row: text without a zone is UTC, as
/// written, whatever the zone of the machine.
void main() {
  test('the SQL form and ISO-8601 without a zone are UTC', () {
    final notification = _row(
      '2026-10-26T08:00:00',
      '2026-10-26 08:00:00.123456',
    );
    expect(notification.createdAt, DateTime.utc(2026, 10, 26, 8));
    expect(notification.createdAt!.isUtc, isTrue);
    expect(notification.readAt, DateTime.utc(2026, 10, 26, 8, 0, 0, 123, 456));
  });

  test('a zone or an offset names the instant', () {
    expect(
      _row('2026-10-26T08:00:00Z').createdAt,
      DateTime.utc(2026, 10, 26, 8),
    );
    expect(
      _row('2026-10-26 08:00:00+07:00').createdAt,
      DateTime.utc(2026, 10, 26, 1),
    );
  });

  test("the data that Laravel writes for an empty array is no data", () {
    final row = {'id': 'x', 'type': 'y', 'read_at': null, 'created_at': null};
    for (final data in ['[]', 'null', <Object?>[]]) {
      expect(
        DatabaseNotification.fromRow({...row, 'data': data}).data,
        isEmpty,
      );
    }
  });

  test('a list that Laravel stored has its numbers as names', () {
    DatabaseNotification of(Object? data) =>
        DatabaseNotification.fromRow({'id': '1', 'type': 't', 'data': data});
    expect(of('["invoice-7",8]').data, {'0': 'invoice-7', '1': 8});
  });

  test(
    'a scalar is no data, and keeps nobody from the other notifications',
    () {
      for (final data in ['"text"', '42', 'false']) {
        expect(
          DatabaseNotification.fromRow({'id': '1', 'type': 't', 'data': data})
              .data,
          isEmpty,
          reason: data,
        );
      }
    },
  );

  test('null, a DateTime and text that is not a date', () {
    final date = DateTime.utc(2026, 10, 26, 8);
    expect(_row(null).createdAt, isNull);
    expect(_row(date).createdAt, same(date));
    expect(_row('yesterday').createdAt, isNull);
    expect(_row(1793001600000).createdAt, isNull);
  });
}
