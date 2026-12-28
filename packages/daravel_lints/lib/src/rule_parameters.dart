/// The parameters of a rule text (what follows the `:`), and whether each
/// stood in double quotes.
///
/// A copy of `RuleParser._arguments` of `package:daravel`, on which this
/// package cannot depend (kept equal by
/// `packages/daravel/test/validation/rule_names_lint_test.dart`): one in
/// double quotes may hold a comma, and a quote written twice, and is taken as
/// it is; any other is trimmed.
List<({String value, bool quoted})> ruleParameters(String text) {
  final parameters = <({String value, bool quoted})>[];
  var at = 0;
  while (true) {
    final quote = _quote.matchAsPrefix(text, at);
    final parameter = StringBuffer();
    if (quote != null) {
      at = quote.end;
      while (at < text.length) {
        final char = text[at++];
        if (char == '"') {
          if (!text.startsWith('"', at)) {
            break;
          }
          at++;
        } else if (char == r'\' && at < text.length) {
          // As PHP: what follows is no end of the text, and both stay.
          parameter.write(char);
          parameter.write(text[at++]);
          continue;
        }
        parameter.write(char);
      }
    }
    final comma = text.indexOf(',', at);
    final rest = text.substring(at, comma < 0 ? text.length : comma);
    parameters.add((
      value: quote == null ? rest.trim() : '$parameter$rest',
      quoted: quote != null,
    ));
    if (comma < 0) {
      return parameters;
    }
    at = comma + 1;
  }
}

final RegExp _quote = RegExp(r'\s*"');
