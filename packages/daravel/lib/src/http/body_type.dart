/// What the `content-type` of a request makes of its body.
///
/// Not exported. The limits, the method override and the parser of the body
/// all ask, and each put the same text in lower case and searched it again.
final class BodyType {
  BodyType._(String declared, String lower)
    : this._read(declared, lower, _withoutParameters(lower));

  BodyType._read(this._declared, String lower, String media)
    : isJson = media.contains('json'),
      isForm = media.contains(_form),
      isMultipart = lower.startsWith(_multipart),
      mentionsForm = lower.contains(_form) || lower.contains(_multipart);

  /// The type of a body declared as [declared], null when nothing was.
  static BodyType of(String? declared) {
    if (declared == null) {
      return _none;
    }
    final last = _last;
    if (last._declared == declared) {
      return last;
    }
    final type = BodyType._(declared, declared.toLowerCase());
    // Only the last one is kept, and none that a client made long.
    return declared.length > 256 ? type : _last = type;
  }

  static const String _form = 'application/x-www-form-urlencoded';
  static const String _multipart = 'multipart/form-data';
  static final BodyType _none = BodyType._('', '');
  static BodyType _last = _none;

  final String _declared;

  /// JSON: `application/json` and the `+json` types. The parameters do not
  /// count: the boundary of an upload may hold any text.
  final bool isJson;

  /// A form in `application/x-www-form-urlencoded`, without the parameters.
  final bool isForm;

  /// `multipart/form-data`.
  final bool isMultipart;

  /// Whether the text names a form anywhere, its parameters included.
  final bool mentionsForm;

  static String _withoutParameters(String lower) {
    final end = lower.indexOf(';');
    return end < 0 ? lower : lower.substring(0, end);
  }
}
