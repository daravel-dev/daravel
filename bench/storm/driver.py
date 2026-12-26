"""The scenes of the storm. Runs inside the container of the server (storm.sh
starts it); README.md says what each promise means and why its limit is what
it is. Exit code 1 when a promise does not hold, 2 when the run is not valid."""
import argparse, base64, http.client, json, os, signal, subprocess, sys, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # python3 -I leaves it out
import soak

A = argparse.ArgumentParser()
for name, kind in dict(engines=str, scenes=str, db=str, server_cpus=str, load_cpus=str, rate=float, storms=str, faults=str, idle=int, slow=int, soak_minutes=float,
                       server_env=str, accepted_p99_ms=float, refused_p99_ms=float, memory_mb=float).items():
    A.add_argument('--' + name.replace('_', '-'), type=kind, default=None)
A = A.parse_args()
W, PORT, PROXY, BUNDLE = '/work', 8000, 8080, '/work/server/bundle/bin/server'
MAX_CONNS = 20000
promises, notes = [], []


def cpu_list(s):
    out = []
    for part in s.split(','):
        a, _, b = part.partition('-')
        out += range(int(a), int(b or a) + 1)
    return out


ISOLATES = len(cpu_list(A.server_cpus))


def say(*a):
    print(time.strftime('%H:%M:%S'), *a, flush=True)


def promise(scene, text, held, measured):
    promises.append(dict(engine=engine, scene=scene, promise=text, held=bool(held), measured=measured))
    say('  ' + ('held  ' if held else 'BROKEN'), f'{scene}: {text}: {measured}')


def note(scene, text):
    notes.append(dict(engine=engine, scene=scene, note=text))
    say('   note ', f'{scene}: {text}')


# ---- the two servers behind the application, asked of storm.sh ----------------
asked = 0


def ask(what):
    global asked
    asked += 1
    base = f'{W}/ctl/{asked}'
    with open(base + '.part', 'w') as f:
        f.write(what + '\n')
    os.rename(base + '.part', base + '.req')
    while not os.path.exists(base + '.out'):
        time.sleep(.02)
    with open(base + '.out') as f:
        out = f.read()
    if 'failed' in out or 'unknown request' in out:
        raise RuntimeError(f'{what}: {out}')
    return out


# ---- the server ---------------------------------------------------------------
def settings(**env):
    """The environment of the server, as a production .env would set it."""
    e = dict(PATH=os.environ['PATH'], HOME='/tmp', APP_ENV='production', APP_NAME='Storm', APP_HOST='127.0.0.1', APP_PORT=str(PORT),
             APP_KEY='base64:' + base64.b64encode(b'storm-key-of-32-bytes-0123456789').decode(), APP_ISOLATES=str(ISOLATES),
             DARAVEL_ENGINE=engine, LOG_LEVEL='info', AUTH_GUARD='web', HTTP_ACCESS_LOG='false', HTTP_CANCEL_ON_TIMEOUT='enforce',
             DB_CONNECTION=A.db, DB_HOST='127.0.0.1', DB_PORT='5432' if A.db == 'pgsql' else '3306', DB_DATABASE='storm',
             DB_USERNAME='postgres' if A.db == 'pgsql' else 'root', DB_PASSWORD='secret', REDIS_HOST='127.0.0.1',
             CACHE_STORE='redis', CACHE_LIMITER='redis', SESSION_DRIVER='redis', QUEUE_CONNECTION='database', SERVER_EMBED_QUEUE='true')
    # The load signs in once, before the first scene: 60 and 120 minutes as the
    # framework has them, and as much longer as a soak lasts.
    e.update(JWT_TTL=str(60 + int(A.soak_minutes)), SESSION_LIFETIME=str(120 + int(A.soak_minutes)))
    e.update(x.split('=', 1) for x in (A.server_env or '').split())
    e.update(env)
    return e


servers = []


