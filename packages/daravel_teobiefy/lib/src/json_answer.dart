import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';

/// A response that says it is JSON, read for the middlewares that seal it.
final class JsonAnswer {
  JsonAnswer._(this._response, this._raw, this.json, {required this._packed});

  /// [response], or null when its `content-type`, in whatever case, is not
  /// one of JSON.
  ///
  /// A body that a handler compressed, or passes on from another server as it
  /// came, is unpacked. In a coding that is not known here, or not the one it
  /// says, it is a [StateError] and so a `500`, and so is a text that is not
  /// UTF-8 and a part of a file (`206` with `content-range`): what cannot be
  /// read cannot be sealed, and does not leave in clear.
  static Future<JsonAnswer?> of(Response response) async {
    final type = response.headers.first('content-type') ?? '';
    if (!type.toLowerCase().contains('json')) {
      return null;
    }
    if (response.status == 206 && response.headers.has('content-range')) {
      throw StateError(
        'Teobiefy cannot seal a part of a JSON response, which its client '
        'asked for with the header Range.',
      );
    }
    // Read once: a stream body cannot be read twice.
    final raw = await response.bodyBytes();
    final coding = (response.headers.first(_coding) ?? '').trim().toLowerCase();
    final packed = raw.isNotEmpty && coding != '' && coding != 'identity';
    final List<int> plain;
    try {
      plain = packed ? _unpack(raw, coding) : raw;
    } on FormatException {
      throw _unreadable(coding);
    }
    final String text;
    try {
      text = utf8.decode(plain);
    } on FormatException {
      throw StateError(
        'Teobiefy cannot seal a JSON response that is not in UTF-8, the '
        'encoding of JSON: its content-type is [$type].',
      );
    }
    Object? json;
    try {
      json = jsonDecode(text);
    } on FormatException {
      json = notJson;
    }
    return JsonAnswer._(response, raw, json, packed: packed);
  }

  static List<int> _unpack(List<int> raw, String coding) => switch (coding) {
    'gzip' || 'x-gzip' => gzip.decode(raw),
    'deflate' => zlib.decode(raw),
    _ => throw _unreadable(coding),
  };

  static StateError _unreadable(String coding) => StateError(
    'Teobiefy cannot seal a JSON response whose content-encoding is '
    '[$coding]: compress it outside of the middleware that encrypts.',
  );

  static const String _coding = 'content-encoding';

  /// What [json] is for a body that is no JSON after all, or several texts
  /// of it (`application/x-ndjson`).
  static const Object notJson = Object();

  final Response _response;
  final List<int> _raw;
  final bool _packed;

  /// The value of the body, or [notJson].
  final Object? json;

  /// The answer as it was read, when there is nothing to seal.
  Response unchanged() => _with(_response.headers, _raw);

  /// The answer with [body] in place of its own.
  Response sealed(List<int> body) => _with(
    _packed ? (_response.headers.copy()..remove(_coding)) : _response.headers,
    body,
  );

  Response _with(Headers headers, List<int> body) => Response(
    status: _response.status,
    headers: headers,
    body: BytesBody(body is Uint8List ? body : Uint8List.fromList(body)),
  );
}
