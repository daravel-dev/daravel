import 'dart:math';

import '../database/orm/keys.dart';
import '../foundation/json_text.dart';
import '../foundation/untrusted_json.dart';

/// String helpers with Laravel's `Str` semantics (BLUEPRINT_V2 §7.12).
///
/// ```dart
/// Str.slug('Hello World!');          // hello-world
/// Str.snake('emailVerifiedAt');      // email_verified_at
/// Str.studly('user_profile');        // UserProfile
/// Str.plural('category');            // categories
/// Str.limit('The quick brown fox', 9); // The quick...
/// ```
abstract final class Str {
  static final RegExp _whitespace = RegExp(r'\s+');
  static final RegExp _wordSeparators = RegExp(r'[\s_-]+');

  // -- Case ------------------------------------------------------------------

  /// `fooBar` / `Foo Bar` → `foo_bar` (Laravel `Str::snake`).
  static String snake(String value, [String delimiter = '_']) {
    // Without space, a text in lower case is its own answer.
    if (value.toLowerCase() == value &&
        (_isPlain(value) || !value.contains(_whitespace))) {
      return value;
    }
    final joined = ucwords(value).replaceAll(_whitespace, '');
    final separated = joined.replaceAllMapped(
      RegExp(r'(.)(?=[A-Z])'),
      (m) => '${m[1]}$delimiter',
    );
    return separated.toLowerCase();
  }

  // Whether [value] is ASCII without a space, as nearly every name is: this
  // is much cheaper than to look for one with a pattern.
  static bool _isPlain(String value) {
    for (var i = 0; i < value.length; i++) {
      final unit = value.codeUnitAt(i);
      if (unit <= 0x20 || unit >= 0x7F) {
        return false;
      }
    }
    return true;
  }

  /// `foo_bar` / `foo-bar` / `foo bar` → `FooBar`.
  static String studly(String value) => value
      .split(_wordSeparators)
      .where((w) => w.isNotEmpty)
      .map(ucfirst)
      .join();

  /// `foo_bar` → `fooBar`.
  static String camel(String value) => lcfirst(studly(value));

  /// `fooBar` → `foo-bar`.
  static String kebab(String value) => snake(value, '-');

  // A run of letters as Unicode's title case has it: what it calls "case
  // ignorable" (an apostrophe, a full stop, an accent) ends none.
  static final RegExp _letters = RegExp(
    r'(?!\p{Case_Ignorable})\p{Cased}[\p{Cased}\p{Case_Ignorable}]*',
    unicode: true,
  );

  /// `hello world` → `Hello World`: upper case after anything but a letter
  /// (`(Hello) A/B 1St Don't`), as PHP's `MB_CASE_TITLE`.
  static String title(String value) =>
      value.toLowerCase().replaceAllMapped(_letters, (m) => ucfirst(m[0]!));

  static final RegExp _beforeUpper = RegExp(r'(?=\p{Lu})', unicode: true);
  static final RegExp _headlineSeparators = RegExp('[-_ ]+');

  /// `emailNotificationSent` / `email_notification_sent` → `Email
  /// Notification Sent`. As in Laravel, the words of a text with space in it
  /// are the ones between the spaces (`fooBar baz` → `Foobar Baz`), and
  /// every capital of one without begins a word (`myPDF` → `My P D F`).
  static String headline(String value) => value
      .split(value.contains(_whitespace) ? _whitespace : _beforeUpper)
      .map(title)
      .join('_')
      .split(_headlineSeparators)
      .where((word) => word.isNotEmpty)
      .join(' ');

  /// URL slug: lower case ASCII, separators collapsed, `@` → `at`.
  static String slug(String value, {String separator = '-'}) {
    final flip = separator == '-' ? '_' : '-';
    var result = ascii(value)
        .replaceAll(flip, separator)
        .replaceAll('@', '${separator}at$separator')
        .toLowerCase();
    result = result.replaceAll(
      RegExp('[^${_inClass(separator)}a-z0-9\\s]'),
      '',
    );
    result = result.replaceAll(
      RegExp('[${_inClass(separator)}\\s]+'),
      separator,
    );
    return trimChars(result, separator);
  }

  /// [chars] as themselves in a character class: `RegExp.escape` leaves a
  /// `-` alone, which between two characters is a range.
  static String _inClass(String chars) =>
      RegExp.escape(chars).replaceAll('-', r'\-');