class Server:
    generation = 0

    def __init__(self, **env):
        Server.generation += 1
        self.port, self.log = PORT, f'{W}/results/{engine}-server-{Server.generation}.log'
        self.p = subprocess.Popen(['taskset', '-c', A.server_cpus, BUNDLE], cwd=f'{W}/run', env=settings(**env), stdout=open(self.log, 'w'), stderr=subprocess.STDOUT)
        self.pid, self.samples, self.sampling = self.p.pid, [], True
        servers.append(self.p)
        threading.Thread(target=self._sample, daemon=True).start()

    def text(self):
        with open(self.log, errors='replace') as f:
            return f.read()

    def ready(self, limit=40):
        end = time.time() + limit
        while time.time() < end:
            if self.p.poll() is not None:
                raise RuntimeError('the server ended: ' + self.text()[-2000:])
            if get('/up/ready', self.port, 2)[0] == 200:
                return self
            time.sleep(.1)
        raise RuntimeError('the server is not ready: ' + self.text()[-2000:])

    def _sample(self):
        while self.sampling and self.p.poll() is None:
            s = self.look()
            if s:
                self.samples.append(s)
            time.sleep(.5)

    def look(self):
        """(time, resident MB, open files, its connections among them)"""
        try:
            with open(f'/proc/{self.pid}/status') as f:
                rss = next(int(x.split()[1]) for x in f if x.startswith('VmRSS')) / 1024
            fds = os.listdir(f'/proc/{self.pid}/fd')
            return (time.time(), rss, len(fds))
        except (OSError, StopIteration):
            return None

    def peak(self, since=0):
        return max((s[1] for s in self.samples if s[0] >= since), default=0)

    def stop(self, limit=45):
        self.p.send_signal(signal.SIGTERM)
        t = time.time()
        try:
            self.p.wait(limit)
        except subprocess.TimeoutExpired:
            self.p.kill()
            self.p.wait()
            note('stop', f'the server did not end within {limit} s of SIGTERM and was killed')
        self.sampling = False
        return self.p.returncode, time.time() - t


def get(path, port=PORT, timeout=5, method='GET', body=None, headers=None):
    c = http.client.HTTPConnection('127.0.0.1', port, timeout=timeout)
    try:
        c.request(method, path, body=body, headers=headers or {})
        r = c.getresponse()
        return r.status, r.read().decode(errors='replace'), r
    except (OSError, http.client.HTTPException) as e:
        return 0, repr(e), None
    finally:
        c.close()


class Health:
    """Asks /up and /up/ready every 200 ms, as a load balancer would."""

    def __init__(self):
        self.seen, self.on = [], True
        self.t = [threading.Thread(target=self._ask, args=(p,), daemon=True) for p in ('/up', '/up/ready')]
        [t.start() for t in self.t]

    def _ask(self, path):
        while self.on:
            t = time.time()
            status = get(path, timeout=10)[0]
            self.seen.append((t, path, status, time.time() - t))
            time.sleep(.2)

    def end(self):
        self.on = False
        [t.join() for t in self.t]

    def of(self, path, a, b):
        return [(t, s, d) for t, p, s, d in self.seen if p == path and a <= t < b]


# ---- the load -------------------------------------------------------------------
KEY = '@K@' + '0' * 13                      # the tool puts a number of 16 digits here
MIX = dict(read=45, me_session=10, me_jwt=10, page=10, write=17, upload=3, job=4, login=.05, login_jwt=.05)
ledgers, runs = [], 0


def sign_in():
    """Sessions and tokens for the load, as twenty users would hold them."""
    cookies, tokens = [], []
    for i in range(1, 21):
        body = json.dumps(dict(email=f'user{i}@storm.test', password='storm-password'))
        h = {'content-type': 'application/json', 'accept': 'application/json'}
        s, text, r = get('/login', method='POST', body=body, headers=h, timeout=30)
        assert s == 204, (s, text)
        cookies.append('; '.join(v.split(';')[0] for k, v in r.getheaders() if k.lower() == 'set-cookie'))
        s, text, _ = get('/api/login', method='POST', body=body, headers=h, timeout=30)
        assert s == 200, (s, text)
        tokens.append(json.loads(text)['token'])
    return cookies, tokens


def write_requests():
    cookies, tokens = sign_in()
    d = f'{W}/spec-{engine}'
    os.makedirs(d, exist_ok=True)
    common = 'host: storm.test\r\naccept: application/json\r\nuser-agent: storm\r\n'

    def put(name, line, heads, body=b''):
        n = f'content-length: {len(body)}\r\n' if body else ''
        with open(f'{d}/{name}.head', 'w') as f:
            f.write(''.join(f'{line} HTTP/1.1\r\n{common}{h}{n}\r\n' for h in heads))
        with open(f'{d}/{name}.body', 'wb') as f:
            f.write(body)
        return f'{d}/{name}.head', f'{d}/{name}.body' if body else '-'
    js = 'content-type: application/json\r\n'
    jwt = [f'authorization: Bearer {t}\r\n' for t in tokens]
    login = json.dumps(dict(email='user1@storm.test', password='storm-password')).encode()
    file = (f'--storm\r\ncontent-disposition: form-data; name="file"; filename="{KEY}.bin"\r\ncontent-type: application/octet-stream\r\n\r\n'
            ).encode() + bytes(range(1, 251)) * 262 + b'\r\n--storm--\r\n'
    return dict(
        read=put('read', 'GET /api/notes/7', ['']), page=put('page', 'GET /api/notes', ['']),
        me_session=put('me_session', 'GET /me', [f'cookie: {c}\r\n' for c in cookies]), me_jwt=put('me_jwt', 'GET /api/me', jwt),
        write=put('write', 'POST /api/entries', [js + t for t in jwt], f'{{"k":{KEY},"body":"a line of text that somebody wrote"}}'.encode()),
        upload=put('upload', 'POST /api/uploads', ['content-type: multipart/form-data; boundary=storm\r\n' + t for t in jwt], file),
        job=put('job', 'POST /api/jobs', [js + t for t in jwt], f'{{"k":{KEY}}}'.encode()),
        login=put('login', 'POST /login', [js], login), login_jwt=put('login_jwt', 'POST /api/login', [js], login))


