// The English messages are Laravel's (laravel/framework,
// lang/en/validation.php), Copyright (c) Taylor Otwell, MIT License:
// see THIRD_PARTY_NOTICES.md.

import '../foundation/config.dart';
import '../foundation/locale.dart';

/// Default validation messages (Laravel `lang/en/validation.php` parity)
/// with an Indonesian translation as the second bundled locale.
abstract final class ValidationMessages {
  /// The messages by locale, then by rule name (`required`,
  /// `min.string`...), with `:attribute`, `:min` and other placeholders.
  static const Map<String, Map<String, String>> translations = {
    'en': {
      'required': 'The :attribute field is required.',
      'present': 'The :attribute field must be present.',
      'filled': 'The :attribute field must have a value.',
      'prohibited': 'The :attribute field is prohibited.',
      'accepted': 'The :attribute field must be accepted.',
      'accepted_if':
          'The :attribute field must be accepted when :other is :value.',
      'declined': 'The :attribute field must be declined.',
      'declined_if':
          'The :attribute field must be declined when :other is :value.',
      'required_if': 'The :attribute field is required when :other is :value.',
      'required_unless':
          'The :attribute field is required unless :other is in :values.',
      'required_with':
          'The :attribute field is required when :values is present.',
      'required_without':
          'The :attribute field is required when :values is not present.',
      'string': 'The :attribute field must be a string.',
      'integer': 'The :attribute field must be an integer.',
      'numeric': 'The :attribute field must be a number.',
      'boolean': 'The :attribute field must be true or false.',
      'array': 'The :attribute field must be an array.',
      'list': 'The :attribute field must be a list.',
      'map': 'The :attribute field must be an object.',
      'email': 'The :attribute field must be a valid email address.',
      'url': 'The :attribute field must be a valid URL.',
      'active_url': 'The :attribute field must be a valid URL.',
      'current_password': 'The password is incorrect.',
      'can': 'The :attribute field contains an unauthorized value.',
      'dimensions': 'The :attribute field has invalid image dimensions.',
      'uuid': 'The :attribute field must be a valid UUID.',
      'ulid': 'The :attribute field must be a valid ULID.',
      'ip': 'The :attribute field must be a valid IP address.',
      'ipv4': 'The :attribute field must be a valid IPv4 address.',
      'ipv6': 'The :attribute field must be a valid IPv6 address.',
      'json': 'The :attribute field must be a valid JSON string.',
      'alpha': 'The :attribute field must only contain letters.',
      'alpha_num':
          'The :attribute field must only contain letters and numbers.',
      'alpha_dash': 'The :attribute field must only contain letters, numbers, dashes, and underscores.',
      'ascii': 'The :attribute field must only contain single-byte alphanumeric characters and symbols.',
      'lowercase': 'The :attribute field must be lowercase.',
      'uppercase': 'The :attribute field must be uppercase.',
      'regex': 'The :attribute field format is invalid.',
      'not_regex': 'The :attribute field format is invalid.',
      'min.numeric': 'The :attribute field must be at least :min.',
      'min.string': 'The :attribute field must be at least :min characters.',
      'min.array': 'The :attribute field must have at least :min items.',
      'max.numeric': 'The :attribute field must not be greater than :max.',
      'max.string':
          'The :attribute field must not be greater than :max characters.',
      'max.array': 'The :attribute field must not have more than :max items.',
      'between.numeric': 'The :attribute field must be between :min and :max.',
      'between.string':
          'The :attribute field must be between :min and :max characters.',
      'between.array':
          'The :attribute field must have between :min and :max items.',
      'size.numeric': 'The :attribute field must be :size.',
      'size.string': 'The :attribute field must be :size characters.',
      'size.array': 'The :attribute field must contain :size items.',
      'min.file': 'The :attribute field must be at least :min kilobytes.',
      'max.file':
          'The :attribute field must not be greater than :max kilobytes.',
      'between.file':
          'The :attribute field must be between :min and :max kilobytes.',
      'size.file': 'The :attribute field must be :size kilobytes.',
      'file': 'The :attribute field must be a file.',
      'image': 'The :attribute field must be an image.',
      'mimes': 'The :attribute field must be a file of type: :values.',
      'mimetypes': 'The :attribute field must be a file of type: :values.',
      'extensions': 'The :attribute field must have one of the following extensions: :values.',
      'uploaded': 'The :attribute failed to upload.',
      'digits': 'The :attribute field must be :digits digits.',
      'digits_between':
          'The :attribute field must be between :min and :max digits.',
      'in': 'The selected :attribute is invalid.',
      'not_in': 'The selected :attribute is invalid.',
      'distinct': 'The :attribute field has a duplicate value.',
      'confirmed': 'The :attribute field confirmation does not match.',
      'same': 'The :attribute field must match :other.',
      'different': 'The :attribute field and :other must be different.',
      'gt.numeric': 'The :attribute field must be greater than :value.',
      'gt.string':
          'The :attribute field must be greater than :value characters.',
      'gt.file': 'The :attribute field must be greater than :value kilobytes.',
      'gt.array': 'The :attribute field must have more than :value items.',
      'gte.numeric':
          'The :attribute field must be greater than or equal to :value.',
      'gte.string': 'The :attribute field must be greater than or equal to :value characters.',
      'gte.file': 'The :attribute field must be greater than or equal to :value kilobytes.',
      'gte.array': 'The :attribute field must have :value items or more.',
      'lt.numeric': 'The :attribute field must be less than :value.',
      'lt.string': 'The :attribute field must be less than :value characters.',
      'lt.file': 'The :attribute field must be less than :value kilobytes.',
      'lt.array': 'The :attribute field must have less than :value items.',
      'lte.numeric':
          'The :attribute field must be less than or equal to :value.',
      'lte.string': 'The :attribute field must be less than or equal to :value characters.',
      'lte.file': 'The :attribute field must be less than or equal to :value kilobytes.',
      'lte.array': 'The :attribute field must not have more than :value items.',
      'date_equals': 'The :attribute field must be a date equal to :date.',
      'decimal': 'The :attribute field must have :decimal decimal places.',
      'enum': 'The selected :attribute is invalid.',
      'max_digits': 'The :attribute field must not have more than :max digits.',
      'max_bytes': 'The :attribute field must not be greater than :max bytes.',
      'min_digits': 'The :attribute field must have at least :min digits.',
      'multiple_of': 'The :attribute field must be a multiple of :value.',
      'present_if':
          'The :attribute field must be present when :other is :value.',
      'prohibited_if':
          'The :attribute field is prohibited when :other is :value.',
      'prohibited_unless':
          'The :attribute field is prohibited unless :other is in :values.',
      'prohibits': 'The :attribute field prohibits :other from being present.',
      'required_if_accepted':
          'The :attribute field is required when :other is accepted.',
      'missing': 'The :attribute field must be missing.',
      'missing_if':
          'The :attribute field must be missing when :other is :value.',
      'missing_unless':
          'The :attribute field must be missing unless :other is :value.',
      'missing_with':
          'The :attribute field must be missing when :values is present.',
      'missing_with_all':
          'The :attribute field must be missing when :values are present.',
      'present_unless':
          'The :attribute field must be present unless :other is :value.',
      'present_with':
          'The :attribute field must be present when :values is present.',
      'present_with_all':
          'The :attribute field must be present when :values are present.',
      'prohibited_if_accepted':
          'The :attribute field is prohibited when :other is accepted.',
      'prohibited_if_declined':
          'The :attribute field is prohibited when :other is declined.',
      'required_if_declined':
          'The :attribute field is required when :other is declined.',
      'required_array_keys':
          'The :attribute field must contain entries for: :values.',
      'contains': 'The :attribute field is missing a required value.',
      'doesnt_contain': 'The :attribute field must not contain any of the following: :values.',
      'doesnt_start_with': 'The :attribute field must not start with one of the following: :values.',
      'doesnt_end_with': 'The :attribute field must not end with one of the following: :values.',
      'in_array': 'The :attribute field must exist in :other.',
      'in_array_keys': 'The :attribute field must contain at least one of the following keys: :values.',
      'array_keys':
          'The :attribute field must only contain the following keys: :values.',
      'hex_color': 'The :attribute field must be a valid hexadecimal color.',
      'mac_address': 'The :attribute field must be a valid MAC address.',
      'any_of': 'The :attribute field is invalid.',
      'encoding': 'The :attribute field must be encoded in :encoding.',
      'base64': 'The :attribute field must be a valid Base64 string.',
      'required_with_all':
          'The :attribute field is required when :values are present.',
      'required_without_all':
          'The :attribute field is required when none of :values are present.',
      'timezone': 'The :attribute field must be a valid timezone.',
      'starts_with':
          'The :attribute field must start with one of the following: :values.',
      'ends_with':
          'The :attribute field must end with one of the following: :values.',
      'date': 'The :attribute field must be a valid date.',
      'date_format': 'The :attribute field must match the format :format.',
      'after': 'The :attribute field must be a date after :date.',
      'after_or_equal':
          'The :attribute field must be a date after or equal to :date.',
      'before': 'The :attribute field must be a date before :date.',
      'before_or_equal':
          'The :attribute field must be a date before or equal to :date.',
      'unique': 'The :attribute has already been taken.',
      'exists': 'The selected :attribute is invalid.',
      'password.letters':
          'The :attribute field must contain at least one letter.',
      'password.mixed': 'The :attribute field must contain at least one uppercase and one lowercase letter.',
      'password.numbers':
          'The :attribute field must contain at least one number.',
      'password.symbols':
          'The :attribute field must contain at least one symbol.',
      'custom': 'The :attribute field is invalid.',
    },
    'id': {
      'required': 'Kolom :attribute wajib diisi.',
      'present': 'Kolom :attribute harus ada.',
      'filled': 'Kolom :attribute harus memiliki nilai.',
      'prohibited': 'Kolom :attribute tidak diperbolehkan.',
      'accepted': 'Kolom :attribute harus diterima.',
      'accepted_if':
          'Kolom :attribute harus diterima bila :other bernilai :value.',
      'declined': 'Kolom :attribute harus ditolak.',
      'declined_if':
          'Kolom :attribute harus ditolak bila :other bernilai :value.',
      'required_if':
          'Kolom :attribute wajib diisi bila :other bernilai :value.',
      'required_unless':
          'Kolom :attribute wajib diisi kecuali :other bernilai :values.',
      'required_with': 'Kolom :attribute wajib diisi bila :values ada.',
      'required_without':
          'Kolom :attribute wajib diisi bila :values tidak ada.',
      'string': 'Kolom :attribute harus berupa teks.',
      'integer': 'Kolom :attribute harus berupa bilangan bulat.',
      'numeric': 'Kolom :attribute harus berupa angka.',
      'boolean': 'Kolom :attribute harus bernilai true atau false.',
      'array': 'Kolom :attribute harus berupa array.',
      'list': 'Kolom :attribute harus berupa daftar.',
      'map': 'Kolom :attribute harus berupa objek.',
      'email': 'Kolom :attribute harus berupa alamat email yang valid.',
      'url': 'Kolom :attribute harus berupa URL yang valid.',
      'active_url': 'Kolom :attribute harus berupa URL yang valid.',
      'current_password': 'Kata sandi salah.',
      'can': 'Kolom :attribute berisi nilai yang tidak diizinkan.',
      'dimensions':
          'Kolom :attribute memiliki dimensi gambar yang tidak valid.',
      'uuid': 'Kolom :attribute harus berupa UUID yang valid.',
      'ulid': 'Kolom :attribute harus berupa ULID yang valid.',
      'ip': 'Kolom :attribute harus berupa alamat IP yang valid.',
      'ipv4': 'Kolom :attribute harus berupa alamat IPv4 yang valid.',
      'ipv6': 'Kolom :attribute harus berupa alamat IPv6 yang valid.',
      'json': 'Kolom :attribute harus berupa string JSON yang valid.',
      'alpha': 'Kolom :attribute hanya boleh berisi huruf.',
      'alpha_num': 'Kolom :attribute hanya boleh berisi huruf dan angka.',
      'alpha_dash': 'Kolom :attribute hanya boleh berisi huruf, angka, tanda hubung, dan garis bawah.',
      'ascii': 'Kolom :attribute hanya boleh berisi karakter alfanumerik dan simbol single-byte.',
      'lowercase': 'Kolom :attribute harus huruf kecil.',
      'uppercase': 'Kolom :attribute harus huruf besar.',
      'regex': 'Format kolom :attribute tidak valid.',
      'not_regex': 'Format kolom :attribute tidak valid.',
      'min.numeric': 'Kolom :attribute minimal :min.',
      'min.string': 'Kolom :attribute minimal :min karakter.',
      'min.array': 'Kolom :attribute minimal :min item.',
      'max.numeric': 'Kolom :attribute maksimal :max.',
      'max.string': 'Kolom :attribute maksimal :max karakter.',
      'max.array': 'Kolom :attribute maksimal :max item.',
      'between.numeric': 'Kolom :attribute harus antara :min dan :max.',
      'between.string': 'Kolom :attribute harus antara :min dan :max karakter.',
      'between.array': 'Kolom :attribute harus antara :min dan :max item.',
      'size.numeric': 'Kolom :attribute harus bernilai :size.',
      'size.string': 'Kolom :attribute harus :size karakter.',
      'size.array': 'Kolom :attribute harus berisi :size item.',
      'min.file': 'Kolom :attribute minimal :min kilobyte.',
      'max.file': 'Kolom :attribute maksimal :max kilobyte.',
      'between.file': 'Kolom :attribute harus antara :min dan :max kilobyte.',
      'size.file': 'Kolom :attribute harus :size kilobyte.',
      'file': 'Kolom :attribute harus berupa file.',
      'image': 'Kolom :attribute harus berupa gambar.',
      'mimes': 'Kolom :attribute harus berupa file bertipe: :values.',
      'mimetypes': 'Kolom :attribute harus berupa file bertipe: :values.',
      'extensions':
          'Kolom :attribute harus berekstensi salah satu dari: :values.',
      'uploaded': 'Kolom :attribute gagal diunggah.',
      'digits': 'Kolom :attribute harus :digits digit.',
      'digits_between': 'Kolom :attribute harus antara :min dan :max digit.',
      'in': 'Kolom :attribute yang dipilih tidak valid.',
      'not_in': 'Kolom :attribute yang dipilih tidak valid.',
      'distinct': 'Kolom :attribute memiliki nilai duplikat.',
      'confirmed': 'Konfirmasi kolom :attribute tidak cocok.',
      'same': 'Kolom :attribute harus sama dengan :other.',
      'different': 'Kolom :attribute dan :other harus berbeda.',
      'gt.numeric': 'Kolom :attribute harus lebih besar dari :value.',
      'gt.string': 'Kolom :attribute harus lebih dari :value karakter.',
      'gt.file': 'Kolom :attribute harus lebih besar dari :value kilobyte.',
      'gt.array': 'Kolom :attribute harus memiliki lebih dari :value item.',
      'gte.numeric':
          'Kolom :attribute harus lebih besar dari atau sama dengan :value.',
      'gte.string':
          'Kolom :attribute harus sekurang-kurangnya :value karakter.',
      'gte.file': 'Kolom :attribute harus sekurang-kurangnya :value kilobyte.',
      'gte.array': 'Kolom :attribute harus memiliki :value item atau lebih.',
      'lt.numeric': 'Kolom :attribute harus lebih kecil dari :value.',
      'lt.string': 'Kolom :attribute harus kurang dari :value karakter.',
      'lt.file': 'Kolom :attribute harus lebih kecil dari :value kilobyte.',
      'lt.array': 'Kolom :attribute harus memiliki kurang dari :value item.',
      'lte.numeric':
          'Kolom :attribute harus lebih kecil dari atau sama dengan :value.',
      'lte.string': 'Kolom :attribute tidak boleh lebih dari :value karakter.',
      'lte.file': 'Kolom :attribute tidak boleh lebih dari :value kilobyte.',
      'lte.array':
          'Kolom :attribute tidak boleh memiliki lebih dari :value item.',
      'date_equals':
          'Kolom :attribute harus berupa tanggal yang sama dengan :date.',
      'decimal': 'Kolom :attribute harus memiliki :decimal angka desimal.',
      'enum': 'Kolom :attribute yang dipilih tidak valid.',
      'max_digits':
          'Kolom :attribute tidak boleh memiliki lebih dari :max digit.',
      'max_bytes': 'Kolom :attribute maksimal :max byte.',
      'min_digits':
          'Kolom :attribute harus memiliki sekurang-kurangnya :min digit.',
      'multiple_of': 'Kolom :attribute harus kelipatan dari :value.',
      'present_if': 'Kolom :attribute harus ada ketika :other bernilai :value.',
      'prohibited_if':
          'Kolom :attribute dilarang ketika :other bernilai :value.',
      'prohibited_unless':
          'Kolom :attribute dilarang kecuali :other ada di :values.',
      'prohibits': 'Kolom :attribute melarang :other untuk diisi.',
      'required_if_accepted':
          'Kolom :attribute wajib diisi ketika :other diterima.',
      'missing': 'Kolom :attribute tidak boleh ada.',
      'missing_if':
          'Kolom :attribute tidak boleh ada ketika :other bernilai :value.',
      'missing_unless':
          'Kolom :attribute tidak boleh ada kecuali :other bernilai :value.',
      'missing_with': 'Kolom :attribute tidak boleh ada ketika :values ada.',
      'missing_with_all':
          'Kolom :attribute tidak boleh ada ketika semua :values ada.',
      'present_unless':
          'Kolom :attribute harus ada kecuali :other bernilai :value.',
      'present_with': 'Kolom :attribute harus ada ketika :values ada.',
      'present_with_all':
          'Kolom :attribute harus ada ketika semua :values ada.',
      'prohibited_if_accepted':
          'Kolom :attribute dilarang ketika :other diterima.',
      'prohibited_if_declined':
          'Kolom :attribute dilarang ketika :other ditolak.',
      'required_if_declined':
          'Kolom :attribute wajib diisi ketika :other ditolak.',
      'required_array_keys':
          'Kolom :attribute harus memuat entri untuk: :values.',
      'contains': 'Kolom :attribute tidak memuat nilai yang wajib ada.',
      'doesnt_contain':
          'Kolom :attribute tidak boleh memuat salah satu dari: :values.',
      'doesnt_start_with':
          'Kolom :attribute tidak boleh diawali salah satu dari: :values.',
      'doesnt_end_with':
          'Kolom :attribute tidak boleh diakhiri salah satu dari: :values.',
      'in_array': 'Kolom :attribute harus ada di :other.',
      'in_array_keys': 'Kolom :attribute harus memuat sekurang-kurangnya satu dari kunci: :values.',
      'array_keys': 'Kolom :attribute hanya boleh memuat kunci: :values.',
      'hex_color':
          'Kolom :attribute harus berupa warna heksadesimal yang valid.',
      'mac_address': 'Kolom :attribute harus berupa alamat MAC yang valid.',
      'any_of': 'Kolom :attribute tidak valid.',
      'encoding': 'Kolom :attribute harus dikodekan dalam :encoding.',
      'base64': 'Kolom :attribute harus berupa teks Base64 yang valid.',
      'required_with_all': 'Kolom :attribute wajib diisi ketika :values ada.',
      'required_without_all': 'Kolom :attribute wajib diisi ketika tidak ada satu pun dari :values.',
      'timezone': 'Kolom :attribute harus berupa zona waktu yang valid.',
      'starts_with': 'Kolom :attribute harus diawali salah satu dari: :values.',
      'ends_with': 'Kolom :attribute harus diakhiri salah satu dari: :values.',
      'date': 'Kolom :attribute harus berupa tanggal yang valid.',
      'date_format': 'Kolom :attribute harus sesuai dengan format :format.',
      'after': 'Kolom :attribute harus tanggal setelah :date.',
      'after_or_equal':
          'Kolom :attribute harus tanggal setelah atau sama dengan :date.',
      'before': 'Kolom :attribute harus tanggal sebelum :date.',
      'before_or_equal':
          'Kolom :attribute harus tanggal sebelum atau sama dengan :date.',
      'unique': ':attribute sudah digunakan.',
      'exists': 'Kolom :attribute yang dipilih tidak valid.',
      'password.letters':
          'Kolom :attribute harus mengandung minimal satu huruf.',
      'password.mixed': 'Kolom :attribute harus mengandung minimal satu huruf besar dan satu huruf kecil.',
      'password.numbers':
          'Kolom :attribute harus mengandung minimal satu angka.',
      'password.symbols':
          'Kolom :attribute harus mengandung minimal satu simbol.',
      'custom': 'Kolom :attribute tidak valid.',
    },
  };

