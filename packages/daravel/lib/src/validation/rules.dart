import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:meta/meta.dart';

import '../database/database_manager.dart';
import '../database/orm/model.dart';
import '../database/orm/model_definition.dart';
import '../database/query/query_builder.dart';
import '../database/query/query_grammar.dart';
import '../database/query_executor.dart';
import '../database/run_at_once.dart';
import '../foundation/clock.dart';
import '../foundation/container.dart';
import '../foundation/json_text.dart';
import '../foundation/secret_hash.dart';
import '../foundation/untrusted_json.dart';
import '../http/uploaded_file.dart';
import '../logging/logger.dart';
import 'auth_rules.dart';
import 'dns.dart';
import 'email_rfc.dart';
import 'image_size.dart';
import 'input_path.dart';
import 'key_pattern.dart';
import 'object_rules.dart';
import 'php_compare.dart';
import 'php_date_format.dart';
import 'php_email_filter.dart';
import 'php_url.dart';
import 'rule.dart';
import 'typed_rules.dart';

/// Factory facade for built-in rules (`Rule.required()`, `Rule.email()`...).
/// Each factory returns a `const`-friendly [Rule] subclass that can be
/// introspected for messages and OpenAPI hints.
abstract final class Rules {
  /// `gt:field` or `gt:value`: greater than another field (same type) or a number.
  static Rule gt(Object target) => CompareRule('gt', '$target');

  /// `gte`: greater than or equal to another field or a number.
  static Rule gte(Object target) => CompareRule('gte', '$target');

  /// `lt`: less than another field or a number.
  static Rule lt(Object target) => CompareRule('lt', '$target');

  /// `lte`: less than or equal to another field or a number.
  static Rule lte(Object target) => CompareRule('lte', '$target');

  /// `decimal:min,max`: a number with [min] to [max] digits after the point
  /// (exactly [min] without [max]).
  static Rule decimal(int min, [int? max]) => DecimalRule(min, max);

  /// `multiple_of`: a multiple of [factor].
  static Rule multipleOf(Object factor) => MultipleOfRule(factor);

  /// `min_digits`: an integer of at least [digits] digits.
  static Rule minDigits(int digits) => DigitCountRule('min_digits', digits);

  /// `max_digits`: an integer of at most [digits] digits.
  static Rule maxDigits(int digits) => DigitCountRule('max_digits', digits);

  /// `max_bytes`: a string of at most [bytes] bytes once UTF-8 encoded, for
  /// a byte-limited column (a MySQL `TEXT` holds 65,535 bytes, one to four
  /// per character under utf8mb4), where [max] counts characters. Not a
  /// Laravel rule. Other types pass: their own rules apply.
  static Rule maxBytes(int bytes) => MaxBytesRule(bytes);

  /// `date_equals`: the same day as a date or another field.
  static Rule dateEquals(String dateOrField) =>
      DateCompareRule('date_equals', dateOrField);

  /// `timezone`: a time zone identifier of [group] (`all` by default).
  static Rule timezone([String group = 'all']) => TimezoneRule(group);

  /// `required_with_all`: required when all of [others] are present.
  static Rule requiredWithAll(List<String> others) =>
      RequiredWithAllRule(others);

  /// `required_without_all`: required when none of [others] is present.
  static Rule requiredWithoutAll(List<String> others) =>
      RequiredWithoutAllRule(others);

  /// `required_if_accepted`: required when [other] is accepted.
  static Rule requiredIfAccepted(String other) => RequiredIfAcceptedRule(other);

  /// `present_if`: present when [other] is one of [values].
  static Rule presentIf(String other, List<String> values) =>
      DependentRule('present_if', other, values);

  /// `prohibited_if`: must be empty or absent when [other] is one of [values].
  static Rule prohibitedIf(String other, List<String> values) =>
      DependentRule('prohibited_if', other, values);

  /// `prohibited_unless`: must be empty or absent unless [other] is one of
  /// [values].
  static Rule prohibitedUnless(String other, List<String> values) =>
      DependentRule('prohibited_unless', other, values);

  /// `prohibits`: when present, every one of [others] must be absent.
  static Rule prohibits(List<String> others) => ProhibitsRule(others);

  /// `missing`: the key must not be in the input at all.
  static Rule missing() => const MissingRule();

  /// `missing_if`: missing when [other] is one of [values].
  static Rule missingIf(String other, List<String> values) =>
      DependentRule('missing_if', other, values);

  /// `missing_unless`: missing unless [other] is one of [values].
  static Rule missingUnless(String other, List<String> values) =>
      DependentRule('missing_unless', other, values);

  /// `missing_with`: missing when any of [others] is present.
  static Rule missingWith(List<String> others) =>
      PresenceWithRule('missing_with', others);

  /// `missing_with_all`: missing when all of [others] are present.
  static Rule missingWithAll(List<String> others) =>
      PresenceWithRule('missing_with_all', others);

  /// `present_unless`: present unless [other] is one of [values].
  static Rule presentUnless(String other, List<String> values) =>
      DependentRule('present_unless', other, values);

  /// `present_with`: present when any of [others] is present.
  static Rule presentWith(List<String> others) =>
      PresenceWithRule('present_with', others);

  /// `present_with_all`: present when all of [others] are present.
  static Rule presentWithAll(List<String> others) =>
      PresenceWithRule('present_with_all', others);

  /// `prohibited_if_accepted`: must be empty or absent when [other] is
  /// accepted.
  static Rule prohibitedIfAccepted(String other) =>
      AcceptanceConditionRule('prohibited_if_accepted', other);

  /// `prohibited_if_declined`: must be empty or absent when [other] is
  /// declined.
  static Rule prohibitedIfDeclined(String other) =>
      AcceptanceConditionRule('prohibited_if_declined', other);

  /// `required_if_declined`: required when [other] is declined.
  static Rule requiredIfDeclined(String other) =>
      AcceptanceConditionRule('required_if_declined', other);

  /// `required_array_keys`: an array (JSON object or list) with every one
  /// of [keys].
  static Rule requiredArrayKeys(List<String> keys) =>
      RequiredArrayKeysRule(keys);

  /// `contains`: an array holding every one of [values] (compared loosely,
  /// as PHP's `in_array`).
  static Rule contains(List<String> values) =>
      ArrayValuesRule('contains', values);

  /// `doesnt_contain`: an array holding none of [values], each item compared
  /// as the text PHP makes of it: `1`, `1.0` and `true` are `'1'`, `false`
  /// and null `''`.
  static Rule doesntContain(List<String> values) =>
      ArrayValuesRule('doesnt_contain', values);

  /// `doesnt_start_with`: text that starts with none of [prefixes].
  static Rule doesntStartWith(List<String> prefixes) =>
      DoesntAffixRule('doesnt_start_with', prefixes);

  /// `doesnt_end_with`: text that ends with none of [suffixes].
  static Rule doesntEndWith(List<String> suffixes) =>
      DoesntAffixRule('doesnt_end_with', suffixes);

  /// `in_array`: one of the values at [other], a path with `*`
  /// (`in_array:items.*.id`), compared strictly.
  static Rule inArray(String other) => InArrayRule(other);

  /// `in_array_keys`: an array with at least one of [keys].
  static Rule inArrayKeys(List<String> keys) =>
      ArrayKeysRule('in_array_keys', keys);

  /// `array_keys`: an array with no key but [keys] (Laravel 13).
  static Rule arrayKeys(List<String> keys) => ArrayKeysRule('array_keys', keys);

  /// `hex_color`: `#rgb`, `#rgba`, `#rrggbb` or `#rrggbbaa`.
  static Rule hexColor() => const HexColorRule();

  /// `mac_address`: six hex pairs joined by `:` or `-`, or three hex
  /// quads joined by `.` (PHP's `FILTER_VALIDATE_MAC`).
  static Rule macAddress() => const MacAddressRule();

  /// `encoding:UTF-8`: text (or an uploaded file's bytes) valid in
  /// [encoding]: `UTF-8`, `ASCII` or `ISO-8859-1`; any other name is an
  /// [ArgumentError], as Laravel throws for an unknown one.
  static Rule encoding(String encoding) => EncodingRule(encoding);

  /// `base64`: text that decodes as standard Base64 and encodes back to the
  /// same text (Laravel 13).
  static Rule base64() => const Base64Rule();

  /// `exclude`: leaves the field out of the validated data.
  static Rule exclude() => const ExcludeRule('exclude');

  /// `exclude_if`: leaves the field out when [other] is one of [values].
  static Rule excludeIf(String other, List<String> values) =>
      ExcludeRule('exclude_if', other: other, values: values);

  /// `exclude_unless`: leaves the field out unless [other] is one of [values].
  static Rule excludeUnless(String other, List<String> values) =>
      ExcludeRule('exclude_unless', other: other, values: values);

  /// `exclude_with`: leaves the field out when [other] is present.
  static Rule excludeWith(String other) =>
      ExcludeRule('exclude_with', other: other);

  /// `exclude_without`: leaves the field out when [other] is absent or
  /// empty.
  static Rule excludeWithout(String other) =>
      ExcludeRule('exclude_without', other: other);

  /// `exclude_without:a,b`: leaves the field out when any of [others] is
  /// absent or empty (Laravel's `anyFailingRequired`).
  static Rule excludeWithoutAny(List<String> others) => others.isEmpty
      ? throw ArgumentError.value(
          others,
          'others',
          'Validation rule exclude_without requires at least 1 parameters.',
        )
      : ExcludeRule(
          'exclude_without',
          other: others.first,
          values: List.unmodifiable(others.skip(1)),
        );

  /// `Rule::enum()`: the value is the enum's name, or [toValue] of it.
  static EnumRule<E> enum_<E extends Enum>(
    List<E> values, {
    Object? Function(E value)? toValue,
    List<E>? only,
    List<E>? except,
  }) => EnumRule<E>(values, toValue: toValue, only: only, except: except);

  /// `required`: present and not empty (not null, `''`, `[]` or `{}`).
  static Rule required() => const RequiredRule();

  /// `nullable`: null passes, and the field's other rules are skipped.
  static Rule nullable() => const NullableRule();

  /// `sometimes`: validate only when the field is present.
  static Rule sometimes() => const SometimesRule();

  /// `bail`: stop at the field's first failing rule.
  static Rule bail() => const BailRule();

  /// `present`: the key must exist, even empty.
  static Rule present() => const PresentRule();

  /// `filled`: not empty when present.
  static Rule filled() => const FilledRule();

  /// `prohibited`: must be empty or absent.
  static Rule prohibited() => const ProhibitedRule();

  /// `required_if:other,value`: required when [other] is [value], compared
  /// as Laravel compares them (`'true'` matches a boolean input, `'null'`
  /// a null one, `'5'` the number 5). A missing [other] never requires it.
  static Rule requiredIf(String other, Object? value) =>
      RequiredIfRule(other, value);

  /// `required_if:role,admin,owner`: required when [other] is one of
  /// [values].
  static Rule requiredIfIn(String other, List<Object?> values) =>
      RequiredIfRule.oneOf(other, _atLeastOne('required_if', values));

  /// `required_unless:other,value`: required unless [other] is [value].
  static Rule requiredUnless(String other, Object? value) =>
      RequiredUnlessRule(other, value);

  /// `required_unless:role,guest,bot`: required unless [other] is one of
  /// [values].
  static Rule requiredUnlessIn(String other, List<Object?> values) =>
      RequiredUnlessRule.oneOf(other, _atLeastOne('required_unless', values));

  /// `accepted`: `yes`, `on`, `1`, `true` (checkboxes, terms).
  static Rule accepted() => const AcceptanceRule('accepted', _isAccepted);

  /// `accepted_if`: accepted when [other] is one of [values].
  static Rule acceptedIf(String other, List<String> values) =>
      AcceptanceRule('accepted_if', _isAccepted, other: other, values: values);

  /// `declined`: `no`, `off`, `0`, `false`.
  static Rule declined() => const AcceptanceRule('declined', _isDeclined);

  /// `declined_if`: declined when [other] is one of [values].
  static Rule declinedIf(String other, List<String> values) =>
      AcceptanceRule('declined_if', _isDeclined, other: other, values: values);

  /// `required_with`: required when any of [others] is present.
  static Rule requiredWith(List<String> others) => RequiredWithRule(others);

  /// `required_without`: required when any of [others] is absent.
  static Rule requiredWithout(List<String> others) =>
      RequiredWithoutRule(others);

  /// `string`: a string.
  static Rule string() => const StringRule();

  /// `integer`: an integer, or a string of one. With [strict]
  /// (`integer:strict`), an integer only.
  static Rule integer({bool strict = false}) => IntegerRule(strict: strict);

  /// `numeric`: a number, or a string of one. With [strict]
  /// (`numeric:strict`), a number only.
  static Rule numeric({bool strict = false}) => NumericRule(strict: strict);

  /// `boolean`: `true`, `false`, `1`, `0`, `'1'`, `'0'`, `'true'` or
  /// `'false'` (Laravel accepts the first six and not the last two, nor
  /// `1.0` and `0.0`, which this rule also accepts: ADR-030).
  ///
  /// With [strict] (`boolean:strict`), only the values `true` and `false`
  /// pass, as in Laravel: `1`, `0`, `'1'`, `'0'`, `'true'` and `'false'`
  /// fail.
  static Rule boolean({bool strict = false}) => BooleanRule(strict: strict);

  /// `array`: a JSON array or a JSON object, as Laravel's `array` accepts
  /// any PHP array. With [keys] (`array:name,email`), every key of the
  /// value must be one of them; a list's keys are its indexes (`'0'`,
  /// `'1'`, ...), as in PHP.
  static Rule array([List<String>? keys]) => ArrayRule(keys);

  /// `list`: a JSON array, as Laravel's `list` (an array whose keys are
  /// `0..n-1`). A JSON object fails.
  static Rule list() => const ListRule();

  /// `map` (Daravel): a JSON object. A JSON array fails.
  static Rule map() => const MapRule();

  /// `email`, or `email:rfc,dns,...` with the modes set: every mode given
  /// must pass, `rfc` when none is. [dns] looks the domain up as egulias'
  /// `DNSCheckValidation` (through the container's [DnsResolver]); it is
  /// checked last and, as in Laravel, alone it does not check the syntax
  /// (`email:rfc,dns` does both). [spoof] needs ICU: it throws
  /// [UnsupportedError] here, when the rule is built. [rfc] is egulias' RFC
  /// parser (a port of egulias/EmailValidator 4), [strict] the same with no
  /// RFC warning.
  static Rule email({
    bool rfc = false,
    bool strict = false,
    bool dns = false,
    bool spoof = false,
    bool filter = false,
    bool filterUnicode = false,
  }) => EmailRule.checked({
    if (rfc) 'rfc',
    if (strict) 'strict',
    if (dns) 'dns',
    if (spoof) 'spoof',
    if (filter) 'filter',
    if (filterUnicode) 'filter_unicode',
  });

  /// `active_url`: a URL whose host has an A or AAAA record (one lookup
  /// through the container's [DnsResolver]; an IP address fails, as in
  /// Laravel).
  static Rule activeUrl() => const ActiveUrlRule();

  /// `current_password` / `current_password:guard`: the password of the
  /// user signed in on [guard] (the default guard when null); a guest
  /// fails. Needs a [CurrentPasswordVerifier] in the container, which an
  /// `Application` binds; without one it throws [StateError].
  static Rule currentPassword({String? guard}) =>
      CurrentPasswordRule(guard: guard);

  /// `Rule::can($ability, $model, ...)`: the current user may perform
  /// [ability] with [arguments] and the value (in that order; `null`,
  /// `false`, `0`, `''`, `'0'` and empty collections are dropped, as PHP's
  /// `array_filter` in Laravel's rule). Needs an [AbilityChecker] in the
  /// container, which an `Application` binds; without one it throws
  /// [StateError].
  static Rule can(String ability, [List<Object?> arguments = const []]) =>
      CanRule(ability, arguments);

  /// `url`: an absolute `http` or `https` URL with a host; with [protocols]
  /// (`url:https`, `url:ftp,sftp`), one of these schemes.
  static Rule url({List<String> protocols = const []}) =>
      protocols.isEmpty ? const UrlRule() : UrlRule(protocols: protocols);

  /// `file`: an uploaded file.
  static Rule file() => const FileRule();

  /// `image`: an uploaded jpg, jpeg, png, bmp, gif or webp; svg only when
  /// [allowSvg].
  static Rule image({bool allowSvg = false}) => ImageRule(allowSvg: allowSvg);

  /// `dimensions` (`Rule::dimensions()`): an uploaded image whose size
  /// meets every constraint given; an SVG passes. A ratio is written as
  /// Laravel reads it (`'3/2'`, `'1.5'`).
  static Rule dimensions({
    int? width,
    int? height,
    int? minWidth,
    int? maxWidth,
    int? minHeight,
    int? maxHeight,
    String? ratio,
    String? minRatio,
    String? maxRatio,
  }) => DimensionsRule({
    'width': ?width?.toString(),
    'height': ?height?.toString(),
    'min_width': ?minWidth?.toString(),
    'max_width': ?maxWidth?.toString(),
    'min_height': ?minHeight?.toString(),
    'max_height': ?maxHeight?.toString(),
    'ratio': ?ratio,
    'min_ratio': ?minRatio,
    'max_ratio': ?maxRatio,
  });

  /// `mimes`: an uploaded file whose content matches one of [extensions].
  static Rule mimes(List<String> extensions) => MimesRule(extensions);

  /// `mimetypes`: an uploaded file of one of the MIME [types].
  static Rule mimetypes(List<String> types) => MimetypesRule(types);

  /// `extensions`: an uploaded file whose name ends with one of [extensions].
  static Rule extensions(List<String> extensions) => ExtensionsRule(extensions);

  /// `uuid`: a UUID, the nil UUID and those that are of no version of RFC
  /// 9562 included. With a [version] (`uuid:4`), one of that version: 1 to 8,
  /// 0 for the nil UUID, or `'max'` for the one of ones.
  static Rule uuid({Object? version}) =>
      UuidRule(version: version == null ? null : '$version');

  /// `ulid`: a ULID.
  static Rule ulid() => const UlidRule();

  /// `ip`: an IPv4 or IPv6 address.
  static Rule ip() => const IpRule();

  /// `ipv4`: an IPv4 address.
  static Rule ipv4() => const IpRule(version: 4);

  /// `ipv6`: an IPv6 address.
  static Rule ipv6() => const IpRule(version: 6);

  /// `json`: a string holding valid JSON.
  static Rule json() => const JsonRule();

  /// `alpha`: Unicode letters only; with [ascii] (`alpha:ascii`), `a` to `z`
  /// and `A` to `Z`.
  static Rule alpha({bool ascii = false}) => AlphaRule(ascii: ascii);

  /// `alpha_num`: Unicode letters and digits only; with [ascii]
  /// (`alpha_num:ascii`), those of ASCII.
  static Rule alphaNum({bool ascii = false}) => AlphaNumRule(ascii: ascii);

  /// `alpha_dash`: letters, digits, `-` and `_` only; with [ascii]
  /// (`alpha_dash:ascii`), those of ASCII.
  static Rule alphaDash({bool ascii = false}) => AlphaDashRule(ascii: ascii);

  /// `ascii`: 7-bit ASCII characters only.
  static Rule ascii() => const AsciiRule();

  /// `lowercase`: no upper case letters.
  static Rule lowercase() => const LowercaseRule();

  /// `uppercase`: no lower case letters.
  static Rule uppercase() => const UppercaseRule();

  /// `regex`: matches [pattern]. A value too long for the regular
  /// expression engine (millions of characters, or under one million when
  /// [pattern] captures several groups in a repeat) fails, and costs the
  /// process memory it does not get back: put `bail` and a `max` first.
  static Rule regex(RegExp pattern) => RegexRule(pattern);

  /// `not_regex`: does not match [pattern]. A value too long for the
  /// regular expression engine fails, as for [regex].
  static Rule notRegex(RegExp pattern) => RegexRule(pattern, negate: true);

  /// `min`: at least [value]: the number, the string's length, the list's
  /// size, or the file's kilobytes.
  static Rule min(num value) => MinRule(value);

  /// `max`: at most [value], measured as [min].
  static Rule max(num value) => MaxRule(value);

  /// `between`: from [min] to [max], measured as [Rules.min].
  static Rule between(num min, num max) => BetweenRule(min, max);

  /// `size`: exactly [value], measured as [min].
  static Rule size(num value) => SizeRule(value);

  /// `digits`: an integer of exactly [length] digits.
  static Rule digits(int length) => DigitsRule(length);

  /// `digits_between`: an integer of [min] to [max] digits.
  static Rule digitsBetween(int min, int max) => DigitsBetweenRule(min, max);

  /// `in`: one of [values].
  static Rule inList(List<Object?> values) => InRule(values);

  /// `not_in`: none of [values].
  static Rule notIn(List<Object?> values) => InRule(values, negate: true);

