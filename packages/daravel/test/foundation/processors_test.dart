import 'dart:io';

import 'package:daravel/src/foundation/processors.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('processors'));
  tearDown(() => root.deleteSync(recursive: true));

  void write(String path, String contents) => File('${root.path}$path')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(contents);

  const mount =
      '36 25 0:31 / /sys/fs/cgroup ro,nosuid shared:9 - cgroup2 cgroup rw\n';

  int read({int processors = 48, bool linux = true}) => readUsableProcessors(
    processors: processors,
    root: root.path,
    linux: linux,
  );

  /// A process in [group], with [limits] as the `cpu.max` of each group.
  void process(
    String group,
    Map<String, String> limits, {
    String mountinfo = mount,
    String at = '/sys/fs/cgroup',
  }) {
    write('/proc/self/cgroup', '0::$group\n');
    write(
      '/proc/self/mountinfo',
      '22 1 8:1 / / rw - ext4 /dev/sda1 rw\n$mountinfo',
    );
    for (final MapEntry(:key, :value) in limits.entries) {
      write('$at$key/cpu.max', '$value\n');
    }
  }

  void affinity(String list) => write(
    '/proc/self/status',
    'Name:\tserver\nCpus_allowed:\tffff\nCpus_allowed_list:\t$list\n'
        'Mems_allowed_list:\t0\n',
  );

  test('without a limit, the processors of the machine', () {
    affinity('0-47');
    process('/', {'': 'max 100000'});
    expect(read(), 48);
  });

  test('nothing to read, the processors of the machine', () {
    expect(read(), 48);
    expect(read(processors: 1), 1);
  });

  group('the affinity', () {
    for (final (list, count) in [
      ('0-1', 2),
      ('0-1,4', 3),
      ('3', 1),
      ('0-3,2-5', 6),
      ('0-5,1-2', 6),
      ('0,0', 1),
    ]) {
      test('$list is $count', () {
        affinity(list);
        expect(read(), count);
      });
    }

    for (final list in [
      '',
      'x',
      '5-2',
      '0-1,x',
      '0-99999999999999999999',
      '-1',
    ]) {
      test('"$list" is ignored', () {
        affinity(list);
        expect(read(), 48);
      });
    }

    test('a wide range costs nothing and never adds processors', () {
      affinity('0-9000000000000000');
      expect(read(), 48);
    });
  });

  group('the CPU quota', () {
    for (final (max, count) in [
      ('200000 100000', 2),
      ('150000 100000', 1),
      ('199999 100000', 1),
      ('50000 100000', 1),
      ('40000 10000', 4),
      ('200000', 2),
      ('9900000 100000', 48),
    ]) {
      test('$max is $count', () {
        process('/', {'': max});
        expect(read(), count);
      });
    }

    for (final max in [
      '',
      'x 100000',
      '0 100000',
      '-5 100000',
      '200000 0',
      '200000 x',
    ]) {
      test('"$max" is ignored', () {
        process('/', {'': max});
        expect(read(), 48);
      });
    }

    test('the tightest of the group and its parents counts', () {
      process('/a/b/c', {
        '/a': '300000 100000',
        '/a/b': 'max 100000',
        '/a/b/c': '800000 100000',
      });
      expect(read(), 3);
    });

    test('a level that cannot be read does not hide its parents', () {
      process('/a/b/c', {'/a': '300000 100000', '/a/b/c': 'nonsense'});
      expect(read(), 3);
    });

    test('a mount below the root of the hierarchy', () {
      process(
        '/docker/id/app',
        {'': '200000 100000'},
        mountinfo:
            '36 25 0:31 /docker/id /sys/fs/cgroup ro - cgroup2 cgroup rw\n',
      );
      expect(read(), 2);
    });

    test('a mount of another group limits nothing', () {
      process(
        '/docker/id/app',
        {'': '400000 100000', '/app': '100000 100000'},
        mountinfo:
            '36 25 0:31 /docker/other /sys/fs/cgroup ro - cgroup2 cgroup rw\n',
      );
      expect(read(), 48);
    });

    test("only a group inside the process's own is mounted", () {
      process(
        '/docker',
        {'': '400000 100000'},
        mountinfo:
            '36 25 0:31 /docker/id /sys/fs/cgroup ro - cgroup2 cgroup rw\n',
      );
      expect(read(), 48);
    });

    test('the mount point of mountinfo, with its escapes', () {
      process(
        '/app',
        {'/app': '200000 100000'},
        mountinfo:
            r'36 25 0:31 / /mnt/c\040g rw - cgroup2 none rw'
            '\n',
        at: '/mnt/c g',
      );
      expect(read(), 2);
    });

    test('a group outside the mount limits nothing', () {
      process('/../../other', {'': '400000 100000'});
      write('/sys/other/cpu.max', '100000 100000\n');
      expect(read(), 48);
    });

    test('a mount and a group outside the root of the namespace', () {
      process(
        '/../other/app',
        {'': 'max 100000', '/app': '200000 100000'},
        mountinfo:
            '36 25 0:31 /../other /sys/fs/cgroup ro - cgroup2 cgroup rw\n',
      );
      expect(read(), 2);
    });

    test('a mount of a group around the namespace: its own limit', () {
      process('/', {
        '': '200000 100000',
      }, mountinfo: '36 25 0:31 /.. /sys/fs/cgroup ro - cgroup2 cgroup rw\n');
      expect(read(), 2);
    });

    test('a mount around the namespace that shows the way down', () {
      process('/../pod/app', {
        '': 'max 100000',
        '/pod/app': '200000 100000',
      }, mountinfo: '36 25 0:31 /.. /sys/fs/cgroup ro - cgroup2 cgroup rw\n');
      expect(read(), 2);
    });

    test('a mount around a group outside the namespace', () {
      process(
        '/../worker',
        {'': '200000 100000'},
        mountinfo: '36 25 0:31 /../.. /sys/fs/cgroup ro - cgroup2 cgroup rw\n',
      );
      expect(read(), 2);
    });

    test('a carriage return is part of the name of a group', () {
      process('/a\rb', {'/a\rb': '200000 100000'});
      expect(read(), 2);
    }, testOn: '!windows');

    test('every mount of the hierarchy is read', () {
      process(
        '/pod/app',
        {'': '400000 100000'},
        mountinfo:
            '36 25 0:31 /pod/app /sys/fs/cgroup ro - cgroup2 cgroup rw\n'
            '37 25 0:31 / /host/cgroup ro - cgroup2 cgroup rw\n',
      );
      write('/host/cgroup/pod/cpu.max', '200000 100000\n');
      expect(read(), 2);
    });

    test('cgroup v1 is not read', () {
      write('/proc/self/cgroup', '4:cpu,cpuacct:/docker/id\n');
      write(
        '/proc/self/mountinfo',
        '36 25 0:31 / /sys/fs/cgroup/cpu rw - cgroup cgroup rw,cpu\n',
      );
      expect(read(), 48);
    });
  });

  group('the memory limit', () {
    int? memory({bool linux = true}) =>
        readMemoryLimit(root: root.path, linux: linux);

    /// A process in [group], with [limits] as the `memory.max` of each.
    void limited(
      String group,
      Map<String, String> limits, {
      String? mountinfo,
    }) {
      process(group, const {}, mountinfo: mountinfo ?? mount);
      for (final MapEntry(:key, :value) in limits.entries) {
        write('/sys/fs/cgroup$key/memory.max', '$value\n');
      }
    }

    test('in bytes', () {
      limited('/', {'': '1073741824'});
      expect(memory(), 1073741824);
    });

    test('0 is a limit', () {
      limited('/', {'': '0'});
      expect(memory(), 0);
    });

    for (final value in ['max', '', 'x', '-1', '1.5', '99999999999999999999']) {
      test('"$value" limits nothing', () {
        limited('/', {'': value});
        expect(memory(), isNull);
      });
    }

    test('nothing to read limits nothing', () {
      expect(memory(), isNull);
    });

    test('the tightest of the group and its parents counts', () {
      limited('/a/b/c', {
        '/a': '2147483648',
        '/a/b': 'max',
        '/a/b/c': '4294967296',
      });
      expect(memory(), 2147483648);
    });

    test('a mount of another group limits nothing', () {
      limited(
        '/docker/id/app',
        {'': '536870912'},
        mountinfo:
            '36 25 0:31 /docker/other /sys/fs/cgroup ro - cgroup2 cgroup rw\n',
      );
      expect(memory(), isNull);
    });

    test('the CPU quota does not count, nor the memory for the processors', () {
      process('/', {'': '200000 100000'});
      write('/sys/fs/cgroup/memory.max', '536870912\n');
      expect(memory(), 536870912);
      expect(read(), 2);
    });

    test('other systems: none', () {
      limited('/', {'': '1073741824'});
      expect(memory(linux: false), isNull);
    });

    test('this process: none, or at least a byte', () {
      expect(usableMemory, anyOf(isNull, greaterThan(0)));
    });
  });

  test('a process name that is not UTF-8 hides nothing', () {
    File('${root.path}/proc/self/status')
      ..parent.createSync(recursive: true)
      ..writeAsBytesSync([
        ...'Name:\tser'.codeUnits,
        0xff,
        ...'ver\nCpus_allowed_list:\t0-1\n'.codeUnits,
      ]);
    expect(read(), 2);
  });

  test('the smaller of the affinity and the quota', () {
    affinity('0-3');
    process('/', {'': '200000 100000'});
    expect(read(), 2);
    affinity('0');
    expect(read(), 1);
  });

  test('other systems: what Dart reports', () {
    affinity('0');
    process('/', {'': '100000 100000'});
    expect(read(linux: false), 48);
  });

  test('this process has at least one, and no more than the machine', () {
    expect(usableProcessors, inInclusiveRange(1, Platform.numberOfProcessors));
  });
}