KEYED = {'write', 'upload', 'job'}


def overflows():
    """Connections the kernel dropped because a listen queue in here was full."""
    with open('/proc/net/netstat') as f:
        names, values = [x.split() for x in f if x.startswith('TcpExt')]
    return int(values[names.index('ListenOverflows')])


def served():
    """Connections open on both sides at the port of the server."""
    with open('/proc/net/tcp') as f:
        return sum(x.split()[1].endswith(f':{PORT:04X}') and x.split()[3] == '01' for x in f)


class Load:
    def __init__(self, seconds, rate=0, conns=MAX_CONNS, timeout=15, mix=MIX, port=PORT):
        global runs
        runs += 1
        self.name = f'{W}/results/{engine}-load-{runs}'
        ledgers.append(self.name + '.ledger')
        lines = [f'port {port}', f'conns {conns}', f'rate {rate}', f'duration {seconds}', f'timeout {timeout}', 'sources 8',
                 f'key0 {(1000000 + int(time.time()) % 1000000 + runs) * 10**9}', f'ledger {self.name}.ledger']
        lines += [f'req {k} {w / sum(mix.values())} {requests[k][0]} {requests[k][1]} {int(k in KEYED)}' for k, w in mix.items()]
        with open(self.name + '.spec', 'w') as f:
            f.write('\n'.join(lines) + '\n')
        self.began, self.rate, self.dropped = time.time(), rate, overflows()
        self.p = subprocess.Popen(['taskset', '-c', A.load_cpus, f'{W}/storm', 'load', self.name + '.spec'], stdout=subprocess.PIPE, text=True)

    def end(self, late_counts=True):
        out = self.p.communicate()[0]
        assert self.p.returncode == 0, 'the load generator failed'
        r = json.loads(out)
        r['good'] = r['ok'] / r['seconds']
        r['listen_overflows'] = overflows() - self.dropped
        # Not an answer at all, or one that is no refusal of the documented kind.
        r['lost'] = r['cut_fresh'] + r['cut_reused'] + r['timeout'] + r['garbled'] + r['connect_failed']
        r['other'] = r['lost'] + r['http_4xx'] + r['http_5xx'] + r['shed_without_retry_after']
        with open(self.name + '.json', 'w') as f:
            json.dump(r, f)
        # `generator_full` of connect_failed found MAX_CONNS clients waiting
        # already: that is the server's queue, and counts as no answer.
        if self.rate and late_counts and r['sent_late_ms'] > 250:
            invalid.append(f'{os.path.basename(self.name)}: the generator sent up to {r["sent_late_ms"]} ms late')
            note('generator', invalid[-1])
        return r


def load(*a, **k):
    return Load(*a, **k).end()


def ms(r, q='p99', of='accepted'):
    return r[of][q] or 0


def brief(r):
    odd = {k: r[k] for k in ('shed_without_retry_after', 'http_4xx', 'http_5xx', 'connect_failed', 'cut_fresh', 'cut_reused', 'timeout', 'garbled') if r[k]}
    return (f'{r["good"]:.0f} good/s, p50 {ms(r, "p50")} p99 {ms(r)} max {ms(r, "max")} ms; {r["shed"]} refused, p99 {ms(r, of="refused")} ms'
            + (f'; {odd}' if odd else '') + (f' ({r["generator_full"]} of them found {MAX_CONNS} clients waiting already)' if r['generator_full'] else '') + (f'; listen queue overflowed {r["listen_overflows"]} times' if r['listen_overflows'] else ''))


def by_kind(r):
    return ', '.join(f'{k} {v["p99"]:.0f}' for k, v in r['kinds'].items() if v['n'])