  /// [value] with its first character upper case.
  static String ucfirst(String value) =>
      value.isEmpty ? value : value[0].toUpperCase() + value.substring(1);

  /// [value] with its first character lower case.
  static String lcfirst(String value) =>
      value.isEmpty ? value : value[0].toLowerCase() + value.substring(1);

  /// Upper-cases the first letter of every whitespace separated word.
  static String ucwords(String value) => value.splitMapJoin(
    RegExp(r'\S+'),
    onMatch: (m) => ucfirst(m[0]!),
    onNonMatch: (s) => s,
  );

  // -- Slicing ---------------------------------------------------------------

  /// What follows the first [search] in [subject], or all of it without one.
  static String after(String subject, String search) {
    final index = search.isEmpty ? -1 : subject.indexOf(search);
    return index == -1 ? subject : subject.substring(index + search.length);
  }

  /// What follows the last [search] in [subject], or all of it without one.
  static String afterLast(String subject, String search) {
    final index = search.isEmpty ? -1 : subject.lastIndexOf(search);
    return index == -1 ? subject : subject.substring(index + search.length);
  }

  /// What precedes the first [search] in [subject], or all of it without
  /// one.
  static String before(String subject, String search) {
    final index = search.isEmpty ? -1 : subject.indexOf(search);
    return index == -1 ? subject : subject.substring(0, index);
  }

  /// What precedes the last [search] in [subject], or all of it without one.
  static String beforeLast(String subject, String search) {
    final index = search.isEmpty ? -1 : subject.lastIndexOf(search);
    return index == -1 ? subject : subject.substring(0, index);
  }

  /// The part between the first [from] and the last [to].
  static String between(String subject, String from, String to) =>
      from.isEmpty || to.isEmpty
      ? subject
      : beforeLast(after(subject, from), to);

  /// Truncates to [limit] characters plus [end] (`Str::limit`). A character
  /// beyond the Basic Multilingual Plane, such as an emoji, counts as two,
  /// as in Laravel, and is kept whole or left out.
  static String limit(String value, [int limit = 100, String end = '...']) {
    if (value.length <= limit) {
      return value;
    }
    var cut = max(0, limit);
    if (cut > 0 && _isPairAt(value, cut - 1)) {
      cut--;
    }
    return '${value.substring(0, cut).trimRight()}$end';
  }

  /// Whether the code units at [index] and after it are one character.
  static bool _isPairAt(String value, int index) =>
      value.codeUnitAt(index) & 0xFC00 == 0xD800 &&
      value.codeUnitAt(index + 1) & 0xFC00 == 0xDC00;

  /// Keeps the first [count] words plus [end] (`Str::words`); none of them
  /// for a [count] below 1.
  static String words(String value, [int count = 100, String end = '...']) {
    final matches = RegExp(r'\S+').allMatches(value).toList();
    if (matches.length <= max(0, count)) {
      return value;
    }
    final kept = count < 1 ? 0 : matches[count - 1].end;
    return '${value.substring(0, kept)}$end';
  }

  /// Replaces [length] characters from [index] with [character]
  /// (`Str::mask('taylor@example.com', '*', 3)`). Negative [index] counts
  /// from the end.
  static String mask(String value, String character, int index, [int? length]) {
    if (character.isEmpty) {
      return value;
    }
    // By code points, as Laravel's `mb_substr`: half an emoji is no text.
    final chars = value.runes.toList();
    final start = index < 0 ? max(0, chars.length + index) : index;
    final end = length == null
        ? chars.length
        : min(
            chars.length,
            length < 0 ? chars.length + length : start + length,
          );
    if (end <= start) {
      return value;
    }
    return String.fromCharCodes(chars, 0, start) +
        String.fromCharCode(character.runes.first) * (end - start) +
        String.fromCharCodes(chars, end);
  }

  /// Trims and collapses inner whitespace (`Str::squish`).
  static String squish(String value) =>
      value.trim().replaceAll(_whitespace, ' ');

  /// [value] with [prefix] in front of it once, however often it was there
  /// (`Str::start`).
  static String start(String value, String prefix) {
    var from = 0;
    while (prefix.isNotEmpty && value.startsWith(prefix, from)) {
      from += prefix.length;
    }
    return '$prefix${value.substring(from)}';
  }

