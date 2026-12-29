import 'dart:typed_data';

/// [text] in its plain spelling: in lower case, letters without accents and
/// other marks, wide forms and the digits of other scripts as `a` to `z` and
/// `0` to `9`, Japanese syllables in katakana, without what is not seen
/// (control characters, most marks), with no blanks but one between two
/// words and no zeros or plus before a number.
///
/// A text is typed in more ways than the one it is stored in, and a
/// database may find it by all of them: to MySQL's usual collations
/// `Ana@x.io`, `àna@x.io` and `ana@x.io` with a blank behind it are one
/// text, and to a column of numbers `7`, `007` and `+7`. What is counted by
/// a text that somebody typed is counted by its plain spelling.
///
/// The plain spelling of several texts with a sign between them (`|`, `:`)
/// is that of each, put together so.
String plainSpelling(String text) {
  if (_isPlain(text)) {
    return text;
  }
  final lower = text.toLowerCase();
  // A character becomes three at most.
  final plain = _Plain(lower.length * 3);
  for (var i = 0; i < lower.length; i++) {
    final unit = lower.codeUnitAt(i);
    if (unit >= _letters.length) {
      _addAbove(plain, unit);
    } else if (_letters[unit] case final letter when letter != _several) {
      plain.add(letter);
    } else {
      _parts[unit]!.forEach(plain.add);
    }
  }
  return plain.end();
}

const int _blank = 0x20;
const int _zero = 0x30;
const int _plus = 0x2b;

bool _isDigit(int unit) => unit >= _zero && unit <= 0x39;

/// Whether [unit] is a letter or a digit, or no ASCII.
bool _isInWord(int unit) =>
    unit >= 0x80 || (unit >= 0x61 && unit <= 0x7a) || _isDigit(unit);

/// A plain spelling while it is written, letter by letter.
final class _Plain {
  /// One of [most] code units at the most.
  _Plain(int most) : _units = Uint16List(most);

  final Uint16List _units;
  int _length = 0;

  /// Where the word begins that is being written; below 0 between two.
  int _word = -1;

  /// Whether there was a blank after the last word.
  bool _apart = false;

  /// Adds a letter, a sign or a blank; nothing for 0.
  void add(int unit) {
    if (unit == 0) {
      return;
    }
    if (_isInWord(unit)) {
      if (_word < 0) {
        if (_apart) {
          _units[_length++] = _blank;
        }
        _word = _length;
      }
    } else {
      _endWord();
      if (unit == _blank) {
        _apart = _length > 0 && _isInWord(_units[_length - 1]);
        return;
      }
    }
    _apart = false;
    _units[_length++] = unit;
  }

  /// Takes the zeros that a number begins with away, and the plus before it.
  /// A word that has letters too is no number.
  void _endWord() {
    final word = _word;
    if (word < 0) {
      return;
    }
    _word = -1;
    var from = word;
    while (from < _length - 1 && _units[from] == _zero) {
      from++;
    }
    for (var i = from; i < _length; i++) {
      if (!_isDigit(_units[i])) {
        return;
      }
    }
    var to = word;
    while (to > 0 && _units[to - 1] == _plus) {
      to--;
    }
    if (to > 0 && _isInWord(_units[to - 1])) {
      to = word;
    }
    if (to < from) {
      _units.setRange(to, to + _length - from, _units, from);
      _length -= from - to;
    }
  }

  /// The text.
  String end() {
    _endWord();
    return String.fromCharCodes(_units, 0, _length);
  }
}

/// Whether [text] is one of ASCII without capitals, blanks, control
/// characters and zeros or a plus before a number, as nearly every text is
/// that a server counts by.
bool _isPlain(String text) {
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit <= _blank || unit >= 0x7f || (unit >= 0x41 && unit <= 0x5a)) {
      return false;
    }
    if (_isDigit(unit) &&
        (i == 0 || !_isInWord(text.codeUnitAt(i - 1))) &&
        !_isPlainWord(text, i)) {
      return false;
    }
  }
  return true;
}