def as_before(before, after):
    """p50 within 1.25 times + 2 ms, p99 within 1.5 times + 20 ms, nothing refused."""
    return (ms(after, 'p50') <= 1.25 * ms(before, 'p50') + 2 and ms(after) <= 1.5 * ms(before) + 20
            and after['shed'] + after['other'] == 0)


# ---- scene 6: every write once -------------------------------------------------
def check_writes(scene):
    end = time.time() + 120
    left = -1
    while time.time() < end:
        left = int(ask('count jobs').split()[0])
        if left == 0:
            break
        time.sleep(1)
    time.sleep(1)
    rows = {}
    for table in ('entries', 'job_runs'):
        rows[table] = {int(k): int(n) for k, n in (x.split() for x in ask('rows ' + table).splitlines())}
    count = dict(answered=0, missing=0, twice=0, refused=0, refused_but_written=0, unknown=0, unknown_and_written=0)
    jobs = dict(count)
    shed_written, example = 0, []
    for path in ledgers:
        with open(path) as f:
            for line in f:
                k, kind, outcome, status = line.split()
                n = rows['job_runs' if kind == 'job' else 'entries'].get(int(k), 0)
                c = jobs if kind == 'job' else count
                c['twice'] += n > 1
                if outcome == 'A':
                    c['answered'] += 1
                    c['missing'] += n == 0
                    if n != 1 and len(example) < 5:
                        example.append(f'{kind} {k}: {n} rows')
                elif outcome == 'R':
                    c['refused'] += 1
                    c['refused_but_written'] += n > 0
                else:
                    c['unknown'] += 1
                    c['unknown_and_written'] += n > 0
    ledgers.clear()
    promise(scene + '/6', 'every write answered with success is in the database exactly once', count['missing'] + count['twice'] == 0,
            f'{count["answered"]} answered, {count["missing"]} missing, {count["twice"]} twice' + (f' ({example})' if example else ''))
    promise(scene + '/6', 'every job answered with success ran', jobs['missing'] == 0 and left == 0,
            f'{jobs["answered"]} answered, {jobs["missing"]} missing, {jobs["twice"]} ran twice (a queue may), {left} left in the queue')
    note(scene + '/6', f'answered with an error: {count["refused"]} writes, {count["refused_but_written"]} of them in the database all the same; '
         f'without an answer: {count["unknown"]}, {count["unknown_and_written"]} in the database')


# ---- scene 1 --------------------------------------------------------------------
def capacity():
    """What the server can do with this mix: 64 clients that never pause."""
    load(5, conns=64)
    r = load(10, conns=64)
    say('capacity', brief(r))
    return r['good']


def scene1():
    global cap
    s = Server().ready()
    cap = A.rate or capacity()
    before = load(15, .5 * cap)
    say('half', brief(before))
    best, at = cap, {}
    for x in map(int, A.storms.split(',')):
        t = time.time()
        r = at[x] = load(20, x * cap)
        best = max(best, r['good'])
        r['memory'] = s.peak(t)
        say(f'{x}x', brief(r), f'{r["memory"]:.0f} MB')
        note('1', f'{x}x ({x * cap:.0f}/s): {brief(r)}; {r["memory"]:.0f} MB; p99 by kind, ms: {by_kind(r)}')
        if x >= 5:
            load(10, .5 * cap)
            r['after'] = load(15, .5 * cap)
            say('after', brief(r['after']))
    for x, r in at.items():
        if x == 1:
            continue
        if x >= 5:
            promise('1', f'{x}x: at least 80 % of the best throughput goes on as good answers', r['good'] >= .8 * best,
                    f'{r["good"]:.0f} of {best:.0f}/s, {100 * r["good"] / best:.0f} %')
        promise('1', f'{x}x: the rest is refused with 503 and Retry-After, nothing else happens to it', r['other'] == 0, f'{r["shed"]} refused, {r["other"]} other: {brief(r)}')
        promise('1', f'{x}x: the refusals are quick (p99 under {A.refused_p99_ms:.0f} ms)', ms(r, of='refused') <= A.refused_p99_ms, f'{ms(r, of="refused")} ms')
        promise('1', f'{x}x: p99 of the accepted under {A.accepted_p99_ms:.0f} ms', ms(r) <= A.accepted_p99_ms, f'{ms(r)} ms')
        promise('1', f'{x}x: memory under {A.memory_mb:.0f} MB', r['memory'] <= A.memory_mb, f'{r["memory"]:.0f} MB')
        if x >= 5:
            promise('1', f'10 s after {x}x the latency is as before', as_before(before, r['after']), f'before {brief(before)}, after {brief(r["after"])}')
    s.stop()
    s2 = Server().ready()               # the queue worker needs a server to empty the queue
    check_writes('1')
    s2.stop()


