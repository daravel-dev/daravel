import 'dart:io';

/// The errors Windows gives a delete while another handle still has a file
/// open: ERROR_ACCESS_DENIED (5) and ERROR_SHARING_VIOLATION (32), and
/// ERROR_DIR_NOT_EMPTY (145) while a file deleted under such a handle is
/// still pending delete and keeps its directory non-empty.
const _heldCodes = {5, 32, 145};

/// The longest pause between two tries: 50 ms doubled up to 3.2 s, about
/// 6.4 s of waiting in all.
const _lastPause = 3200;

/// Deletes [directory] and what is in it, for a test's teardown.
///
/// Windows refuses to delete a file another handle still has open (errno
/// 32, or 5): for a moment after a binary or a child process has exited,
/// or a virus scanner on a file just written (#742). A file deleted while
/// such a handle is open stays pending delete for that moment, and its
/// directory cannot be deleted yet (errno 145). On Windows a delete that
/// fails with one of these three is tried again after 50 ms, and after
/// twice as long each time up to 3.2 s. A directory still held after that
/// stays where it is and one line names it: what is left on a machine says
/// nothing about the test's subject. Any other error is thrown, as is any
/// error off Windows, where an open file can be deleted.
///
/// A directory that is gone already is no error.
///
/// [delete], [isWindows], [wait] and [note] stand in for
/// `Directory.deleteSync(recursive: true)`, `Platform.isWindows`,
/// `Future.delayed` and `print` in the tests of this helper.
Future<void> deleteTempDirectory(
  Directory directory, {
  void Function(Directory directory)? delete,
  bool? isWindows,
  Future<void> Function(Duration duration)? wait,
  void Function(String line)? note,
}) async {
  final windows = isWindows ?? Platform.isWindows;
  for (var pause = 50; ; pause *= 2) {
    try {
      if (directory.existsSync()) {
        (delete ?? _delete)(directory);
      }
      return;
    } on FileSystemException catch (error) {
      if (!windows || !_heldCodes.contains(error.osError?.errorCode)) {
        rethrow;
      }
      if (pause > _lastPause) {
        (note ?? print)(
          'Left the temporary directory ${directory.path}: '
          'Windows still holds a file of it ($error).',
        );
        return;
      }
    }
    await (wait ?? _wait)(Duration(milliseconds: pause));
  }
}

void _delete(Directory directory) => directory.deleteSync(recursive: true);

Future<void> _wait(Duration duration) => Future<void>.delayed(duration);
