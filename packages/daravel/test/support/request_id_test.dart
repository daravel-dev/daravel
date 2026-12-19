import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  test('request ids are 24 lowercase hex characters and unique', () {
    final ids = {for (var i = 0; i < 1000; i++) RequestId.generate()};
    expect(ids, hasLength(1000));
    for (final id in ids) {
      expect(id, matches(RegExp(r'^[0-9a-f]{24}$')));
    }
  });

  test('isValid: 8 to 128 of letters, digits, dot, underscore and dash', () {
    for (final value in <String>[
      'abcdefgh',
      'a' * 128,
      'Req_1.2-3',
      // nginx's \$request_id, a UUID, a ULID.
      '5f0c3b2a9d8e4f1a8b7c6d5e4f3a2b1c',
      '123e4567-e89b-12d3-a456-426614174000',
      '01ARZ3NDEKTSV4RRFFQ69G5FAV',
    ]) {
      expect(RequestId.isValid(value), isTrue, reason: value);
    }
    for (final value in <String>[
      '',
      'abcdefg',
      'a' * 129,
      'abc defgh',
      'abcdefgh ',
      ' abcdefgh',
      'abcdefgh\r\nx-evil: 1',
      'abcdefgh\n',
      'abcd\tefgh',
      'abcdefgh,ijklmnop',
      'abcdefgh, ijklmnop',
      'abcd/efgh',
      'abcd+efgh',
      'abcd=efgh',
      'abcdéfgh',
      'abcd\u0000efgh',
    ]) {
      expect(RequestId.isValid(value), isFalse, reason: value);
    }
  });
}
