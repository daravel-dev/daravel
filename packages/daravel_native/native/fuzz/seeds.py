#!/usr/bin/env python3
"""seeds.py <dir>: a small corpus by hand, so that the fuzzers start with whole requests."""
import os, struct, sys
def put(target, name, data):
    d = os.path.join(sys.argv[1], target); os.makedirs(d, exist_ok=True)
    open(os.path.join(d, name), 'wb').write(b'\x02' + data)
put('http', 'get', b'GET /api/v1/chirps?page=2 HTTP/1.1\r\nHost: localhost\r\nAccept: */*\r\n\r\n')
put('http', 'post', b'POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\nConnection: close\r\nExpect: 100-continue\r\n\r\nabc')
put('http', 'chunked', b'POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n')
put('http', 'chunks', b'5;a=b\r\nhello\r\n0\r\nX: y\r\n\r\n')
def key(s): return struct.pack('<I', len(s)) + s
plan = b'\x01\0\0\0' + struct.pack('<I', 0) + key(b'{"id":') + b'\x03\0\0\0' + key(b',"a":') + key(b'\x02\0\0\0' + key(b'{}')) + b'\x02\0\0\0' + key(b'}')
cells = struct.pack('<8i', 0, 5, 5, 8, -1, 0, 8, 9)
for f in range(10): put('json', f'form{f}', bytes([len(plan), len(cells)]) + plan[:2] + bytes([f]) + plan[3:] + cells + b'hello"\\\n\xc3\xa9 2026-01-01')
def rec(op, b): return struct.pack('<II', op, len(b) + 8) + b
put('records', 'answer', rec(1, struct.pack('<QHHIQII', 1, 200, 0, 6, 2, 2, 0) + b'a: b\r\nhi'))
put('records', 'part', rec(2, struct.pack('<QII', 1, 1, 2) + b'hi') + rec(11, struct.pack('<QI', 1, 9)))
put('records', 'socket', rec(6, struct.pack('<QII', 1, 2, 0) + b'hi') + rec(8, struct.pack('<QI', 1, 1)) + rec(9, struct.pack('<Q', 1)) + rec(10, struct.pack('<Q', 1)) + rec(7, struct.pack('<Q', 1)))
get = b'GET /a HTTP/1.1\r\nHost: a\r\n\r\n'
post = b'POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 300\r\n\r\n' + b'x' * 300
chunks = b'POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n'
for i, r in enumerate((get, post, chunks, get + chunks + post, post + get + get)):
    for how in (0, 1, 2, 3, 4): put('session', f's{i}{how}', bytes([how * 37 + i, how]) + r)
