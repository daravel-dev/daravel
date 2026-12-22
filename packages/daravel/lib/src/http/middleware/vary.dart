import '../headers.dart';

/// The `Vary` of [headers] with [field] in it, on one line. Every line of
/// the field counts: one left out would let a shared cache give an answer
/// that depends on it (`Cookie`) to somebody else. A [field] already named,
/// in any case, is not added twice, and `*` (which varies on everything) is
/// left as it is.
String varyWith(Headers headers, String field) {
  final fields = [
    for (final value in headers.all('vary'))
      for (final name in value.split(','))
        if (name.trim().isNotEmpty) name.trim(),
  ];
  final named = fields.any(
    (name) => name == '*' || name.toLowerCase() == field.toLowerCase(),
  );
  return [...fields, if (!named) field].join(', ');
}