/// Whether the word of [text] that begins with the digit at [start] stays as
/// it is: no number, or one without a zero or a plus before it.
bool _isPlainWord(String text, int start) {
  var sign = start - 1;
  while (sign >= 0 && text.codeUnitAt(sign) == _plus) {
    sign--;
  }
  final afterPlus =
      sign < start - 1 && (sign < 0 || !_isInWord(text.codeUnitAt(sign)));
  if (!afterPlus && text.codeUnitAt(start) != _zero) {
    return true;
  }
  var end = start + 1;
  while (end < text.length && _isDigit(text.codeUnitAt(end))) {
    end++;
  }
  final isNumber = end == text.length || !_isInWord(text.codeUnitAt(end));
  return !isNumber || !afterPlus && end == start + 1;
}

/// Adds what a code unit past [_letters] becomes.
void _addAbove(_Plain plain, int unit) {
  switch (unit) {
    // A syllable of Hangul is its two or three letters.
    case >= 0xac00 && <= 0xd7a3:
      final syllable = unit - 0xac00;
      plain
        ..add(0x1100 + syllable ~/ 588)
        ..add(0x1161 + syllable % 588 ~/ 28)
        ..add(syllable % 28 == 0 ? 0 : 0x11a7 + syllable % 28);
    case >= 0xf900 && <= 0xfad9:
      final same = _ideographs[unit - 0xf900];
      String.fromCharCode(same == _itself ? unit : same).codeUnits
          .forEach(plain.add);
    case >= 0xfb1d && <= 0xfb4e:
      final same = _pointed.codeUnitAt(unit - 0xfb1d);
      plain.add(same == _itself ? unit : same);
    // The wide forms, as an input method writes them, and the narrow ones.
    case >= 0xff01 && <= 0xff5e:
      plain.add(unit - 0xfee0);
    case >= 0xff61 && <= 0xff9d:
      plain.add(_narrow.codeUnitAt(unit - 0xff61));
    // The marks of the narrow ones, the variation selectors, the byte order
    // mark.
    case 0xff9e || 0xff9f || (>= 0xfe00 && <= 0xfe0f) || 0xfeff:
      break;
    default:
      plain.add(unit);
  }
}

/// In [_letters]: one that becomes several, those in [_parts].
const int _several = 0xffff;

/// What each code unit below U+3100 becomes: 0 for nothing.
final Uint16List _letters = () {
  final letters = Uint16List(0x3100);
  final blank = RegExp(r'[\s\x85]');
  final unseen = RegExp(r'\p{C}', unicode: true);
  for (var unit = 0; unit < letters.length; unit++) {
    final text = String.fromCharCode(unit);
    letters[unit] = blank.hasMatch(text)
        ? _blank
        : unseen.hasMatch(text)
        ? 0
        : unit;
  }
  for (final range in _marks.split(' ')) {
    final ends = range.split('-').map((unit) => int.parse(unit, radix: 16));
    letters.fillRange(ends.first, ends.last + 1, 0);
  }
  for (final group in '$_accented $_kana'.split(' ')) {
    for (var i = 1; i < group.length; i++) {
      letters[group.codeUnitAt(i)] = group.codeUnitAt(0);
    }
  }
  // Hiragana is written as the katakana of the same sound.
  for (var unit = 0x3041; unit <= 0x3096; unit++) {
    letters[unit] = letters[unit + 0x60];
  }
  letters.fillRange(0x309d, 0x309f, 0x30fd);
  // The capitals of Georgian, which `toLowerCase` does not know.
  for (var unit = 0x10d0; unit <= 0x10ff; unit++) {
    letters[unit + 0xbc0] = unit;
  }
  for (final unit in _parts.keys) {
    letters[unit] = _several;
  }
  for (final zero in _zeros) {
    for (var digit = 0; digit < 10; digit++) {
      letters[zero + digit] = 0x30 + digit;
    }
  }
  return letters;
}();

/// What the letters of [_two] and the vowels of [_vowels] become.
final Map<int, List<int>> _parts = {
  for (final MapEntry(key: letter, value: two) in _two.entries)
    letter.codeUnitAt(0): two.codeUnits,
  for (final vowel in _vowels.split(' '))
    if (vowel.split('.').map((unit) => int.parse(unit, radix: 16)).toList()
        case [final letter, ...final parts])
      letter: parts,
};

