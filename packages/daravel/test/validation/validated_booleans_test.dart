import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// `in:0,1` takes `true`, for PHP writes it "1" and Laravel compares that. So
/// whoever reads the value as another type gets what PHP's cast gives.
void main() {
  Request post(Map<String, Object?> json) =>
      Request.fake(method: 'POST', path: '/flags', json: json);

  Future<ValidatedData> validated(String rules, Object? flag) =>
      post({'flag': flag}).validate({'flag': rules});

  test('a true that `in` takes reads as 1', () async {
    final data = await validated('required|in:0,1', true);
    expect(data.integer('flag'), 1);
    expect(data.maybeInteger('flag'), 1);
    expect(data.number('flag'), 1);
    expect(data.decimal('flag'), 1.0);
    expect(data.string('flag'), '1');
    expect(data.maybeString('flag'), '1');
    expect(data.boolean('flag'), isTrue);
    expect(data.field(const Field<int>('flag')), 1);
    expect(data.field(const Field<int?>('flag')), 1);
    expect(data.field(const Field<double>('flag')), 1.0);
    expect(data.field(const Field<num>('flag')), 1);
    expect(data.field(const Field<bool>('flag')), isTrue);
    expect(data.field(const Field<String>('flag')), '1');
    expect(data.field(const Field<String?>('flag')), '1');
    expect(data.get('flag'), isTrue, reason: 'as it was sent');
  });

  test('a false reads as 0, and as no text', () async {
    final data = await validated('boolean', false);
    expect(data.integer('flag'), 0);
    expect(data.maybeInteger('flag'), 0);
    expect(data.number('flag'), 0);
    expect(data.decimal('flag'), 0.0);
    expect(data.string('flag'), '');
    expect(data.maybeString('flag'), '');
    expect(data.field(const Field<int>('flag')), 0);
    expect(data.field(const Field<String>('flag')), '');
  });

  test(
    'a whole number written with a point reads as `in` compared it',
    () async {
      final data = await validated('in:0,1', 1.0);
      expect(data.integer('flag'), 1);
      expect(data.string('flag'), '1');
      expect(data.maybeString('flag'), '1');
      expect(data.field(const Field<String>('flag')), '1');
      expect(data.boolean('flag'), isTrue);
    },
  );

  test('the items of a list read as a field of their type does', () async {
    final data =
        await post({
          'v': [true, 2, '1', 2.0],
          'none': [null, '3'],
          'maps': [
            {'id': 1},
          ],
        }).validate({
          'v': 'array',
          'v.*': 'in:1,2',
          'none': 'array',
          'none.*': 'nullable|integer',
          'maps': 'array',
          'maps.*.id': 'integer',
        });
    expect(data.list<int>('v'), [1, 2, 1, 2]);
    expect(data.list<String>('v'), ['1', '2', '1', '2']);
    expect(data.list<num>('v'), [1, 2, 1, 2]);
    expect(data.list<Object?>('v'), [true, 2, '1', 2.0], reason: 'as sent');
    expect(data.list<int?>('none'), [null, 3]);
    expect(data.list<Map<String, Object?>>('maps').single['id'], 1);
    expect(data.list<ValidatedData>('maps').single.integer('id'), 1);
  });

  test('an empty text, which the rules let through, is null where the type '
      'has that', () async {
    final data = await post({
      'ids': ['1', '', ' '],
    }).validate({'ids': 'array', 'ids.*': 'nullable|integer'});
    expect(data.list<int?>('ids'), [1, null, null]);
    final others =
        await post({
          'lists': [
            <Object?>[1],
            '',
          ],
          'list': '',
        }).validate({
          'lists': 'array',
          'lists.*': 'nullable|array',
          'list': 'nullable|array',
        });
    expect(others.list<List<Object?>?>('lists'), [
      [1],
      null,
    ]);
    expect(others.list<Object?>('lists').last, '', reason: 'as sent');
    expect(others.field(const Field<List<Object?>?>('list')), isNull);
    expect(data.list<String?>('ids'), ['1', '', ' '], reason: 'a text');
    expect(() => data.list<int>('ids'), throwsStateError);
  });

  test('an item that has no such value says which one and what it is', () {
    expect(
      () => const ValidatedData({
        'v': [1, 'secret'],
      }).list<int>('v'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          allOf(
            contains('[v.1]'),
            contains('String of length 6'),
            isNot(contains('secret')),
          ),
        ),
      ),
    );
    // Null is a value of `int?`; an item that is no number is not.
    const some = ValidatedData({
      'v': ['1', null, 'secret'],
    });
    expect(
      () => some.list<int?>('v'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          allOf(contains('[v.2]'), contains('String of length 6')),
        ),
      ),
    );
    expect(
      () => const ValidatedData({
        'v': [1, null],
      }).list<int>('v'),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('[v.1]'),
        ),
      ),
    );
  });

  test('the text of any other number keeps its digits', () async {
    for (final number in [2, -7, 1.5, 0.1, 123456789012345.67, 1e300]) {
      final data = await validated('numeric', number);
      expect(data.string('flag'), '$number');
      expect(data.maybeString('flag'), '$number');
    }
  });

  test(
    'the input of a request reads as (int), (float) and (string) do',
    () async {
      final request = post({
        'on': true,
        'off': false,
        'ten': 10.0,
        'some': 0.1,
      });
      expect(await request.integer('on'), 1);
      expect(await request.float('on'), 1.0);
      expect(await request.integer('off', 5), 0);
      expect(await request.float('off', 5), 0.0);
      expect(await request.integer('missing', 5), 5);
      expect(await request.string('on'), '1');
      expect(await request.string('off', 'x'), '');
      expect(await request.string('ten'), '10');
      expect(await request.string('some'), '0.1');
      expect(await request.string('missing', 'x'), 'x');
    },
  );
}