  /// `Rule::enum`: the name (or value) of one of the enum's [values].
  static Rule enumValues<E extends Enum>(List<E> values) =>
      InRule(values.map((v) => v.name).toList());

  /// `distinct`: no other value of the rule's pattern (`items.*`,
  /// `items.*.tags.*` across every item) equals this one, loosely as PHP 8;
  /// by `===` with [strict] (`distinct:strict`), and for strings whatever
  /// their case with [ignoreCase] (`distinct:ignore_case`).
  static Rule distinct({bool strict = false, bool ignoreCase = false}) =>
      DistinctRule(strict: strict, ignoreCase: ignoreCase);

  /// `confirmed`: equals `<field>_confirmation`, or [field] when given.
  static Rule confirmed([String? field]) => ConfirmedRule(field);

  /// `same`: identical to [other] (PHP's `===`: `5` is not `'5'`).
  static Rule same(String other) => SameRule(other);

  /// `different`: not identical to [other] when [other] is present.
  static Rule different(String other) => SameRule(other, negate: true);

  /// `different:a,b`: not identical to any of [others] that is present.
  static Rule differentFrom(List<String> others) => others.isEmpty
      ? throw ArgumentError.value(
          others,
          'others',
          'Validation rule different requires at least 1 parameters.',
        )
      : SameRule.differentFrom(others.first, List.unmodifiable(others.skip(1)));

  /// `starts_with`: starts with one of [prefixes].
  static Rule startsWith(List<String> prefixes) => StartsWithRule(prefixes);

  /// `ends_with`: ends with one of [suffixes].
  static Rule endsWith(List<String> suffixes) => EndsWithRule(suffixes);

  /// `date`: a date `DateTime.tryParse` reads, of a day that exists.
  static Rule date() => const DateRule();

  /// Laravel's `date_format:Y-m-d` (several formats: any of them).
  static Rule dateFormat(List<String> formats) => DateFormatRule(formats);

  /// `after`: after a date (`'2026-01-01'`), a relative date (`'today'`,
  /// `'+1 week'`) or another field, as [DateCompareRule.dateOrField]
  /// reads it.
  static Rule after(String dateOrField) =>
      DateCompareRule('after', dateOrField);

  /// `after_or_equal`: on or after a date or another field.
  static Rule afterOrEqual(String dateOrField) =>
      DateCompareRule('after_or_equal', dateOrField);

  /// `before`: before a date or another field.
  static Rule before(String dateOrField) =>
      DateCompareRule('before', dateOrField);

  /// `before_or_equal`: on or before a date or another field.
  static Rule beforeOrEqual(String dateOrField) =>
      DateCompareRule('before_or_equal', dateOrField);

  /// `unique:table,column`: no row of [table] has the value in [column]
  /// (the field name when null); [ignore] skips the row with that
  /// [idColumn], for updates.
  static UniqueRule unique(
    String table, [
    String? column,
    Object? ignore,
    String idColumn = 'id',
  ]) => UniqueRule(table, column: column, ignore: ignore, idColumn: idColumn);

  /// `exists:table,column`: a row of [table] has the value in [column].
  static ExistsRule exists(String table, [String? column]) =>
      ExistsRule(table, column: column);

  /// `Password::min(8)` and its rules: at least [min] characters, and
  /// letters, mixed case, numbers or symbols when asked.
  static Rule password({
    int min = 8,
    bool letters = false,
    bool mixedCase = false,
    bool numbers = false,
    bool symbols = false,
  }) => PasswordRule(
    min: min,
    letters: letters,
    mixedCase: mixedCase,
    numbers: numbers,
    symbols: symbols,
  );

  /// The rules that read [definition]'s table, typed by its columns:
  /// `Rules.of(User.definition).unique(User.cols.email)`.
  static ModelRules<M> of<M extends Model>(ModelDefinition<M> definition) =>
      ModelRules<M>(definition);

  /// A rule of your own: [check] returns an error message, or null when the
  /// value passes; [name] keys its translations.
  static Rule custom(
    FutureOr<String?> Function(ValidationContext context) check, {
    String name = 'custom',
  }) => ClosureRule(check, name: name);

  /// `Rule::when($condition, $rules, $defaultRules)`: [rules] when
  /// [condition] is true, [otherwise] when it is false. For a condition on
  /// the input, use [whenInput].
  static Rule when(
    bool condition,
    List<Rule> rules, {
    List<Rule> otherwise = const [],
  }) => ConditionalRule('when', (_) => condition, rules, otherwise);

  /// `Rule::when(fn ($input) => ..., $rules, $defaultRules)`: [rules] when
  /// [condition] holds for the whole input, [otherwise] when it does not.
  /// Decided once per validation, before any rule runs, on the input after
  /// `FormRequest.prepare` (Laravel's `filterConditionalRules`).
  static Rule whenInput(
    bool Function(Map<String, Object?> input) condition,
    List<Rule> rules, {
    List<Rule> otherwise = const [],
  }) => ConditionalRule('when', condition, rules, otherwise);

  /// `Rule::unless($condition, $rules, $defaultRules)`: [rules] when
  /// [condition] is false, [otherwise] when it is true.
  static Rule unless(
    bool condition,
    List<Rule> rules, {
    List<Rule> otherwise = const [],
  }) => ConditionalRule('unless', (_) => !condition, rules, otherwise);

  /// `Rule::unless(fn ($input) => ..., $rules, $defaultRules)`: [whenInput]
  /// with the condition inverted.
  static Rule unlessInput(
    bool Function(Map<String, Object?> input) condition,
    List<Rule> rules, {
    List<Rule> otherwise = const [],
  }) =>
      ConditionalRule('unless', (input) => !condition(input), rules, otherwise);

  /// `Rule::forEach(fn ($value, $attribute) => [...])`: rules for each
  /// element of an array attribute (`'items.*.id': Rules.forEach(...)`),
  /// built from the element's value, attribute, parent and the input.
  static Rule forEach(List<Rule> Function(ForEachItem item) rules) =>
      ForEachRule.own(rules);

  /// `Rule::forEach` returning keyed rules: rules for keys of each element
  /// (`{'meta': [...]}` validates `items.2.meta`); those attributes are part
  /// of the validated data, as in Laravel.
  static Rule forEachNested(
    Map<String, List<Rule>> Function(ForEachItem item) rules,
  ) => ForEachRule.nested(rules);

  /// `Rule::anyOf([...])`: the value passes when it passes one of
  /// [alternatives]. Each is validated on the value alone, as Laravel does:
  /// a rule naming another field does not see the rest of the input.
  static Rule anyOf(List<List<Rule>> alternatives) => AnyOfRule(alternatives);

  /// `Rule::anyOf` with keyed alternatives: a map value passes when its keys
  /// pass one of [alternatives] (`[{'type': [...], 'id': [...]}, ...]`).
  static Rule anyOfKeyed(List<Map<String, List<Rule>>> alternatives) =>
      AnyOfRule.keyed(alternatives);
}

// ---------------------------------------------------------------------------
// Presence
// ---------------------------------------------------------------------------

/// `required`: see [Rules.required].
final class RequiredRule extends Rule {
  /// The required rule; use [Rules.required].
  const RequiredRule();
  @override
  String get name => 'required';
  @override
  bool get implicit => true;
  @override
  Map<String, Object?> get schemaHint => const {'required': true};
  @override
  String? passes(ValidationContext c) =>
      isEmptyValue(c.value) ? 'required' : null;
}

/// `present`: see [Rules.present].
final class PresentRule extends Rule {
  /// The present rule; use [Rules.present].
  const PresentRule();
  @override
  String get name => 'present';
  @override
  bool get implicit => true;
  @override
  Map<String, Object?> get schemaHint => const {'required': true};
  @override
  String? passes(ValidationContext c) => c.present ? null : 'present';
}

/// `filled`: see [Rules.filled].
final class FilledRule extends Rule {
  /// The filled rule; use [Rules.filled].
  const FilledRule();
  @override
  String get name => 'filled';
  @override
  bool get implicit => true;
  @override
  String? passes(ValidationContext c) =>
      c.present && isEmptyValue(c.value) ? 'filled' : null;
}

/// `prohibited`: see [Rules.prohibited].
final class ProhibitedRule extends Rule {
  /// The prohibited rule; use [Rules.prohibited].
  const ProhibitedRule();
  @override
  String get name => 'prohibited';
  @override
  bool get implicit => true;
  @override
  String? passes(ValidationContext c) =>
      c.present && !holdsNothing(c.value) ? 'prohibited' : null;
}

/// `required_if`: see [Rules.requiredIf] and [Rules.requiredIfIn].
final class RequiredIfRule extends Rule {
  /// Required when [other] is [expected].
  const RequiredIfRule(this.other, Object? expected)
    : _one = expected,
      _many = null;

  /// Required when [other] is one of [values]
  /// (`required_if:role,admin,owner`); use [Rules.requiredIfIn].
  const RequiredIfRule.oneOf(this.other, List<Object?> values)
    : _one = null,
      _many = values;

  final Object? _one;
  final List<Object?>? _many;

  /// The field compared.
  final String other;

  /// The values that make this field required, as written in the rule
  /// (`true`, `null`, `5`), compared as Laravel compares them.
  List<String> get values => [
    for (final value in _many ?? [_one]) '$value',
  ];

  /// The first of [values].
  Object? get expected => _many == null ? _one : _many.first;

  @override
  String get name => 'required_if';
  @override
  bool get implicit => true;
  @override
  Map<String, Object?> get parameters => {
    'other': other,
    'value': values.first,
  };

  // Laravel's replaceRequiredIf is replaceAcceptedIf: `:value` is the
  // other field's input.
  @override
  Map<String, Object?> parametersFor(ValidationContext context) =>
      _otherParameters(context, other);

  @override
  String? passes(ValidationContext c) {
    // 13.x ValidatesAttributes::validateRequiredIf (2189-2204): a missing
    // other field never requires this one.
    if (!c.has(other)) {
      return null;
    }
    return _otherMatches(c, other, values) && isEmptyValue(c.value)
        ? 'required_if'
        : null;
  }
}

/// `required_unless`: see [Rules.requiredUnless] and
/// [Rules.requiredUnlessIn].
final class RequiredUnlessRule extends Rule {
  /// Required unless [other] is [expected].
  const RequiredUnlessRule(this.other, Object? expected)
    : _one = expected,
      _many = null;

  /// Required unless [other] is one of [values]
  /// (`required_unless:role,guest,bot`); use [Rules.requiredUnlessIn].
  const RequiredUnlessRule.oneOf(this.other, List<Object?> values)
    : _one = null,
      _many = values;

  final Object? _one;
  final List<Object?>? _many;

  /// The field compared.
  final String other;

  /// The values that make this field optional, as written in the rule.
  List<String> get values => [
    for (final value in _many ?? [_one]) '$value',
  ];

  /// The first of [values].
  Object? get expected => _many == null ? _one : _many.first;

  @override
  String get name => 'required_unless';
  @override
  bool get implicit => true;
  @override
  Map<String, Object?> get parameters => {
    'other': other,
    'values': values.join(', '),
  };

  // Laravel's replaceRequiredUnless: the other field's display name and
  // the rule's values, joined.
  @override
  Map<String, Object?> parametersFor(ValidationContext context) => {
    'other': context.displayName(other),
    'values': values.join(', '),
  };

  @override
  String? passes(ValidationContext c) =>
      // 13.x ValidatesAttributes::validateRequiredUnless (2413-2424).
      !_otherMatches(c, other, values) && isEmptyValue(c.value)
      ? 'required_unless'
      : null;
}

/// [values], refused when empty as Laravel's `requireParameterCount(2)`.
List<Object?> _atLeastOne(String rule, List<Object?> values) =>
    values.isNotEmpty
    ? List.unmodifiable(values)
    : throw ArgumentError.value(
        values,
        'values',
        'Validation rule $rule requires at least 2 parameters.',
      );

/// Whether [other]'s input is one of [values], as Laravel 13.x decides it:
/// `parseDependentRuleParameters` (ValidatesAttributes.php 2470-2485)
/// converts `'true'`/`'false'` to booleans when [other] has a `boolean`
/// rule or its input is a bool, and `'null'` to null when the input is
/// null; then `in_array($other, $values, is_bool($other) ||
/// is_null($other))` compares strictly for a bool or null input and with
/// PHP's loose `==` otherwise.
bool _dependentMatches(ValidationContext c, String other, List<String> values) {
  final input = c.root(other);
  final toBool = input is bool || c.isBoolean(other);
  final converted = [
    for (final value in values)
      switch (value) {
        'true' when toBool => true,
        'false' when toBool => false,
        _ when input == null && value.toLowerCase() == 'null' => null,
        _ => value,
      },
  ];
  if (input == null || input is bool) {
    return converted.any(
      (value) => value == input && (value == null) == (input == null),
    );
  }
  // As PHP's `==` reads a text, read once and not once for each value.
  final text = input is String
      ? _ofField(c, _Reading.loose, other, (_) => PhpLooseString(input))
      : null;
  return converted.any((value) => _phpLooseEquals(input, text, value));
}

/// What a rule reads of another field, in the keys of [_ofField].
enum _Reading {
  empty,
  nothing,
  decimal,
  length,
  number,
  written,
  date,
  loose,
  key,
}

/// What [read] makes of the field [other] that a rule names; [what] is a
/// [_Reading], with its arguments. A long text is read once and not once for
/// each attribute that names the field, for it may be as long as all of them
/// together: the last answer is kept, and with it the text by instance, since
/// to compare it with another that is the same takes as long as to read it.
T _ofField<T>(
  ValidationContext c,
  Object what,
  String other,
  T Function(Object? value) read,
) {
  final value = c.root(other);
  final memo = c.memo;
  if (memo == null || value is! String || value.length < 64) {
    return read(value);
  }
  final field = (what, other);
  if (memo[field] case (final String text, final T answer)
      when identical(text, value)) {
    return answer;
  }
  final answer = read(value);
  memo[field] = (value, answer);
  return answer;
}

/// Whether the field [other] is empty, as [isEmptyValue] says.
bool _isEmptyField(ValidationContext c, String other) =>
    _ofField(c, _Reading.empty, other, isEmptyValue);

/// PHP 8's `==` between an input value ([a]: a string, number, list or
/// map; [text] is [a] when it is a string) and a rule value ([b]: a string
/// or a bool), for `in_array` without strict.
bool _phpLooseEquals(Object a, PhpLooseString? text, Object? b) {
  if (b is bool) {
    return phpTruthy(a) == b;
  }
  if (b is! String) {
    return a == b;
  }
  if (text != null) {
    return text.equals(b);
  }
  if (a is! num) {
    return false;
  }
  final bNumber = phpNumeric(b);
  return bNumber != null
      ? phpNumbersEqual(a, bNumber)
      : phpNumberString(a) == b;
}

/// Whether [other]'s input is one of [values] for `required_if` and the
/// rules that Laravel 13.x decides as it does (`accepted_if`, `declined_if`,
/// `prohibited_if`, `missing_if`, `present_if`, `exclude_if` and their
/// `unless` forms): [_dependentMatches], so `1.0`, `'1.0'` and `'01'` match
/// `1` by PHP's loose `==`.
///
/// One case is Daravel's own. Its `boolean` rule passes the strings
/// `'true'` and `'false'`, which Laravel's rejects (ADR-030), so with that
/// rule on [other] they are the booleans they name. For `'true'` that is
/// what [_dependentMatches] answers already; `'false'` it would match to
/// `true`, as PHP's loose `==` takes any other text than `'0'` for true.
/// Comparing `'false'` as text matches it to `false` instead, and without
/// a `boolean` rule text is how [_dependentMatches] compares it anyway.
bool _otherMatches(ValidationContext c, String other, List<String> values) {
  final value = c.root(other);
  if (value == 'false') {
    return values.contains(value);
  }
  return _dependentMatches(c, other, values);
}

/// The most characters of a value taken from the request that a
/// validation message shows; see [_displayedValue].
const int _displayedValueLimit = 255;

/// [value], text taken from the request, as a validation message shows
/// it: whole when it has [_displayedValueLimit] characters or fewer, else
/// its first [_displayedValueLimit] characters followed by `...`.
///
/// Laravel shows such a value whole (`getDisplayableValue`), so this is a
/// deliberate difference, for a longer value only (ADR-030, section 4):
/// one field can be shown in the message of every attribute that depends
/// on it, and the size of the messages must not grow with the length of
/// the field times the number of those attributes.
///
/// The form is that of Laravel's `Str::limit($value, 255)`, with two
/// differences. A character here is a Unicode code point, never half of a
/// surrogate pair, and each counts one; `Str::limit` measures
/// `mb_strwidth`, where a wide character (CJK, for one) counts two. And
/// the characters kept are not trimmed, where `Str::limit` removes the
/// whitespace at their end before the dots. A code point is not a
/// grapheme: a combining mark or a ZWJ sequence can be separated from its
/// base at the cut.
///
/// The limit is on what `:value` of `required_if`, `accepted_if`,
/// `declined_if`, `prohibited_if`, `missing_if` and `present_if` shows and
/// on `:unexpected` of `array_keys`, whatever its origin: `:value` is the
/// input, so a rule value of more than [_displayedValueLimit] characters
/// that the input matches is shown cut too. Everything else the developer
/// writes in a rule (`:values`, `:min`, the `:value` of `missing_unless`
/// and `present_unless`, field names) is shown whole.
String _displayedValue(String value) {
  // A code point is one or two code units: no more code points than code
  // units, so the usual value is answered without reading it.
  if (value.length <= _displayedValueLimit) {
    return value;
  }
  var end = 0;
  for (var shown = 0; shown < _displayedValueLimit; shown++) {
    final unit = value.codeUnitAt(end++);
    // A high surrogate with its low one is one character of two units; a
    // lone surrogate counts as one, as in [String.runes].
    if (unit >= 0xD800 &&
        unit <= 0xDBFF &&
        end < value.length &&
        (value.codeUnitAt(end) & 0xFC00) == 0xDC00) {
      end++;
    }
    if (end == value.length) {
      return value;
    }
  }
  return '${value.substring(0, end)}...';
}

/// `replaceAcceptedIf`: `:value` is the input, not the rule's argument,
/// through [_displayedValue].
Map<String, Object?> _otherParameters(ValidationContext c, String other) => {
  'other': c.displayName(other),
  'value': _displayedValue(switch (c.root(other)) {
    null => 'empty',
    List<Object?>() || Map<Object?, Object?>() => 'array',
    // getDisplayableValue's (string) cast: 5.0 is "5", as PHP writes it.
    final num value => phpNumberString(value),
    final value => '$value',
  }),
};

// `in_array($value, $acceptable, true)`: strict, so 1.0 is neither.
bool _isAccepted(Object? value) => switch (value) {
  bool() => value,
  int() => value == 1,
  String() => const {'yes', 'on', '1', 'true'}.contains(value),
  _ => false,
};

bool _isDeclined(Object? value) => switch (value) {
  bool() => !value,
  int() => value == 0,
  String() => const {'no', 'off', '0', 'false'}.contains(value),
  _ => false,
};

/// `accepted`, `declined` and, with [other], `accepted_if` and `declined_if`
/// (laravel/framework `ValidatesAttributes`, the same from 8 to 13): the
/// value must pass [_test], only while [other] is one of [values] for the
/// conditional rules. Implicit, so a missing attribute fails.
final class AcceptanceRule extends Rule {
  /// `accepted` or `declined`, optionally only when [other] is one of
  /// [values].
  const AcceptanceRule(
    this.name,
    this._test, {
    this.other,
    this.values = const <String>[],
  });

  @override
  final String name;
  final bool Function(Object?) _test;

  /// The field compared, for the `_if` forms.
  final String? other;

  /// The values of [other] that turn the rule on.
  final List<String> values;

  @override
  bool get implicit => true;

  @override
  Map<String, Object?> get schemaHint =>
      other == null ? const {'required': true} : const {};

  @override
  Map<String, Object?> parametersFor(ValidationContext context) {
    final other = this.other;
    return other == null
        ? const <String, Object?>{}
        : _otherParameters(context, other);
  }

  @override
  String? passes(ValidationContext c) {
    final other = this.other;
    if (other != null && !_otherMatches(c, other, values)) {
      return null;
    }
    return _test(c.value) ? null : name;
  }
}

/// `required_with`: see [Rules.requiredWith].
final class RequiredWithRule extends Rule {
  /// Required when any of [others] is present.
  const RequiredWithRule(this.others);

  /// The fields whose presence requires this one.
  final List<String> others;
  @override
  String get name => 'required_with';
  @override
  bool get implicit => true;
  @override
  Map<String, Object?> get parameters => {'values': others.join(' / ')};