  /// [value] with [cap] at its end once, however often it was there
  /// (`Str::finish`).
  static String finish(String value, String cap) {
    var end = value.length;
    while (cap.isNotEmpty &&
        end >= cap.length &&
        value.startsWith(cap, end - cap.length)) {
      end -= cap.length;
    }
    return '${value.substring(0, end)}$cap';
  }

  /// [subject] with its first [search] replaced.
  static String replaceFirst(String search, String replace, String subject) =>
      search.isEmpty ? subject : subject.replaceFirst(search, replace);

  /// [subject] with its last [search] replaced.
  static String replaceLast(String search, String replace, String subject) {
    final index = search.isEmpty ? -1 : subject.lastIndexOf(search);
    return index == -1
        ? subject
        : subject.replaceRange(index, index + search.length, replace);
  }

  /// [value] padded on both sides to [length] characters with [pad].
  static String padBoth(String value, int length, [String pad = ' ']) {
    final missing = length - value.runes.length;
    if (missing <= 0 || pad.isEmpty) {
      return value;
    }
    final left = missing ~/ 2;
    return _repeat(pad, left) + value + _repeat(pad, missing - left);
  }

  /// [value] padded on the left to [length] characters with [pad].
  static String padLeft(String value, int length, [String pad = ' ']) {
    final missing = length - value.runes.length;
    return missing <= 0 || pad.isEmpty ? value : _repeat(pad, missing) + value;
  }

  /// [value] padded on the right to [length] characters with [pad].
  static String padRight(String value, int length, [String pad = ' ']) {
    final missing = length - value.runes.length;
    return missing <= 0 || pad.isEmpty ? value : value + _repeat(pad, missing);
  }

  static String _repeat(String pad, int length) {
    final chars = pad.runes.toList();
    return pad * (length ~/ chars.length) +
        String.fromCharCodes(chars, 0, length % chars.length);
  }

  /// The number of words in [value].
  static int wordCount(String value) => RegExp(r'\S+').allMatches(value).length;

  /// [value] without the characters of [chars] at either end. Each stands
  /// for itself: `a-z` is the letters `a` and `z` and a hyphen.
  static String trimChars(String value, String chars) {
    final trimmed = chars.runes.toSet();
    final first = RuneIterator(value);
    while (first.moveNext() && trimmed.contains(first.current)) {}
    if (first.rawIndex == -1) {
      return '';
    }
    final last = RuneIterator.at(value, value.length);
    while (last.movePrevious() && trimmed.contains(last.current)) {}
    return value.substring(first.rawIndex, last.rawIndex + last.currentSize);
  }

  // -- Predicates ------------------------------------------------------------

  /// Whether [haystack] contains any of [needles] (a `String` or an
  /// `Iterable<String>`).
  static bool contains(
    String haystack,
    Object needles, {
    bool ignoreCase = false,
  }) {
    final subject = ignoreCase ? haystack.toLowerCase() : haystack;
    return _needles(needles).any(
      (n) => n.isNotEmpty && subject.contains(ignoreCase ? n.toLowerCase() : n),
    );
  }

  /// Whether [haystack] contains every needle.
  static bool containsAll(
    String haystack,
    Iterable<String> needles, {
    bool ignoreCase = false,
  }) => needles.every((n) => contains(haystack, n, ignoreCase: ignoreCase));

  /// Whether [haystack] starts with a string, or with one of a list.
  static bool startsWith(String haystack, Object needles) =>
      _needles(needles).any((n) => n.isNotEmpty && haystack.startsWith(n));

  /// Whether [haystack] ends with a string, or with one of a list.
  static bool endsWith(String haystack, Object needles) =>
      _needles(needles).any((n) => n.isNotEmpty && haystack.endsWith(n));

  static Iterable<String> _needles(Object needles) => switch (needles) {
    final String single => [single],
    final Iterable<Object?> many => many.whereType<String>(),
    _ => throw ArgumentError.value(needles, 'needles', 'String or Iterable'),
  };

