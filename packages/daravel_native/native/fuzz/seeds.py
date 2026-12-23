#!/usr/bin/env python3
"""seeds.py <dir>: a small corpus by hand, so that the fuzzers start behind the login."""
import os, struct, sys
def put(target, name, data):
    d = os.path.join(sys.argv[1], target); os.makedirs(d, exist_ok=True)
    open(os.path.join(d, name), 'wb').write(b'\x02' + data)
put('http', 'get', b'GET /api/v1/chirps?page=2 HTTP/1.1\r\nHost: localhost\r\nAccept: */*\r\n\r\n')
put('http', 'post', b'POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\nConnection: close\r\nExpect: 100-continue\r\n\r\nabc')
put('http', 'chunked', b'POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n')
put('http', 'chunks', b'5;a=b\r\nhello\r\n0\r\nX: y\r\n\r\n')
def my(seq, p): return struct.pack('<I', len(p))[:3] + bytes([seq]) + p
def text(s): return bytes([len(s)]) + s
caps = 0xffffffff
greet = b'\x0a8.4.0\0' + struct.pack('<I', 7) + b'12345678\0' + struct.pack('<H', caps & 0xffff) + b'\xff\x02\0' + struct.pack('<H', caps >> 16) + b'\x15' + b'\0' * 10 + b'123456789012\0' + b'caching_sha2_password\0'
ok, end = b'\0\0\0\x02\0\0\0', b'\xfe\0\0\x02\0\0\0'
def col(name, t, charset=45): return text(b'def') + text(b'd') + text(b't') + text(b't') + text(name) + text(name) + b'\x0c' + struct.pack('<HIBHB', charset, 80, t, 0, 0) + b'\0\0'
start = my(0, greet) + my(2, b'\x01\x03') + my(3, ok) + my(1, ok)
rows = my(1, b'\x02') + my(2, col(b'id', 8, 63)) + my(3, col(b'text', 253)) + my(4, text(b'1') + text(b'hello')) + my(5, b'\xfb' + text(b'x')) + my(6, end)
prep = my(1, b'\0' + struct.pack('<IHHBH', 5, 1, 1, 0, 0)) + my(2, col(b'?', 8)) + my(3, col(b'id', 8, 63))
binary = my(1, b'\x02') + my(2, col(b'id', 8, 63)) + my(3, col(b'at', 12, 63)) + my(4, b'\0\0' + struct.pack('<q', 9) + b'\x07\xe8\x07\x01\x02\x03\x04\x05') + my(5, b'\0\x04' + b'\0' ) + my(6, end)
put('mysql', 'all', start + rows + prep + binary); put('mysql', 'error', start + my(1, b'\xff\x28\x04#42000broken')); put('mysql', 'login', start)
def pg(t, p): return t + struct.pack('>I', len(p) + 4) + p
login = pg(b'R', struct.pack('>I', 0)) + pg(b'S', b'client_encoding\0UTF8\0') + pg(b'K', b'\0' * 8) + pg(b'Z', b'I')
desc = pg(b'T', struct.pack('>H', 2) + b'id\0' + struct.pack('>IHIhih', 0, 0, 20, 8, -1, 1) + b'text\0' + struct.pack('>IHIhih', 0, 0, 25, -1, -1, 1))
row = pg(b'D', struct.pack('>HIqI', 2, 8, 7, 2) + b'hi') + pg(b'D', struct.pack('>Hii', 2, -1, -1))
one = pg(b'1', b'') + pg(b'2', b'') + desc + row + pg(b'C', b'SELECT 2\0') + pg(b'Z', b'I')
put('postgres', 'all', login + one + one); put('postgres', 'error', login + pg(b'E', b'SERROR\0C42P01\0Mno table\0\0') + pg(b'Z', b'I') + one)
put('postgres', 'sasl', pg(b'R', struct.pack('>I', 10) + b'SCRAM-SHA-256\0\0') + pg(b'R', struct.pack('>I', 11) + b'r=nx,s=c2FsdA==,i=2'))
def key(s): return struct.pack('<I', len(s)) + s
plan = b'\x01\0\0\0' + struct.pack('<I', 0) + key(b'{"id":') + b'\x03\0\0\0' + key(b',"a":') + key(b'\x02\0\0\0' + key(b'{}')) + b'\x02\0\0\0' + key(b'}')
cells = struct.pack('<8i', 0, 5, 5, 8, -1, 0, 8, 9)
for f in range(10): put('json', f'form{f}', bytes([len(plan), len(cells)]) + plan[:2] + bytes([f]) + plan[3:] + cells + b'hello"\\\n\xc3\xa9 2026-01-01')
put('records', 'query', struct.pack('<IIQIIII', 2, 48, 1, 8, 1, 8, 1000) + b'select ?' + b'\x03\x03\0\0\0abc')
put('records', 'answer', struct.pack('<IIQHHIQII', 1, 48, 1, 200, 0, 6, 2, 2, 0) + b'a: b\r\nhi')