  // replaceRequiredWith (13.x 509-520): getAttributeList, asterisks
  // replaced, joined with ' / '.
  @override
  Map<String, Object?> parametersFor(ValidationContext context) => {
    'values': _attributeList(context, others),
  };
  @override
  String? passes(ValidationContext c) {
    final anyPresent = others.any((o) => !_isEmptyField(c, o));
    return anyPresent && isEmptyValue(c.value) ? 'required_with' : null;
  }
}

/// `required_without`: see [Rules.requiredWithout].
final class RequiredWithoutRule extends Rule {
  /// Required when any of [others] is absent.
  const RequiredWithoutRule(this.others);

  /// The fields whose absence requires this one.
  final List<String> others;
  @override
  String get name => 'required_without';
  @override
  bool get implicit => true;
  @override
  Map<String, Object?> get parameters => {'values': others.join(' / ')};

  // replaceRequiredWith (13.x 509-520): getAttributeList, asterisks
  // replaced, joined with ' / '.
  @override
  Map<String, Object?> parametersFor(ValidationContext context) => {
    'values': _attributeList(context, others),
  };
  @override
  String? passes(ValidationContext c) {
    final anyMissing = others.any((o) => _isEmptyField(c, o));
    return anyMissing && isEmptyValue(c.value) ? 'required_without' : null;
  }
}

// ---------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------

/// `string`: see [Rules.string].
final class StringRule extends Rule {
  /// The string rule; use [Rules.string].
  const StringRule();
  @override
  String get name => 'string';
  @override
  Map<String, Object?> get schemaHint => const {'type': 'string'};
  @override
  String? passes(ValidationContext c) => c.value is String ? null : 'string';
}

/// `integer`: see [Rules.integer].
final class IntegerRule extends Rule {
  /// The integer rule; use [Rules.integer].
  const IntegerRule({this.strict = false});

  /// Whether a string of an integer fails (`integer:strict`).
  final bool strict;
  @override
  String get name => 'integer';
  @override
  Map<String, Object?> get schemaHint => const {'type': 'integer'};
  @override
  String? passes(ValidationContext c) => switch (c.value) {
    int() => null,
    _ when strict => 'integer',
    // PHP filters the text of a number: 1.0 is "1", 1e20 is "1.0E+20".
    final double value when _isWritten(phpNumberString(value)) => null,
    final String value when _isWritten(value) => null,
    _ => 'integer',
  };

  /// Whether PHP's `FILTER_VALIDATE_INT` takes [text]: decimal digits of 64
  /// bits, with a sign or without, no zero in front of others (`007`), and
  /// space around them.
  static bool _isWritten(String text) {
    bool isSpace(int unit) =>
        unit == 0x20 || unit >= 0x09 && unit <= 0x0D && unit != 0x0C;
    var start = 0;
    var end = text.length;
    while (start < end && isSpace(text.codeUnitAt(start))) {
      start++;
    }
    while (end > start && isSpace(text.codeUnitAt(end - 1))) {
      end--;
    }
    if (start < end && (text[start] == '-' || text[start] == '+')) {
      start++;
    }
    if (start == end || text[start] == '0' && end - start > 1) {
      return false;
    }
    for (var i = start; i < end; i++) {
      final unit = text.codeUnitAt(i);
      if (unit < 0x30 || unit > 0x39) {
        return false;
      }
    }
    return asInt(text) != null;
  }

  /// [value] as an int, to read it: itself, a whole number, or one parsed
  /// from a string, with zeros in front too (`"007"` under `digits:3`);
  /// null otherwise, and for one beyond 64 bits.
  static int? asInt(Object? value) => switch (value) {
    int() => value,
    // `toInt` gives the largest int for any double above it.
    double()
        when value >= -9223372036854775808.0 &&
            value < 9223372036854775808.0 &&
            value == value.truncateToDouble() =>
      value.toInt(),
    // `phpNumeric`, as `int.tryParse` reads `0x1A` too.
    String() => switch (phpNumeric(value)) {
      final int number => number,
      _ => null,
    },
    _ => null,
  };
}

/// `numeric`: see [Rules.numeric].
final class NumericRule extends Rule {
  /// The numeric rule; use [Rules.numeric].
  const NumericRule({this.strict = false});

  /// Whether a string of a number fails (`numeric:strict`).
  final bool strict;
  @override
  String get name => 'numeric';
  @override
  Map<String, Object?> get schemaHint => const {'type': 'number'};
  @override
  String? passes(ValidationContext c) =>
      asNum(c.value) == null || strict && c.value is String ? 'numeric' : null;

  /// [value] as a number: itself, or parsed from a string that PHP calls
  /// numeric (not `NaN`, `Infinity` or `0x1A`); null otherwise.
  static num? asNum(Object? value) => switch (value) {
    num() => value,
    String() => phpNumeric(value),
    _ => null,
  };
}

/// `boolean`: see [Rules.boolean].
final class BooleanRule extends Rule {
  /// The boolean rule; use [Rules.boolean].
  const BooleanRule({this.strict = false});

  /// Whether only `true` and `false` pass (`boolean:strict`).
  final bool strict;
  @override
  String get name => 'boolean';
  @override
  Map<String, Object?> get schemaHint => const {'type': 'boolean'};
  @override
  String? passes(ValidationContext c) =>
      (strict ? c.value is bool : asBool(c.value) != null) ? null : 'boolean';

  /// [value] as a boolean, accepting `1`, `0`, `'1'`, `'0'`, `'true'` and
  /// `'false'`; null otherwise.
  static bool? asBool(Object? value) => switch (value) {
    bool() => value,
    1 || '1' || 'true' => true,
    0 || '0' || 'false' => false,
    _ => null,
  };
}

/// `array`, a JSON array or object: see [Rules.array].
final class ArrayRule extends Rule {
  /// The array rule; use [Rules.array].
  const ArrayRule([this.keys]);

  /// The keys allowed (`array:name,email`), or `null` for any.
  final List<String>? keys;
  @override
  String get name => 'array';

  /// No single JSON Schema type: `rulesToJsonSchema` writes
  /// `["array", "object"]` unless nested rules (`field.*`, `field.key`)
  /// say which one.
  @override
  Map<String, Object?> get schemaHint => const {};
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    final Iterable<String> present;
    if (value is List<Object?>) {
      present = [for (var i = 0; i < value.length; i++) '$i'];
    } else if (value is Map<Object?, Object?>) {
      present = value.keys.map((k) => '$k');
    } else {
      return 'array';
    }
    final allowed = keys;
    return allowed == null || present.every(allowed.contains) ? null : 'array';
  }
}

/// `list`, a JSON array: see [Rules.list].
final class ListRule extends Rule {
  /// The list rule; use [Rules.list].
  const ListRule();
  @override
  String get name => 'list';
  @override
  Map<String, Object?> get schemaHint => const {'type': 'array'};
  @override
  String? passes(ValidationContext c) =>
      c.value is List<Object?> ? null : 'list';
}

/// `map`, a JSON object: see [Rules.map].
final class MapRule extends Rule {
  /// The map rule; use [Rules.map].
  const MapRule();
  @override
  String get name => 'map';
  @override
  Map<String, Object?> get schemaHint => const {'type': 'object'};
  @override
  String? passes(ValidationContext c) =>
      c.value is Map<Object?, Object?> ? null : 'map';
}

// ---------------------------------------------------------------------------
// Formats
// ---------------------------------------------------------------------------

abstract class _PatternRule extends Rule {
  const _PatternRule();
  RegExp get pattern;
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    return value is String && pattern.hasMatch(value) ? null : name;
  }
}

/// A rule for a value made of certain characters only, whose [pattern] is
/// `^[...]+$`. The engine keeps a stack for it that grows with the text,
/// and gives up from about 4 200 000 characters (see [RegexRule]), so a
/// long value is matched in slices.
abstract class _CharactersRule extends _PatternRule {
  const _CharactersRule();

  static const int _slice = 1 << 16;

  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    if (value is! String || value.length <= _slice) {
      return super.passes(c);
    }
    for (var start = 0; start < value.length;) {
      var end = min(start + _slice, value.length);
      // Not between the two halves of a surrogate pair.
      if (end < value.length &&
          (value.codeUnitAt(end - 1) & 0xFC00) == 0xD800) {
        end--;
      }
      if (!pattern.hasMatch(value.substring(start, end))) {
        return name;
      }
      start = end;
    }
    return null;
  }
}

/// `email` and `email:rfc,dns,...`: see [Rules.email].
///
/// As Laravel's `validateEmail`: the value is a string without `\r` or
/// `\n`, and passes **every** mode in [modes] (`rfc` when none is given; a
/// name Laravel does not know is `rfc`, as Laravel's `default` arm).
final class EmailRule extends Rule {
  /// The email rule; use [Rules.email].
  const EmailRule({this.modes = const <String>{}});

  /// The modes, by Laravel's names: `rfc`, `strict`, `dns`, `spoof`,
  /// `filter`, `filter_unicode`.
  final Set<String> modes;

  /// The rule with [modes], refusing `spoof` at once: [Rules.email] and
  /// the string parser build it this way, so the error comes when the
  /// rules are built (a `Validator`, OpenAPI), not on each value checked.
  static EmailRule checked(Set<String> modes) {
    if (modes.contains('spoof')) {
      throw UnsupportedError(_spoofUnsupported);
    }
    return EmailRule(modes: modes);
  }

  static const String _spoofUnsupported =
      'email:spoof needs ICU\'s Spoofchecker, which Dart does not have; '
      'Daravel does not check it (dartisan lint reports it).';

  /// The modes Daravel checks; `spoof` throws [UnsupportedError].
  static const Set<String> knownModes = {
    'rfc',
    'strict',
    'dns',
    'spoof',
    'filter',
    'filter_unicode',
  };

  // Something, an `@`, then a domain without spaces: looser than the RFC
  // parser on purpose, so a client never refuses an address the server
  // accepts (a quoted local part with a space, a domain literal).
  static final RegExp _client = RegExp(r'^.+@[^@\s]+$');

  /// The pattern a client checks before sending (`dartisan client:flutter`
  /// writes it into the Flutter form validators): a loose shape only; the
  /// server's check, with its modes, decides.
  RegExp get pattern => _client;

  @override
  String get name => 'email';

  @override
  Map<String, Object?> get schemaHint => const {
    'type': 'string',
    'format': 'email',
  };

  @override
  Future<String?> passes(ValidationContext context) async => answer(context);

  /// What [passes] gives, at once unless the DNS has to be asked.
  @internal
  FutureOr<String?> answer(ValidationContext context) {
    final value = context.value;
    if (value is! String || value.contains('\r') || value.contains('\n')) {
      return name;
    }
    final checks = {
      for (final mode in modes.isEmpty ? const {'rfc'} : modes)
        knownModes.contains(mode) ? mode : 'rfc',
    };
    // Reached only by a `const EmailRule(modes: {'spoof'})` built directly.
    if (checks.contains('spoof')) {
      throw UnsupportedError(_spoofUnsupported);
    }
    // egulias/EmailValidator 4's RFCValidation and NoRFCWarningsValidation
    // (ported in email_rfc.dart).
    if (checks.contains('rfc') && !rfcEmailValid(value)) {
      return name;
    }
    if (checks.contains('strict') && !strictEmailValid(value)) {
      return name;
    }
    // PHP's FILTER_VALIDATE_EMAIL, read in one pass: PHP's regex
    // backtracks exponentially, and Dart's engine has no limit to stop it.
    if (checks.contains('filter') && !phpFilterEmail(value)) {
      return name;
    }
    if (checks.contains('filter_unicode') &&
        !phpFilterEmail(value, unicode: true)) {
      return name;
    }
    // Last, so an address that fails the cheap checks costs no lookup.
    return checks.contains('dns')
        ? emailDomainResolves(
            value,
            _resolver(context),
          ).then((resolves) => resolves ? null : name)
        : null;
  }
}

/// The [DnsResolver] bound in the container of [context], or the shared
/// [SystemDnsResolver].
DnsResolver _resolver(ValidationContext context) =>
    context.container?.tryMake<DnsResolver>() ?? SystemDnsResolver.instance;

/// `active_url`: see [Rules.activeUrl].
final class ActiveUrlRule extends Rule {
  /// The active URL rule; use [Rules.activeUrl].
  const ActiveUrlRule();

  @override
  String get name => 'active_url';

  @override
  Map<String, Object?> get schemaHint => const {
    'type': 'string',
    'format': 'uri',
  };

  @override
  Future<String?> passes(ValidationContext context) async {
    // Laravel 13: dns_get_record(parse_url's host . '.', A|AAAA), the host
    // as written: no IDN conversion and no percent-decoding. A name DNS
    // cannot answer as written (`bücher.de`, `b%C3%BCcher.de`, an empty
    // label as in `example.com.`, a space) never has an address there, so
    // it fails here without a lookup; so does an IP address, which is not
    // a name. Any other name is the one Laravel asks for.
    final value = context.value;
    if (value is! String) {
      return name;
    }
    final host = phpUrlHost(value);
    if (host == null ||
        host.length > maxHostLength ||
        !_dnsName.hasMatch(host) ||
        isIpLiteral(host)) {
      return name;
    }
    final ascii = toAsciiHost(host);
    if (ascii == null) {
      return name;
    }
    return await _resolver(context).hasAddress(ascii) ? null : name;
  }

  // Labels of letters, digits, '-' and '_', none empty.
  static final RegExp _dnsName = RegExp(
    r'^[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)*$',
  );
}

/// `url`: see [Rules.url].
final class UrlRule extends Rule {
  /// The URL rule; use [Rules.url].
  const UrlRule({this.protocols = const []});

  /// The schemes that may be used; `http` and `https` when it is empty.
  final List<String> protocols;

  /// Longest URL accepted.
  static const int maxLength = 8192;

  @override
  String get name => 'url';
  @override
  Map<String, Object?> get schemaHint => const {
    'type': 'string',
    'format': 'uri',
  };

  /// Whether nothing in [url] has to be escaped first: spaces, control
  /// characters, any of ``"<>\^`{|}`` or a lone `%`. [Uri.tryParse] escapes
  /// them itself.
  static bool _isEscaped(String url) {
    bool isHex(int at) {
      final unit = at < url.length ? url.codeUnitAt(at) | 0x20 : 0;
      return unit >= 0x30 && unit <= 0x39 || unit >= 0x61 && unit <= 0x66;
    }

    for (var i = 0; i < url.length; i++) {
      switch (url.codeUnitAt(i)) {
        case <= 0x20 || 0x22 || 0x3C || 0x3E || 0x5C || 0x5E || 0x60:
        case 0x7B || 0x7C || 0x7D || 0x7F:
          return false;
        case 0x25 when !isHex(i + 1) || !isHex(i + 2):
          return false;
        case > 0x7F when url[i].trim().isEmpty:
          return false;
      }
    }
    return true;
  }

  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    // Longer than any URL a browser or server accepts (RFC 9110 suggests
    // supporting 8000 octets); rejecting early bounds parse time (§9.3).
    if (value is! String || value.length > maxLength || !_isEscaped(value)) {
      return 'url';
    }
    final uri = Uri.tryParse(value);
    final ok =
        uri != null &&
        (protocols.isEmpty
            ? uri.scheme == 'http' || uri.scheme == 'https'
            : protocols.any((p) => p.toLowerCase() == uri.scheme)) &&
        uri.host.isNotEmpty;
    return ok ? null : 'url';
  }
}

/// `uuid`: see [Rules.uuid].
final class UuidRule extends _PatternRule {
  /// The UUID rule; use [Rules.uuid].
  const UuidRule({this.version});

  /// The version asked for, as `uuid:4` writes it; null for any UUID.
  final String? version;

  static const String _hex = '[0-9a-fA-F]';

  // Laravel's `Str::isUuid` without a version: any digits.
  static final RegExp _uuid = RegExp(
    '^$_hex{8}-$_hex{4}-$_hex{4}-$_hex{4}-$_hex{12}\$',
  );
  static final RegExp _nil = RegExp(r'^0{8}-0{4}-0{4}-0{4}-0{12}$');
  static final RegExp _max = RegExp(
    r'^[fF]{8}-[fF]{4}-[fF]{4}-[fF]{4}-[fF]{12}$',
  );
  static final RegExp _none = RegExp('(?!)');

  // Each of its version and of the variant of RFC 9562, the only one that
  // has versions.
  static final Map<String, RegExp> _versions = {
    for (final version in const ['1', '2', '3', '4', '5', '6', '7', '8'])
      version: RegExp(
        '^$_hex{8}-$_hex{4}-$version$_hex{3}-[89abAB]$_hex{3}-$_hex{12}\$',
      ),
  };

  // The number that PHP's `(int)` reads of a version, `''` for 0: `4x` is 4
  // and `x` is 0.
  static final RegExp _number = RegExp(r'^\+?0*(\d*)');

  @override
  String get name => 'uuid';
  @override
  RegExp get pattern => switch (version) {
    null => _uuid,
    'max' => _max,
    final version => switch (_number.firstMatch(version)?.group(1)) {
      null || '' => _nil,
      final number => _versions[number] ?? _none,
    },
  };
  @override
  Map<String, Object?> get schemaHint => const {
    'type': 'string',
    'format': 'uuid',
  };
}

/// `ulid`: see [Rules.ulid].
final class UlidRule extends _PatternRule {
  /// The ULID rule; use [Rules.ulid].
  const UlidRule();
  static final RegExp _ulid = RegExp(
    r'^[0-7][0-9A-HJKMNP-TV-Za-hjkmnp-tv-z]{25}$',
  );
  @override
  String get name => 'ulid';
  @override
  RegExp get pattern => _ulid;
}

/// `ip`, `ipv4` and `ipv6`: see [Rules.ip].
final class IpRule extends Rule {
  /// An address of IP [version] 4 or 6, or either when null.
  const IpRule({this.version});

  /// 4, 6, or null for either.
  final int? version;
  @override
  String get name => switch (version) {
    4 => 'ipv4',
    6 => 'ipv6',
    _ => 'ip',
  };
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    final address = value is String ? InternetAddress.tryParse(value) : null;
    if (address == null) {
      return name;
    }
    final ok = switch (version) {
      4 => address.type == InternetAddressType.IPv4,
      6 => address.type == InternetAddressType.IPv6,
      _ => true,
    };
    return ok ? null : name;
  }
}

/// `json`: see [Rules.json].
final class JsonRule extends Rule {
  /// The JSON rule; use [Rules.json].
  const JsonRule();
  @override
  String get name => 'json';
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    return value is String && isJsonText(value) && !jsonTextKeysCollide(value)
        ? null
        : 'json';
  }
}

/// `alpha`: see [Rules.alpha].
final class AlphaRule extends _CharactersRule {
  /// The alpha rule; use [Rules.alpha].
  const AlphaRule({this.ascii = false});

  /// Whether only the letters of ASCII pass (`alpha:ascii`).
  final bool ascii;
  static final RegExp _alpha = RegExp(r'^[\p{L}\p{M}]+$', unicode: true);
  static final RegExp _ofAscii = RegExp(r'^[a-zA-Z]+$');
  @override
  String get name => 'alpha';
  @override
  RegExp get pattern => ascii ? _ofAscii : _alpha;
}

/// `alpha_num`: see [Rules.alphaNum].
final class AlphaNumRule extends _CharactersRule {
  /// The alpha_num rule; use [Rules.alphaNum].
  const AlphaNumRule({this.ascii = false});

  /// Whether only the letters and digits of ASCII pass (`alpha_num:ascii`).
  final bool ascii;
  static final RegExp _ofAscii = RegExp(r'^[a-zA-Z0-9]+$');
  static final RegExp _alphaNum = RegExp(
    r'^[\p{L}\p{M}\p{N}]+$',
    unicode: true,
  );
  @override
  String get name => 'alpha_num';
  @override
  RegExp get pattern => ascii ? _ofAscii : _alphaNum;
}

/// `alpha_dash`: see [Rules.alphaDash].
final class AlphaDashRule extends _CharactersRule {
  /// The alpha_dash rule; use [Rules.alphaDash].
  const AlphaDashRule({this.ascii = false});

  /// Whether only the letters and digits of ASCII pass, with `-` and `_`
  /// (`alpha_dash:ascii`).
  final bool ascii;
  static final RegExp _ofAscii = RegExp(r'^[a-zA-Z0-9_-]+$');
  static final RegExp _alphaDash = RegExp(
    r'^[\p{L}\p{M}\p{N}_-]+$',
    unicode: true,
  );
  @override
  String get name => 'alpha_dash';
  @override
  RegExp get pattern => ascii ? _ofAscii : _alphaDash;
}

/// `ascii`: see [Rules.ascii].
final class AsciiRule extends _PatternRule {
  /// The ASCII rule; use [Rules.ascii].
  const AsciiRule();
  static final RegExp _ascii = RegExp(r'^[\x00-\x7F]*$');
  @override
  String get name => 'ascii';
  @override
  RegExp get pattern => _ascii;
}

