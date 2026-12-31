import 'dart:io';

import 'package:daravel/src/foundation/directory_listing.dart';

/// Says what each entry of a folder is, whose path is the argument.
Future<void> main(List<String> args) => listDirectory(Directory(args.single))
    .map(
      (entry) => switch (entry) {
        Directory() => 'directory',
        Link() => 'link',
        _ => 'file',
      },
    )
    .handleError((Object _) => stdout.writeln('error'))
    .forEach(stdout.writeln);
