/// Encrypts the texts of `Cast.encrypted` and `Cast.encryptedJson` at once.
///
/// The application binds its `Encrypter` (`APP_KEY`, `APP_PREVIOUS_KEYS`,
/// `APP_CIPHER`) as this. Bind another to encrypt columns with a key of
/// their own, as Laravel's `Model::encryptUsing` does.
abstract interface class StringEncrypter {
  /// [value], encrypted.
  String encryptStringSync(String value);

  /// The text of which [encryptStringSync] made [payload]; throws when it
  /// cannot be decrypted.
  String decryptStringSync(String payload);

  /// Whether there are older keys that decrypt too: a value that is set
  /// again is then saved again, with the key of now.
  bool get hasPreviousKeys;
}
