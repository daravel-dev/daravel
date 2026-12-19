import 'storage.dart';

/// What a write stores with a file besides its bytes: Laravel's `$options`
/// of `Storage::put($path, $contents, ['ContentType' => ...])`, Flysystem's
/// `mimetype` option.
///
/// A disk that keeps such metadata ([WriteOptionsDisk], an S3 disk of
/// `package:daravel_s3`) stores it; any other disk writes the bytes only,
/// as Flysystem's local adapter ignores a `mimetype`.
final class DiskWriteOptions {
  /// Options of one write; `null` leaves a value to the disk.
  const DiskWriteOptions({this.contentType});

  /// The `Content-Type` the file is served with. The S3 disk otherwise
  /// takes it from the path's extension.
  final String? contentType;
}

/// A [Disk] that stores [DiskWriteOptions] with a file: an S3 disk of
/// `package:daravel_s3` sends the `Content-Type` with the object.
///
/// A separate interface, so a [Disk] of an application or a package keeps
/// compiling: call these through [DiskWriteOptionsSupport] on any disk.
abstract interface class WriteOptionsDisk implements Disk {
  /// [Disk.put] of [contents], with [options].
  Future<void> putWithOptions(
    String path,
    Object contents,
    DiskWriteOptions options,
  );

  /// [Disk.putStream] of [stream], with [options].
  Future<void> putStreamWithOptions(
    String path,
    Stream<List<int>> stream,
    DiskWriteOptions options,
  );

  /// [Disk.copy] of [from] to [to], whose metadata is [options], not
  /// [from]'s.
  Future<void> copyWithOptions(
    String from,
    String to,
    DiskWriteOptions options,
  );
}

/// [WriteOptionsDisk]'s writes on any [Disk]: a disk that does not store
/// options writes the bytes with [Disk.put], [Disk.putStream] or
/// [Disk.copy].
extension DiskWriteOptionsSupport on Disk {
  /// Whether this disk is a [WriteOptionsDisk], which takes
  /// [DiskWriteOptions]. A disk that passes them on answers `true` whatever
  /// the disk behind it does with them: a `ReadThroughDisk` over a local
  /// primary takes them and the local disk writes the bytes only.
  bool get storesWriteOptions => this is WriteOptionsDisk;

  /// Writes [contents] to [path] with [options] where the disk stores
  /// them.
  Future<void> putWithOptions(
    String path,
    Object contents,
    DiskWriteOptions options,
  ) {
    final disk = this;
    return disk is WriteOptionsDisk
        ? disk.putWithOptions(path, contents, options)
        : put(path, contents);
  }

  /// Writes [stream] to [path] with [options] where the disk stores them.
  Future<void> putStreamWithOptions(
    String path,
    Stream<List<int>> stream,
    DiskWriteOptions options,
  ) {
    final disk = this;
    return disk is WriteOptionsDisk
        ? disk.putStreamWithOptions(path, stream, options)
        : putStream(path, stream);
  }

  /// Copies [from] to [to] with [options] where the disk stores them.
  Future<void> copyWithOptions(
    String from,
    String to,
    DiskWriteOptions options,
  ) {
    final disk = this;
    return disk is WriteOptionsDisk
        ? disk.copyWithOptions(from, to, options)
        : copy(from, to);
  }
}
