import 'dart:convert';
import 'dart:typed_data';

import 'package:xml/xml.dart' show XmlParserException;
import 'package:xml/xml_events.dart';

import 'zip.dart';

/// Reads the XML of a part a chunk at a time and counts what is held of it:
/// the bytes read after the last event that was [release]d.
///
/// It finds the end of each tag, comment, CDATA section and processing
/// instruction itself, and gives a decoder only whole ones, which it has to
/// read to their end. A decoder that is given chunks reads an unfinished one
/// again from its beginning with each of them, and keeps every start tag that
/// no end tag took away. A document type declaration takes it a time that
/// grows with the square of its length even at once: that one is refused
/// before it sees it.
///
/// So the two have to agree where each thing ends, whatever is read; a test
/// compares them.
///
/// Not a stream: a stream may ask for the next chunk before the events of the
/// last one are looked at, and what is held is known only afterwards.
final class XmlChunks {
  /// Reads the part at [path], of which at most [maxHeld] bytes may be held
  /// (any number when null).
  XmlChunks(this.path, {this.maxHeld});

  /// Where the part lies in the workbook.
  final String path;

  /// The most bytes held.
  final int? maxHeld;

  /// The most attributes of a tag or an XML declaration, since a short one
  /// takes far more memory than it has bytes: words with a space before them,
  /// and characters that are not ASCII, some of which the decoder takes for a
  /// space. The tags of a spreadsheet have a few dozen.
  static const int maxAttributes = 1024;

  /// The bytes held now.
  int get held => _read - _released;

  /// How many bytes were read, and up to where they are [release]d.
  int _read = 0;
  int _released = 0;

  /// Read, and not given to a decoder yet.
  final BytesBuilder _waiting = BytesBuilder(copy: false);

  /// One for the whole part: it leaves out a byte order mark at the start.
  final _TextSink _text = _TextSink();
  late final ByteConversionSink _utf8 = const Utf8Decoder(allowMalformed: true)
      .startChunkedConversion(_text);

  /// The characters given to decoders so far.
  int _characters = 0;

  /// Where each thing between `<` and `>` ends that was decoded last, and how
  /// many of these were [pass]ed.
  final List<int> _marks = [];
  int _passed = 0;

  /// Where the last one that was passed ended.
  int _at = 0;

  /// Why this is no XML, once that is known. Thrown after the events before.
  Exception? _failure;

  /// Reads [chunk]; the events that are complete now. Each is to be [pass]ed,
  /// and after them comes a [check].
  List<XmlEvent> add(List<int> chunk) {
    _throwFailure();
    final whole = _scan(chunk);
    _read += chunk.length;
    if (whole == 0) {
      _waiting.add(chunk);
      return const [];
    }
    _waiting.add(chunk.sublist(0, whole));
    _utf8.add(_waiting.takeBytes());
    _waiting.add(chunk.sublist(whole));
    final events = _decode();
    var marks = 0;
    for (final event in events) {
      if (event is! XmlTextEvent) {
        marks++;
      }
    }
    // Never so, as far as the test finds: what is held would be wrong.
    if (marks != _marks.length) {
      _failure ??= ZipFormatException('$path is not well-formed XML.');
    }
    return events;
  }

  /// Goes past [event], the next one of the last [add].
  void pass(XmlEvent event) {
    // A text ends where the next mark begins, which is in the same chunks.
    if (event is! XmlTextEvent && _passed < _marks.length) {
      _at = _marks[_passed++];
    }
  }

  /// Tells that nothing up to the event last [pass]ed is held any more.
  void release() => _released = _at;

  /// Throws a [ZipFormatException] when more than [maxHeld] is held.
  void check() {
    _throwFailure();
    if (maxHeld case final max? when held > max) {
      throw ZipFormatException('One row of $path inflates beyond $max bytes.');
    }
  }

  /// The events of what is left. An unfinished one throws, after those before
  /// it.
  Iterable<XmlEvent> close() sync* {
    _throwFailure();
    _marks.clear();
    _passed = 0;
    _utf8
      ..add(_waiting.takeBytes())
      ..close();
    yield* _decode();
    _throwFailure();
  }

  /// The events of the [_text], up to where it is no XML.
  List<XmlEvent> _decode() {
    final text = _text.take();
    final events = _EventSink();
    try {
      // As the last of its input: nothing is left for another time.
      XmlEventDecoder()
          .startChunkedConversion(events)
          .addSlice(text, 0, text.length, true);
    } on XmlParserException catch (e) {
      _failure = XmlParserException(
        e.message,
        position: _characters + (e.position ?? 0),
      );
    }
    _characters += text.length;
    return events.events;
  }

  void _throwFailure() {
    if (_failure case final failure?) {
      throw failure;
    }
  }

