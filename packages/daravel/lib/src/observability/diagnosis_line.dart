import 'dart:convert';

import '../foundation/url_redaction.dart';

/// The first line of [value], redacted and limited to 300 characters
/// including the ellipsis.
String diagnosisLine(Object value) {
  String text;
  try {
    text = '$value';
  } on Object {
    text = '[unprintable ${value.runtimeType}]';
  }
  // Cutting a DSN before its @ would expose the start of the password.
  final line = redactUrlInText(LineSplitter.split(text).firstOrNull ?? '');
  return line.length > 300 ? '${line.substring(0, 299)}…' : line;
}
