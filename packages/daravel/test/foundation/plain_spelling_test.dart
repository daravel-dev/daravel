import 'dart:io';
import 'dart:math';

import 'package:daravel/src/foundation/plain_spelling.dart';
import 'package:test/test.dart';

void main() {
  test('a text in its plain spelling is given back as it is', () {
    for (final text in const [
      'ana.b+c@x.io|127.0.0.1',
      'user:100|10.0.0.10|::1',
      '2001:db8:0:1::a0',
      'a0b00c-0',
      // Hex digits are no number, whatever they begin with.
      'user:01a2b3c4-05d6-7e08-9f0a-0b1c2d3e4f50',
      'voucher:007abc',
      'ana+1@x.io',
      '',
    ]) {
      expect(plainSpelling(text), same(text));
    }
  });

  test('other spellings of a text have the same plain one', () {
    const spellings = <String, List<String>>{
      'ana@x.io': [
        'Ana@X.io',
        'ÀNÁ@x.io',
        'åña@x.io',
        // The accent as a character of its own.
        'a\u0301na@x.io',
        // Wide letters, as an input method for Japanese writes them.
        'ａｎａ＠ｘ．ｉｏ',
        ' ana@x.io  ',
        'ana@x.io\t\n',
        // What comes along with a copied text: a no-break space, marks of
        // direction, a soft hyphen, a byte order mark.
        '\u00a0ana@x.io\u200e',
        '\u202aana\u00ad@x.io\u202c',
        '\ufeffana@x.io\u0000',
      ],
      'strasse': ['straße', 'STRAßE'],
      'oeuvre': ['œuvre', 'Œuvre'],
      'aero': ['ærø', 'Ærø'],
      // One blank between two words, and none beside a sign.
      'dang van lam': ['Đặng Văn Lâm', ' Đặng\t Văn\u00a0\u3000Lâm '],
      'a@x.io|b c': ['a@x.io | b  c', 'a @ x.io\n|\nb\nc'],
      'lodz': ['Łódź'],
      'ilgaz': ['ılgaz', 'İlgaz', 'ILGAZ'],
      '8123456789': [
        '٠٨١٢٣٤٥٦٧٨٩',
        '۰۸۱۲۳۴۵۶۷۸۹',
        '०८१२३४५६७८९',
        '０８１２３４５６７８９',
      ],
      'семен': ['Семён', 'СЕМЕ\u0308Н'],
      'ιωαννησ': ['Ιωάννης', 'ἸΩΆΝΝΗΣ'],
      '\u0627\u062d\u0645\u062f': [
        '\u0623\u062d\u0645\u062f',
        '\u0623\u064e\u062d\u0645\u064e\u062f',
      ],
      // Hebrew without its points and without the forms at the end of a word,
      // Thai without the mark of a tone.
      '\u05e9\u05dc\u05d5\u05de': [
        '\u05e9\u05dc\u05d5\u05dd',
        '\u05e9\u05b8\u05c1\u05dc\u05d5\u05b9\u05dd',
      ],
      '\u0e19\u0e2d\u0e07': ['\u0e19\u0e49\u0e2d\u0e07'],
      // Japanese: katakana for hiragana, small and voiced ones as the others,
      // half the width.
      'タロウ': ['たろう', 'ﾀﾛｳ', 'ダロウ', 'タロゥ'],
      'ケン': ['けん', 'ｹﾝ', 'ゖん', 'ヶン'],
      'カツ・ハーテイ': ['がっ・ぱーてぃ', 'ｶﾞｯ･ﾊﾟｰﾃｨ', 'カ\u3099ッ・ハ\u309aーティ'],
      // Georgian in capitals, Ukrainian with a letter that many keyboards lack.
      'დავით': ['ᲓᲐᲕᲘᲗ'],
      'галаган': ['Ґалаґан'],
      // Thai with a vowel that is written as one or as two.
      '\u0e19\u0e32': ['\u0e19\u0e33', '\u0e19\u0e4d\u0e32'],
      // A number, which a column of numbers keeps without what is before it.
      '812345': [
        '0812345',
        '000812345',
        '+812345',
        '+0812345',
        ' + 812345',
        '٠٠٨١٢٣٤٥',
        '＋８１２３４５',
      ],
      '0': ['00', '+0', '0000'],
      'user:7|10.0.0.1|a 5': [
        'user:007|10.00.0.01|a 05',
        'User:+7|10.0.0.1|a 5',
      ],
      'ana+1@x.io': ['ana+01@x.io'],
    };
    for (final MapEntry(key: plain, value: others) in spellings.entries) {
      for (final other in others) {
        expect(plainSpelling(other), plain, reason: other);
      }
    }
  });

  test('letters that Unicode takes for one text have one plain spelling', () {
    final pairs = File('test/foundation/fixtures/unicode_letters.txt')
        .readAsLinesSync()
        .where((line) => !line.startsWith('#'))
        .expand((line) => line.split(' '))
        .map((pair) => pair.split(RegExp('[=.]')))
        .map((units) => [for (final unit in units) int.parse(unit, radix: 16)])
        .toList();
    expect(pairs, hasLength(greaterThan(1400)));
    final apart = <String>[
      for (final [one, ...parts] in pairs)
        if (plainSpelling('a${String.fromCharCode(one)}b') !=
            plainSpelling('a${String.fromCharCodes(parts)}b'))
          one.toRadixString(16),
      // Hangul: a syllable and its two or three letters.
      for (var i = 0; i < 11172; i++)
        if (plainSpelling('a${String.fromCharCode(0xac00 + i)}b') !=
            plainSpelling(
              'a${String.fromCharCodes([
                0x1100 + i ~/ 588, //
                0x1161 + i % 588 ~/ 28,
                if (i % 28 > 0) 0x11a7 + i % 28,
              ])}b',
            ))
          (0xac00 + i).toRadixString(16),
    ];
    expect(
      apart,
      isEmpty,
      reason: '${apart.length}: ${apart.take(40).join(' ')}',
    );
    // A text of nothing but letters that become three.
    expect(plainSpelling('김' * 99), plainSpelling('\u1100\u1175\u11b7' * 99));
    expect(plainSpelling('\u0ccb' * 99), '\u0cc6\u0cc2\u0cd5' * 99);
    expect(plainSpelling('김'), isNot(plainSpelling('긴')));
    expect(plainSpelling('김'), isNot(plainSpelling('기')));
  });

  test('other letters stay other letters', () {
    for (final (a, b) in const [
      ('a', 'b'),
      ('ana1', 'ana2'),
      ('か', 'き'),
      ('カ', 'キ'),
      ('ソ', 'ン'),
      ('山', '川'),
      ('ж', 'з'),
      ('a.b', 'ab'),
      ('a+b', 'ab'),
      ('1 23', '12 3'),
      ('か な', 'かな'),
      ('😀', '😁'),
      ('ⓐ', 'a'),
      ('70', '7'),
      ('a07', 'a7'),
      ('07a', '7a'),
      ('+7a', '7a'),
      ('05-1a', '5-1b'),
      ('1 07', '107'),
      ('0 7', '7'),
      ('-7', '7'),
      ('a+7', 'a7'),
      // The vowels of a script that writes them around their consonant.
      ('राम', 'रमा'),
      ('रीमा', 'रोमी'),
      ('กี', 'กู'),
      ('क्या', 'कया'),
    ]) {
      expect(plainSpelling(a), isNot(plainSpelling(b)), reason: '$a $b');
    }
  });

  test('it is that of its parts with a sign between, and its own', () {
    final random = Random(20261230);
    // Letters of every kind that it knows, and some that it does not.
    int rune() => switch (random.nextInt(11)) {
      9 => 0x3040 + random.nextInt(0xc0),
      10 => 0xf900 + random.nextInt(0x700),
      0 => random.nextInt(0x80),
      8 => '0+7 '.codeUnitAt(random.nextInt(4)),
      1 => 0x80 + random.nextInt(0x180),
      2 => 0x200 + random.nextInt(0x500),
      3 => 0x1e00 + random.nextInt(0x300),
      4 => 0xff00 + random.nextInt(0xf0),
      5 => random.nextInt(0xd800),
      6 => 0x1d400 + random.nextInt(0x400),
      _ => 0x61 + random.nextInt(26),
    };
    String text() => String.fromCharCodes([
      for (var i = random.nextInt(9); i > 0; i--) rune(),
    ]);
    for (var i = 0; i < 20000; i++) {
      final a = text(), b = text();
      final plain = plainSpelling(a);
      expect(
        plainSpelling('$a|$b'),
        '$plain|${plainSpelling(b)}',
        reason: '$a|$b',
      );
      expect(plainSpelling(plain), plain, reason: a);
      expect(plainSpelling(a.toLowerCase()), plain, reason: a);
    }
  });
}