  /// The English messages of Laravel 8 and 9 (`The :attribute must be a
  /// string.`) where they differ from 10 to 13, used under
  /// `COMPAT_LARAVEL_VERSION` 8 or 9. Source: laravel/laravel 9.x
  /// `lang/en/validation.php` (8.x `resources/lang/en/validation.php`
  /// has the same text for every rule it knows).
  static const Map<String, String> legacyEnglish = {
    'accepted': 'The :attribute must be accepted.',
    'accepted_if': 'The :attribute must be accepted when :other is :value.',
    'declined': 'The :attribute must be declined.',
    'declined_if': 'The :attribute must be declined when :other is :value.',
    'string': 'The :attribute must be a string.',
    'integer': 'The :attribute must be an integer.',
    'numeric': 'The :attribute must be a number.',
    'array': 'The :attribute must be an array.',
    'email': 'The :attribute must be a valid email address.',
    'url': 'The :attribute must be a valid URL.',
    'uuid': 'The :attribute must be a valid UUID.',
    'ulid': 'The :attribute must be a valid ULID.',
    'ip': 'The :attribute must be a valid IP address.',
    'ipv4': 'The :attribute must be a valid IPv4 address.',
    'ipv6': 'The :attribute must be a valid IPv6 address.',
    'json': 'The :attribute must be a valid JSON string.',
    'alpha': 'The :attribute must only contain letters.',
    'alpha_num': 'The :attribute must only contain letters and numbers.',
    'alpha_dash': 'The :attribute must only contain letters, numbers, dashes and underscores.',
    'ascii': 'The :attribute must only contain single-byte alphanumeric characters and symbols.',
    'lowercase': 'The :attribute must be lowercase.',
    'uppercase': 'The :attribute must be uppercase.',
    'regex': 'The :attribute format is invalid.',
    'not_regex': 'The :attribute format is invalid.',
    'min.numeric': 'The :attribute must be at least :min.',
    'min.string': 'The :attribute must be at least :min characters.',
    'min.array': 'The :attribute must have at least :min items.',
    'max.numeric': 'The :attribute must not be greater than :max.',
    'max.string': 'The :attribute must not be greater than :max characters.',
    'max.array': 'The :attribute must not have more than :max items.',
    'between.numeric': 'The :attribute must be between :min and :max.',
    'between.string':
        'The :attribute must be between :min and :max characters.',
    'between.array': 'The :attribute must have between :min and :max items.',
    'size.numeric': 'The :attribute must be :size.',
    'size.string': 'The :attribute must be :size characters.',
    'size.array': 'The :attribute must contain :size items.',
    'min.file': 'The :attribute must be at least :min kilobytes.',
    'max.file': 'The :attribute must not be greater than :max kilobytes.',
    'between.file': 'The :attribute must be between :min and :max kilobytes.',
    'size.file': 'The :attribute must be :size kilobytes.',
    'file': 'The :attribute must be a file.',
    'image': 'The :attribute must be an image.',
    'mimes': 'The :attribute must be a file of type: :values.',
    'mimetypes': 'The :attribute must be a file of type: :values.',
    'digits': 'The :attribute must be :digits digits.',
    'digits_between': 'The :attribute must be between :min and :max digits.',
    'confirmed': 'The :attribute confirmation does not match.',
    'same': 'The :attribute and :other must match.',
    'different': 'The :attribute and :other must be different.',
    'starts_with':
        'The :attribute must start with one of the following: :values.',
    'ends_with': 'The :attribute must end with one of the following: :values.',
    'date': 'The :attribute is not a valid date.',
    'date_format': 'The :attribute does not match the format :format.',
    'after': 'The :attribute must be a date after :date.',
    'after_or_equal': 'The :attribute must be a date after or equal to :date.',
    'before': 'The :attribute must be a date before :date.',
    'before_or_equal':
        'The :attribute must be a date before or equal to :date.',
    'password.letters': 'The :attribute must contain at least one letter.',
    'password.mixed': 'The :attribute must contain at least one uppercase and one lowercase letter.',
    'password.numbers': 'The :attribute must contain at least one number.',
    'password.symbols': 'The :attribute must contain at least one symbol.',
  };

