import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// PHP 8.1 writes the case of an enum as `E:<length>:"<class>:<case>";`, and
/// one that is there already as `r:<number>;`: its place among the values, from
/// 1, the keys of arrays and the names of properties not counted.
void main() {
  const hearts = PhpEnum('Suit', 'Hearts');

  test('a case is read and written', () {
    expect(phpUnserialize('E:11:"Suit:Hearts";'), hearts);
    expect(phpSerialize(hearts), 'E:11:"Suit:Hearts";');
    expect(looksPhpSerialized('E:11:"Suit:Hearts";'), isTrue);
    expect(hearts, isNot(const PhpEnum('Suit', 'Spades')));
    expect('$hearts', 'PhpEnum(Suit::Hearts)');
  });

  test('its length counts bytes', () {
    const text = r'E:9:"App\É:Ä";';
    final value = phpUnserialize(text);
    expect(value, const PhpEnum(r'App\É', 'Ä'));
    expect(phpSerialize(value), text);
  });

  test('a second one of the same case is the first again', () {
    // serialize(['a' => [1, Suit::Hearts], 'b' => (object) ['c' =>
    // Suit::Hearts], 'd' => Suit::Hearts, 'e' => Suit::Spades, 'f' =>
    // Suit::Spades])
    expect(
      phpUnserialize(
        'a:5:{s:1:"a";a:2:{i:0;i:1;i:1;E:11:"Suit:Hearts";}'
        's:1:"b";O:8:"stdClass":1:{s:1:"c";r:4;}s:1:"d";r:4;'
        's:1:"e";E:11:"Suit:Spades";s:1:"f";r:8;}',
      ),
      {
        'a': [1, hearts],
        'b': const PhpObject('stdClass', {'c': hearts}),
        'd': hearts,
        'e': const PhpEnum('Suit', 'Spades'),
        'f': const PhpEnum('Suit', 'Spades'),
      },
    );
  });

  test('anything else is refused', () {
    for (final bad in [
      'E:4:"Suit";',
      'E:5:"Suit:";',
      'E:7:":Hearts";',
      'E:12:"Suit:Hearts";',
      'E:11:"Suit:Hearts"',
      'a:1:{E:11:"Suit:Hearts";i:1;}',
      // Of a value that is no enum, or is not there.
      'a:2:{i:0;i:1;i:1;r:2;}',
      'a:2:{i:0;E:11:"Suit:Hearts";i:1;r:3;}',
      'a:2:{i:0;E:11:"Suit:Hearts";i:1;R:2;}',
    ]) {
      expect(() => phpUnserialize(bad), throwsFormatException, reason: bad);
    }
  });
}
