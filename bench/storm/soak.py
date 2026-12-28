"""What scene 5 makes of a soak: whether the last quarter is above the second
by more than the spread, and it still rises in the second half. A module of its
own, so that it can be tested without a server: python3 -I bench/storm/soak.py"""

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


def lower_quartile(values):
    return sorted(values)[(len(values) - 1) // 4]


# What stands for the values of a stretch of time: their median, but for the p99.
# The work of other machines only ever makes an answer slower, and in some hours it
# reaches half of the windows; a quarter of them it leaves alone. What makes all of our
# own answers slower raises those too. What comes in bursts does so once it is in more
# than three of four windows (README, "What it cannot show").
LEVELS = dict(p99=lower_quartile)


def line(points, level=median):
    """The slope of the line that fits the levels of ten parts of (time, value)
    best, and how far they lie apart around it: a leak must not pass for a
    spread of its own."""
    size = len(points) / BLOCKS
    parts = [points[int(i * size):int((i + 1) * size)] for i in range(BLOCKS)]
    parts = [(median([t for t, _ in p]), level([v for _, v in p])) for p in parts]
    t = sum(x for x, _ in parts) / BLOCKS
    v = sum(y for _, y in parts) / BLOCKS
    slope = sum((x - t) * (y - v) for x, y in parts) / sum((x - t) ** 2 for x, _ in parts)
    rest = [y - v - slope * (x - t) for x, y in parts]
    return slope, max(rest) - min(rest)


def judge(points, length, kind):
    """(held, second quarter, last quarter, how much more it may be, how much the
    second half rises) of the points (time, value) of a soak of `length`. The
    first quarter is the warm-up.

    It is broken when the last quarter is above the second by more than the limit
    and the line through the second half rises by more than half of it. What
    leaks at a steady rate does both: from the middle of the one quarter to that
    of the other is as long as the second half. What took a step and stays there
    is no leak, however high the step."""
    second = [p for p in points if length / 4 <= p[0] < length / 2]
    last = [p for p in points if length * 3 / 4 <= p[0] < length]
    if min(len(second), len(last)) < BLOCKS:
        raise ValueError(f'{len(second)} and {len(last)} points in the quarters: the soak was too short')
    level = LEVELS.get(kind, median)
    a, b = (level([v for _, v in q]) for q in (second, last))
    limit = max(FLOORS[kind], SHARES.get(kind, 0) * a, line(second, level)[1])
    rise = line([p for p in points if length / 2 <= p[0] < length], level)[0] * length / 2
    return b - a <= limit or rise <= limit / 2, a, b, limit, rise


# Three hours of native, 24 December 2026: the resident memory in MB, the median
# of each three minutes. One step after 80 minutes, then level. The last quarter is
# 6.7 above the second.
STEP = '''
110.3 110.1 112.2 111.5 111.5 112.0 111.1 111.3 111.0 111.4 114.4 113.9 113.0 114.1 114.3
114.2 113.9 113.4 113.6 112.9 114.3 114.0 113.5 113.7 114.9 112.6 114.2 118.2 118.5 120.7
121.7 122.2 122.6 121.7 119.7 119.7 119.9 122.4 122.2 123.2 120.7 121.1 121.9 121.9 121.8
121.5 122.7 123.0 122.4 122.4 121.0 120.9 121.4 119.6 120.6 119.4 121.0 119.0 119.7 120.3
'''

# The p99 of each ten seconds of an hour on dart:io, 28 December 2026, on a runner
# whose neighbours were at work all the time, and more in the last quarter. An hour
# later the same commit stayed below 5 ms. By the medians it went from 3.3 to 13.7.
NOISE = '''
3.8 3.5 3.7 3.6 4.1 4.1 4.5 15.9 327.4 3.4 3.4 3.2 3.3 3.8 3.5 3.3 6.2 194.1 6.9 3.4 4 15.8
204.3 34.1 56.2 25.1 23.5 135.2 37.3 53.9 23.5 3.6 2.8 7.8 6.1 218.6 4.9 3.9 3.3 5.9 6.7 3 3.8
3.1 8.1 2.9 2.9 3.4 3.1 3.8 2.9 3.8 12.6 84.7 5.1 2.8 3.6 89.4 3.1 3.4 150.5 45.5 3.1 3.8 3
15.6 3 2.9 3.1 9.6 98 131.6 80.9 246.8 36 3 3.3 3.1 3.8 3.3 2.8 4.7 3.5 3.5 3.4 42.1 61.3 138.9
4.7 28.1 78.4 3.2 3.1 43 11.9 3.2 3.5 11.3 2.9 3.7 2.9 3.2 3.4 2.7 3.2 2.8 3.4 2.9 3.3 4.9 2.6
3.6 3 2.9 3.4 3 12.3 13.8 2.8 3.6 11.4 2.7 3.9 3.3 7.9 6.8 60 95.9 79.4 3.5 6 3.1 3.1 4 4.9 5.1
3.5 2.9 3.9 3.3 3.5 2.9 2.8 2.9 3.9 3.9 3.2 2.8 3.4 3.2 3.2 2.8 3 3.4 2.8 2.9 2.7 2.8 2.9 3.2
3.3 3.3 2.8 2.8 2.8 3 3.3 4.6 3.5 3.9 3.4 3.9 6.8 3.3 3.9 3.9 3.6 203.5 15.7 3.1 33.6 226.6
103.2 3.4 65.4 104.7 3.1 111.4 4.4 6.3 3 3.4 5.6 125 79.1 3.5 10 3.9 3.7 3.6 3.9 3.4 3.7 2.6 4
4.2 2.8 5.9 15.4 16.4 79.5 86.7 17.3 550.6 10.8 2.8 2.7 3.4 3 2.9 3.2 3.2 3.4 5.6 3.2 68.4 99.6
5.2 46.5 30.5 2.9 4 14.3 3.1 3.3 3 3.7 207.5 283.6 4.8 14.7 15.6 4.6 266.6 16.6 3.3 3.5 2.9 2.8
3.1 3.3 3.8 3.3 3.1 3.8 3 2.8 15.7 17.4 12.6 19.4 13.5 5.8 105.5 11.8 5.3 3.3 3.2 2.8 4.1 3.3
2.8 4.5 14.1 3.9 42.6 10.2 2.8 3.8 16.5 21.7 3.3 2.8 242.3 16.5 2.7 3 3.2 2.8 3 3.1 2.9 3.4 3
13.3 3 3.7 85.3 48.3 85.4 20.8 6.1 504.3 1509.4 310.5 351.8 197.9 83.6 162.8 123.1 103 17.1
15.3 23.8 116.2 54.4 4.9 2.7 53 68.4 53.3 170.9 89.1 147.2 26.8 34.2 3.1 4.8 3.9 34.1 62.3 2.8
4.4 103.9 110.2 2.9 3.4 3.6 71.8 160.1 3.5 22.4 64.2 4.2 72.5 16.9 2.9 3.9 3.9 3.4 77.1 3.8 2.9
3.9 108.6 3.6 3.2 3.6 24.6 3.9
'''


def _test():
    import random
    chance = random.Random(1)
    hour = [(t, 100 + chance.uniform(-4, 4)) for t in range(0, 3600, 10)]
    held, a, b, limit, _ = judge(hour, 3600, 'memory')
    assert held and abs(a - 100) < 1 and abs(b - 100) < 1 and limit == 6, (a, b, limit)
    # A leak of 20 MB an hour: 10 between the middles of the quarters.
    held, a, b, limit, rise = judge([(t, v + t / 180) for t, v in hour], 3600, 'memory')
    assert not held and 9 < b - a < 11 and 9 < rise < 11 and limit == 6, (a, b, limit, rise)
    # 7 bytes for each of 500 requests a second is what an hour can just show.
    leak = 7 * 500 / 2 ** 20
    held, a, b, limit, rise = judge([(t, 100 + leak * t) for t in range(0, 3600, 10)], 3600, 'memory')
    assert not held and 6 < b - a < 6.1 and 5.9 < rise < 6.1, (a, b, limit, rise)
    # A step that stays is no leak: a run that was called one.
    step = [(90 + 180 * i, float(v)) for i, v in enumerate(STEP.split())]
    held, a, b, limit, rise = judge(step, 10800, 'memory')
    assert held and b - a > limit == 6 and rise < 0, (a, b, limit, rise)
    # But with a leak beside it, it is.
    assert not judge([(t, v + leak * t) for t, v in step], 10800, 'memory')[0]
    # A step in the second half still counts as rising, for the run ends before it
    # can be seen to stay; one in the first half does not.
    assert not judge([(t, v + 10 * (t > 2160)) for t, v in hour], 3600, 'memory')[0]
    assert judge([(t, v + 10 * (t > 1500)) for t, v in hour], 3600, 'memory')[0]
    # Where it goes up and down by 40 in minutes, 10 more is no finding.
    waves = [(t, v + 20 * (t // 300 % 2) + t / 180) for t, v in hour]
    held, a, b, limit, _ = judge(waves, 3600, 'memory')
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
    # Work of other machines that comes and goes is no finding, and does not hide one.
    noise = [(10 * i, float(v)) for i, v in enumerate(NOISE.split())]
    held, a, b, limit, rise = judge(noise, 3600, 'p99')
    assert held and a < 4 and b < 5, (a, b, limit, rise)
    held, a, b, limit, rise = judge([(t, v + t / 300) for t, v in noise], 3600, 'p99')
    assert not held and 6 < b - a < 8, (a, b, limit, rise)
    try:
        judge(hour[:279], 3600, 'memory')
        raise AssertionError('too short a soak was judged')
    except ValueError:
        pass
    print('all passed')


if __name__ == '__main__':
    _test()