/// Accents, points and marks of a tone, by their code units: those that the
/// collations of MySQL 8.4 and MariaDB 11.8 for texts in any case leave out
/// when they compare. Not among them are the vowels that several scripts of
/// Asia write around a consonant: another vowel is another word.
const String _marks =
    '300-362 483-489 591-5bd 5bf 5c1-5c2 5c4-5c5 5c7 610-61a 640 64b-65f 670 '
    '6d6-6dc 6de-6e4 6e7-6e8 6ea-6ed 711 730-74a 7eb-7f3 7fa 7fd 818-819 '
    '81c-82d 859-85b 898-89f 8ca-8e1 8e3-903 93c 951-954 981-983 9bc 9fe '
    'a01-a03 a3c a70-a71 a81-a83 abc afa-aff b01-b03 b3c b55 b82 c00-c04 c3c '
    'c81-c83 cbc d00-d03 d81-d83 e47-e4e ec8-ecd f18-f19 f35 f37 f39 f3e-f3f '
    'f7e-f7f f82-f83 f86-f87 fc6 1036-1038 108d 135d-135f 17b4-17b5 17c6-17d1 '
    '17d3 17dd 180a-180d 180f 1939-193b 1a74-1a7c 1a7f 1ab0-1abe 1ac1-1acb '
    '1b00-1b04 1b34 1b6b-1b73 1b80-1b82 1be6 1c37 1cd0-1ce8 1ced 1cf2-1cf4 '
    '1cf7-1cf9 1dc0-1dc9 1dcb-1dd1 1df5-1dff 20d0-20f0 302a-302f 3099-309a';

/// Letters that are typed as two.
const Map<String, String> _two = {
  'æ': 'ae',
  'ǣ': 'ae',
  'ǽ': 'ae',
  'œ': 'oe',
  'ß': 'ss',
  'þ': 'th',
  'ĳ': 'ij',
};

/// Vowels that are written of several parts around their consonant, by their
/// code units: each one, then its parts, as a keyboard may write them too.
const String _vowels =
    '9cb.9c7.9be 9cc.9c7.9d7 b48.b47.b56 b4b.b47.b3e b4c.b47.b57 b94.b92.bd7 '
    'bca.bc6.bbe bcb.bc7.bbe bcc.bc6.bd7 c48.c46.c56 cc0.cbf.cd5 cc7.cc6.cd5 '
    'cc8.cc6.cd6 cca.cc6.cc2 ccb.cc6.cc2.cd5 d4a.d46.d3e d4b.d47.d3e '
    'd4c.d46.d57 dda.dd9.dca ddc.dd9.dcf ddd.dd9.dcf.dca dde.dd9.ddf '
    'f43.f42.fb7 f4d.f4c.fb7 f52.f51.fb7 f57.f56.fb7 f5c.f5b.fb7 f69.f40.fb5 '
    'f73.f71.f72 f75.f71.f74 f76.fb2.f80 f78.fb3.f80 f81.f71.f80 f93.f92.fb7 '
    'f9d.f9c.fb7 fa2.fa1.fb7 fa7.fa6.fb7 fac.fab.fb7 fb9.f90.fb5 '
    '1026.1025.102e 1b06.1b05.1b35 1b08.1b07.1b35 1b0a.1b09.1b35 '
    '1b0c.1b0b.1b35 1b0e.1b0d.1b35 1b12.1b11.1b35 1b3b.1b3a.1b35 '
    '1b3d.1b3c.1b35 1b40.1b3e.1b35 1b41.1b3f.1b35 1b43.1b42.1b35';

/// The zero of each script that has digits of its own; its nine others come
/// after it.
const List<int> _zeros = [
  0x0660, 0x06f0, 0x07c0, 0x0966, 0x09e6, 0x0a66, 0x0ae6, 0x0b66, 0x0be6, //
  0x0c66, 0x0ce6, 0x0d66, 0x0de6, 0x0e50, 0x0ed0, 0x0f20, 0x1040, 0x1090,
  0x17e0, 0x1810, 0x1946, 0x19d0, 0x1a80, 0x1a90, 0x1b50, 0x1bb0, 0x1c40,
  0x1c50,
];

