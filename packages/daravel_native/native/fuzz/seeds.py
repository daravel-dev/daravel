#!/usr/bin/env python3
"""seeds.py <dir>: a small corpus by hand, so that the fuzzers start with whole requests."""
import os, struct, sys
def put(target, name, data, first=b''):
    d = os.path.join(sys.argv[1], target); os.makedirs(d, exist_ok=True)
    open(os.path.join(d, name), 'wb').write(first + data)
cut = b'\x02'
put('http', 'get', b'GET /api/v1/chirps?page=2 HTTP/1.1\r\nHost: localhost\r\nAccept: */*\r\n\r\n', cut)
put('http', 'post', b'POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\nConnection: close\r\nExpect: 100-continue\r\n\r\nabc', cut)
put('http', 'chunked', b'POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n', cut)
put('http', 'chunks', b'5;a=b\r\nhello\r\n0\r\nX: y\r\n\r\n', cut)
def key(s): return struct.pack('<I', len(s)) + s
# One column of each form of json.rs, then the same again and a NULL.
values = {2: b'hello"\\\n\xc3\xa9 and more than sixteen', 3: b'-120', 14: b'2026-01-02 03:04:05.12', 17: b'\xea\x07\x01\x02\x03\x04\x05\x01\x00\x00\x00'}
for f in range(18):
    v = values.get(f, bytes([1] * {4: 1, 5: 1, 6: 2, 7: 2, 8: 2, 9: 4, 10: 4, 11: 4, 15: 4}.get(f, 8)))
    plan = struct.pack('<BBH', f, 0, 5) + b',"a":'
    cells = struct.pack('<6i', 0, len(v), 0, len(v), -1, 0)
    put('json', f'form{f}', bytes([0, 60, 3 * len(plan), len(cells)]) + 3 * plan + cells + v)
def rec(op, b): return struct.pack('<II', op, len(b) + 8) + b
put('records', 'answer', rec(1, struct.pack('<QHHIQII', 1, 200, 0, 6, 2, 2, 0) + b'a: b\r\nhi'))
put('records', 'part', rec(2, struct.pack('<QII', 1, 1, 2) + b'hi') + rec(11, struct.pack('<QI', 1, 9)))
put('records', 'socket', rec(6, struct.pack('<QII', 1, 2, 0) + b'hi') + rec(8, struct.pack('<QI', 1, 1)) + rec(9, struct.pack('<Q', 1)) + rec(10, struct.pack('<Q', 1)) + rec(7, struct.pack('<Q', 1)))
get = b'GET /a HTTP/1.1\r\nHost: a\r\n\r\n'
post = b'POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 300\r\n\r\n' + b'x' * 300
chunks = b'POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n'
for i, r in enumerate((get, post, chunks, get + chunks + post, post + get + get, 12 * get)):
    for how, size in enumerate((0, 1, 4, 40, 255)): put('session', f's{i}{how}', bytes([how * 37 + i, size]) + r)