  static final RegExp _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
    caseSensitive: false,
  );
  static final RegExp _ulid = RegExp(
    r'^[0-7][0-9A-HJKMNP-TV-Z]{25}$',
    caseSensitive: false,
  );

  /// Whether [value] is a UUID.
  static bool isUuid(String value) => _uuid.hasMatch(value);

  /// Whether [value] is a ULID.
  static bool isUlid(String value) => _ulid.hasMatch(value);

  /// Whether [value] is 7-bit ASCII only.
  static bool isAscii(String value) => value.codeUnits.every((c) => c < 0x80);

  /// Whether [value] is JSON that [decodeUntrustedJsonText] reads.
  static bool isJson(String value) =>
      isJsonText(value) && !jsonTextKeysCollide(value);

  // -- Generators ------------------------------------------------------------

  static final Random _random = Random.secure();
  static const String _alphanumeric =
      'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';

  /// Cryptographically secure alphanumeric string (`Str::random`).
  static String random([int length = 16]) => String.fromCharCodes([
    for (var i = 0; i < length; i++)
      _alphanumeric.codeUnitAt(_random.nextInt(_alphanumeric.length)),
  ]);

  /// Random UUID v4.
  static String uuid() => KeyGenerator.uuid();

  /// Sortable ULID (26 Crockford base32 characters).
  static String ulid([DateTime? time]) => KeyGenerator.ulid(time).toUpperCase();

  // -- Transliteration ---------------------------------------------------------

  static const Map<String, String> _ascii = {
    'à': 'a',
    'á': 'a',
    'â': 'a',
    'ã': 'a',
    'ä': 'a',
    'å': 'a',
    'æ': 'ae',
    'ç': 'c',
    'è': 'e',
    'é': 'e',
    'ê': 'e',
    'ë': 'e',
    'ì': 'i',
    'í': 'i',
    'î': 'i',
    'ï': 'i',
    'ñ': 'n',
    'ò': 'o',
    'ó': 'o',
    'ô': 'o',
    'õ': 'o',
    'ö': 'o',
    'ø': 'o',
    'œ': 'oe',
    'ù': 'u',
    'ú': 'u',
    'û': 'u',
    'ü': 'u',
    'ý': 'y',
    'ÿ': 'y',
    'ß': 'ss',
    'À': 'A',
    'Á': 'A',
    'Â': 'A',
    'Ã': 'A',
    'Ä': 'A',
    'Å': 'A',
    'Æ': 'AE',
    'Ç': 'C',
    'È': 'E',
    'É': 'E',
    'Ê': 'E',
    'Ë': 'E',
    'Ì': 'I',
    'Í': 'I',
    'Î': 'I',
    'Ï': 'I',
    'Ñ': 'N',
    'Ò': 'O',
    'Ó': 'O',
    'Ô': 'O',
    'Õ': 'O',
    'Ö': 'O',
    'Ø': 'O',
    'Œ': 'OE',
    'Ù': 'U',
    'Ú': 'U',
    'Û': 'U',
    'Ü': 'U',
    'Ý': 'Y',
  };

  /// Replaces common Latin accented letters with ASCII (`Str::ascii`, for
  /// Latin scripts; other characters are kept).
  static String ascii(String value) {
    if (isAscii(value)) {
      return value;
    }
    final out = StringBuffer();
    for (final char in value.split('')) {
      out.write(_ascii[char] ?? char);
    }
    return out.toString();
  }

  // -- Pluralization (English) ---------------------------------------------------

  static const Map<String, String> _irregular = {
    'person': 'people',
    'man': 'men',
    'woman': 'women',
    'child': 'children',
    'tooth': 'teeth',
    'foot': 'feet',
    'mouse': 'mice',
    'goose': 'geese',
    'ox': 'oxen',
    'leaf': 'leaves',
    'life': 'lives',
    'knife': 'knives',
    'wife': 'wives',
    'half': 'halves',
    'wolf': 'wolves',
    'shelf': 'shelves',
    'criterion': 'criteria',
    'datum': 'data',
    'medium': 'media',
    'analysis': 'analyses',
    'crisis': 'crises',
    'thesis': 'theses',
    'quiz': 'quizzes',
    'status': 'statuses',
    'alias': 'aliases',
    'bus': 'buses',
    'hero': 'heroes',
    'potato': 'potatoes',
    'tomato': 'tomatoes',
    'cactus': 'cacti',
    // Latin plurals doctrine/inflector (behind `Str::plural`) applies too.
    'alumnus': 'alumni',
    'bacillus': 'bacilli',
    'focus': 'foci',
    'fungus': 'fungi',
    'nucleus': 'nuclei',
    'radius': 'radii',
    'stimulus': 'stimuli',
    'syllabus': 'syllabi',
    'terminus': 'termini',
    'curriculum': 'curricula',
    'memorandum': 'memoranda',
    'index': 'indices',
    'matrix': 'matrices',
    'vertex': 'vertices',
  };

  static const Set<String> _uncountable = {
    'audio',
    'education',
    'equipment',
    'feedback',
    'fish',
    'furniture',
    'information',
    'knowledge',
    'metadata',
    'money',
    'news',
    'police',
    'rice',
    'series',
    'sheep',
    'species',
    'traffic',
    'deer',
    'moose',
    'software',
    'hardware',
    'luggage',
    'advice',
    'evidence',
    'research',
  };

  static final Map<String, String> _singularIrregular = {
    for (final entry in _irregular.entries) entry.value: entry.key,
  };

  /// English plural of [value] (singular when [count] is 1), keeping its
  /// case (`Str::plural`).
  static String plural(String value, [num count = 2]) {
    if (count == 1 || value.isEmpty) {
      return value;
    }
    return _matchCase(_inflect(value, _pluralOf), value);
  }

  /// English singular of [value] (`Str::singular`).
  static String singular(String value) =>
      value.isEmpty ? value : _matchCase(_inflect(value, _singularOf), value);

  /// `UserProfile` → `UserProfiles`: pluralizes the last studly word.
  static String pluralStudly(String value, [num count = 2]) {
    final parts = RegExp(r'[A-Z][^A-Z]*|^[^A-Z]+').allMatches(value);
    if (parts.isEmpty) {
      return plural(value, count);
    }
    final last = parts.last;
    return value.substring(0, last.start) + plural(last[0]!, count);
  }

  /// Applies [rule] to the last word of [value] (`blog_post` → `blog_posts`).
  ///
  /// The last word is the run of ASCII letters that ends [value], found
  /// backwards in one pass: `RegExp(r'([A-Za-z]+)$')` took time quadratic in
  /// a run of letters that does not end the value (64 000 letters and a
  /// digit: 71 s).
  static String _inflect(String value, String Function(String) rule) {
    var start = value.length;
    while (start > 0 && _isAsciiLetter(value.codeUnitAt(start - 1))) {
      start--;
    }
    if (start == value.length) {
      return value;
    }
    return value.substring(0, start) + rule(value.substring(start));
  }

  static bool _isAsciiLetter(int c) =>
      (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);

  static String _pluralOf(String word) {
    final lower = word.toLowerCase();
    if (_uncountable.contains(lower) || _singularIrregular.containsKey(lower)) {
      return word;
    }
    final irregular = _irregular[lower];
    if (irregular != null) {
      return irregular;
    }
    if (RegExp(r'[^aeiou]y$').hasMatch(lower)) {
      return '${word.substring(0, word.length - 1)}ies';
    }
    if (RegExp(r'(s|x|z|ch|sh)$').hasMatch(lower)) {
      return '${word}es';
    }
    return '${word}s';
  }

  static String _singularOf(String word) {
    final lower = word.toLowerCase();
    if (_uncountable.contains(lower) || _irregular.containsKey(lower)) {
      return word;
    }
    final irregular = _singularIrregular[lower];
    if (irregular != null) {
      return irregular;
    }
    if (lower.endsWith('ies') && lower.length > 3) {
      return '${word.substring(0, word.length - 3)}y';
    }
    if (RegExp(r'(ss|x|z|ch|sh|ses)es$').hasMatch(lower) ||
        RegExp(r'(x|z|ch|sh)es$').hasMatch(lower)) {
      return word.substring(0, word.length - 2);
    }
    if (lower.endsWith('sses')) {
      return word.substring(0, word.length - 2);
    }
    if (lower.endsWith('s') &&
        !lower.endsWith('ss') &&
        !lower.endsWith('us') &&
        !lower.endsWith('is')) {
      return word.substring(0, word.length - 1);
    }
    return word;
  }

  static String _matchCase(String value, String comparison) {
    if (comparison == comparison.toUpperCase() &&
        comparison != comparison.toLowerCase()) {
      return value.toUpperCase();
    }
    if (comparison.isNotEmpty &&
        comparison[0] == comparison[0].toUpperCase() &&
        comparison[0] != comparison[0].toLowerCase()) {
      return ucfirst(value);
    }
    return value;
  }
}
