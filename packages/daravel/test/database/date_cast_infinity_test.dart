import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _Offer extends Model {
  static final ModelDefinition<_Offer> definition = ModelDefinition<_Offer>(
    table: 'offers',
    factory: _Offer.new,
    guarded: [],
    casts: {'ends_at': Cast.dateTime, 'title': Cast.string},
  );
  @override
  ModelDefinition<_Offer> get modelDefinition => definition;
}

/// PostgreSQL's `infinity` is no [DateTime]: a date cast says so, as
/// Carbon's parse does in Laravel, and never reads it as "no date".
void main() {
  final casts = <String, Cast>{
    'dateTime': Cast.dateTime,
    'date': Cast.date,
    'dateTimeFormat': Cast.dateTimeFormat('Y-m-d'),
    'dateTimeIn': Cast.dateTimeIn('Asia/Makassar'),
    'dateIn': Cast.dateIn('Asia/Makassar'),
  };
  final saysSo = throwsA(
    isA<FormatException>().having(
      (e) => e.message,
      'message',
      allOf(contains('infinity'), contains('DateTime')),
    ),
  );

  for (final MapEntry(key: name, value: cast) in casts.entries) {
    test(
      'Cast.$name refuses to read infinity and -infinity, and writes it',
      () {
        expect(() => cast.get('infinity'), saysSo);
        expect(() => cast.get('-infinity'), saysSo);
        // Past the last DateTime, in September 275760.
        for (final far in ['5874897-01-01', '294276-01-01 00:00:00+00']) {
          expect(
            () => cast.get(far),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'message',
                contains("cannot hold PostgreSQL's $far"),
              ),
            ),
          );
        }
        // Years a DateTime holds: read, or no date, as before.
        for (final held in ['100000-01-01', '275759-12-31 00:00:00']) {
          expect(() => cast.get(held), returnsNormally);
        }
        expect(cast.get(null), isNull);
        expect(cast.get('no date'), isNull, reason: 'as before');
        expect(cast.get('2024-01-02'), isA<DateTime>());
        expect(cast.set('infinity'), 'infinity', reason: 'the column takes it');
      },
    );
  }

  test('a model with infinity in a cast column gives its other attributes, '
      'its raw value, and stays clean', () {
    final offer = _Offer.definition.hydrate({
      'id': 1,
      'title': 'open',
      'ends_at': 'infinity',
    });
    expect(offer.getAttr<String>('title'), 'open');
    expect(offer.attributes['ends_at'], 'infinity');
    expect(offer.isDirty(), isFalse);
    expect(() => offer.getAttr<DateTime?>('ends_at'), saysSo);
    expect(offer.toJson, saysSo);
    offer.setAttr('ends_at', DateTime.utc(2024));
    expect(offer.isDirty('ends_at'), isTrue);
  });

  test('a timestamp without a cast gives infinity as its text, and says so '
      'when a DateTime is asked for', () {
    final offer = _Offer.definition.hydrate({'created_at': '-infinity'});
    expect(offer.getAttr<Object?>('created_at'), '-infinity');
    expect(() => offer.getAttr<DateTime?>('created_at'), saysSo);
  });

  test('the custom cast of the upgrade note reads infinity as null, and '
      'leaves the rest to the cast in it', () {
    for (final own in [Cast.dateTime, Cast.dateTimeIn('Asia/Makassar')]) {
      final cast = Cast.custom<Object>(
        get: (raw) => raw == 'infinity' ? null : own.get(raw),
        set: own.set,
      );
      expect(cast.get('infinity'), isNull);
      expect(() => cast.get('-infinity'), saysSo);
      expect(cast.set(null), isNull);
      expect(cast.set('infinity'), 'infinity');
      for (final value in [DateTime.utc(2024), '2024-01-01T08:00:00+08:00']) {
        final stored = cast.set(value);
        expect(stored, own.set(value));
        expect(cast.get(stored), DateTime.utc(2024));
      }
    }
  });

  test('parseDateTime still takes the text for no date', () {
    expect(parseDateTime('infinity'), isNull);
    expect(parseDateTime('-infinity'), isNull);
  });
}