  /// Resolves [key] for [locale] (falling back to `en`, then the key itself)
  /// and substitutes `:attribute` plus every entry of [parameters].
  static String resolve(
    String key, {
    required String locale,
    required String attribute,
    Map<String, Object?> parameters = const {},
    Map<String, String> overrides = const {},
    int? laravelCompat,
  }) {
    final legacy = (laravelCompat ?? currentLaravelCompat()) <= 9;
    final template =
        overrides[key] ??
        // `lang/<locale>/validation.php`: the application's own lines.
        translationLine('validation.$key', locale: locale, fallback: false) ??
        (locale == 'en'
            ? null
            : translations[locale]?[key] ??
                  // The fallback locale's: Laravel finds `lang/en` there.
                  translationLine('validation.$key', locale: locale)) ??
        (legacy
            ? legacyEnglish[key] ??
                  translations['en']![key]?.replaceFirst(' field must', ' must')
            : null) ??
        translations['en']![key] ??
        (locale == 'en'
            ? translationLine('validation.$key', locale: locale)
            : null) ??
        (key.contains(' ') ? key : translations['en']!['custom']!);
    return _fill(template, attribute, parameters);
  }

  /// [template] with `:attribute` replaced by [attribute], then each
  /// `:name` of [parameters] by its value, in the order of the map (where
  /// two names match at the same place, `:value` and `:values`, the earlier
  /// one is replaced), each time in the text of the template only. A value
  /// put in stays as it is: text such as `:other` inside it is not a
  /// placeholder (an attribute name can hold a key of the input), and it
  /// forms none with the text next to it.
  static String _fill(
    String template,
    String attribute,
    Map<String, Object?> parameters,
  ) {
    if (parameters.isEmpty) {
      return template.replaceAll(':attribute', attribute);
    }
    // At the even indexes the text of the template that is still searched,
    // at the odd ones the values put in between, which are never searched.
    var parts = <String>[template];
    void replace(String placeholder, String value) {
      final next = <String>[];
      for (var i = 0; i < parts.length; i++) {
        if (i.isOdd) {
          next.add(parts[i]);
          continue;
        }
        // A placeholder starts with `:`, so it is never empty and the
        // split has at least one piece.
        final pieces = parts[i].split(placeholder);
        next.add(pieces.first);
        for (final piece in pieces.skip(1)) {
          next
            ..add(value)
            ..add(piece);
        }
      }
      parts = next;
    }

    replace(':attribute', attribute);
    for (final entry in parameters.entries) {
      replace(':${entry.key}', '${entry.value}');
    }
    return parts.join();
  }
}