def scene_rate():
    global cap
    if not cap:
        cap = A.rate or capacity()
    return .5 * cap


# ---- scene 3 --------------------------------------------------------------------
def fault(scene, begin, end, server, lasts=20, tells=True):
    rate = scene_rate()
    before = load(10, rate)
    pid, health = server.pid, Health()
    l = Load(10 + lasts + 10, rate, timeout=45)
    time.sleep(10)
    begin()
    a = time.time()
    time.sleep(lasts)
    b0 = time.time()
    end()
    b = time.time()
    r = l.end()
    back = next((t for t, s, _ in health.of('/up/ready', b0, 1e12) if s == 200), None)
    time.sleep(5)
    after = load(15, rate)
    health.end()
    note(scene, f'during the 40 s: {brief(r)}; statuses {r["status"]}')
    longest = max(ms(r, 'max'), ms(r, 'max', 'refused'))
    promise(scene, 'no hang: every request is answered, none after more than 32 s', r['lost'] == 0 and longest <= 32000, f'{r["lost"]} without an answer, longest {longest / 1e3:.1f} s')
    during = health.of('/up/ready', a + 3, b0)
    told = sum(s != 200 for _, s, _ in during)
    if tells:
        promise(scene, '/up/ready says no from 3 s into the fault to its end', during and told == len(during), f'{told} of {len(during)} answers were not 200, statuses {sorted({s for _, s, _ in during})}')
    else:
        note(scene, f'/up/ready: {told} of {len(during)} answers were not 200')
    up = health.of('/up', a, b0)
    promise(scene, '/up says yes all the time (the process lives)', all(s == 200 for _, s, _ in up), f'{sum(s != 200 for _, s, _ in up)} of {len(up)} answers were not 200, slowest {max(d for _, _, d in up) * 1e3:.0f} ms')
    promise(scene, '/up/ready says yes again within 5 s', back is not None and back - b <= 5, 'never' if back is None else f'{max(0, back - b):.1f} s')
    promise(scene, '5 s after the load everything is as before, without a restart', as_before(before, after) and server.p.poll() is None and server.pid == pid, f'before {brief(before)}, after {brief(after)}')


FAULTS = {
    'db-stopped': ('3 database stopped', 'stop db', 'start db'),
    'db-frozen': ('3 database frozen', 'pause db', 'unpause db'),
    'redis-stopped': ('3 redis stopped', 'stop redis', 'start redis'),
    'redis-frozen': ('3 redis frozen', 'pause redis', 'unpause redis'),
}


def scene3():
    wanted = A.faults.split(',')
    if any(f != 'db-slow' for f in wanted):
        s = Server().ready()
        scene_rate()
        for f in wanted:
            if f in FAULTS:
                name, begin, end = FAULTS[f]
                say(name[2:])
                fault(name, lambda: ask(begin), lambda: ask(end), server=s)
                check_writes(name)
        s.stop()
    if 'db-slow' in wanted:
        database_slow()