/// Each letter with those that are the same one with an accent, by
/// Unicode's canonical decompositions, or with a stroke, or (`ı`) without
/// its dot.
const String _accented =
    'aàáâãäåāăąǎǟǡǻȁȃȧḁạảấầẩẫậắằẳẵặ bḃḅḇ cçćĉċčḉ dðďđḋḍḏḑḓ '
    'eèéêëēĕėęěȅȇȩḕḗḙḛḝẹẻẽếềểễệ fḟ gĝğġģǧǵḡ hĥħȟḣḥḧḩḫẖ iìíîïĩīĭįıǐȉȋḭḯỉị '
    'jĵǰ kķĸǩḱḳḵ lĺļľŀłḷḹḻḽ mḿṁṃ nñńņňŋǹṅṇṉṋ '
    'oòóôõöøōŏőơǒǫǭǿȍȏȫȭȯȱṍṏṑṓọỏốồổỗộớờởỡợ pṕṗ rŕŗřȑȓṙṛṝṟ sśŝşšſșṡṣṥṧṩẛ '
    'tţťŧțṫṭṯṱẗ uùúûüũūŭůűųưǔǖǘǚǜȕȗṳṵṷṹṻụủứừửữự vṽṿ wŵẁẃẅẇẉẘ xẋẍ '
    'yýÿŷȳẏẙỳỵỷỹ zźżžẑẓẕ αάἀἁἂἃἄἅἆἇὰάᾀᾁᾂᾃᾄᾅᾆᾇᾰᾱᾲᾳᾴᾶᾷ εέἐἑἒἓἔἕὲέ '
    'ηήἠἡἢἣἤἥἦἧὴήᾐᾑᾒᾓᾔᾕᾖᾗῂῃῄῆῇ ιΐίϊἰἱἲἳἴἵἶἷὶίιῐῑῒΐῖῗ οόὀὁὂὃὄὅὸό ρῤῥ σς '
    'υΰϋύὐὑὒὓὔὕὖὗὺύῠῡῢΰῦῧ ωώὠὡὢὣὤὥὦὧὼώᾠᾡᾢᾣᾤᾥᾦᾧῲῳῴῶῷ аӑӓ гѓґ еѐёӗ жӂӝ зӟ '
    'ийѝӣӥ кќ оӧ уўӯӱӳ чӵ ыӹ эӭ ії ѵѷ әӛ өӫ \u0627\u0622\u0623\u0625 '
    '\u0648\u0624 \u064a\u0626 \u06c1\u06c2 \u06d2\u06d3 \u06d5\u06c0 ʒǯ \u02b9\u0374 ϒϓϔ '
    // Hebrew letters as they are at the end of a word.
    '\u05db\u05da \u05de\u05dd \u05e0\u05df \u05e4\u05e3 \u05e6\u05e5 '
    // Letters of India with the dot below.
    '\u0915\u0958 \u0916\u0959 \u0917\u095a \u091c\u095b \u0921\u095c '
    '\u0922\u095d \u0928\u0929 \u092b\u095e \u092f\u095f \u0930\u0931 '
    '\u0933\u0934 \u09a1\u09dc \u09a2\u09dd \u09af\u09df \u0a16\u0a59 '
    '\u0a17\u0a5a \u0a1c\u0a5b \u0a2b\u0a5e \u0a32\u0a33 \u0a38\u0a36 '
    '\u0b21\u0b5c \u0b22\u0b5d '
    // Thai and Lao: a vowel with the mark above that is left out.
    '\u0e32\u0e33 \u0eb2\u0eb3';

/// Each katakana with those that are smaller or have a mark of their sound,
/// which the collations take for the same one.
const String _kana =
    'アァ イィ ウゥヴ エェ オォ カガヵ キギ クグ ケゲヶ コゴ サザ シジ スズ セゼ ソゾ '
    'タダ チヂ ツッヅ テデ トド ハバパ ヒビピ フブプ ヘベペ ホボポ ヤャ ユュ ヨョ '
    'ワヮヷ ヰヸ ヱヹ ヲヺ ヽヾ';

