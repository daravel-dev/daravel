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
  });

  group('cgroup v1', () {
    /// A container as Docker makes one on a v1 host: each hierarchy mounted
    /// from the container's own group, `/docker/id`.
    void container({
      String cpu = '/docker/id',
      String memory = '/docker/id',
      String mounted = '/docker/id',
      String unified = '',
    }) {
      write(
        '/proc/self/cgroup',
        '12:cpuset:/docker/id\n'
            '9:memory:$memory\n'
            '4:cpu,cpuacct:$cpu\n'
            '1:name=systemd:/docker/id\n'
            '$unified',
      );
      write(
        '/proc/self/mountinfo',
        '22 1 8:1 / / rw - ext4 /dev/sda1 rw\n'
            '30 25 0:26 $mounted /sys/fs/cgroup/systemd ro - cgroup cgroup '
            'rw,name=systemd\n'
            '33 25 0:29 $mounted /sys/fs/cgroup/cpu,cpuacct ro,nosuid '
            'master:14 - cgroup cgroup rw,cpu,cpuacct\n'
            '34 25 0:30 $mounted /sys/fs/cgroup/cpuset ro - cgroup cgroup '
            'rw,cpuset\n'
            '36 25 0:32 $mounted /sys/fs/cgroup/memory ro - cgroup cgroup '
            'rw,memory\n',
      );
    }

    void quota(String value, {String period = '100000', String at = ''}) {
      write('/sys/fs/cgroup/cpu,cpuacct$at/cpu.cfs_quota_us', '$value\n');
      write('/sys/fs/cgroup/cpu,cpuacct$at/cpu.cfs_period_us', '$period\n');
    }

    void limit(String value, {String at = ''}) =>
        write('/sys/fs/cgroup/memory$at/memory.limit_in_bytes', '$value\n');

    int? memory() => readMemoryLimit(root: root.path, linux: true);

    test('the quota of a container held to one processor', () {
      container();
      quota('100000');
      expect(read(processors: 16), 1);
    });

    for (final (value, period, count) in [
      ('250000', '100000', 2),
      ('40000', '10000', 4),
      ('50000', '100000', 1),
      ('-1', '100000', 48),
      ('0', '100000', 48),
      ('x', '100000', 48),
      ('200000', '0', 48),
      ('200000', '', 48),
    ]) {
      test('a quota of $value in a period of "$period" is $count', () {
        container();
        quota(value, period: period);
        expect(read(), count);
      });
    }

    test('a quota without its period limits nothing', () {
      container();
      write('/sys/fs/cgroup/cpu,cpuacct/cpu.cfs_quota_us', '200000\n');
      expect(read(), 48);
    });

    test('a process that may not read a file is not limited by it', () {
      container();
      expect(read(), 48);
      expect(memory(), isNull);
    });

    test('the memory limit of a container', () {
      container();
      limit('536870912');
      expect(memory(), 536870912);
    });

    test('the limit of a parent that is not mounted here', () {
      container();
      limit('9223372036854771712');
      String stat(int bytes) =>
          'cache 0\nrss 4096\nhierarchical_memory_limit $bytes\n'
          'hierarchical_memsw_limit 9223372036854771712\ntotal_cache 0\n';
      const file = '/sys/fs/cgroup/memory/memory.stat';
      write(file, stat(536870912));
      expect(memory(), 536870912);
      // The group's own, when it is the smaller one.
      limit('268435456');
      expect(memory(), 268435456);
      limit('9223372036854771712');
      write(file, stat(9223372036854771712));
      expect(memory(), isNull);
      write(file, 'hierarchical_memory_limit x\n');
      expect(memory(), isNull);
    });

    for (final value in [
      // What the kernel writes for no limit: the most its page counter
      // holds, with pages of 4 KiB and of 64 KiB.
      '9223372036854771712',
      '9223372036854710272',
      '-1',
      '',
      'x',
    ]) {
      test('a memory limit of "$value" is none', () {
        container();
        limit(value);
        expect(memory(), isNull);
      });
    }

    test('each hierarchy has a group of its own, and the tightest of it '
        'and its parents counts', () {
      container(cpu: '/a/b', memory: '/c/d', mounted: '/');
      quota('300000', at: '/a');
      quota('800000', at: '/a/b');
      limit('2147483648', at: '/c');
      limit('4294967296', at: '/c/d');
      // Groups of the other hierarchy: not this process's.
      quota('100000', at: '/c');
      limit('1024', at: '/a');
      expect(read(), 3);
      expect(memory(), 2147483648);
    });

    test('a mount of another group limits nothing', () {
      container(mounted: '/docker/other');
      quota('100000');
      limit('1024');
      expect(read(), 48);
      expect(memory(), isNull);
    });

    test('a hierarchy of another controller is not read', () {
      container();
      write('/sys/fs/cgroup/cpuset/cpu.cfs_quota_us', '100000\n');
      write('/sys/fs/cgroup/cpuset/cpu.cfs_period_us', '100000\n');
      write('/sys/fs/cgroup/cpuset/memory.limit_in_bytes', '1024\n');
      expect(read(), 48);
      expect(memory(), isNull);
    });

    test('next to cgroup v2 (hybrid), both are read', () {
      container(unified: '0::/docker/id\n');
      File('${root.path}/proc/self/mountinfo').writeAsStringSync(
        '31 25 0:27 /docker/id /sys/fs/cgroup/unified ro - cgroup2 cgroup '
        'rw\n',
        mode: FileMode.append,
      );
      quota('400000');
      limit('2147483648');
      expect(read(), 4);
      expect(memory(), 2147483648);
      write('/sys/fs/cgroup/unified/cpu.max', '200000 100000\n');
      write('/sys/fs/cgroup/unified/memory.max', '1073741824\n');
      expect(read(), 2);
      expect(memory(), 1073741824);
    });

    test('a colon in the name of a group', () {
      container(cpu: '/a:b', mounted: '/');
      quota('200000', at: '/a:b');
      expect(read(), 2);
    }, testOn: '!windows');
  });

  group('the usable memory', () {
    int? memory({bool linux = true}) =>
        readUsableMemory(root: root.path, linux: linux);

    /// A machine with [kib] of memory.
    void machine(Object kib) => write(
      '/proc/meminfo',
      'MemTotal:       $kib kB\nMemFree:         1024 kB\n'
          'SwapTotal:       4096 kB\n',
    );

    void limited(String value) {
      process('/', const {});
      write('/sys/fs/cgroup/memory.max', '$value\n');
    }

    test("without a limit, the machine's", () {
      machine(1003520);
      expect(memory(), 1003520 * 1024);
      limited('max');
      expect(memory(), 1003520 * 1024);
      // Not a limit: nothing kills the process at that size.
      expect(readMemoryLimit(root: root.path, linux: true), isNull);
    });

    test('the limit, when it is smaller', () {
      machine(16384256);
      limited('536870912');
      expect(memory(), 536870912);
    });

    test("the machine's, when the limit is larger", () {
      machine(1003520);
      limited('8589934592');
      expect(memory(), 1003520 * 1024);
    });

    test('a limit where the machine cannot be read', () {
      limited('536870912');
      expect(memory(), 536870912);
    });

    for (final kib in ['x', '-1', '0', '99999999999999999999']) {
      test('MemTotal of "$kib" says nothing', () {
        machine(kib);
        expect(memory(), isNull);
      });
    }

    test('nothing to read, and other systems: unknown', () {
      expect(memory(), isNull);
      machine(1003520);
      expect(memory(linux: false), isNull);
    });

    test('of this process on Linux is known', () {
      expect(usableMemory, greaterThan(0));
    }, testOn: 'linux');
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
      expect(memoryLimit, anyOf(isNull, greaterThan(0)));
    });
  });

  group('the memory in use', () {
    const mib = 1024 * 1024;

    MemoryUse? use({bool linux = true}) =>
        readMemoryUse(root: root.path, linux: linux);

    /// The group [at] under the mount point, with [current] MiB counted by
    /// the kernel, [active] and [inactive] of them page cache.
    void group(
      String at, {
      required String max,
      required int current,
      int active = 0,
      int inactive = 0,
      int slab = 0,
    }) {
      write('/sys/fs/cgroup$at/memory.max', '$max\n');
      write('/sys/fs/cgroup$at/memory.current', '${current * mib}\n');
      write(
        '/sys/fs/cgroup$at/memory.stat',
        'anon 1\nfile ${(active + inactive) * mib}\n'
            'inactive_anon 7\nactive_anon 7\n'
            'inactive_file ${inactive * mib}\nactive_file ${active * mib}\n'
            'slab_reclaimable ${slab * mib}\nslab_unreclaimable 9\n',
      );
    }

    test('leaves out what the kernel can drop: the page cache, active or '
        'not, and its own caches', () {
      process('/', const {});
      group(
        '',
        max: '${512 * mib}',
        current: 500,
        active: 150,
        inactive: 100,
        slab: 10,
      );
      expect(use(), (used: 240 * mib, limit: 512 * mib));
    });

    test('is never less than nothing: the two files are read one after the '
        'other', () {
      process('/', const {});
      group('', max: '${512 * mib}', current: 10, inactive: 11);
      expect(use(), (used: 0, limit: 512 * mib));
    });

    test('of the group closest to its limit, not of the smallest limit', () {
      process('/a/b', const {});
      group('/a', max: '${1024 * mib}', current: 900);
      group('/a/b', max: '${512 * mib}', current: 100);
      expect(use(), (used: 900 * mib, limit: 1024 * mib));
    });

    test('without a limit, or with one the machine cannot reach: nothing', () {
      process('/', const {});
      group('', max: 'max', current: 100);
      expect(use(), isNull);
      group('', max: '${2048 * mib}', current: 100);
      expect(use(), isNotNull);
      write('/proc/meminfo', 'MemTotal:       ${2048 * 1024} kB\n');
      expect(use(), isNull);
    });

    test('nothing to read, a limit of 0, and other systems: nothing', () {
      expect(use(), isNull);
      process('/', const {});
      write('/sys/fs/cgroup/memory.max', '${512 * mib}\n');
      expect(use(), isNull, reason: 'no memory.current');
      group('', max: '0', current: 1);
      expect(use(), isNull);
      group('', max: '${512 * mib}', current: 1);
      expect(use(linux: false), isNull);
    });

    test('cgroup v1', () {
      write('/proc/self/cgroup', '9:memory:/docker/id\n');
      write(
        '/proc/self/mountinfo',
        '36 25 0:32 /docker/id /sys/fs/cgroup/memory ro - cgroup cgroup '
            'rw,memory\n',
      );
      const at = '/sys/fs/cgroup/memory';
      write('$at/memory.limit_in_bytes', '${512 * mib}\n');
      write('$at/memory.usage_in_bytes', '${300 * mib}\n');
      write(
        '$at/memory.stat',
        'inactive_file 1\nhierarchical_memory_limit ${512 * mib}\n'
            'total_inactive_file ${50 * mib}\ntotal_active_file '
            '${20 * mib}\n',
      );
      expect(use(), (used: 230 * mib, limit: 512 * mib));
    });

    test('of one process: what is its own, not the files it maps', () {
      write(
        '/proc/42/status',
        'Name:\tserver\nVmRSS:\t  900 kB\nRssAnon:\t  500 kB\n'
            'RssFile:\t  300 kB\nRssShmem:\t  100 kB\n',
      );
      expect(readHeldMemory(42, root: root.path), 600 * 1024);
      expect(readHeldMemory(43, root: root.path), 0);
    });
  });

  test('a hangup stops a server, unless it was started to ignore it', () {
    void ignored(String mask) => write(
      '/proc/self/status',
      'Name:\tserver\nSigBlk:\t0000000000000000\nSigIgn:\t$mask\n'
          'SigCgt:\t0000000000000001\n',
    );
    // What the Dart VM ignores: SIGPIPE (13).
    ignored('0000000000001000');
    expect(hangupStops(root: root.path), isTrue);
    // Under `nohup`: SIGHUP (1) as well.
    ignored('0000000000001001');
    expect(hangupStops(root: root.path), isFalse);
    // With SIGINT (2) and SIGQUIT (3), as a shell starts a job behind it.
    ignored('0000000000001006');
    expect(hangupStops(root: root.path), isTrue);
    ignored('0000000000001007');
    expect(hangupStops(root: root.path), isFalse);
  });

  test('where the system does not tell, it stays as it is', () {
    expect(hangupStops(root: root.path), isFalse);
    write('/proc/self/status', 'Name:\tserver\n');
    expect(hangupStops(root: root.path), isFalse);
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