  _Scan _scanning = _Scan.text;

  /// How much of what ends it, or of [_word], was there.
  int _matched = 0;

  /// What a `<!` goes on with, as its first character says.
  List<int> _word = const [];

  /// The attributes of this tag so far, and whether a space came last.
  int _attributes = 0;
  bool _space = false;

  /// The quote that is open in an XML declaration, or 0.
  int _quote = 0;

  static final List<int> _xml = ascii.encode('xml');
  static final List<int> _dashes = ascii.encode('--');
  static final List<int> _cdata = ascii.encode('[CDATA[');
  static final List<int> _doctype = ascii.encode('DOCTYPE');

  /// Finds the [_marks] that end in [chunk]; how much of it goes up to the
  /// last. All that it looks for is ASCII, of which UTF-8 has no byte within
  /// another character.
  int _scan(List<int> chunk) {
    _marks.clear();
    _passed = 0;
    var whole = 0;
    var state = _scanning;
    for (var i = 0; i < chunk.length; i++) {
      final c = chunk[i];
      var ends = false;
      switch (state) {
        case _Scan.text:
          if (c == 0x3c) {
            state = _Scan.opening;
          }
          continue;
        case _Scan.opening when c == 0x21: // !
          _matched = 0;
          state = _Scan.declaration;
        case _Scan.opening when c == 0x3f: // ?
          _matched = 0;
          state = _Scan.target;
        case _Scan.opening:
          _attributes = 0;
          _space = false;
          state = _Scan.tag;
          ends = c == 0x3e;
        case _Scan.declaration:
          if (_matched == 0) {
            _word = switch (c) {
              0x2d => _dashes,
              0x5b => _cdata,
              _ => _doctype,
            };
          }
          if (c != _word[_matched]) {
            // Nothing that XML has: the decoder says so.
            state = _Scan.tag;
            ends = c == 0x3e;
          } else if (++_matched == _word.length) {
            if (identical(_word, _doctype)) {
              throw ZipFormatException(
                '$path has a document type declaration (<!DOCTYPE), which '
                'Office Open XML does not allow.',
              );
            }
            _matched = 0;
            state = identical(_word, _dashes) ? _Scan.comment : _Scan.cdata;
          }
        case _Scan.tag:
          if (c == 0x3e) {
            ends = true;
          } else {
            _countAttribute(c);
            if (c == 0x22) {
              state = _Scan.doubleQuoted;
            } else if (c == 0x27) {
              state = _Scan.singleQuoted;
            }
          }
        case _Scan.doubleQuoted:
          if (c == 0x22) {
            state = _Scan.tag;
          }
        case _Scan.singleQuoted:
          if (c == 0x27) {
            state = _Scan.tag;
          }
        case _Scan.comment:
          ends = _endsAfterTwo(c, 0x2d);
        case _Scan.cdata:
          ends = _endsAfterTwo(c, 0x5d);
        case _Scan.target:
          if (_matched < _xml.length && c == _xml[_matched]) {
            _matched++;
          } else {
            state = _matched == _xml.length && (c <= 0x20 || c >= 0x80)
                ? _Scan.xml
                : _Scan.instruction;
            _matched = c == 0x3f ? 1 : 0;
            _attributes = 0;
            _space = c <= 0x20;
            _quote = 0;
          }
        case _Scan.instruction:
          ends = c == 0x3e && _matched == 1;
          _matched = c == 0x3f ? 1 : 0;
        case _Scan.xml:
          _countAttribute(c);
          ends = c == 0x3e && _matched == 1;
          _matched = c == 0x3f ? 1 : 0;
          if (_quote != 0) {
            // The decoder reads on to the end of the quote if there is one,
            // and ends here if there is none.
            if (ends) {
              throw ZipFormatException(
                'The XML declaration of $path has a ?> within quotes.',
              );
            }
            if (c == _quote) {
              _quote = 0;
            }
          } else if (c == 0x22 || c == 0x27) {
            _quote = c;
          }
      }
      if (ends) {
        whole = i + 1;
        _marks.add(_read + whole);
        state = _Scan.text;
      }
    }
    _scanning = state;
    return whole;
  }

  void _countAttribute(int c) {
    if (c <= 0x20) {
      _space = true;
    } else if (_space || c >= 0x80) {
      _space = false;
      if (++_attributes > maxAttributes) {
        throw ZipFormatException(
          'A tag of $path has more than $maxAttributes attributes.',
        );
      }
    }
  }

  /// Whether [c] is a `>` after two of [mark] at least.
  bool _endsAfterTwo(int c, int mark) {
    if (c == mark) {
      _matched++;
      return false;
    }
    final ends = c == 0x3e && _matched >= 2;
    _matched = 0;
    return ends;
  }
}