/// `lowercase`: see [Rules.lowercase].
final class LowercaseRule extends Rule {
  /// The lowercase rule; use [Rules.lowercase].
  const LowercaseRule();
  @override
  String get name => 'lowercase';
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    return value is String && value == value.toLowerCase() ? null : 'lowercase';
  }
}

/// `uppercase`: see [Rules.uppercase].
final class UppercaseRule extends Rule {
  /// The uppercase rule; use [Rules.uppercase].
  const UppercaseRule();
  @override
  String get name => 'uppercase';
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    return value is String && value == value.toUpperCase() ? null : 'uppercase';
  }
}

/// `regex` and `not_regex`: see [Rules.regex].
///
/// The regular expression engine keeps a stack of its own, up to 64 MiB,
/// that grows with the text a repeat such as `[a-z]+` matches. When it is
/// full, the engine throws a [StackOverflowError] and the process never
/// gets those 64 MiB back (Dart 3.14). The value fails then, and a warning
/// says so.
final class RegexRule extends Rule {
  /// Matches [pattern], or must not when [negate].
  const RegexRule(this.pattern, {this.negate = false});

  /// The pattern tested.
  final RegExp pattern;

  /// Whether a match fails the rule (`not_regex`).
  final bool negate;
  @override
  String get name => negate ? 'not_regex' : 'regex';
  @override
  Map<String, Object?> get schemaHint => negate
      ? const {}
      : {'type': 'string', if (_isPortable) 'pattern': pattern.pattern};

  /// Whether a JSON Schema can say [pattern]: it has no place for flags, and
  /// reads each as one of `u`, where `\_` is an error.
  bool get _isPortable {
    if (!pattern.isCaseSensitive || pattern.isMultiLine || pattern.isDotAll) {
      return false;
    }
    try {
      RegExp(pattern.pattern, unicode: true);
      return true;
    } on FormatException {
      return false;
    }
  }

  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    if (value is! String) {
      return name;
    }
    final bool matches;
    try {
      matches = pattern.hasMatch(value);
    } on StackOverflowError {
      _warnGaveUp(c, value.length);
      // Of `not_regex` too: whether the value holds what the pattern
      // refuses is not known.
      return name;
    }
    return matches != negate ? null : name;
  }

  void _warnGaveUp(ValidationContext context, int length) {
    final message =
        'Validation: the $name rule of "${context.pattern}" gave up on a '
        'value of $length characters, which fails. Each such value costs '
        'the process about 64 MiB until it ends: bound the length first '
        '(bail|max:10000|$name:...).';
    final logger = (context.container ?? Container.currentOrNull)
        ?.tryMake<Logger>();
    if (logger == null) {
      stderr.writeln(message);
    } else {
      logger.warning(message);
    }
  }
}

// ---------------------------------------------------------------------------
// Sizes
// ---------------------------------------------------------------------------

/// Size of a value Laravel-style: numbers by value, strings by rune count,
/// collections by length. `null` for unsupported types.
/// Uploaded files by size in kilobytes, as Laravel measures them.
num? sizeOf(Object? value, {bool numeric = false}) => switch (value) {
  num() => value,
  UploadedFile() => value.size / 1024,
  // With a `numeric`/`integer` rule on the attribute a string is measured
  // by its value, as Laravel's getSize does: every form and query input
  // is a string, so `numeric|max:100` must bound "500" by 500, not by its
  // three characters.
  String() when numeric => phpNumeric(value) ?? _runes(value),
  String() => _runes(value),
  List<Object?>() => value.length,
  Map<Object?, Object?>() => value.length,
  _ => null,
};

/// `text.runes.length` without an iterator: a surrogate pair is one.
int _runes(String text) {
  var count = text.length;
  for (var i = text.length - 1; i > 0; i--) {
    if ((text.codeUnitAt(i) & 0xFC00) == 0xDC00 &&
        (text.codeUnitAt(i - 1) & 0xFC00) == 0xD800) {
      count--;
      i--;
    }
  }
  return count;
}

/// How the size of [c]'s value ([sizeOf]) compares with [bound]: below, at
/// or above it; null when it has none. A number sent as text is read as the
/// double nearest to it, so one that comes out at the bound is compared once
/// more by its digits: `1.0000000000000001` is above 1. The others lie on
/// the side their double does.
int? _sizeAgainst(ValidationContext c, num bound) {
  final value = c.value;
  final size = sizeOf(value, numeric: c.numeric);
  if (size == null || size.isNaN) {
    return null;
  }
  if (size != bound) {
    return size > bound ? 1 : -1;
  }
  // A length is an int, and so is a whole number, which is exact.
  final exact = size is double && value is String ? _decimalOf(value) : null;
  final limit = exact == null ? null : _decimalOf(bound);
  return limit == null ? 0 : exact!.compareTo(limit);
}

/// Which message a size rule gives: with a `numeric` or `integer` rule on
/// the attribute that of a number, whatever was sent, as Laravel's
/// `getAttributeType` (`min:18` of `"abc"` is "at least 18", not "18
/// characters"); else the one for [value].
String _sizeKind(Object? value, {bool numeric = false}) => switch (value) {
  _ when numeric => 'numeric',
  num() => 'numeric',
  UploadedFile() => 'file',
  List<Object?>() || Map<Object?, Object?>() => 'array',
  _ => 'string',
};

/// `min`: see [Rules.min].
final class MinRule extends Rule {
  /// At least [min].
  const MinRule(this.min);

  /// The smallest size allowed.
  final num min;
  @override
  String get name => 'min';
  @override
  Map<String, Object?> get parameters => {'min': min};
  @override
  Map<String, Object?> get schemaHint => {'minimum': min, 'minLength': min};
  @override
  String? passes(ValidationContext c) {
    final order = _sizeAgainst(c, min);
    return order != null && order >= 0
        ? null
        : 'min.${_sizeKind(c.value, numeric: c.numeric)}';
  }
}

/// `max`: see [Rules.max].
final class MaxRule extends Rule {
  /// At most [max].
  const MaxRule(this.max);

  /// The largest size allowed.
  final num max;
  @override
  String get name => 'max';
  @override
  Map<String, Object?> get parameters => {'max': max};
  @override
  Map<String, Object?> get schemaHint => {'maximum': max, 'maxLength': max};
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    if (value is String && !c.numeric && value.length <= max) {
      return null; // It has no more characters than that.
    }
    final order = _sizeAgainst(c, max);
    return order != null && order <= 0
        ? null
        : 'max.${_sizeKind(c.value, numeric: c.numeric)}';
  }
}

/// `max_bytes`: see [Rules.maxBytes].
final class MaxBytesRule extends Rule {
  /// At most [max] UTF-8 bytes.
  const MaxBytesRule(this.max);

  /// The most bytes allowed.
  final int max;
  @override
  String get name => 'max_bytes';
  @override
  Map<String, Object?> get parameters => {'max': max};
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    return value is! String || _fitsUtf8(value, max) ? null : 'max_bytes';
  }
}