/// What the narrow forms from U+FF61 to U+FF9D are, small letters as the
/// others.
const String _narrow =
    '。「」、・ヲアイウエオヤユヨツーアイウエオカキクケコサシスセソタチツテトナニヌネノハヒフヘホマミムメモ'
    'ヤユヨラリルレロワン';

/// In [_pointed] and [_ideographs]: one that is no other.
const int _itself = 0x2e;

/// The Hebrew letters that are one character with their points, from U+FB1D
/// to U+FB4E, without them.
const String _pointed =
    '\u05d9.\u05f2..........\u05e9\u05e9\u05e9\u05e9\u05d0\u05d0\u05d0'
    '\u05d1\u05d2\u05d3\u05d4\u05d5\u05d6.\u05d8\u05d9\u05db\u05db\u05dc.'
    '\u05de.\u05e0\u05e1.\u05e4\u05e4.\u05e6\u05e7\u05e8\u05e9\u05ea\u05d5'
    '\u05d1\u05db\u05e4';

/// The ideographs from U+F900 to U+FAD9, which came from other standards, as
/// the ones that Unicode takes for the same.
final List<int> _ideographs =
    '豈更車賈滑串句龜龜契金喇奈懶癩羅蘿螺裸邏樂洛烙珞落酪駱亂卵欄爛蘭鸞嵐'
            '濫藍襤拉臘蠟廊朗浪狼郎來冷勞擄櫓爐盧老蘆虜路露魯鷺碌祿綠菉錄鹿論壟弄'
            '籠聾牢磊賂雷壘屢樓淚漏累縷陋勒肋凜凌稜綾菱陵讀拏樂諾丹寧怒率異北磻便'
            '復不泌數索參塞省葉說殺辰沈拾若掠略亮兩凉梁糧良諒量勵呂女廬旅濾礪閭驪'
            '麗黎力曆歷轢年憐戀撚漣煉璉秊練聯輦蓮連鍊列劣咽烈裂說廉念捻殮簾獵令囹'
            '寧嶺怜玲瑩羚聆鈴零靈領例禮醴隸惡了僚寮尿料樂燎療蓼遼龍暈阮劉杻柳流溜'
            '琉留硫紐類六戮陸倫崙淪輪律慄栗率隆利吏履易李梨泥理痢罹裏裡里離匿溺吝'
            '燐璘藺隣鱗麟林淋臨立笠粒狀炙識什茶刺切度拓糖宅洞暴輻行降見廓兀嗀..'
            '塚.晴..凞猪益礼神祥福靖精羽.蘒.諸..逸都...飯飼館鶴郞隷侮僧'
            '免勉勤卑喝嘆器塀墨層屮悔慨憎懲敏既暑梅海渚漢煮爫琢碑社祉祈祐祖祝禍禎'
            '穀突節練縉繁署者臭艹艹著褐視謁謹賓贈辶逸難響頻恵𤋮舘..並况全侀充冀'
            '勇勺喝啕喙嗢塚墳奄奔婢嬨廒廙彩徭惘慎愈憎慠懲戴揄搜摒敖晴朗望杖歹殺流'
            '滛滋漢瀞煮瞧爵犯猪瑱甆画瘝瘟益盛直睊着磌窱節类絛練缾者荒華蝹襁覆視調'
            '諸請謁諾諭謹變贈輸遲醙鉶陼難靖韛響頋頻鬒龜𢡊𢡄𣏕㮝䀘䀹𥉉𥳐𧻓齃龎'
        .runes
        .toList();

/// The key a rate limiter counts under for a text that is not in its plain
/// spelling: what all spellings have in common ([shared], 40 characters),
/// and what tells this one from the others ([own], as many).
String spelledKey(String shared, String own) => '$shared~$own';

/// Whether [key] is a [spelledKey], or one with something before it.
bool isSpelledKey(String key) =>
    key.length > 80 && key.codeUnitAt(key.length - 41) == 0x7e;

/// What a [spelledKey] has in common with the other spellings; any other
/// [key] as it is.
String sharedKey(String key) =>
    isSpelledKey(key) ? key.substring(0, key.length - 41) : key;