/// What a byte of XML is part of.
enum _Scan {
  text,

  /// The `<` was the last.
  opening,

  /// After `<!`, before it is known what comes.
  declaration,
  tag,
  doubleQuoted,
  singleQuoted,
  comment,
  cdata,

  /// After `<?`, before it is known what comes.
  target,

  /// An XML declaration, `<?xml` and a space: the decoder reads its attributes
  /// as those of a tag.
  xml,
  instruction,
}

/// The local part of an XML [name].
String localName(String name) {
  final colon = name.indexOf(':');
  return colon < 0 ? name : name.substring(colon + 1);
}

/// The attribute of [event] called [name], or null. One with a prefix belongs
/// to an extension, whatever its local name.
String? attributeOf(XmlStartElementEvent event, String name) {
  for (final attribute in event.attributes) {
    if (attribute.name == name) {
      return attribute.value;
    }
  }
  return null;
}

/// Tells the elements of a part that are of the format from those of an
/// extension, which may have the same local names: Excel 2013 and later write
/// an `<x15:workbookPr>` after the `<workbookPr>`.
///
/// Those of the format have a namespace of it, or that of the root, or none:
/// what a program wrote without a thought for namespaces is still read. All
/// that is in an element of another namespace (such as
/// `<mc:AlternateContent>`) or in an `<extLst>` is of an extension.
///
/// Held are a number and a few prefixes, however the part goes on.
final class OwnElements {
  /// For the elements of the part at [path], from its first.
  OwnElements(this.path);

  /// Where the part lies in the workbook.
  final String path;

  /// Those of a workbook, of a strict one, and of the relationships.
  static const Set<String> _format = {
    'http://schemas.openxmlformats.org/spreadsheetml/2006/main',
    'http://purl.oclc.org/ooxml/spreadsheetml/main',
    'http://schemas.openxmlformats.org/package/2006/relationships',
  };

  /// The namespace of the root, empty when it has none. Null before it.
  String? _root;

  bool _isOwn(String namespace) =>
      namespace.isEmpty || namespace == _root || _format.contains(namespace);

  /// The prefixes of the format's elements.
  final Set<String> _prefixes = {};

  /// How many elements are open from that of an extension on, and its name.
  int _foreign = 0;
  String _opened = '';

  /// Whether what comes now is in an extension.
  bool get inExtension => _foreign > 0;

  /// The local name of the element that [event] opens, or null for one of an
  /// extension.
  String? start(XmlStartElementEvent event) {
    if (_foreign == 0) {
      final name = event.name;
      final colon = name.indexOf(':');
      final prefix = colon < 0 ? '' : name.substring(0, colon);
      if (_root == null) {
        _root = attributeOf(event, colon < 0 ? 'xmlns' : 'xmlns:$prefix') ?? '';
        _prefixes.add(prefix);
        if (_isOwn(attributeOf(event, 'xmlns') ?? '')) {
          _prefixes.add('');
        }
      }
      var own = _prefixes.contains(prefix);
      for (final attribute in event.attributes) {
        if (!attribute.name.startsWith('xmlns')) {
          continue;
        }
        final declared = switch (attribute.name) {
          'xmlns' => '',
          final other => localName(other),
        };
        final isOwn = _isOwn(attribute.value);
        if (declared == prefix) {
          own = isOwn;
        }
        if (isOwn && _prefixes.add(declared) && _prefixes.length > 64) {
          throw ZipFormatException(
            '$path has more than 64 prefixes for its own elements.',
          );
        }
      }
      final local = colon < 0 ? name : name.substring(colon + 1);
      if (own && local != 'extLst') {
        return local;
      }
    }
    if (!event.isSelfClosing && _foreign++ == 0) {
      _opened = event.name;
    }
    return null;
  }

  /// The local name of the element that [event] ends, or null for one of an
  /// extension. Where that is not closed, what comes after it would be taken
  /// for a part of it: a [ZipFormatException].
  String? end(XmlEndElementEvent event) {
    if (_foreign > 0) {
      if (--_foreign == 0 && event.name != _opened) {
        throw ZipFormatException('An extension in $path is not closed.');
      }
      return null;
    }
    return localName(event.name);
  }
}

/// Collects the events of an [XmlEventDecoder].
final class _EventSink implements Sink<List<XmlEvent>> {
  final List<XmlEvent> events = [];

  @override
  void add(List<XmlEvent> data) => events.addAll(data);

  @override
  void close() {}
}

/// Collects the text of a [Utf8Decoder].
final class _TextSink implements Sink<String> {
  StringBuffer _text = StringBuffer();

  @override
  void add(String data) => _text.write(data);

  @override
  void close() {}

  /// The text since the last call.
  String take() {
    final taken = _text.toString();
    _text = StringBuffer();
    return taken;
  }
}
