import 'dart:io';

import 'package:daravel/src/foundation/directory_listing.dart';

/// Says what each entry of a folder is, whose path is the argument.
Future<void> main(List<String> args) async {
  await for (final entry in listDirectory(Directory(args.single))) {
    stdout.writeln(switch (entry) {
      Directory() => 'directory',
      Link() => 'link',
      _ => 'file',
    });
  }
}