/// Whether [text] takes at most [max] bytes encoded as UTF-8, counted as
/// `utf8.encode` writes it (a lone surrogate as U+FFFD, three bytes)
/// without encoding it, and no further than [max].
bool _fitsUtf8(String text, int max) {
  var bytes = 0;
  for (var i = 0; i < text.length && bytes <= max; i++) {
    final unit = text.codeUnitAt(i);
    if (unit < 0x80) {
      bytes += 1;
    } else if (unit < 0x800) {
      bytes += 2;
    } else if (unit >= 0xD800 &&
        unit < 0xDC00 &&
        i + 1 < text.length &&
        (text.codeUnitAt(i + 1) & 0xFC00) == 0xDC00) {
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes <= max;
}

/// `between`: see [Rules.between].
final class BetweenRule extends Rule {
  /// From [min] to [max] inclusive.
  const BetweenRule(this.min, this.max);

  /// The smallest size allowed.
  final num min;

  /// The largest size allowed.
  final num max;
  @override
  String get name => 'between';
  @override
  Map<String, Object?> get parameters => {'min': min, 'max': max};
  @override
  String? passes(ValidationContext c) {
    final low = _sizeAgainst(c, min);
    final high = low == null || low < 0 ? null : _sizeAgainst(c, max);
    return high != null && high <= 0
        ? null
        : 'between.${_sizeKind(c.value, numeric: c.numeric)}';
  }
}

/// `size`: see [Rules.size].
final class SizeRule extends Rule {
  /// Exactly [size].
  const SizeRule(this.size);

  /// The size required.
  final num size;
  @override
  String get name => 'size';
  @override
  Map<String, Object?> get parameters => {'size': size};
  @override
  String? passes(ValidationContext c) => _sizeAgainst(c, size) == 0
      ? null
      : 'size.${_sizeKind(c.value, numeric: c.numeric)}';
}

/// `digits`: see [Rules.digits].
final class DigitsRule extends Rule {
  /// An integer of exactly [length] digits.
  const DigitsRule(this.length);

  /// The number of digits.
  final int length;
  @override
  String get name => 'digits';
  @override
  Map<String, Object?> get parameters => {'digits': length};
  @override
  Map<String, Object?> get schemaHint => {'pattern': '^\\d{$length}\$'};
  @override
  String? passes(ValidationContext c) {
    final text = '${c.value}';
    return text.length == length && _onlyDigits(text) ? null : 'digits';
  }
}

/// Whether [text] is one or more ASCII digits (`^\d+$`), read one code
/// unit at a time: the regular expression kept a backtracking entry per
/// digit and threw a `StackOverflowError` from about 4 200 000.
bool _onlyDigits(String text) {
  if (text.isEmpty) {
    return false;
  }
  for (var i = 0; i < text.length; i++) {
    final c = text.codeUnitAt(i);
    if (c < 0x30 || c > 0x39) {
      return false;
    }
  }
  return true;
}

/// `digits_between`: see [Rules.digitsBetween].
final class DigitsBetweenRule extends Rule {
  /// An integer of [min] to [max] digits.
  const DigitsBetweenRule(this.min, this.max);

  /// The fewest digits.
  final int min;

  /// The most digits.
  final int max;
  @override
  String get name => 'digits_between';
  @override
  Map<String, Object?> get parameters => {'min': min, 'max': max};
  @override
  Map<String, Object?> get schemaHint => {'pattern': '^\\d{$min,$max}\$'};
  @override
  String? passes(ValidationContext c) {
    final text = '${c.value}';
    final ok = text.length >= min && text.length <= max && _onlyDigits(text);
    return ok ? null : 'digits_between';
  }
}

// ---------------------------------------------------------------------------
// Sets & comparisons
// ---------------------------------------------------------------------------

/// `in` and `not_in`: see [Rules.inList].
final class InRule extends Rule {
  /// One of [values], or none of them when [negate].
  const InRule(this.values, {this.negate = false});

  /// The values listed.
  final List<Object?> values;

  /// Whether it is `not_in`.
  final bool negate;
  @override
  String get name => negate ? 'not_in' : 'in';
  @override
  Map<String, Object?> get parameters => {'values': values.join(', ')};
  @override
  Map<String, Object?> get schemaHint => negate ? const {} : {'enum': values};
  @override
  String? passes(ValidationContext c) {
    final elements = _arrayValues(c.value);
    if (negate) {
      return (elements ?? [c.value]).any(_excludes) ? name : null;
    }
    // With `array` beside it, `in` is about each element, and none may be a
    // list or map itself.
    if (elements != null && c.isArray) {
      return elements.every((e) => _arrayValues(e) == null && _lists(e))
          ? null
          : name;
    }
    return _lists(c.value) ? null : name;
  }

  /// Whether `not_in` is against [value], the value or an element of it, as
  /// in Laravel: it is listed, or a number that is, however it is written
  /// (`00` and ` 0` under `not_in:0`). A list or map in a list is not.
  bool _excludes(Object? value) {
    if (_arrayValues(value) != null) {
      return false;
    }
    if (_lists(value)) {
      return true;
    }
    if (value == null || value == false) {
      return values.contains('');
    }
    final number = value == true ? 1 : NumericRule.asNum(value);
    return number != null &&
        values.any((v) {
          final listed = NumericRule.asNum(v);
          return listed != null && phpNumbersEqual(listed, number);
        });
  }

  /// Whether [value] is listed, as PHP writes it (true as `1`, 1.0 too, null
  /// as nothing), or as Dart does: `in:true` lists true here.
  bool _lists(Object? value) {
    final text = value == null ? '' : '$value';
    final form = phpStringForm(value);
    return values.any(
      (v) =>
          v == value ||
          '$v' == text ||
          form != null && phpStringForm(v) == form,
    );
  }
}

/// `distinct`: see [Rules.distinct].
///
/// As Laravel 13's `validateDistinct`: the value is compared with every
/// value of the input whose key matches the rule's pattern (`items.*.id`,
/// each `*` one key, across all the items: `getDistinctValues`), its own
/// key left out. Loosely as PHP 8's `in_array` does, by `===` with
/// [strict], and, for a string, ignoring case with [ignoreCase]
/// (`preg_grep` with `/iu`; a list or map among the values is never equal
/// there, where Laravel's request fails on PHP's array-to-string warning).
/// A value that is not a string (a number, a bool, null, an object) is
/// compared as without [ignoreCase], so [strict] decides for it when both
/// are given.
///
/// A list or map that is not empty is walked for its own keys, never
/// compared, and nothing below the pattern's last part is read: a value
/// nested deep, or one that contains itself, costs nothing more. An object
/// (an uploaded file) equals itself only, the same instance.
///
/// A key that holds a dot is one key, which a `*` matches whole, as
/// Laravel's placeholders make it (`{"a.b": 5}` under `*`), and never the
/// field its dotted form reads like (`a.b`, the key `b` of `a`).
/// [phpIdentical] and [phpLooseEquals] compare on a stack of their own, so
/// a value nested deep, or one that contains itself, is compared to an end.
final class DistinctRule extends Rule {
  /// The distinct rule; use [Rules.distinct].
  const DistinctRule({this.strict = false, this.ignoreCase = false});

  /// `distinct:strict`: values equal only by `===` (`1` is not `'1'`).
  final bool strict;

  /// `distinct:ignore_case`: strings equal whatever their case.
  final bool ignoreCase;

  @override
  String get name => 'distinct';

  @override
  String? passes(ValidationContext c) {
    // The values of the pattern's keys, kept for the run, so each item is
    // checked in constant time: scanning them for every item took time
    // quadratic in their number.
    final pattern = c.rulePattern;
    final leaves = _Leaves.of(c, ('distinct', c.pattern), () {
      final keys = KeyPattern.of(pattern, crossDots: false);
      return (input, along) {
        final leaves = _distinctLeaves(input, keys, along);
        return (keys: leaves.keys, values: leaves.values);
      };
    });
    final value = c.value;
    final self = leaves.keys.contains(c.inputPath);
    final int others;
    if (ignoreCase && value is String && _wellFormed(value)) {
      others =
          leaves.count((index) => index.caseInsensitive(value)) -
          (self ? 1 : 0);
    } else if (strict) {
      others =
          leaves.count((index) => index.identical(value)) -
          (self && phpIdentical(value, value) ? 1 : 0);
    } else {
      others =
          leaves.count((index) => index.loose(value)) -
          (self && phpLooseEquals(value, value) ? 1 : 0);
    }
    return others > 0 ? name : null;
  }

  // mb_check_encoding($value, 'UTF-8'): no lone surrogate.
  static bool _wellFormed(String value) {
    for (var i = 0; i < value.length; i++) {
      final unit = value.codeUnitAt(i);
      if (unit >= 0xD800 && unit <= 0xDBFF) {
        if (i + 1 >= value.length ||
            value.codeUnitAt(i + 1) < 0xDC00 ||
            value.codeUnitAt(i + 1) > 0xDFFF) {
          return false;
        }
        i++;
      } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
        return false;
      }
    }
    return true;
  }
}

/// Reads an [input]: the whole one, or one that holds a value at the end of
/// the segments [along] and nothing else.
typedef _ReadLeaves =
    ({Iterable<InputPath> keys, Iterable<Object?> values}) Function(
      Map<String, Object?> input,
      List<PathSegment> along,
    );

/// The values of the input that a rule compares its own with, kept for a run
/// ([ValidationContext.memo]). They are read once, and once more after an
/// exclude rule has left something out for the first time: what is left out
/// from then on is taken off ([LeftOut]).
final class _Leaves {
  _Leaves._(this._read, Map<String, Object?> input, this._leftOut)
    : _seen = _leftOut?.changes.length ?? 0 {
    _add(input);
  }

  /// What [read] gives of the input of [c], with what it gave for the same
  /// [rule] before.
  factory _Leaves.of(
    ValidationContext c,
    Object rule,
    _ReadLeaves Function() read,
  ) {
    final ValidationContext(:data, :memo) = c;
    if (memo == null) {
      return _Leaves._(read(), data, null);
    }
    final leftOut = LeftOut.of(memo, data);
    final leaves =
        memo.putIfAbsent((
              rule,
              leftOut ?? data,
            ), () => _Leaves._(read(), data, leftOut))!
            as _Leaves;
    return leaves.._follow();
  }

  final _ReadLeaves _read;
  final LeftOut? _leftOut;

  // How many of the changes are counted.
  int _seen;

  /// Where they are.
  final Set<InputPath> keys = {};
  final PhpValueIndex _there = PhpValueIndex(const []);
  PhpValueIndex? _gone;

  /// How many of them [of] gives.
  int count(int Function(PhpValueIndex index) of) => switch (_gone) {
    null => of(_there),
    final gone => of(_there) - of(gone),
  };

  void _add(Map<String, Object?> input, [List<PathSegment> along = const []]) {
    final read = _read(input, along);
    keys.addAll(read.keys);
    read.values.forEach(_there.add);
  }

  void _follow() {
    final changes = _leftOut?.changes ?? const [];
    while (_seen < changes.length) {
      final (:path, :value, :gone) = changes[_seen++];
      final input = path.holding(value);
      if (gone) {
        final read = _read(input, path.segments);
        keys.removeAll(read.keys);
        read.values.forEach((_gone ??= PhpValueIndex(const [])).add);
      } else {
        _add(input, path.segments);
      }
    }
  }
}

/// The leaves of Laravel's `Arr::dot` of [data] (a list or map that is
/// not empty is walked; any other value, an empty list or map too, is a
/// leaf) whose keys match the pattern [keys], for `distinct`: each part of
/// it matches one key, a `*` one key or part of one
/// (`getDistinctValues`, [KeyPattern]). A key that holds a dot is one key,
/// as Laravel's placeholders make it, so the leaves are keyed by path.
///
/// Nothing below the pattern's last part can match, nor below a key that does
/// not match its own part, and the walk stops there: its depth follows the
/// pattern, which the application writes, not the input.
///
/// Where [data] leads [along] these segments first, and nowhere else, the
/// paths have them and not new ones: they know their hash code by now, and a
/// key may be long.
Map<InputPath, Object?> _distinctLeaves(
  Map<String, Object?> data,
  KeyPattern keys,
  List<PathSegment> along,
) {
  final leaves = <InputPath, Object?>{};
  if (data.isEmpty) {
    // `Arr::dot` of nothing: the one leaf is the empty input, at ``.
    if (keys.matches('')) {
      leaves[InputPath([PathSegment('')])] = data;
    }
    return leaves;
  }
  final deepest = keys.length;
  final stack = <PathSegment>[];
  void walk(Object? node) {
    void visit(Object? key, Object? value) {
      final text = '$key';
      // Asked here and not for each value below it: it may be long.
      if (!keys.matchesPart(stack.length, text)) {
        return;
      }
      final depth = stack.length;
      stack.add(depth < along.length ? along[depth] : PathSegment(text));
      final empty = switch (value) {
        Map<Object?, Object?>() => value.isEmpty,
        List<Object?>() => value.isEmpty,
        _ => null,
      };
      if (empty ?? true) {
        if (stack.length == deepest) {
          leaves[InputPath(stack)] = value;
        }
      } else if (stack.length < deepest) {
        walk(value);
      }
      stack.removeLast();
    }

    if (node is List<Object?>) {
      for (var i = 0; i < node.length; i++) {
        if (!ListWithGaps.isGap(node, i)) {
          visit(i, node[i]);
        }
      }
    } else if (node is Map<Object?, Object?>) {
      for (final MapEntry(:key, :value) in node.entries) {
        visit(key, value);
      }
    }
  }

  walk(data);
  return leaves;
}

/// Laravel's `Arr::dot` of [data] (a non-empty list or map is walked; any
/// other value, an empty list or map too, is a leaf), the values of the
/// leaves whose dotted key matches the pattern [keys], each `*` any text,
/// dots and line breaks included (`Str::is` with `su`, `in_array`'s
/// parameter).
///
/// A key that holds a dot is one key, as Laravel's placeholders make it
/// (`Validator::parseData`): only a `*` takes its dot, so a dot of the pattern
/// matches a nesting dot alone (`a.b` is the key `b` of `a`, not the key
/// `a.b`). An empty key is joined like any other (`$prefix.$key`, `Arr.php`
/// 12.x :188-193), so `{"": {"a": 1}}` is `.a` and never stands in for the
/// field `a`. Every matching leaf gives its value, also two whose keys read
/// alike once written with dots (`{"a.b": 1, "a": {"b": 2}}` under `*`).
///
/// No dotted key is written: each list and map keeps how far the pattern is
/// read before its own keys, so a key is read once and not once for each leaf
/// below it. The client writes the keys, and one that no rule asks for is
/// walked too.
///
/// The walk keeps its own stack, so its depth is not the call stack's: a
/// value nested tens of thousands of levels deep is read like any other.
/// Every level that can still match is read, and a list or map met again
/// inside itself is not walked again and gives no value (a PHP array cannot
/// contain itself, so Laravel has no answer there); one met twice side by
/// side is walked twice.
List<Object?> _leavesMatching(Map<String, Object?> data, KeyPattern keys) {
  final leaves = <Object?>[];
  if (data.isEmpty) {
    // `Arr::dot` of nothing: the one leaf is the empty input, at ``.
    if (keys.matches('')) {
      leaves.add(data);
    }
    return leaves;
  }
  // The lists and maps being walked, the root first: one frame each.
  final stack = <_WalkFrame>[_WalkFrame(data, keys.start)];
  // The same ones by instance, to know one met again inside itself.
  final walking = Set<Object>.identity()..add(data);

  // Whether [value] is a list or map to walk into: one that is not empty
  // and not met again inside itself.
  bool enters(Object? value) => switch (value) {
    Map<Object?, Object?>() when value.isNotEmpty => walking.add(value),
    List<Object?>() when value.isNotEmpty => walking.add(value),
    _ => false,
  };

  bool isLeaf(Object? value) => switch (value) {
    Map<Object?, Object?>() => value.isEmpty,
    List<Object?>() => value.isEmpty,
    _ => true,
  };

  // Takes [value], at [key] of [frame], when it is a leaf that matches, and
  // answers whether it is a list or map that is now to be walked.
  bool visit(_WalkFrame frame, Object? key, Object? value) {
    final state = keys.readKey(frame.state, key, stack.length - 1);
    if (state == KeyPattern.none) {
      return false;
    }
    if (isLeaf(value)) {
      if (keys.isMatch(state)) {
        leaves.add(value);
      }
      return false;
    }
    if (!enters(value)) {
      return false;
    }
    stack.add(_WalkFrame(value!, keys.readDot(state)));
    return true;
  }

  walk:
  while (stack.isNotEmpty) {
    final frame = stack.last;
    final list = frame.list;
    if (list != null) {
      while (frame.index < list.length) {
        final index = frame.index++;
        if (!ListWithGaps.isGap(list, index) &&
            visit(frame, index, list[index])) {
          continue walk;
        }
      }
    } else {
      final entries = frame.entries!;
      while (entries.moveNext()) {
        final MapEntry(:key, :value) = entries.current;
        if (visit(frame, key, value)) {
          continue walk;
        }
      }
    }
    walking.remove(frame.node);
    stack.removeLast();
  }
  return leaves;
}

// A list or map that is not empty, being walked by [_leavesMatching].
final class _WalkFrame {
  _WalkFrame(this.node, this.state)
    : list = node is List<Object?> ? node : null,
      entries = node is Map<Object?, Object?> ? node.entries.iterator : null;

  final Object node;

  // How far the pattern is read before the keys of [node].
  final int state;

  // How far the walk is: the index in [list], or the [entries] of a map.
  final List<Object?>? list;
  final Iterator<MapEntry<Object?, Object?>>? entries;
  int index = 0;
}

/// `confirmed`: see [Rules.confirmed].
final class ConfirmedRule extends Rule {
  /// Equal to [field], or to `<attribute>_confirmation`.
  const ConfirmedRule([this.field]);

  /// The confirming field, when not `<attribute>_confirmation`.
  final String? field;
  @override
  String get name => 'confirmed';
  @override
  String? passes(ValidationContext c) {
    // 13.x validateConfirmed calls validateSame: `===`.
    final field = this.field;
    final confirming = field == null ? c.confirmation : c.root(field);
    return _phpIdentical(c.value, confirming) ? null : 'confirmed';
  }
}

/// `same` and `different`: see [Rules.same].
final class SameRule extends Rule {
  /// Equal to [other], or different when [negate].
  const SameRule(this.other, {this.negate = false}) : others = const [];

  /// `different:a,b`: different from each of [other] and [others] that is
  /// present.
  const SameRule.differentFrom(this.other, this.others) : negate = true;

  /// The field compared (the first, for `different`).
  final String other;

  /// The further fields of `different`.
  final List<String> others;

  /// Whether it is `different`.
  final bool negate;
  @override
  String get name => negate ? 'different' : 'same';
  // replaceSame/replaceDifferent: `:other` is the first field.
  @override
  Map<String, Object?> get parameters => {'other': other};

  // getDisplayableAttribute of the field with its asterisks replaced
  // (`items.0.a`), as Laravel writes it.
  @override
  Map<String, Object?> parametersFor(ValidationContext context) => {
    'other': context.displayName(other),
  };
  @override
  String? passes(ValidationContext c) {
    if (!negate) {
      // 13.x validateSame (2624-2631): `$value === Arr::get(data, other)`.
      return _phpIdentical(c.value, c.root(other)) ? null : name;
    }
    // 13.x validateDifferent (732-745): each field that is present must
    // not be identical to the value.
    for (final field in [other, ...others]) {
      if (c.has(field) && _phpIdentical(c.value, c.root(field))) {
        return name;
      }
    }
    return null;
  }
}

/// Laravel's `getAttributeList` joined with `' / '`: each field's
/// displayable name (custom name, or `_` as spaces) with its asterisks
/// replaced by the attribute's own keys.
String _attributeList(ValidationContext context, List<String> fields) =>
    fields.map(context.displayName).join(' / ');

/// PHP's `===` between two input values: the same type (an int is not a
/// float, `'5'` is not `5`) and the same value. For arrays the PHP manual
/// (Comparison Operators) defines `$a === $b` as "the same key/value pairs
/// in the same order and of the same types", so lists and maps compare
/// element by element and maps in the same key order.
///
/// Two lists or two maps are compared on a stack of the function's own, so
/// the depth of the comparison is not the call stack's: values nested tens
/// of thousands of levels deep are compared like any other. Memory is then
/// the only bound: each list or map being compared holds some 160 to 200
/// bytes until it is done (measured on a chain of 1 000 000 lists).
///
/// A pair of lists or maps met again inside itself is not compared again
/// and decides nothing: the two values are identical unless they differ
/// somewhere else. Only a value that contains itself gives one; a request
/// body cannot, and Laravel defines no answer to follow there. A pair met
/// twice side by side is compared twice, as it always was: a value that
/// holds one list in many places costs what its copies would, growing as
/// fast as before, and looking for an open pair adds to each list or map
/// opened ([OpenPairs] has the figures).
///
/// The comparison ends at the first difference, and what comes after it
/// is not read. It used to read every element of two lists before it
/// decided, so a list whose element throws when read (a class of the
/// application's) threw then; now it is read only up to the difference.
bool _phpIdentical(Object? a, Object? b) {
  // The pairs of lists or maps being compared, the outermost first.
  final stack = <_ComparedPair>[];
  // The same pairs by instance, to know one met again inside itself.
  final open = OpenPairs();

  // Whether [x] and [y] can still be identical: false once they differ.
  // Two lists or two maps that do not differ in length or in the order of
  // their keys are put on the stack, their entries still to compare.
  bool agree(Object? x, Object? y) {
    switch ((x, y)) {
      case (null, null):
        return true;
      case (final bool x, final bool y):
        return x == y;
      case (final int x, final int y):
        return x == y;
      case (final double x, final double y):
        return x == y;
      case (final String x, final String y):
        return x == y;
      case (final List<Object?> x, final List<Object?> y):
        if (x.length != y.length) {
          return false;
        }
        if (x.isNotEmpty && open.enter(x, y)) {
          stack.add(_ComparedPair.lists(x, y));
        }
        return true;
      case (final Map<Object?, Object?> x, final Map<Object?, Object?> y):
        if (x.length != y.length || !_sameKeyOrder(x.keys, y.keys)) {
          return false;
        }
        if (x.isNotEmpty && open.enter(x, y)) {
          stack.add(_ComparedPair.maps(x, y));
        }
        return true;
      default:
        return false;
    }
  }

  if (!agree(a, b)) {
    return false;
  }
  while (stack.isNotEmpty) {
    final pair = stack.last;
    final Object? x;
    final Object? y;
    if (pair.leftList case final left?) {
      if (pair.index == left.length) {
        open.leave();
        stack.removeLast();
        continue;
      }
      final index = pair.index++;
      x = left[index];
      y = pair.rightList![index];
    } else {
      final keys = pair.keys!;
      if (!keys.moveNext()) {
        open.leave();
        stack.removeLast();
        continue;
      }
      // The value of the left map's key in both: the keys are in the same
      // order as text, and a key that is not the same key in the right map
      // (`1` beside `'1'`) reads null there.
      final key = keys.current;
      x = pair.leftMap![key];
      y = pair.rightMap![key];
    }
    if (!agree(x, y)) {
      return false;
    }
  }
  return true;
}

// Two lists, or two maps, that [_phpIdentical] is comparing entry by
// entry.
final class _ComparedPair {
  _ComparedPair.lists(List<Object?> left, List<Object?> right)
    : leftList = left,
      rightList = right,
      leftMap = null,
      rightMap = null,
      keys = null;

  _ComparedPair.maps(Map<Object?, Object?> left, Map<Object?, Object?> right)
    : leftList = null,
      rightList = null,
      leftMap = left,
      rightMap = right,
      keys = left.keys.iterator;

  final List<Object?>? leftList;
  final List<Object?>? rightList;
  final Map<Object?, Object?>? leftMap;
  final Map<Object?, Object?>? rightMap;

  // How far the comparison is: the index in the lists, or the [keys] of
  // the left map.
  int index = 0;
  final Iterator<Object?>? keys;
}

bool _sameKeyOrder(Iterable<Object?> a, Iterable<Object?> b) {
  final left = a.toList();
  final right = b.toList();
  for (var i = 0; i < left.length; i++) {
    if ('${left[i]}' != '${right[i]}') {
      return false;
    }
  }
  return true;
}

/// `starts_with`: see [Rules.startsWith].
final class StartsWithRule extends Rule {
  /// Starts with one of [prefixes].
  const StartsWithRule(this.prefixes);

  /// The prefixes accepted.
  final List<String> prefixes;
  @override
  String get name => 'starts_with';
  @override
  Map<String, Object?> get parameters => {'values': prefixes.join(', ')};
  @override
  String? passes(ValidationContext c) =>
      _hasAffix(c.value, prefixes, start: true) ?? false ? null : name;
}

/// `ends_with`: see [Rules.endsWith].
final class EndsWithRule extends Rule {
  /// Ends with one of [suffixes].
  const EndsWithRule(this.suffixes);

  /// The suffixes accepted.
  final List<String> suffixes;
  @override
  String get name => 'ends_with';
  @override
  Map<String, Object?> get parameters => {'values': suffixes.join(', ')};
  @override
  String? passes(ValidationContext c) =>
      _hasAffix(c.value, suffixes, start: false) ?? false ? null : name;
}

/// Laravel 13's `Str::startsWith` / `endsWith` over a validated value:
/// null when the value is neither a string nor a number (the four rules
/// fail it); otherwise whether its text, as PHP's `(string)` writes it,
/// starts (or ends) with one of [affixes], an empty one matching nothing.
bool? _hasAffix(Object? value, List<String> affixes, {required bool start}) {
  // `is_string($value) || is_numeric($value)`.
  final text = switch (value) {
    String() => value,
    // PHP's (string) of a number: JSON 1.0 is "1", 1e14 is "1.0E+14".
    num() => phpNumberString(value),
    _ => null,
  };
  if (text == null) {
    return null;
  }
  return affixes.any(
    (a) => a.isNotEmpty && (start ? text.startsWith(a) : text.endsWith(a)),
  );
}

// ---------------------------------------------------------------------------
// Dates
// ---------------------------------------------------------------------------

/// Parses ISO-8601 dates/datetimes and `yyyy-MM-dd`; null for a day that
/// does not exist (`2025-02-29`), as Laravel's `checkdate`, which
/// [DateTime.tryParse] reads as one of the next month.
DateTime? parseDate(Object? value) => switch (value) {
  DateTime() => value,
  String() => _parseDateText(value.trim()),
  _ => null,
};

/// No date is longer than this: [DateTime.tryParse] reads with a pattern,
/// on which the engine gives up for millions of digits (see [RegexRule]).
DateTime? _parseDateText(String text) {
  // Its pattern begins with a sign or a digit. Most texts that are no date
  // do not, the name of a field in `after:other` among them.
  if (text.isEmpty || !_beginsNumber(text.codeUnitAt(0))) {
    return null;
  }
  final date = text.length > 1 << 20 ? null : DateTime.tryParse(text);
  return date != null && _exists(text) ? date : null;
}

bool _beginsNumber(int unit) =>
    unit ^ 0x30 <= 9 || unit == 0x2B || unit == 0x2D;

/// The fields of a date that [DateTime.tryParse] has read.
final RegExp _dateFields = RegExp(
  r'^([+-]?\d{4,6})-?(\d\d)-?(\d\d)'
  r'(?:[ T](\d\d)(?::?(\d\d)(?::?(\d\d))?)?)?',
);

/// Whether the date [text] names a day of its month and a time of the day,
/// with the hour 24 and the leap second 60 that `strtotime` takes too.
bool _exists(String text) {
  final fields = _dateFields.firstMatch(text);
  if (fields == null) {
    return false;
  }
  int field(int group) => int.parse(fields[group] ?? '0');
  final month = field(2);
  final day = field(3);
  return month >= 1 &&
      month <= 12 &&
      day >= 1 &&
      (day <= 28 || day <= DateTime.utc(field(1), month + 1, 0).day) &&
      field(4) <= 24 &&
      field(5) <= 59 &&
      field(6) <= 60;
}

/// `date`: see [Rules.date].
final class DateRule extends Rule {
  /// The date rule; use [Rules.date].
  const DateRule();
  @override
  String get name => 'date';
  @override
  Map<String, Object?> get schemaHint => const {
    'type': 'string',
    'format': 'date-time',
  };
  static final RegExp _oddYear = RegExp(r'\s*[-+0]');

  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    if (parseDate(value) == null) {
      return 'date';
    }
    // The years of PHP's `checkdate` begin at 1; [DateTime] knows a year 0.
    // Such a text begins with a zero or a sign.
    if (value is! String || !value.startsWith(_oddYear)) {
      return null;
    }
    final year = _dateFields.firstMatch(value.trim())?.group(1);
    return year == null || int.parse(year) > 0 ? null : 'date';
  }
}

// One part of a relative date, as `strtotime` reads it: a keyword, a
// number with a unit (`+1 day`, `-2weeks`, `3 hours`), or `ago`. The
// units are timelib's `reltextunit` from seconds to years, with and
// without their `s`.
final RegExp _relativePart = RegExp(
  r'\s*(?:(now|today|tomorrow|yesterday|midnight|noon)'
  r'|([+-]?)\s*(\d{1,13})\s*'
  r'(seconds?|secs?|minutes?|mins?|hours?|days?|weeks?|fortnights?'
  r'|months?|years?)'
  r'|(ago))(?![a-z0-9])',
  caseSensitive: false,
);

/// [text] as `strtotime` reads the relative dates below, from [now] in
/// the local time zone of the process (the zone `DateTime.tryParse`
/// gives a date without an offset); null for any other text.
///
/// - keywords, as many as given, as `strtotime` reads them: `now` changes
///   nothing; `today` and `midnight` set the time to midnight, `noon` to
///   12:00; `tomorrow` and `yesterday` set midnight and set the days
///   counted so far to 1 and -1 (PHP's quirk: `+1 day tomorrow` is
///   tomorrow). The last time set wins (`tomorrow noon` is 12:00 the next
///   day, `noon tomorrow` its midnight);
/// - offsets of seconds, minutes, hours, days, weeks, fortnights, months
///   or years, signed or not, with or without a space (`+1 day`,
///   `-2weeks`, `3 hours`), from the time the keywords set whatever their
///   place; `ago` negates the offsets before it (`1 day 2 hours ago`), the
///   day of `tomorrow` or `yesterday` included.
///
/// Every offset is added to the wall clock, as PHP does, and the result
/// is read in the process's zone: January 31 plus a month is March 3,
/// and on a day the clocks change, `+3 hours` from 00:30 is 03:30 (a time
/// the change skips moves forward an hour, one it repeats is the
/// first).
DateTime? _relativeDate(String text, DateTime now) {
  final source = text.trim();
  if (source.isEmpty) {
    return null;
  }
  // What _relativePart begins with: a number, or the first letter of one of
  // its words.
  final first = source.codeUnitAt(0);
  if (!_beginsNumber(first) &&
      !const {0x6E, 0x74, 0x79, 0x6D, 0x61}.contains(first | 0x20)) {
    return null;
  }
  int? hour; // null keeps the time of [now]
  var years = 0;
  var months = 0;
  var days = 0;
  var seconds = 0;
  var position = 0;
  while (position < source.length) {
    final part = _relativePart.matchAsPrefix(source, position);
    if (part == null) {
      return null;
    }
    position = part.end;
    if (part[1] case final word?) {
      switch (word.toLowerCase()) {
        case 'now':
          break;
        case 'noon':
          hour = 12;
        case 'tomorrow':
          days = 1;
          hour = 0;
        case 'yesterday':
          days = -1;
          hour = 0;
        default: // today, midnight
          hour = 0;
      }
    } else if (part[5] != null) {
      years = -years;
      months = -months;
      days = -days;
      seconds = -seconds;
    } else {
      final count = int.parse(part[3]!) * (part[2] == '-' ? -1 : 1);
      switch (part[4]!.toLowerCase().substring(0, 2)) {
        case 'se':
          seconds += count;
        case 'mi':
          seconds += count * 60;
        case 'ho':
          seconds += count * 3600;
        case 'da':
          days += count;
        case 'we':
          days += count * 7;
        case 'fo':
          days += count * 14;
        case 'mo':
          months += count;
        default:
          years += count;
      }
    }
    // Each part within _yearRange years, so their sums in DateTime's
    // microseconds neither overflow nor leave its range.
    if (years.abs() > _yearRange ||
        months.abs() > _yearRange * 12 ||
        days.abs() > _yearRange * 366 ||
        seconds.abs() > _yearRange * 31622400) {
      return null;
    }
  }
  // The process's local time of the instant: `toLocal()` of a
  // `TZDateTime` (`Clock.nowIn`) would answer package:timezone's zone.
  final local = DateTime.fromMicrosecondsSinceEpoch(now.microsecondsSinceEpoch);
  final keep = hour == null;
  return DateTime(
    local.year + years,
    local.month + months,
    local.day + days,
    hour ?? local.hour,
    keep ? local.minute : 0,
    (keep ? local.second : 0) + seconds,
    keep ? local.millisecond : 0,
    keep ? local.microsecond : 0,
  );
}

/// The most years one kind of offset may come to; a relative date past it
/// is not read. Four kinds of 50,000 stay inside DateTime's range (about
/// 271,821 years either side of 1970), where its fields would wrap.
const int _yearRange = 50000;

/// [parameter] of a date rule as a date: an ISO-8601 date ([parseDate])
/// or a relative date from [Clock.now]; null when it is neither, and then
/// it names a field.
DateTime? _dateParameter(String parameter) =>
    parseDate(parameter) ?? _relativeDate(parameter, Clock.now());

// A word of a date as `strtotime` reads more of them than Daravel: a
// keyword, `ago`, `next`, `last`, `this`, a unit (with a number before
// it or not), a day of the week or a month.
final RegExp _dateWord = RegExp(
  r'^(?:now|today|tomorrow|yesterday|midnight|noon|ago|next|last|this'
  r'|[+-]?\d*(?:sec|second|min|minute|hour|day|week|fortnight|month|year'
  r'|weekday)s?'
  r'|(?:mon|tues|wednes|thurs|fri|satur|sun)day'
  r'|january|february|march|april|may|june|july|august|september'
  r'|october|november|december)$',
  caseSensitive: false,
);

final RegExp _signedNumber = RegExp(r'^[+-]\d+$');

final RegExp _spaces = RegExp(r'\s+');

/// Whether [parameter] looks like a date `strtotime` may read and Daravel
/// does not (`next monday`, `Friday 25 December 2026`, `+1 weak`): one
/// word of it is a [_dateWord], or, when it has several words, a signed
/// number.
bool _looksLikeDate(String parameter) {
  final words = parameter.trim().split(_spaces);
  return words.any(
    (word) =>
        _dateWord.hasMatch(word) ||
        (words.length > 1 && _signedNumber.hasMatch(word)),
  );
}

