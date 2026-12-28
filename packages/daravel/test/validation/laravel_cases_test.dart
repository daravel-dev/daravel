import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// Cases of Laravel's own `ValidationValidatorTest.php` (12.75.0) that
/// answered otherwise here; the lines are those of that file.
void main() {
  Future<bool> ok(Map<String, Object?> data, Map<String, Object> rules) async =>
      (await Validator(data, rules).run()).isEmpty;

  group('with date_format, a field compared with that has no value', () {
    const start = 'date_format:d/m/Y|before:ends';

    test('says nothing against the date (:6899, :7070)', () async {
      for (final data in [
        {'start': '31/12/2012', 'ends': null},
        {'start': '31/12/2012'},
      ]) {
        expect(
          await ok(data, {
            'start': start,
            'ends': 'nullable|date_format:d/m/Y|after:start',
          }),
          isTrue,
          reason: '$data',
        );
      }
      expect(
        await ok(
          {'foo': '2012-01-15 11:00', 'bar': null},
          {
            'foo': 'date_format:Y-m-d H:i|before_or_equal:bar',
            'bar': 'date_format:Y-m-d H:i|nullable',
          },
        ),
        isTrue,
      );
    });

    test('under a wildcard, each element by its own', () async {
      expect(
        (await Validator(
          {
            'items': [
              {'from': '02/01/2026', 'to': null},
              {'from': '02/01/2026', 'to': '01/01/2026'},
            ],
          },
          {'items.*.from': 'date_format:d/m/Y|before:items.*.to'},
        ).run()).keys,
        ['items.1.from'],
      );
    });

    test('one that has a value has to be a date, as before', () async {
      expect(
        await ok({'start': '31/12/2012', 'ends': 'x'}, {'start': start}),
        isFalse,
      );
      expect(
        await ok(
          {'start': '31/12/2012', 'ends': '30/12/2012'},
          {'start': start},
        ),
        isFalse,
      );
      expect(await ok({'start': 'x', 'ends': null}, {'start': start}), isFalse);
    });

    test('a date that is not read here is no field without a value', () async {
      for (final date in ['next monday', '2012-01-15Z', '1/2/2012', '']) {
        expect(
          await ok(
            {'start': '31/12/2012'},
            {'start': 'date_format:d/m/Y|before:$date'},
          ),
          isFalse,
          reason: date,
        );
      }
    });

    test('without date_format it fails, as the guide says', () async {
      expect(
        await ok(
          {'start': '2012-12-31', 'ends': null},
          {'start': 'before:ends'},
        ),
        isFalse,
      );
    });
  });

  group('a parameter in double quotes', () {
    List<Object?> values(String dsl) =>
        (RuleParser.parse(dsl).last as InRule).values;

    test('may hold a comma, a quote and a line break (:4451-:4457)', () async {
      expect(
        await ok(
          {
            'name': ['foo,bar', 'qux'],
          },
          {'name': 'array|in:"foo,bar",baz,qux'},
        ),
        isTrue,
      );
      expect(
        await ok({'name': 'f"o"o'}, {'name': 'in:"f""o""o",baz,qux'}),
        isTrue,
      );
      expect(await ok({'name': 'a,b\nc,d'}, {'name': 'in:"a,b\nc,d"'}), isTrue);
      expect(await ok({'name': 'foo'}, {'name': 'in:"foo,bar",baz'}), isFalse);
    });

    test('is read as str_getcsv reads it', () {
      expect(values('in:"a","b",c'), ['a', 'b', 'c']);
      expect(values('in:"a" , "b"'), ['a ', 'b']);
      expect(values('in:" a ",b'), [' a ', 'b']);
      expect(values('in:"",b'), ['', 'b']);
      expect(values('in:"a"b,c'), ['ab', 'c']);
      expect(values('in:"a,b'), ['a,b']);
      expect(values(r'in:"a\"b",c'), [r'a\"b', 'c']);
      expect(values('in:"a",'), ['a', '']);
    });

    test('a quote further on is a character like any other', () {
      expect(values('in:5",6"'), ['5"', '6"']);
    });

    test('in a pattern it is part of the pattern', () async {
      expect(await ok({'a': '"x,"'}, {'a': 'regex:/^"x,"\$/'}), isTrue);
    });
  });

  test('distinct: a `*` stands for nothing too (:4580)', () async {
    Future<Iterable<String>> failing(
      Map<String, Object?> data,
      String key,
    ) async => (await Validator(data, {key: 'distinct'}).run()).keys;

    expect(
      await failing({
        'foo': {
          '': {
            'bar': {'a': 'baz', 'b': 'baz'},
          },
        },
      }, 'foo.*.bar.*'),
      ['foo..bar.a', 'foo..bar.b'],
    );
    // The key `a*` itself, compared with `a`, as `a[^.]*` has it.
    expect(
      await failing({
        'foo': [
          {'a*': 'x', 'a': 'x'},
        ],
      }, 'foo.*.a*'),
      ['foo.0.a*'],
    );
  });

  test('timezone:all, in any case, and all_with_bc (:6429-:6487)', () async {
    for (final group in ['all', 'All', 'ALL', 'All_with_BC', 'all_with_bc']) {
      for (final zone in ['UTC', 'Africa/Windhoek', 'Europe/London']) {
        expect(
          await ok({'zone': zone}, {'zone': 'timezone:$group'}),
          isTrue,
          reason: '$group $zone',
        );
      }
      expect(
        await ok({'zone': 'Mars/X'}, {'zone': 'timezone:$group'}),
        isFalse,
      );
    }
    expect(
      await ok({'zone': 'Europe/London'}, {'zone': 'timezone:asia'}),
      isFalse,
    );
  });
}
