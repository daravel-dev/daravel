import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The message of `gt`, `gte`, `lt` and `lte` against a field that is `true`
/// or `false`: Laravel's `getSize` (`laravel/framework` 12.75 `ValidatesAttributes.php`
/// :3185-3203) counts the characters of PHP's text of it, one for `true` and
/// none for `false`.
void main() {
  Future<String?> error(Object? value, String rule, Object? other) async =>
      (await Validator(
        {'x': value, 'other': other},
        {'x': rule},
      ).run())['x']?.single;

  test('the message gives its size', () async {
    expect(
      await error('abc', 'lt:other', true),
      'The x field must be less than 1 characters.',
    );
    expect(
      await error(5, 'gt:other', false),
      'The x field must be greater than 0.',
    );
    expect(
      await error([1], 'gte:other', true),
      'The x field must have 1 items or more.',
    );
  });

  test('nothing passes against one, as before', () async {
    expect(
      await error(true, 'gt:other', false),
      'The x field must be greater than 0 characters.',
    );
  });

  test('a field that is not there or null is named, as before', () async {
    expect(
      await error('abc', 'lt:other', null),
      'The x field must be less than other characters.',
    );
  });
}