/// The parameters [_warnUnreadDate] has logged in this isolate, as
/// [_shownParameter] writes them, at most [_maxUnreadDateWarnings]: a
/// parameter is logged once, and none past that many, so rules built
/// from input cannot fill the log.
final Set<String> _unreadDates = <String>{};
const int _maxUnreadDateWarnings = 256;

/// The most characters of a parameter a warning shows.
const int _shownParameterLength = 100;

/// [parameter] as a warning shows it: its first [_shownParameterLength]
/// characters and `…` when it is longer, as a JSON string, so a line
/// break or another control character in it cannot start a log line of
/// its own (U+0085, U+2028 and U+2029, which JSON leaves alone, are
/// escaped too).
String _shownParameter(String parameter) {
  var text = parameter;
  if (text.length > _shownParameterLength) {
    var end = _shownParameterLength;
    // Not between the two halves of a surrogate pair.
    if ((text.codeUnitAt(end - 1) & 0xFC00) == 0xD800) {
      end--;
    }
    text = '${text.substring(0, end)}…';
  }
  return jsonEncode(text).replaceAllMapped(
    RegExp('[\u0085\u2028\u2029]'),
    (m) => '\\u${m[0]!.codeUnitAt(0).toRadixString(16).padLeft(4, '0')}',
  );
}

/// Logs a warning, once per [parameter], when a date rule's parameter
/// looks like a date ([_looksLikeDate]) but is neither a date Daravel
/// reads nor a field in the input. The rule fails, as Laravel's does when
/// `strtotime` and the field both give nothing. The warning shows only
/// the parameter, cut and escaped by [_shownParameter]; it holds input
/// only when the rule was built from input.
void _warnUnreadDate(String parameter, ValidationContext context) {
  final shown = _shownParameter(parameter);
  if (_unreadDates.length >= _maxUnreadDateWarnings ||
      _unreadDates.contains(shown) ||
      !_looksLikeDate(parameter)) {
    return;
  }
  _unreadDates.add(shown);
  final message =
      'Validation: date rule parameter $shown is neither a date '
      'Daravel reads nor a field in the input, so the rule fails. Daravel '
      'reads ISO-8601 dates (2026-01-01), now, today, tomorrow, yesterday, '
      'midnight, noon and offsets of seconds to years (+1 day, -2 weeks, '
      '3 hours ago); not weekdays, months or next/last.';
  final logger = (context.container ?? Container.currentOrNull)
      ?.tryMake<Logger>();
  if (logger == null) {
    stderr.writeln(message);
  } else {
    logger.warning(message);
  }
}

/// `after`, `after_or_equal`, `before`, `before_or_equal` and
/// `date_equals`.
final class DateCompareRule extends Rule {
  /// Compares the date with [dateOrField] by [operator].
  const DateCompareRule(this.operator, this.dateOrField);

  /// The rule name: `after`, `before`, `after_or_equal`...
  final String operator;

  /// What the date is compared with, read in this order when the rule
  /// runs, as Laravel 12.x `compareDates` (`Date::parse` of the parameter,
  /// then of the field's value):
  ///
  /// 1. an ISO-8601 date (`'2026-01-01'`, `'2026-01-01 10:00'`), as
  ///    `DateTime.tryParse` reads it;
  /// 2. a relative date, from `Clock.now()` (so `freezeTime()` and
  ///    `travel()` apply) in the local time zone of the process: `'now'`,
  ///    `'today'`, `'midnight'`, `'tomorrow'` and `'yesterday'`
  ///    (midnight), `'noon'` (12:00), offsets such as `'+1 day'`,
  ///    `'-2 weeks'`, `'+3 hours'` and `'1 month ago'` (seconds to years),
  ///    and keywords with offsets (`'today +1 day'`, `'tomorrow noon'`).
  ///    A field named `today` is therefore not read by `after:today`, as
  ///    in Laravel;
  /// 3. otherwise the value of another field (`'start_date'`,
  ///    `'items.*.start'`); a value that is not a date fails the rule, and
  ///    so does none, but with `date_format` on the attribute.
  ///
  /// With `date_format` on the attribute, the value and the parameter are
  /// read in its format first, and the other field in that of its own
  /// `date_format`, when it has one (Laravel's `checkDateTimeOrder`).
  ///
  /// A parameter that is none of them fails the rule. When it looks like a
  /// date that Laravel's `strtotime` reads and Daravel does not
  /// (`'next monday'`, `'Friday 25 December 2026'`), a warning that names
  /// the parameter is logged, once per parameter.
  final String dateOrField;
  @override
  String get name => operator;
  @override
  Map<String, Object?> get parameters => {'date': dateOrField};

  // replaceBefore (13.x 818-825; date_equals uses it too): a date is
  // written as it is (a relative one too: Laravel asks strtotime), a field
  // as its displayable name. Laravel replaces the asterisks of
  // before/after/*_or_equal ($dependentRules), not of date_equals.
  @override
  Map<String, Object?> parametersFor(ValidationContext context) {
    if (_dateParameter(dateOrField) != null) {
      return {'date': dateOrField};
    }
    return {
      'date': operator == 'date_equals'
          ? context.writtenDisplayName(dateOrField)
          : context.displayName(dateOrField),
    };
  }

  @override
  String? passes(ValidationContext c) {
    final format = c.dateFormat;
    final otherFormat = format == null
        ? null
        : c.dateFormatOf(dateOrField) ?? format;
    final value = _dateIn(format, c.value);
    final other =
        (otherFormat == null
            ? null
            : phpDateFromFormat(dateOrField, otherFormat)) ??
        _dateParameter(dateOrField) ??
        _ofField(
          c,
          (_Reading.date, otherFormat),
          dateOrField,
          (field) => _dateIn(otherFormat, field),
        );
    if (other == null && !c.has(dateOrField)) {
      _warnUnreadDate(dateOrField, c);
    }
    // Laravel's `checkDateTimeOrder`: with a format, a field without a value
    // is not compared with. A date that is not read here (`2026-01-15Z`,
    // `next monday`) is no such field.
    if (other == null &&
        format != null &&
        c.root(dateOrField) == null &&
        dateOrField.isNotEmpty &&
        !_beginsNumber(dateOrField.codeUnitAt(0)) &&
        !_looksLikeDate(dateOrField)) {
      return null;
    }
    if (value == null || other == null) {
      return operator;
    }
    final ok = switch (operator) {
      'after' => value.isAfter(other),
      'after_or_equal' => !value.isBefore(other),
      'before' => value.isBefore(other),
      'before_or_equal' => !value.isAfter(other),
      'date_equals' => value.isAtSameMomentAs(other),
      _ => false,
    };
    return ok ? null : operator;
  }

  static DateTime? _dateIn(String? format, Object? value) =>
      (format != null && (value is String || value is num)
          ? phpDateFromFormat('$value', format)
          : null) ??
      parseDate(value);
}

// ---------------------------------------------------------------------------
// Comparisons (laravel/framework `ValidatesAttributes`)
// ---------------------------------------------------------------------------

final RegExp _decimalPattern = RegExp(
  r'^([+-]?)(\d*)(?:\.(\d*))?(?:[eE]([+-]?\d{1,4}))?$',
);

/// Whether `\s` matches [unit].
bool _isSpace(int unit) => switch (unit) {
  0x20 => true,
  < 0xA0 => unit >= 0x09 && unit <= 0x0D,
  0xA0 || 0x1680 || 0x2028 || 0x2029 || 0x202F || 0x205F => true,
  0x3000 || 0xFEFF => true,
  _ => unit >= 0x2000 && unit <= 0x200A,
};

/// [text] without the characters `\s` matches at its start and end.
String _withoutOuterSpace(String text) {
  var start = 0;
  var end = text.length;
  while (start < end && _isSpace(text.codeUnitAt(start))) {
    start++;
  }
  while (end > start && _isSpace(text.codeUnitAt(end - 1))) {
    end--;
  }
  return text.substring(start, end);
}

/// An exact decimal, as Brick's `BigDecimal` in Laravel: `0.3` is a multiple
/// of `0.1` here, and never in floating point. `null` unless `is_numeric`.
///
/// Laravel trims and calls PHP's `is_numeric` and Brick, both linear. A
/// single `^\s*…\s*$` regex in their place took time quadratic in the
/// length of the value (from 1.22.0 until this was fixed): the spaces
/// around are stripped first now.
_Decimal? _decimalOf(Object? value) {
  if (value is! String && value is! num) {
    return null;
  }
  // The spaces around are stripped first: `^\s*…\s*$` in one regex made
  // every leading space retry the trailing `\s*`, quadratic in the length
  // (100 000 spaces and a letter took 53 s). The number itself has none.
  final match = _decimalPattern.firstMatch(_withoutOuterSpace('$value'));
  if (match == null) {
    return null;
  }
  final whole = match[2]!;
  final fraction = match[3] ?? '';
  if (whole.isEmpty && fraction.isEmpty) {
    return null;
  }
  // The exponent has at most four digits (`_decimalPattern`).
  return _Decimal(
    negative: match[1] == '-',
    digits: '$whole$fraction',
    point: whole.length + int.parse(match[4] ?? '0'),
  );
}

/// An exact decimal kept as its digits, never as one big integer: the
/// value is `±0.[digits] × 10^[point]`, with no zero at either end of
/// [digits] (empty for zero). Reading, comparing and dividing by a short
/// factor are linear in the number of digits. Before, the value went
/// through `BigInt.parse`, quadratic in its length: 256 000 digits held a
/// request for a second, 1 000 000 digits for 35 to 46 s (from 1.22.0
/// until this was fixed).
final class _Decimal {
  factory _Decimal({
    required bool negative,
    required String digits,
    required int point,
  }) {
    var start = 0;
    while (start < digits.length && digits.codeUnitAt(start) == 0x30) {
      start++;
    }
    var end = digits.length;
    while (end > start && digits.codeUnitAt(end - 1) == 0x30) {
      end--;
    }
    if (start == end) {
      return const _Decimal._(0, '', 0);
    }
    return _Decimal._(
      negative ? -1 : 1,
      digits.substring(start, end),
      point - start,
    );
  }

  const _Decimal._(this.sign, this.digits, this.point);

  /// -1, 0 or 1.
  final int sign;

  /// The significant digits, without zeros at either end.
  final String digits;

  /// The value is `0.[digits] × 10^point`.
  final int point;

  /// The digits after the decimal point when the value is written out
  /// (negative: it ends in that many zeros before the point).
  int get scale => digits.length - point;

  /// Orders by value: the sign, then the position of the point, then the
  /// digits from the first; linear in their length.
  int compareTo(_Decimal other) {
    if (sign != other.sign) {
      return sign.compareTo(other.sign);
    }
    if (sign == 0) {
      return 0;
    }
    final magnitude = point != other.point
        ? point.compareTo(other.point)
        : digits.compareTo(other.digits);
    return sign * magnitude;
  }

  /// Whether this is a whole multiple of [factor] (not zero).
  ///
  /// A value with more digits after the point than [factor] is not one:
  /// its last digit is not a zero, so it is not a multiple of the power of
  /// ten [factor]'s scale would need. Otherwise its digits are taken modulo
  /// [factor]'s one at a time (the factor is the developer's, short), then
  /// scaled to [factor]'s scale: linear in the length of the value.
  bool isMultipleOf(_Decimal factor) {
    if (sign == 0) {
      return true;
    }
    if (scale > factor.scale) {
      return false;
    }
    final divisor = BigInt.parse(factor.digits);
    final shift = BigInt.from(factor.scale - scale);
    final ten = BigInt.from(10);
    if (divisor.bitLength < 48) {
      // The usual case, in machine integers: remainder * 10 + 9 stays far
      // below 2^63.
      final d = divisor.toInt();
      var remainder = 0;
      for (var i = 0; i < digits.length; i++) {
        remainder = (remainder * 10 + digits.codeUnitAt(i) - 0x30) % d;
      }
      return (BigInt.from(remainder) * ten.modPow(shift, divisor)) % divisor ==
          BigInt.zero;
    }
    var remainder = BigInt.zero;
    for (var i = 0; i < digits.length; i++) {
      remainder =
          (remainder * ten + BigInt.from(digits.codeUnitAt(i) - 0x30)) %
          divisor;
    }
    return (remainder * ten.modPow(shift, divisor)) % divisor == BigInt.zero;
  }
}

/// PHP's `gettype` equality (`isSameType`): an int and a float differ.
bool _sameType(Object? a, Object? b) => switch ((a, b)) {
  (int(), int()) || (double(), double()) || (String(), String()) => true,
  (List<Object?>() || Map<Object?, Object?>(), List<Object?>()) => true,
  (List<Object?>() || Map<Object?, Object?>(), Map<Object?, Object?>()) => true,
  (UploadedFile(), UploadedFile()) => true,
  _ => false,
};

/// `gt`, `gte`, `lt` and `lte`: against another field of the same type, or a
/// number when the value is numeric too.
final class CompareRule extends Rule {
  /// The comparison [name] (`gt`, `gte`, `lt`, `lte`) against [target].
  const CompareRule(this.name, this.target);
  @override
  final String name;

  /// Another field, or a number.
  final String target;

  bool _holds(int order) => switch (name) {
    'gt' => order > 0,
    'gte' => order >= 0,
    'lt' => order < 0,
    _ => order <= 0,
  };

  @override
  Map<String, Object?> parametersFor(ValidationContext context) {
    final compared = context.root(target);
    final numeric = context.numeric || _decimalOf(context.value) != null;
    return {
      'value': switch (compared) {
        null => context.displayName(target),
        // Laravel's `getSize` counts the characters of PHP's text of it: `1`
        // or none.
        final bool compared => compared ? 1 : 0,
        final num compared when !numeric => phpNumberString(compared).length,
        // And to a number it is its text there, as it was sent.
        _ =>
          (numeric
                  ? _ofField(context, _Reading.written, target, _written)
                  : null) ??
              _sizeOfTarget(context, numeric: numeric),
      },
    };
  }

  static String? _written(Object? value) => switch (value) {
    // As PHP writes it: 1 for the `1.0` of a client in Dart.
    num() => phpNumberString(value),
    String() when _decimalOf(value) != null => _displayedValue(
      _withoutOuterSpace(value),
    ),
    _ => null,
  };

  num? _sizeOfTarget(ValidationContext c, {required bool numeric}) => _ofField(
    c,
    numeric ? _Reading.number : _Reading.length,
    target,
    (value) => sizeOf(value, numeric: numeric),
  );

  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    final compared = c.root(target);
    final literal = _decimalOf(target);
    final decimal = _decimalOf(value);
    final numeric = c.numeric || decimal != null;
    final failure = '$name.${_sizeKind(value, numeric: numeric)}';
    if (literal != null) {
      if (compared != null || decimal == null) {
        return failure;
      }
      return _holds(decimal.compareTo(literal)) ? null : failure;
    }
    final other = _ofField(c, _Reading.decimal, target, _decimalOf);
    if (decimal != null && other != null) {
      return _holds(decimal.compareTo(other)) ? null : failure;
    }
    if (!_sameType(value, compared)) {
      return failure;
    }
    final size = sizeOf(value, numeric: numeric);
    final otherSize = _sizeOfTarget(c, numeric: numeric);
    return size != null &&
            otherSize != null &&
            _holds(size.compareTo(otherSize))
        ? null
        : failure;
  }
}

/// `decimal:2` and `decimal:0,4`.
///
/// Laravel 13's `validateDecimal` reads the places with the possessive
/// `/^[+-]?\d*+\.?+(\d*+)$/`, which PCRE never backtracks into. Dart's
/// `RegExp` has no possessive quantifiers, and the plain `\d*\.?(\d*)` the
/// port first used took time quadratic in the length of the value (from
/// 1.22.0 until this was fixed). The pattern here has one way to match each
/// string, so it is linear, and it matches the same strings with the same
/// capture.
final class DecimalRule extends Rule {
  /// [min] to [max] digits after the decimal point.
  const DecimalRule(this.min, [this.max]);

  /// The fewest digits after the point.
  final int min;

  /// The most digits after the point; exactly [min] when null.
  final int? max;

  static final RegExp _decimalPlaces = RegExp(r'^[+-]?\d*(?:\.(\d*))?$');
  @override
  String get name => 'decimal';
  @override
  Map<String, Object?> get parameters => {
    'decimal': max == null ? '$min' : '$min-$max',
  };
  @override
  String? passes(ValidationContext c) {
    // Laravel 13 writes `^[+-]?\d*+\.?+(\d*+)$`: possessive, so PCRE never
    // backtracks. Dart has no possessive quantifiers, and `\d*\.?(\d*)`
    // split a run of digits every way, quadratic in its length (100 000
    // digits and a letter took 89 s). This form matches the same strings
    // with the same capture, without backtracking.
    final match = _decimalPlaces.firstMatch('${c.value}');
    if (_decimalOf(c.value) == null || match == null) {
      return 'decimal';
    }
    final places = (match[1] ?? '').length;
    final ok = max == null ? places == min : places >= min && places <= max!;
    return ok ? null : 'decimal';
  }
}

/// `multiple_of`: see [Rules.multipleOf].
final class MultipleOfRule extends Rule {
  /// A multiple of [factor].
  const MultipleOfRule(this.factor);

  /// The factor, a number.
  final Object factor;
  @override
  String get name => 'multiple_of';
  @override
  Map<String, Object?> get parameters => {'value': factor};
  @override
  String? passes(ValidationContext c) {
    final value = _decimalOf(c.value);
    final divisor = _decimalOf(factor);
    if (value == null || divisor == null) {
      return 'multiple_of';
    }
    if (divisor.sign == 0) {
      return 'multiple_of';
    }
    return value.isMultipleOf(divisor) ? null : 'multiple_of';
  }
}

/// `min_digits` and `max_digits`: the length of a number made of digits.
final class DigitCountRule extends Rule {
  /// `min_digits` or `max_digits` ([name]) with [limit].
  const DigitCountRule(this.name, this.limit);
  @override
  final String name;

  /// The digit limit.
  final int limit;
  @override
  Map<String, Object?> get parameters => {
    name == 'min_digits' ? 'min' : 'max': limit,
  };
  @override
  String? passes(ValidationContext c) {
    final text = '${c.value}';
    final ok = name == 'min_digits'
        ? text.length >= limit
        : text.length <= limit;
    // No `[^0-9]` anywhere, as before (an empty value has none), with a
    // code unit loop: the regular expression scanned at 0.2 µs per
    // character, 10 s on 50 000 000.
    var digits = true;
    for (var i = 0; i < text.length && digits; i++) {
      final unit = text.codeUnitAt(i);
      digits = unit >= 0x30 && unit <= 0x39;
    }
    return ok && digits ? null : name;
  }
}

/// PHP's `timezone_identifiers_list` by the group of the name. The database
/// here also knows old aliases such as `Asia/Calcutta`, which PHP's list
/// leaves out.
final class TimezoneRule extends Rule {
  /// A time zone of [group].
  const TimezoneRule([this.group = 'all']);

  /// `all`, or a region such as `Asia` or `Europe`.
  final String group;
  @override
  String get name => 'timezone';
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    final region = group.toLowerCase();
    final ok =
        value is String &&
        Clock.isTimeZone(value) &&
        (region == 'all' ||
            region == 'all_with_bc' ||
            value.toLowerCase().startsWith(region));
    return ok ? null : 'timezone';
  }
}

/// `Rule::enum()`: the value of one of [values], by name or by [toValue].
final class EnumRule<E extends Enum> extends Rule {
  /// One of [values], mapped by [toValue] when the stored value is not the
  /// name; [only] and [except] narrow the allowed values.
  const EnumRule(this.values, {this.toValue, this.only, this.except});

  /// Every value of the enum.
  final List<E> values;

  /// The input form of a value (its name when null).
  final Object? Function(E value)? toValue;

  /// When set, the only values allowed.
  final List<E>? only;

  /// Values refused.
  final List<E>? except;
  @override
  String get name => 'enum';
  @override
  Map<String, Object?> get schemaHint => {
    'enum': [for (final e in _allowed) _wire(e)],
  };

  Iterable<E> get _allowed => values.where(
    (e) => (only?.contains(e) ?? true) && !(except?.contains(e) ?? false),
  );

  Object? _wire(E value) => toValue?.call(value) ?? value.name;

  @override
  String? passes(ValidationContext c) =>
      _allowed.any((e) => '${_wire(e)}' == '${c.value}') ? null : 'enum';
}

/// `prohibited_if`, `prohibited_unless` and `present_if`.
final class DependentRule extends Rule {
  /// A rule [name] that applies when [other] is one of [values].
  const DependentRule(this.name, this.other, this.values);
  @override
  final String name;

  /// The field compared.
  final String other;

  /// The values of [other] that turn the rule on.
  final List<String> values;