def database_slow():
    say('database slow')
    real = 5432 if A.db == 'pgsql' else 3306
    proxy = subprocess.Popen(['taskset', '-c', A.load_cpus, f'{W}/storm', 'proxy', '7000', '127.0.0.1', str(real)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)
    proxy.stdout.readline()

    def delay(n):
        proxy.stdin.write(f'delay {n}\n')
        proxy.stdout.readline()
    s = Server(DB_PORT='7000').ready()
    fault('3 database slow', lambda: delay(500), lambda: delay(0), server=s, tells=False)
    check_writes('3 database slow')
    s.stop()
    proxy.stdin.close()
    proxy.wait()


# ---- scene 4 --------------------------------------------------------------------
def scene4():
    s = Server(STORM_KILL_ROUTE='true').ready()
    rate = scene_rate()
    before = load(10, rate)
    l = Load(30, rate)
    time.sleep(10)
    t = time.time()
    get('/api/kill-isolate', method='POST', body='', timeout=1)
    # Where the engine cannot replace an isolate the server ends, and its
    # service manager starts it again: systemd with RestartSec=2 here.
    restarted = None
    while time.time() - t < 18:
        if s.p.poll() is not None:
            restarted = f'the server ended with exit code {s.p.returncode} after {time.time() - t:.1f} s and was started again after 2 s'
            time.sleep(2)
            s = Server(STORM_KILL_ROUTE='true')
            break
        time.sleep(.05)
    r = l.end()
    s.ready()
    note('4 isolate killed', restarted or 'the server replaced the isolate itself')
    promise('4 isolate killed', 'no accepted request is lost', r['lost'] == 0 and r['http_5xx'] == 0, brief(r))
    after = load(10, rate)
    promise('4 isolate killed', 'afterwards everything is as before', as_before(before, after), f'before {brief(before)}, after {brief(after)}')
    check_writes('4 isolate killed')

    say('a new process takes over the port')
    l = Load(30, rate)
    time.sleep(8)
    new = Server(STORM_KILL_ROUTE='true')
    while 'listening on http' not in new.text() and new.p.poll() is None and time.time() - l.began < 20:
        time.sleep(.05)
    listening = 'listening on http' in new.text()
    time.sleep(2)
    code, took = s.stop()
    said = 'listened on the same port' if listening else 'COULD NOT listen beside the old one (' + new.text().strip().splitlines()[-1] + '), so it was started again when that had ended'
    if not listening:
        new.p.kill()
        new.p.wait()
        new = Server(STORM_KILL_ROUTE='true')
    r = l.end()
    note('4 handover', f'the new process {said}; the old one ended with {code} after {took:.1f} s')
    promise('4 handover', 'the new process can listen beside the old one', listening, 'yes' if listening else 'no')
    promise('4 handover', 'no accepted request is lost', r['lost'] == 0 and r['http_5xx'] == 0, brief(r))
    promise('4 handover', 'the old process ends by itself with exit code 0', code == 0, f'{code}, {took:.1f} s')
    new.ready()
    check_writes('4 handover')
    new.stop()

    say('a swap of releases behind a proxy')
    s = Server(APP_PROCESSES='2', APP_ISOLATES=str(max(1, ISOLATES // 2)), SHUTDOWN_DRAIN_DELAY='2s').ready()
    end = time.time() + 20
    while get('/up/ready', PROXY)[0] != 200 and time.time() < end:
        time.sleep(.2)
    time.sleep(2)
    before = load(10, rate, port=PROXY)
    l = Load(30, rate, port=PROXY)
    time.sleep(8)
    s.p.send_signal(signal.SIGHUP)
    r = l.end()
    note('4 swap', 'the supervisor: ' + ' / '.join(x[11:19] + x[27:160] for x in s.text().splitlines() if 'wap' in x))
    promise('4 swap', 'no accepted request is lost behind HAProxy when SIGHUP swaps the processes', r['lost'] == 0 and r['http_5xx'] == 0 and r['shed_without_retry_after'] == 0, brief(r))
    promise('4 swap', 'the swap is done', s.p.poll() is None and any(get('/up/ready', p, 2)[0] == 200 for p in (8002, 8003)), f'ready ports {[p for p in range(8000, 8004) if get("/up/ready", p, 2)[0] == 200]}')
    after = load(10, rate, port=PROXY)
    promise('4 swap', 'afterwards everything is as before', as_before(before, after), f'before {brief(before)}, after {brief(after)}')
    check_writes('4 swap')
    s.stop()


def scene7():
    """Scene 4's handover alone, twelve times: one event says little."""
    s = Server().ready()
    rate = scene_rate()
    for n in range(12):
        l = Load(9, rate)
        time.sleep(1)
        new = Server()
        while 'listening on http' not in new.text() and new.p.poll() is None and time.time() - l.began < 8:
            time.sleep(.05)
        time.sleep(1)
        code, took = s.stop()
        r = l.end()
        note('7', f'handover {n}: lost {r["lost"]}, 5xx {r["http_5xx"]}, code {code}, {took:.2f} s, load {open("/proc/loadavg").read().split()[0]}; {brief(r)}')
        s = new
    s.stop()


def scene8():
    """A stop under load with nobody to take over, twelve times: what is cut
    was accepted, what is refused came while nothing listened."""
    s = Server().ready()
    rate = scene_rate()
    cut = 0
    for n in range(12):
        l = Load(6, rate)
        time.sleep(2)
        code, took = s.stop()
        new = Server()
        r = l.end()
        cut += r['cut_fresh'] + r['cut_reused']
        note('8', f'stop {n}: cut fresh {r["cut_fresh"]}, reused {r["cut_reused"]}, timeout {r["timeout"]}, garbled {r["garbled"]}, 5xx {r["http_5xx"]}, refused while nobody listened {r["connect_failed"]}; code {code}, {took:.2f} s, load {open("/proc/loadavg").read().split()[0]}')
        s = new.ready()
    note('8', f'cut in all: {cut}')
    s.stop()


def scene9():
    """Scene 4's swap behind the proxy alone, five times."""
    s = Server(APP_PROCESSES='2', APP_ISOLATES=str(max(1, ISOLATES // 2)), SHUTDOWN_DRAIN_DELAY='2s').ready()
    time.sleep(3)
    rate = scene_rate()
    for n in range(5):
        l = Load(14, rate, port=PROXY)
        time.sleep(4)
        s.p.send_signal(signal.SIGHUP)
        r = l.end()
        note('9', f'swap {n} at {time.strftime("%H:%M:%S", time.gmtime(l.began + 4))}: lost {r["lost"]}, 5xx {r["http_5xx"]}, 503 without Retry-After {r["shed_without_retry_after"]}, p99 {ms(r)} ms, load {open("/proc/loadavg").read().split()[0]}')
        time.sleep(3)
    s.stop()


# ---- scene 2 --------------------------------------------------------------------
def scene2():
    s = Server().ready()
    rate = scene_rate()
    before = load(15, rate)
    base = s.look()
    n = A.idle
    ws = n // 2 if engine == 'io' else 0
    if not ws:
        r = get('/api/echo', headers={'connection': 'Upgrade', 'upgrade': 'websocket', 'sec-websocket-version': '13', 'sec-websocket-key': 'dGhlIHNhbXBsZSBub25jZQ=='})
        note('2', f'WebSockets are not served on this engine: the handshake is answered {r[0]} (documented); all {n:,} are idle HTTP connections')

    def tool(verb, name, **k):
        path = f'{W}/results/{engine}-{name}.spec'
        with open(path, 'w') as f:
            f.write('\n'.join(f'{a} {b}' for a, b in dict(port=PORT, sources=8, **k).items()) + '\n')
        return subprocess.Popen(['taskset', '-c', A.load_cpus, f'{W}/storm', verb, path], stdout=subprocess.PIPE, text=True)
    held = tool('hold', 'hold', count=n, ws=ws, alive=n - ws, rate=1000, duration=35)
    opened = json.loads(held.stdout.readline())
    look = s.look()
    note('2', f'{n:,} opened in {opened["seconds"]} s: {opened}; memory {base[1]:.0f} -> {look[1]:.0f} MB, open files {base[2]} -> {look[2]}')
    slow = tool('slow', 'slow', count=A.slow, duration=25)
    time.sleep(2)
    t = time.time()
    during = load(20, rate)
    slow = json.loads(slow.communicate()[0])
    end = json.loads(held.communicate()[0].splitlines()[-1])
    promise('2', f'all {n:,} connections are open after 35 s', end['held'] == n, str(end))
    if ws:
        promise('2', 'every WebSocket still echoes', end['echoed'] == ws, f'{end["echoed"]} of {ws} in {end["echo_ms"]} ms')
    promise('2', 'normal traffic beside them is as before', as_before(before, during), f'before {brief(before)}, beside them {brief(during)}')
    promise('2', f'memory under {A.memory_mb:.0f} MB', s.peak(t - 10) <= A.memory_mb, f'{s.peak(t - 10):.0f} MB')
    note('2', f'{A.slow} slow readers and {A.slow} slow senders: {slow}')
    time.sleep(10)
    gone = s.look()
    promise('2', 'the files are closed again 10 s later', gone[2] <= base[2] + 50, f'{base[2]} before, {gone[2]} after')
    check_writes('2')
    s.stop()


# ---- scene 5 --------------------------------------------------------------------
def scene5():
    s = Server().ready()
    rate = scene_rate()
    minutes = A.soak_minutes
    load(20, rate)
    seconds = 60 * minutes
    every = min(10, seconds / 120)
    l, rows = Load(seconds, rate, conns=2000), []
    while l.p.poll() is None and time.time() - l.began < seconds:
        x = s.look()
        if not x:
            break
        # Without the connections of the load: how many it opens is its own doing,
        # and more when the machine stops for a moment.
        rows.append((x[0] - l.began, x[1], x[2] - served(), int(ask('count connections').split()[0])))
        time.sleep(every)
    # A machine that stops for a moment within an hour does not make the hour
    # void: such a moment is in the p99 of ten seconds.
    r = l.end(late_counts=False)
    if s.p.poll() is not None:
        raise RuntimeError('the server ended during the soak: ' + s.text()[-2000:])
    # [good, refused, other, p50, p99] of each step, by when a request was due.
    p99 = [(i * r['step'], x[4]) for i, x in enumerate(r['timeline']) if x[0]]
    with open(f'{W}/results/{engine}-soak.json', 'w') as f:
        json.dump(dict(seconds=seconds, rate=rate, rows=rows, p99=p99), f)
    say(brief(r))

    def tenths(points):
        parts = [[v for t, v in points if i <= t / seconds * 10 < i + 1] for i in range(10)]
        return ' '.join(f'{soak.median(p):.0f}' if p else '-' for p in parts)
    note('5', f'{minutes:.0f} minutes at {rate:.0f}/s: {brief(r)}; requests were sent up to {r["sent_late_ms"]:.0f} ms late')
    for kind, name, unit, points in (
            ('memory', 'resident memory', ' MB', [(x[0], x[1]) for x in rows]),
            ('files', 'open files but for the connections it serves', '', [(x[0], x[2]) for x in rows]),
            ('connections', 'connections of the database', '', [(x[0], x[3]) for x in rows]),
            ('p99', f'p99 of {r["step"]} s', ' ms', p99)):
        note('5', f'{name} by tenth{"," + unit if unit else ""}: {tenths(points)}')
        held, a, b, limit, rise = soak.judge(points, seconds, kind)
        promise('5', f'{name}: the last quarter is not above the second by more than the spread, or it rises no more', held,
                f'{a:.1f} -> {b:.1f}{unit}, {b - a:+.1f} of {limit:.1f}; the second half {rise:+.1f} of {limit / 2:.1f}')
    promise('5', 'every request is answered, at most one of a thousand with a refusal', r['other'] == 0 and r['shed'] <= r['sent'] / 1000, brief(r))
    check_writes('5')
    s.stop()


# ---- the run ----------------------------------------------------------------------
def beside():
    """How busy the cores of this run are before it starts, and the machine."""
    def read():
        with open('/proc/stat') as f:
            return {int(x.split()[0][3:]): list(map(int, x.split()[1:9])) for x in f if x.startswith('cpu') and x[3].isdigit()}
    a = read()
    time.sleep(3)
    b = read()
    mine = cpu_list(A.server_cpus) + cpu_list(A.load_cpus)
    busy = {c: 100 * (1 - (b[c][3] - a[c][3] + b[c][4] - a[c][4]) / max(1, sum(b[c]) - sum(a[c]))) for c in mine if c in a}
    return f'load average {" ".join(open("/proc/loadavg").read().split()[:3])} on {len(a)} cores; cores of this run busy before it: ' + ', '.join(f'{c}: {v:.0f} %' for c, v in busy.items())


invalid, failed = [], False
for engine in A.engines.split(','):
    cap = A.rate or 0
    ledgers.clear()                         # those of an engine that failed are of another database
    say(f'==== {engine}, {A.db}, {ISOLATES} isolates')
    note('machine', beside())
    try:
        os.makedirs(f'{W}/run/storage/logs', exist_ok=True)
        subprocess.run([BUNDLE, '--seed'], env=settings(), cwd=f'{W}/run', check=True, timeout=120)
        s = Server().ready()
        line = next((x for x in s.text().splitlines() if 'listening' in x), '')
        note('machine', 'first line of the server: ' + line)
        if engine == 'native' and 'native engine' not in line:
            raise RuntimeError('the server fell back to dart:io')
        requests = write_requests()
        s.stop()
        for n in A.scenes.split(','):
            say(f'-- scene {n}')
            globals()['scene' + n]()
            with open(f'{W}/results/{engine}-{A.db}-scene{n}.json', 'w') as f:
                json.dump(dict(promises=[p for p in promises if p['engine'] == engine], notes=[x for x in notes if x['engine'] == engine]), f, indent=1)
    except Exception as e:                  # the next engine still runs
        failed = True
        say(f'FAILED on {engine}: {e!r}')
        import traceback
        traceback.print_exc()
    for p in servers:
        if p.poll() is None:
            p.kill()
            p.wait()
print('\n| Scene | Promise | ' + ' | '.join(A.engines.split(',')) + ' |\n|---|---|' + '---|' * len(A.engines.split(',')))
seen = []
for p in promises:
    if (p['scene'], p['promise']) not in seen:
        seen.append((p['scene'], p['promise']))
for key in seen:
    cells = [next((('held: ' if p['held'] else '**broken**: ') + p['measured'] for p in promises if p['engine'] == e and (p['scene'], p['promise']) == key), 'not run') for e in A.engines.split(',')]
    print(f'| {key[0]} | {key[1]} | ' + ' | '.join(cells) + ' |')
broken = [p for p in promises if not p['held']]
print(f'\n{len(promises)} promises checked, {len(broken)} broken' + (f'; the run is not valid: {invalid}' if invalid else ''))
sys.exit(2 if failed or invalid else 1 if broken else 0)
