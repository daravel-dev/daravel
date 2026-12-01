/// The validator as it was at the commit each file of this directory names
/// in its header: `Validator`, `ValidationContext`, the rules and their
/// parser, and `ValidatedData`, kept so that
/// `input_path_differential_test.dart` can run the validator of today
/// beside it and compare the two.
///
/// Import it with a prefix (`as frozen`): every name here is also a name
/// of `package:daravel`.
library;

export 'auth_rules.dart';
export 'object_rules.dart';
export 'rule.dart';
export 'rule_parser.dart';
export 'rules.dart';
export 'validated_data.dart';
export 'validator.dart';