  @override
  Map<String, Object?> parametersFor(ValidationContext context) =>
      switch (name) {
        'prohibited_unless' => {
          'other': context.displayName(other),
          'values': values.join(', '),
        },
        // `replaceMissingUnless`: `:value` is the rule's first value, not
        // the input.
        'missing_unless' || 'present_unless' => {
          'other': context.displayName(other),
          'value': values.isEmpty ? '' : values.first,
        },
        _ => _otherParameters(context, other),
      };

  // Laravel's `Validator::$implicitRules` holds the presence forms, not
  // the prohibited ones.
  @override
  bool get implicit =>
      name.startsWith('present_') || name.startsWith('missing_');

  @override
  String? passes(ValidationContext c) {
    final matches = _otherMatches(c, other, values);
    return switch (name) {
      'present_if' => matches && !c.present ? name : null,
      'present_unless' => !matches && !c.present ? name : null,
      'missing_if' => matches && c.present ? name : null,
      'missing_unless' => !matches && c.present ? name : null,
      'prohibited_if' => matches && !holdsNothing(c.value) ? name : null,
      _ => !matches && !holdsNothing(c.value) ? name : null,
    };
  }
}

/// `missing`: see [Rules.missing].
final class MissingRule extends Rule {
  /// The missing rule; use [Rules.missing].
  const MissingRule();
  @override
  String get name => 'missing';
  @override
  bool get implicit => true;
  @override
  String? passes(ValidationContext c) => c.present ? 'missing' : null;
}

/// `missing_with`, `missing_with_all`, `present_with` and
/// `present_with_all`: the key must be missing (or present) while any (or
/// all) of [others] are in the input. Presence is the key's, as Laravel's
/// `Arr::hasAny`/`Arr::has`: a key with a null or empty value counts.
final class PresenceWithRule extends Rule {
  /// The rule [name] over [others].
  const PresenceWithRule(this.name, this.others);
  @override
  final String name;

  /// The fields whose presence turns the rule on.
  final List<String> others;

  @override
  bool get implicit => true;

  // `replaceMissingWith` / `replacePresentWith`: display names joined with
  // ' / '.
  @override
  Map<String, Object?> parametersFor(ValidationContext context) => {
    'values': others.map(context.displayName).join(' / '),
  };

  @override
  String? passes(ValidationContext c) {
    final on = name.endsWith('_all') ? others.every(c.has) : others.any(c.has);
    if (!on) {
      return null;
    }
    final mustBeMissing = name.startsWith('missing');
    return c.present == mustBeMissing ? name : null;
  }
}

/// `prohibited_if_accepted`, `prohibited_if_declined` and
/// `required_if_declined`: [other] accepted (or declined) makes this field
/// prohibited (or required).
final class AcceptanceConditionRule extends Rule {
  /// The rule [name] on [other].
  const AcceptanceConditionRule(this.name, this.other);
  @override
  final String name;

  /// The field that must be accepted or declined.
  final String other;

  // Only `required_if_declined` is in Laravel's `$implicitRules`.
  @override
  bool get implicit => name == 'required_if_declined';

  @override
  Map<String, Object?> parametersFor(ValidationContext context) => {
    'other': context.displayName(other),
  };

  @override
  String? passes(ValidationContext c) {
    final otherValue = c.root(other);
    final on = name == 'prohibited_if_accepted'
        ? _isAccepted(otherValue)
        : _isDeclined(otherValue);
    if (!on) {
      return null;
    }
    final fails = name == 'required_if_declined'
        ? isEmptyValue(c.value)
        : !holdsNothing(c.value);
    return fails ? name : null;
  }
}

/// `required_array_keys`: see [Rules.requiredArrayKeys].
final class RequiredArrayKeysRule extends Rule {
  /// An array with every one of [keys].
  const RequiredArrayKeysRule(this.keys);

  /// The keys the array must have.
  final List<String> keys;
  @override
  String get name => 'required_array_keys';
  @override
  Map<String, Object?> get parameters => {'values': keys.join(', ')};
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    bool has(String key) => switch (value) {
      Map<Object?, Object?>() => value.containsKey(key),
      // `array_key_exists` on a list: only the canonical integer form of an
      // index matches ('1', not '01' or '+1').
      List<Object?>() => ValidationContext.listIndex(key, value.length) != null,
      _ => false,
    };
    final isArray = value is Map<Object?, Object?> || value is List<Object?>;
    return isArray && keys.every(has) ? null : name;
  }
}

/// `prohibits`: the others must be empty while this one is not.
final class ProhibitsRule extends Rule {
  /// When present, every one of [others] must be absent.
  const ProhibitsRule(this.others);

  /// The fields that must be absent.
  final List<String> others;
  @override
  String get name => 'prohibits';
  @override
  Map<String, Object?> parametersFor(ValidationContext context) => {
    'other': others.map(context.displayName).join(' / '),
  };
  @override
  String? passes(ValidationContext c) =>
      !holdsNothing(c.value) &&
          others.any((o) => !_ofField(c, _Reading.nothing, o, holdsNothing))
      ? 'prohibits'
      : null;
}

/// `required_with_all`: see [Rules.requiredWithAll].
final class RequiredWithAllRule extends Rule {
  /// Required when all of [others] are present.
  const RequiredWithAllRule(this.others);

  /// The fields that together require this one.
  final List<String> others;
  @override
  String get name => 'required_with_all';
  @override
  bool get implicit => true;
  @override
  Map<String, Object?> get parameters => {'values': others.join(' / ')};

  // replaceRequiredWith (13.x 509-520): getAttributeList, asterisks
  // replaced, joined with ' / '.
  @override
  Map<String, Object?> parametersFor(ValidationContext context) => {
    'values': _attributeList(context, others),
  };
  @override
  String? passes(ValidationContext c) =>
      others.every((o) => !_isEmptyField(c, o)) && isEmptyValue(c.value)
      ? name
      : null;
}

/// `required_without_all`: see [Rules.requiredWithoutAll].
final class RequiredWithoutAllRule extends Rule {
  /// Required when none of [others] is present.
  const RequiredWithoutAllRule(this.others);

  /// The fields whose absence requires this one.
  final List<String> others;
  @override
  String get name => 'required_without_all';
  @override
  bool get implicit => true;
  @override
  Map<String, Object?> get parameters => {'values': others.join(' / ')};

  // replaceRequiredWith (13.x 509-520): getAttributeList, asterisks
  // replaced, joined with ' / '.
  @override
  Map<String, Object?> parametersFor(ValidationContext context) => {
    'values': _attributeList(context, others),
  };
  @override
  String? passes(ValidationContext c) =>
      others.every((o) => _isEmptyField(c, o)) && isEmptyValue(c.value)
      ? name
      : null;
}

/// `required_if_accepted`: see [Rules.requiredIfAccepted].
final class RequiredIfAcceptedRule extends Rule {
  /// Required when [other] is accepted.
  const RequiredIfAcceptedRule(this.other);

  /// The field that must be accepted.
  final String other;
  @override
  String get name => 'required_if_accepted';
  @override
  bool get implicit => true;
  @override
  Map<String, Object?> parametersFor(ValidationContext context) => {
    'other': context.displayName(other),
  };
  @override
  String? passes(ValidationContext c) =>
      _isAccepted(c.root(other)) && isEmptyValue(c.value) ? name : null;
}

/// The rules that drop an attribute: [passes] answers its name when the
/// attribute leaves the validated data, and no error is added.
final class ExcludeRule extends Rule {
  /// The exclude rule [name], conditioned on [other] and [values].
  const ExcludeRule(this.name, {this.other, this.values = const <String>[]});
  @override
  final String name;

  /// The field compared, for the conditional forms.
  final String? other;

  /// The values of [other] that exclude the field (`exclude_if`,
  /// `exclude_unless`); for `exclude_without`, the fields after [other].
  final List<String> values;

  /// `Validator::$excludeRules`.
  static const Set<String> names = {
    'exclude',
    'exclude_if',
    'exclude_unless',
    'exclude_with',
    'exclude_without',
  };

  // `isValidatable` always runs them, also on an empty value.
  @override
  bool get implicit => true;

  @override
  String? passes(ValidationContext c) {
    final other = this.other;
    final excluded = switch (name) {
      // `has` resolves `*` to the attribute's own item, as Laravel's
      // replaceAsterisksInParameters does for these dependent rules.
      'exclude_if' => c.has(other!) && _otherMatches(c, other, values),
      'exclude_unless' => !_otherMatches(c, other!, values),
      'exclude_with' => c.has(other!),
      // 13.x validateExcludeWithout (2453-2462): anyFailingRequired over
      // every field.
      'exclude_without' => [
        other!,
        ...values,
      ].any((field) => _isEmptyField(c, field)),
      _ => true,
    };
    return excluded ? name : null;
  }
}

// ---------------------------------------------------------------------------
// Database
// ---------------------------------------------------------------------------

String _identifier(String identifier) {
  if (!QueryGrammar.isIdentifier(identifier)) {
    throw ArgumentError.value(
      identifier,
      'identifier',
      'Invalid SQL identifier',
    );
  }
  return identifier;
}

/// `table` or `schema.table`, as Laravel's `parseTable` allows.
String _table(String table) {
  if (!QueryGrammar.isIdentifier(table)) {
    table.split('.').forEach(_identifier);
  }
  return table;
}

/// A condition added to the query of [UniqueRule] or [ExistsRule]:
/// `Rules.unique('users').where((q) => q.where('active', true))`.
typedef QueryConstraint = Object? Function(QueryBuilder query);

QueryBuilder _constrained(
  QueryBuilder query,
  List<QueryConstraint> constraints,
) {
  var result = query;
  for (final constraint in constraints) {
    final next = constraint(result);
    refuseFuture(next);
    if (next is QueryBuilder) {
      result = next;
    }
  }
  return result;
}

String _columnFor(ValidationContext c, String? column) {
  if (column != null) {
    return column;
  }
  return c.rulePattern.lastPart;
}

/// `unique:table,column,ignore,idColumn` — queries the active connection
/// (joining any Zone transaction).
final class UniqueRule extends Rule {
  /// No row of [table] holds the value in [column]; see [Rules.unique].
  const UniqueRule(
    this.table, {
    this.column,
    Object? ignore,
    this.idColumn = 'id',
    this.constraints = const <QueryConstraint>[],
    this.ignoreFrom,
  }) : ignored = ignore;

  /// The input field whose value is the key to skip (`unique:users,email,
  /// [id]` in the string form): read when the rule runs, as Laravel's
  /// `prepareUniqueId` does. When set, [ignored] is not used.
  final String? ignoreFrom;

  /// The key Laravel's validateUnique skips for [raw], an ignore written
  /// in the string form or read from the input: `null` (in any case), a
  /// missing value, a list or an object skips nothing; otherwise PHP's string of it with
  /// `stripslashes` applied (13.x prepareUniqueId 1149-1164, then
  /// validateUnique 1107-1113). The integer cast in between is undone by
  /// `stripslashes`, which returns a string.
  ///
  /// A text of more than 8192 characters skips nothing either: the keys of
  /// tables are not that long, and it would go to the database with each query.
  static String? skippedKey(Object? raw) {
    if (raw == null) {
      return null;
    }
    // PHP's string of an array throws there (a 500): no key either.
    if (raw is List<Object?> || raw is Map<Object?, Object?>) {
      return null;
    }
    final text = switch (raw) {
      true => '1',
      false => '',
      final num value => phpNumberString(value),
      _ => '$raw',
    };
    if (text.toLowerCase() == 'null') {
      return null;
    }
    // FILTER_VALIDATE_INT: surrounding whitespace, a sign, no leading
    // zero (`' 1'` and `'+1'` are 1, `'01'` stays text); cast to int and
    // back to text by stripslashes.
    final integer = RegExp(
      r'^[ \t\n\r\x0B]*([+-]?(?:0|[1-9][0-9]*))[ \t\n\r\x0B]*$',
    ).firstMatch(text);
    final number = integer == null ? null : int.tryParse(integer[1]!);
    if (number != null) {
      return '$number';
    }
    // stripslashes: `\x` becomes `x`, `\\` a single backslash.
    final key = text.replaceAllMapped(RegExp(r'\\(.?)'), (m) => m[1]!);
    return key.length > 8192 ? null : key;
  }

  /// The table queried; `schema.table` is allowed.
  final String table;

  /// The column checked; the field's name when null.
  final String? column;

  /// The key of the row to skip, for updates.
  final Object? ignored;

  /// The key column of [ignored].
  final String idColumn;

  /// Extra conditions on the query.
  final List<QueryConstraint> constraints;

  /// `->ignore($id, 'staff_id')`: skips the row being edited.
  UniqueRule ignore(Object? id, {String? idColumn}) => UniqueRule(
    table,
    column: column,
    ignore: id,
    idColumn: idColumn ?? this.idColumn,
    constraints: constraints,
  );

  /// `->where(fn ($q) => $q->whereNull('deleted_at'))`.
  UniqueRule where(QueryConstraint constraint) => UniqueRule(
    table,
    column: column,
    ignore: ignored,
    idColumn: idColumn,
    constraints: [...constraints, constraint],
    ignoreFrom: ignoreFrom,
  );
  @override
  String get name => 'unique';
  @override
  Future<String?> passes(ValidationContext c) async {
    final container = c.container;
    if (container == null) {
      throw StateError('Rule.unique requires a container (DatabaseManager).');
    }
    final db = container.make<DatabaseManager>();
    final col = _columnFor(c, column);
    // A list or a map from the request: Laravel's `where` binds the first
    // value of it, flattened (`Builder::flattenValue`); an empty one matches
    // nothing. Binding the list itself failed (a 500).
    final from = _table(table);
    final value = _bindable(_firstFlat(c.value), _dialectFor(c, db));
    if (value == _noMatch) {
      return null;
    }
    final ignoreFrom = this.ignoreFrom;
    final skipped = ignoreFrom != null
        ? _ofField(c, _Reading.key, ignoreFrom, skippedKey)
        : ignored;
    if (constraints.isEmpty &&
        _isPlain(value) &&
        (skipped == null || _isPlain(skipped))) {
      final rows = await QueryBuilder.countRowsWith(
        db,
        from,
        _identifier(col),
        value!,
        skipped == null ? null : _identifier(idColumn),
        skipped,
      );
      return QueryBuilder.countIn(rows) > 0 ? 'unique' : null;
    }
    // The builder quotes identifiers for the connection's dialect.
    var query = db.table(from).where(_identifier(col), value);
    if (skipped != null) {
      query = query.where(_identifier(idColumn), '<>', skipped);
    }
    query = _constrained(query, constraints);
    return await query.count() > 0 ? 'unique' : null;
  }
}

/// Stands for a request value no row can hold (an empty list), so no query is
/// made for it.
const Object _noMatch = Object();

/// A scalar request value as a query binds it: a boolean as the text `1` or
/// `0`, which columns of booleans, numbers and texts all take (Laravel's
/// `DatabasePresenceVerifier::prepareValue`).
///
/// On MySQL a number as its text too, as `prepareValue` does: there a column of
/// texts is turned into numbers to be compared with one.
///
/// A double without a fraction (JSON that Dart wrote has `1.0`) is a whole
/// number for PHP once it is bound. It is one here on MySQL, and on PostgreSQL
/// for a field of numbers ([_dialectFor]), whose column of integers refuses
/// the other one. Else it stays what it is: a column of texts has `1.0` where
/// it was written so.
Object? _bindable(Object? value, SqlDialect? dialect) => switch (value) {
  true => '1',
  false => '0',
  final num number when dialect != null => switch (number) {
    double()
        when number.abs() < 9007199254740992.0 &&
            number == number.truncateToDouble() =>
      dialect.isMySqlFamily ? '${number.toInt()}' : number.toInt(),
    _ => dialect.isMySqlFamily ? '$number' : number,
  },
  _ => value,
};

/// Whether a query with [value] has the same text as with any other.
bool _isPlain(Object? value) => value is String || value is num;

/// The dialect of [db] when [_bindable] has something to do for it: MySQL, and
/// PostgreSQL for a field with a rule for numbers.
SqlDialect? _dialectFor(ValidationContext c, DatabaseManager db) =>
    switch (QueryBuilder.dialectIn(db)) {
      final dialect? when dialect.isMySqlFamily => dialect,
      .postgres when c.numeric => .postgres,
      _ => null,
    };

/// Laravel's `Builder::flattenValue` for `where`: a list or a map gives its
/// first value, depth first; an empty one gives [_noMatch]. Other values
/// are themselves.
Object? _firstFlat(Object? value) {
  Iterable<Object?>? items = switch (value) {
    final List<Object?> list => list,
    final Map<Object?, Object?> map => map.values,
    _ => null,
  };
  if (items == null) {
    return value;
  }
  while (true) {
    if (items!.isEmpty) {
      return _noMatch;
    }
    final first = items.first;
    switch (first) {
      case final List<Object?> list:
        items = list;
      case final Map<Object?, Object?> map:
        items = map.values;
      default:
        return first;
    }
  }
}

/// A value as PHP's `(string)` cast writes it, which `array_unique`
/// compares: `true` is `"1"`, `false` and `null` are `""`, a float has 14
/// significant digits (`1.0` is `"1"`, see [phpNumberString]).
String _phpText(Object? value) => phpStringForm(value) ?? '$value';

/// `exists:table,column` — the value must be present in the table.
final class ExistsRule extends Rule {
  /// A row of [table] holds the value in [column]; see [Rules.exists].
  const ExistsRule(
    this.table, {
    this.column,
    this.constraints = const <QueryConstraint>[],
  });

  /// The table queried.
  final String table;

  /// The column checked; the field's name when null.
  final String? column;

  /// Extra conditions on the query.
  final List<QueryConstraint> constraints;

  /// The most distinct values a list may hold: one query binds them all,
  /// and database drivers cap the placeholders of a query (SQLite 32 766,
  /// PostgreSQL and MySQL 65 535). A longer list fails the rule, where
  /// Laravel gets a database error.
  static const int maxListValues = 10000;

  /// `->where(fn ($q) => $q->whereNull('deleted_at'))`.
  ExistsRule where(QueryConstraint constraint) => ExistsRule(
    table,
    column: column,
    constraints: [...constraints, constraint],
  );
  @override
  String get name => 'exists';
  @override
  Future<String?> passes(ValidationContext c) async {
    final container = c.container;
    if (container == null) {
      throw StateError('Rule.exists requires a container (DatabaseManager).');
    }
    final db = container.make<DatabaseManager>();
    final col = _columnFor(c, column);
    // A map is a PHP array too: its values.
    final value = switch (c.value) {
      final Map<Object?, Object?> map => map.values.toList(),
      final other => other,
    };
    final from = _table(table);
    final dialect = _dialectFor(c, db);
    if (value is List<Object?>) {
      // 13.x validateExists (1039-1059) and getMultiCount: every distinct
      // value (array_unique compares as text) must be found, counted with
      // whereIn and a distinct count.
      //
      // Unlike Laravel, a list holding a list or a map fails: Laravel
      // accepts one nested element by accident (`whereIn` flattens it) and
      // throws for more (`array_unique` converts arrays to text).
      if (value.any((v) => v is List<Object?> || v is Map<Object?, Object?>)) {
        return 'exists';
      }
      // The client writes them, and may choose many that want the same places
      // of a map: these places are secret.
      final distinct = LinkedHashMap<String, Object?>(hashCode: secretHash);
      for (final v in value) {
        // As it is bound, so `false` and `0` are one. No row holds `null`.
        final value = _bindable(v, dialect);
        if (value == null) {
          return 'exists';
        }
        distinct.putIfAbsent(_phpText(value), () => value);
        // Each value is a placeholder, and drivers cap them (SQLite 32 766,
        // PostgreSQL 65 535): above this many, the rule fails, where Laravel
        // gets a database error.
        if (distinct.length > maxListValues) {
          return 'exists';
        }
      }
      if (distinct.isEmpty) {
        return null;
      }
      final found = await _constrained(
        db.table(from).whereIn(_identifier(col), [...distinct.values]),
        constraints,
      ).distinct().count(_identifier(col));
      return found >= distinct.length ? null : 'exists';
    }
    final bound = _bindable(value, dialect);
    if (constraints.isEmpty && _isPlain(bound)) {
      final rows = await QueryBuilder.countRowsWith(
        db,
        from,
        _identifier(col),
        bound!,
      );
      return QueryBuilder.countIn(rows) > 0 ? null : 'exists';
    }
    final count = await _constrained(
      db.table(from).where(_identifier(col), bound),
      constraints,
    ).count();
    return count > 0 ? null : 'exists';
  }
}

// ---------------------------------------------------------------------------
// Passwords & closures
// ---------------------------------------------------------------------------

/// `Password`: see [Rules.password].
final class PasswordRule extends Rule {
  /// A password of at least [min] characters with the asked kinds.
  const PasswordRule({
    this.min = 8,
    this.letters = false,
    this.mixedCase = false,
    this.numbers = false,
    this.symbols = false,
  });

