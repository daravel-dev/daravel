"""What scene 5 makes of a soak: whether the last quarter is above the second
by more than the spread. A module of its own, so that it can be tested without
a server: python3 -I bench/storm/soak.py"""

# A difference below these is never a finding, however steady the second quarter
# was: MB of resident memory, open files, connections of the database, ms. The
# p99 has half of what it was as well: another machine's work on the same
# processor comes and goes in minutes.
FLOORS = dict(memory=6, files=10, connections=2, p99=5)
SHARES = dict(p99=.5)
BLOCKS = 10


def median(values):
    ordered, n = sorted(values), len(values)
    return (ordered[(n - 1) // 2] + ordered[n // 2]) / 2


def spread(points):
    """How far the medians of ten parts of (time, value) lie apart, around the
    line that fits them best: a leak must not pass for a spread of its own."""
    size = len(points) / BLOCKS
    parts = [points[int(i * size):int((i + 1) * size)] for i in range(BLOCKS)]
    parts = [(median([t for t, _ in p]), median([v for _, v in p])) for p in parts]
    t = sum(x for x, _ in parts) / BLOCKS
    v = sum(y for _, y in parts) / BLOCKS
    slope = sum((x - t) * (y - v) for x, y in parts) / sum((x - t) ** 2 for x, _ in parts)
    rest = [y - v - slope * (x - t) for x, y in parts]
    return max(rest) - min(rest)


def judge(points, length, kind):
    """(held, second quarter, last quarter, how much more it may be) of the points
    (time, value) of a soak of `length`. The first quarter is the warm-up."""
    second = [p for p in points if length / 4 <= p[0] < length / 2]
    last = [p for p in points if length * 3 / 4 <= p[0] < length]
    if min(len(second), len(last)) < 2 * BLOCKS:
        raise ValueError(f'{len(second)} and {len(last)} points in the quarters: the soak was too short')
    a, b = (median([v for _, v in q]) for q in (second, last))
    limit = max(FLOORS[kind], SHARES.get(kind, 0) * a, spread(second))
    return b - a <= limit, a, b, limit


def _test():
    import random
    chance = random.Random(1)
    hour = [(t, 100 + chance.uniform(-4, 4)) for t in range(0, 3600, 10)]
    held, a, b, limit = judge(hour, 3600, 'memory')
    assert held and abs(a - 100) < 1 and abs(b - 100) < 1 and limit == 6, (a, b, limit)
    # A leak of 20 MB an hour: 10 between the middles of the quarters.
    held, a, b, limit = judge([(t, v + t / 180) for t, v in hour], 3600, 'memory')
    assert not held and 9 < b - a < 11 and limit == 6, (a, b, limit)
    # Where it goes up and down by 40 in minutes, 10 more is no finding.
    waves = [(t, v + 20 * (t // 300 % 2) + t / 180) for t, v in hour]
    held, a, b, limit = judge(waves, 3600, 'memory')
    assert held and limit > 15, (a, b, limit)
    # What grows in the first quarter only is no leak, nor is what falls.
    assert judge([(t, v + min(t, 800) / 10) for t, v in hour], 3600, 'memory')[0]
    assert judge([(t, v - t / 180) for t, v in hour], 3600, 'memory')[0]
    # Values far off for a moment change nothing.
    assert judge([(t, 9000 if t in (1000, 1010, 3590) else v) for t, v in hour], 3600, 'memory')[3] == 6
    # A steady line has the floor.
    assert judge([(t, 20 + (t > 2000) * 2) for t in range(0, 3600, 10)], 3600, 'connections')[0]
    assert not judge([(t, 20 + (t > 2000) * 3) for t in range(0, 3600, 10)], 3600, 'connections')[0]
    assert judge([(t, 40 + (t > 2000) * 20) for t in range(0, 3600, 10)], 3600, 'p99')[0]
    assert not judge([(t, 40 + (t > 2000) * 21) for t in range(0, 3600, 10)], 3600, 'p99')[0]
    try:
        judge(hour[:120], 3600, 'memory')
        raise AssertionError('too short a soak was judged')
    except ValueError:
        pass
    print('all passed')


if __name__ == '__main__':
    _test()