  /// The fewest characters.
  final int min;

  /// Whether at least one letter is required.
  final bool letters;

  /// Whether upper and lower case letters are both required.
  final bool mixedCase;

  /// Whether at least one digit is required.
  final bool numbers;

  /// Whether at least one symbol is required.
  final bool symbols;
  @override
  String get name => 'password';
  @override
  Map<String, Object?> get parameters => {'min': min};
  @override
  Map<String, Object?> get schemaHint => {
    'type': 'string',
    'format': 'password',
    'minLength': min,
  };
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    if (value is! String) {
      return 'string';
    }
    if (value.runes.length < min) {
      return 'min.string';
    }
    if (letters && !RegExp(r'\p{L}', unicode: true).hasMatch(value)) {
      return 'password.letters';
    }
    if (mixedCase &&
        !(RegExp(r'\p{Ll}', unicode: true).hasMatch(value) &&
            RegExp(r'\p{Lu}', unicode: true).hasMatch(value))) {
      return 'password.mixed';
    }
    if (numbers && !RegExp(r'\p{N}', unicode: true).hasMatch(value)) {
      return 'password.numbers';
    }
    if (symbols && !RegExp(r'[\p{P}\p{S}]', unicode: true).hasMatch(value)) {
      return 'password.symbols';
    }
    return null;
  }
}

/// A rule from a closure: see [Rules.custom].
final class ClosureRule extends Rule {
  /// Runs [check]; [name] keys the rule's message.
  const ClosureRule(this.check, {this.name = 'custom'});

  /// Returns an error message, or null when the value passes.
  final FutureOr<String?> Function(ValidationContext context) check;
  @override
  final String name;
  @override
  FutureOr<String?> passes(ValidationContext c) => check(c);
}

// ---------------------------------------------------------------------------
// Files (Laravel 12 ValidatesAttributes: validateFile, validateImage,
// validateMimes, validateMimetypes, validateExtensions)
// ---------------------------------------------------------------------------

const Set<String> _phpExtensions = {
  'php',
  'php3',
  'php4',
  'php5',
  'php7',
  'php8',
  'phtml',
  'phar',
};

/// Laravel refuses PHP uploads unless `php` is listed explicitly.
bool _blocksPhp(UploadedFile file, List<String> allowed) =>
    !allowed.contains('php') &&
    _phpExtensions.contains(file.clientExtension.trim());

/// `file`: see [Rules.file].
final class FileRule extends Rule {
  /// The file rule; use [Rules.file].
  const FileRule();
  @override
  String get name => 'file';
  @override
  Map<String, Object?> get schemaHint => const {
    'type': 'string',
    'format': 'binary',
  };
  @override
  String? passes(ValidationContext c) => c.value is UploadedFile ? null : name;
}

/// `mimes:jpg,png`: the extension guessed from the content.
final class MimesRule extends Rule {
  /// An upload whose content matches one of [extensions]; [ruleName] keys
  /// the message.
  const MimesRule(this.extensions, {this.ruleName = 'mimes'});

  /// The extensions accepted, such as `pdf` or `jpg`.
  final List<String> extensions;

  /// The rule name used for messages: `mimes` or `image`.
  final String ruleName;
  @override
  String get name => ruleName;
  @override
  Map<String, Object?> get parameters => {'values': extensions.join(', ')};
  @override
  Map<String, Object?> get schemaHint => const {
    'type': 'string',
    'format': 'binary',
  };
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    if (value is! UploadedFile || _blocksPhp(value, extensions)) {
      return name;
    }
    final allowed = {...extensions};
    if (allowed.contains('jpg') || allowed.contains('jpeg')) {
      allowed.addAll(['jpg', 'jpeg']);
    }
    return allowed.contains(value.extension) ? null : name;
  }
}

/// `dimensions:min_width=100,ratio=3/2`: see [Rules.dimensions].
///
/// As Laravel's `validateDimensions`: an SVG passes; anything else must be
/// an upload whose header gives a size (`getimagesize`; here PNG, GIF,
/// JPEG, WebP and BMP, read from at most [maxImageHeaderBytes]), and pass
/// every constraint. A constraint that is not a number fails.
final class DimensionsRule extends Rule {
  /// The rule, with Laravel's constraint names (`min_width`, `ratio`, ...)
  /// and their values as written; use [Rules.dimensions].
  const DimensionsRule(this.constraints);

  /// The constraints by Laravel's names; a name without `=value` is null.
  final Map<String, String?> constraints;

  @override
  String get name => 'dimensions';

  @override
  Future<String?> passes(ValidationContext context) async {
    final file = context.value;
    if (file is! UploadedFile) {
      return name;
    }
    if (file.mimeType == 'image/svg+xml' || file.mimeType == 'image/svg') {
      return null;
    }
    final size = imageSize(await imageHeaderOf(file));
    if (size == null) {
      return name;
    }
    if (constraints.isEmpty) {
      throw ArgumentError(
        'Validation rule dimensions requires at least 1 parameters.',
      );
    }
    final (:width, :height) = size;
    bool fails(String key, bool Function(num limit) failsWith) {
      final raw = constraints[key];
      if (raw == null) {
        return false;
      }
      final limit = num.tryParse(raw.trim());
      return limit == null || failsWith(limit);
    }

    final precision = 1 / (max((width + height) / 2, height) + 1);
    double? ratioOf(String key) {
      final raw = constraints[key];
      return raw == null ? null : phpRatio(raw);
    }

    final ratio = ratioOf('ratio');
    final minRatio = ratioOf('min_ratio');
    final maxRatio = ratioOf('max_ratio');
    // A header declaring height 0 (PHP reports it as is): Laravel's ratio
    // checks divide by it and throw; here a ratio constraint fails.
    if (height == 0 && (ratio ?? minRatio ?? maxRatio) != null) {
      return name;
    }
    final actual = width / height;
    final failed =
        fails('width', (v) => v != width) ||
        fails('min_width', (v) => v > width) ||
        fails('max_width', (v) => v < width) ||
        fails('height', (v) => v != height) ||
        fails('min_height', (v) => v > height) ||
        fails('max_height', (v) => v < height) ||
        (ratio != null && (ratio - actual).abs() > precision) ||
        (minRatio != null && minRatio - actual > precision) ||
        (maxRatio != null && actual - maxRatio > precision);
    return failed ? name : null;
  }

  /// A ratio as Laravel reads it: `sscanf($value, '%f/%d')` with what PHP's
  /// `array_filter` drops replaced by 1 (`'3/2'` is 1.5, `'1.5'` is 1.5/1,
  /// `'0/2'` is 1/2, `'x'` is 1/1).
  static double phpRatio(String value) {
    final match = RegExp(
      r'^\s*([+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?)(?:/\s*([+-]?\d+))?',
    ).firstMatch(value);
    final numerator = double.tryParse(match?.group(1) ?? '');
    final denominator = int.tryParse(match?.group(2) ?? '');
    final n = numerator == null || numerator == 0 ? 1.0 : numerator;
    final d = denominator == null || denominator == 0 ? 1 : denominator;
    return n / d;
  }
}

/// `image` (jpg, jpeg, png, gif, bmp, webp; `image:allow_svg` adds svg).
final class ImageRule extends MimesRule {
  /// An image upload; svg only when [allowSvg].
  const ImageRule({bool allowSvg = false})
    : super(allowSvg ? _withSvg : _images, ruleName: 'image');
  static const List<String> _images = [
    'jpg',
    'jpeg',
    'png',
    'gif',
    'bmp',
    'webp',
  ];
  static const List<String> _withSvg = [..._images, 'svg'];
  @override
  Map<String, Object?> get parameters => const {};
}

/// `mimetypes:image/jpeg,video/*`: the type detected from the content.
final class MimetypesRule extends Rule {
  /// An upload of one of the MIME [types].
  const MimetypesRule(this.types);

  /// The MIME types accepted, such as `application/pdf`.
  final List<String> types;
  @override
  String get name => 'mimetypes';
  @override
  Map<String, Object?> get parameters => {'values': types.join(', ')};
  @override
  Map<String, Object?> get schemaHint => const {
    'type': 'string',
    'format': 'binary',
  };
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    if (value is! UploadedFile || _blocksPhp(value, types)) {
      return name;
    }
    final type = value.mimeType;
    final family = '${type.split('/').first}/*';
    return types.contains(type) || types.contains(family) ? null : name;
  }
}

/// `extensions:csv,txt`: the extension of the client's file name.
final class ExtensionsRule extends Rule {
  /// An upload whose file name ends with one of [extensions].
  const ExtensionsRule(this.extensions);

  /// The extensions accepted.
  final List<String> extensions;
  @override
  String get name => 'extensions';
  @override
  Map<String, Object?> get parameters => {'values': extensions.join(', ')};
  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    if (value is! UploadedFile || _blocksPhp(value, extensions)) {
      return name;
    }
    return extensions.contains(value.clientExtension) ? null : name;
  }
}

/// `date_format:Y-m-d[,d/m/Y]`: the value, a string or a number, reads
/// back exactly in one of [formats] (Laravel's `validateDateFormat`).
final class DateFormatRule extends Rule {
  /// A date in one of the PHP `date()` [formats].
  DateFormatRule(this.formats) {
    if (formats.isEmpty) {
      throw ArgumentError.value(
        formats,
        'formats',
        'date_format needs at least one format',
      );
    }
  }

  /// The PHP `date()` formats accepted.
  final List<String> formats;

  @override
  String get name => 'date_format';

  @override
  Map<String, Object?> get parameters => {'format': formats.first};

  @override
  Map<String, Object?> get schemaHint => const {'type': 'string'};

  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    if (value is! String && value is! num) {
      return 'date_format';
    }
    final text = '$value';
    return formats.any((format) => phpDateMatchesFormat(text, format))
        ? null
        : 'date_format';
  }
}

// ---------------------------------------------------------------------------
// Laravel 13 content rules (W9.4a)
// ---------------------------------------------------------------------------

/// [value] as PHP's loose `==` sees it against a rule's string parameter:
/// the same text or number, a bool by whether the text counts as true
/// (`'false'` does), and null only as the empty text.
bool _looselyEquals(Object? value, String parameter) => switch (value) {
  null => parameter.isEmpty,
  final bool flag => flag == phpTruthy(parameter),
  final String text => PhpLooseString(text).equals(parameter),
  _ => _phpLooseEquals(value, null, parameter),
};

/// The values of an array (JSON list or object), or null for anything else.
Iterable<Object?>? _arrayValues(Object? value) => switch (value) {
  List<Object?>() => value,
  Map<Object?, Object?>() => value.values,
  _ => null,
};

/// `contains` and `doesnt_contain`: see [Rules.contains].
final class ArrayValuesRule extends Rule {
  /// The rule [name] over [values].
  const ArrayValuesRule(this.name, this.values);
  @override
  final String name;

  /// The values looked for.
  final List<String> values;

  // `contains` names nothing; `doesnt_contain` uses replaceIn.
  @override
  Map<String, Object?> get parameters => {'values': values.join(', ')};

  @override
  String? passes(ValidationContext c) {
    final items = _arrayValues(c.value);
    if (items == null) {
      return name;
    }
    final ok = name == 'contains'
        ? values.every((v) => items.any((item) => _looselyEquals(item, v)))
        // `in_array((string) $element, $parameters, true)`: a list or map has
        // no such text and matches nothing.
        : !items.any((item) => values.contains(phpStringForm(item)));
    return ok ? null : name;
  }
}

/// `doesnt_start_with` and `doesnt_end_with`: see [Rules.doesntStartWith].
final class DoesntAffixRule extends Rule {
  /// The rule [name] over [affixes].
  const DoesntAffixRule(this.name, this.affixes);
  @override
  final String name;

  /// The prefixes (or suffixes) refused.
  final List<String> affixes;

  @override
  Map<String, Object?> get parameters => {'values': affixes.join(', ')};

  @override
  String? passes(ValidationContext c) =>
      _hasAffix(c.value, affixes, start: name == 'doesnt_start_with') ?? true
      ? name
      : null;
}

/// `in_array`: see [Rules.inArray].
///
/// As Laravel 13's `validateInArray`: the value must be, by `===`, one of
/// the leaves of the input whose dotted key matches [other], where a `*`
/// is any text, dots included (`Str::is`). A key that holds a dot is one
/// key, which only a `*` takes, as Laravel's placeholders make it: the
/// key `a.b` is not under `a`. So `others.*` takes every leaf
/// below `others`, however deep, and all of it is read, on a stack of the
/// rule's own: a value nested tens of thousands of levels deep is read
/// like any other. A list or map met again inside itself is not walked
/// again and gives no value (a PHP array cannot contain itself, so Laravel
/// has no answer there).
final class InArrayRule extends Rule {
  /// One of the values at [other].
  const InArrayRule(this.other);

  /// The path of the values, with `*` (`items.*.id`).
  final String other;
  @override
  String get name => 'in_array';

  // `replaceInArray`: the parameter as written, not resolved (`in_array` is
  // not one of Laravel's dependent rules).
  @override
  Map<String, Object?> parametersFor(ValidationContext context) => {
    'other': context.writtenDisplayName(other),
  };

  @override
  String? passes(ValidationContext c) {
    // Laravel 13's validateInArray: the leaves of the input whose key
    // matches [other] by `Str::is` (`*` is any text, dots and line breaks
    // included), and `in_array($value, $others, true)`: strict, so `1` is
    // not `1.0` or `'1'`. Kept for the run: walking the input for every item
    // took time quadratic in its size.
    final leaves = _Leaves.of(c, ('in_array', other), () {
      final keys = KeyPattern(other, crossDots: true);
      return (input, _) =>
          (keys: const [], values: _leavesMatching(input, keys));
    });
    return leaves.count((index) => index.identical(c.value)) > 0 ? null : name;
  }
}

/// `in_array_keys` and `array_keys`: see [Rules.inArrayKeys].
final class ArrayKeysRule extends Rule {
  /// The rule [name] over [keys].
  const ArrayKeysRule(this.name, this.keys);
  @override
  final String name;

  /// The keys looked for (`in_array_keys`) or allowed (`array_keys`).
  final List<String> keys;

  /// The keys of an array value; list indexes as their decimal text.
  static List<String>? _keysOf(Object? value) => switch (value) {
    Map<Object?, Object?>() => [for (final k in value.keys) '$k'],
    List<Object?>() => [for (var i = 0; i < value.length; i++) '$i'],
    _ => null,
  };

  // `replaceArrayKeys` also fills `:unexpected`, the keys that are not
  // allowed. They are the request's, so the list goes through
  // [_displayedValue]; `:values` is the rule's and is whole.
  @override
  Map<String, Object?> parametersFor(ValidationContext context) => {
    'values': keys.join(', '),
    if (name == 'array_keys')
      'unexpected': _displayedValue(
        [
          for (final k in _keysOf(context.value) ?? const <String>[])
            if (!keys.contains(k)) k,
        ].join(', '),
      ),
  };

  @override
  String? passes(ValidationContext c) {
    final present = _keysOf(c.value);
    if (present == null || (name == 'in_array_keys' && keys.isEmpty)) {
      return name;
    }
    final ok = name == 'in_array_keys'
        ? keys.any(present.contains)
        : present.every(keys.contains);
    return ok ? null : name;
  }
}

/// `hex_color`: see [Rules.hexColor].
final class HexColorRule extends Rule {
  /// The hex color rule; use [Rules.hexColor].
  const HexColorRule();
  @override
  String get name => 'hex_color';

  static final RegExp _pattern = RegExp(
    r'^#(?:(?:[0-9a-f]{3}){1,2}|(?:[0-9a-f]{4}){1,2})$',
    caseSensitive: false,
  );

  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    return value is String && _pattern.hasMatch(value) ? null : name;
  }
}

/// `mac_address`: see [Rules.macAddress].
final class MacAddressRule extends Rule {
  /// The MAC address rule; use [Rules.macAddress].
  const MacAddressRule();
  @override
  String get name => 'mac_address';

  static final RegExp _pattern = RegExp(
    r'^(?:[0-9a-f]{2}(?::[0-9a-f]{2}){5}|[0-9a-f]{2}(?:-[0-9a-f]{2}){5}|'
    r'[0-9a-f]{4}(?:\.[0-9a-f]{4}){2})$',
    caseSensitive: false,
  );

  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    return value is String && _pattern.hasMatch(value) ? null : name;
  }
}

/// `encoding`: see [Rules.encoding].
final class EncodingRule extends Rule {
  /// Valid in [encoding], checked when the rule runs (as Laravel does): a
  /// name that is not an encoding is an [ArgumentError] (Laravel's
  /// InvalidArgumentException); an encoding PHP knows but Daravel does not
  /// check yet is an [UnsupportedError]. `invalid_validation_rule` flags
  /// both in rule strings before they run.
  const EncodingRule(this.encoding);

  /// The encoding name, as written.
  final String encoding;

  /// The encodings Daravel checks, normalized.
  static const Set<String> supported = {'utf8', 'ascii', 'iso88591', 'latin1'};

  /// Common names of PHP's `mb_list_encodings()` (mbstring) that Daravel
  /// does not check yet, normalized: a rule naming one is valid in Laravel.
  static const Set<String> knownToPhp = {
    'utf16',
    'utf16be',
    'utf16le',
    'utf32',
    'utf32be',
    'utf32le',
    'ucs2',
    'ucs2be',
    'ucs2le',
    'ucs4',
    'ucs4be',
    'ucs4le',
    'utf7',
    'utf7imap',
    'windows1252',
    'cp1252',
    'windows1251',
    'cp1251',
    'windows1254',
    'iso88592',
    'iso88593',
    'iso88594',
    'iso88595',
    'iso88596',
    'iso88597',
    'iso88598',
    'iso88599',
    'iso885910',
    'iso885913',
    'iso885914',
    'iso885915',
    'iso885916',
    'sjis',
    'shiftjis',
    'eucjp',
    'jis',
    'iso2022jp',
    'euckr',
    'big5',
    'gb18030',
    'cp936',
    'euccn',
    'koi8r',
    'koi8u',
    'cp866',
    '7bit',
    '8bit',
  };

  /// [name] without case and punctuation (`UTF-8` and `utf8` match).
  static String normalized(String name) =>
      name.toLowerCase().replaceAll(RegExp('[^a-z0-9]'), '');

  @override
  String get name => 'encoding';
  @override
  Map<String, Object?> get parameters => {'encoding': encoding};

  @override
  String? passes(ValidationContext c) {
    final key = normalized(encoding);
    if (knownToPhp.contains(key)) {
      throw UnsupportedError(
        'Validation rule encoding [$encoding] is not supported by Daravel '
        'yet; supported: UTF-8, ASCII, ISO-8859-1',
      );
    }
    if (!supported.contains(key)) {
      throw ArgumentError.value(
        encoding,
        'encoding',
        'Validation rule encoding parameter [$encoding] is not a valid '
            'encoding',
      );
    }
    final value = c.value;
    final List<int> units;
    final bool bytes;
    switch (value) {
      case UploadedFile():
        units = value.readAsBytesSync();
        bytes = true;
      case String():
        units = value.codeUnits;
        bytes = false;
      default:
        return name;
    }
    final ok = switch (key) {
      'ascii' => units.every((u) => u < 0x80),
      // mb_check_encoding looks at bytes, and every byte sequence is valid
      // ISO-8859-1: a string (sent as UTF-8 bytes) always passes in Laravel.
      'iso88591' || 'latin1' => true,
      _ => bytes ? _utf8(units) : _wellFormed(units),
    };
    return ok ? null : name;
  }

  static bool _utf8(List<int> bytes) {
    try {
      utf8.decode(bytes);
      return true;
    } on FormatException {
      return false;
    }
  }

  /// UTF-16 code units with no lone surrogate: text UTF-8 can hold.
  static bool _wellFormed(List<int> units) {
    for (var i = 0; i < units.length; i++) {
      final u = units[i];
      if (u >= 0xD800 && u <= 0xDBFF) {
        final next = i + 1 < units.length ? units[i + 1] : 0;
        if (next < 0xDC00 || next > 0xDFFF) {
          return false;
        }
        i++;
      } else if (u >= 0xDC00 && u <= 0xDFFF) {
        return false;
      }
    }
    return true;
  }
}

/// `base64`: see [Rules.base64].
final class Base64Rule extends Rule {
  /// The Base64 rule; use [Rules.base64].
  const Base64Rule();
  @override
  String get name => 'base64';

  @override
  String? passes(ValidationContext c) {
    final value = c.value;
    if (value is! String || value.isEmpty) {
      return name;
    }
    try {
      // `base64_decode($value, true)` then `base64_encode` back: only the
      // canonical standard alphabet with padding passes.
      return base64Encode(base64Decode(value)) == value ? null : name;
    } on FormatException {
      return name;
    }
  }
}
