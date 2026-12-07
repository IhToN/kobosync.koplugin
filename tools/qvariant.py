"""Minimal reader/writer for the Qt QDataStream QVariantMap blobs that Kobo
stores in Event.ExtraData. Only the types seen there are supported."""
import struct

def _rstr(b, i):
    n, = struct.unpack_from('>I', b, i); i += 4
    if n == 0xFFFFFFFF:
        return None, i
    return b[i:i+n].decode('utf-16-be'), i + n

def _wstr(s):
    if s is None:
        return struct.pack('>I', 0xFFFFFFFF)
    e = s.encode('utf-16-be')
    return struct.pack('>I', len(e)) + e

class Typed:
    """A value with its Qt type id, so that it is written back unchanged."""
    def __init__(self, t, v, null=0): self.t, self.v, self.null = t, v, null
    def __repr__(self): return f'<{self.t}:{self.v!r}>'
    def __eq__(self, o): return isinstance(o, Typed) and (self.t, self.v, self.null) == (o.t, o.v, o.null)

def _rvar(b, i):
    t, null = struct.unpack_from('>IB', b, i); i += 5
    if t == 0:   v, i = _rstr(b, i)  # invalid variant: Qt writes an (empty) string
    elif t == 1: v = bool(b[i]); i += 1
    elif t == 2: v, = struct.unpack_from('>i', b, i); i += 4
    elif t == 3: v, = struct.unpack_from('>I', b, i); i += 4
    elif t == 4: v, = struct.unpack_from('>q', b, i); i += 8
    elif t == 5: v, = struct.unpack_from('>Q', b, i); i += 8
    elif t == 6: v, = struct.unpack_from('>d', b, i); i += 8
    elif t == 10: v, i = _rstr(b, i)
    elif t == 12:
        n, = struct.unpack_from('>I', b, i); i += 4
        if n == 0xFFFFFFFF: v = None
        else: v = bytes(b[i:i+n]); i += n
    elif t == 8: v, i = _rmap(b, i)
    elif t == 9:
        n, = struct.unpack_from('>I', b, i); i += 4
        v = []
        for _ in range(n):
            x, i = _rvar(b, i); v.append(x)
    else: raise ValueError(f'unsupported QVariant type {t} at {i}')
    return Typed(t, v, null), i

def _rmap(b, i):
    n, = struct.unpack_from('>I', b, i); i += 4
    m = []
    for _ in range(n):
        k, i = _rstr(b, i)
        v, i = _rvar(b, i)
        m.append((k, v))
    return m, i

def loads(b):
    m, i = _rmap(b, 0)
    if i != len(b): raise ValueError(f'trailing bytes: read {i} of {len(b)}')
    return m

def _wvar(x):
    out = struct.pack('>IB', x.t, x.null)
    t, v = x.t, x.v
    if t == 0: out += _wstr(v)
    elif t == 1: out += bytes([1 if v else 0])
    elif t == 2: out += struct.pack('>i', v)
    elif t == 3: out += struct.pack('>I', v)
    elif t == 4: out += struct.pack('>q', v)
    elif t == 5: out += struct.pack('>Q', v)
    elif t == 6: out += struct.pack('>d', v)
    elif t == 10: out += _wstr(v)
    elif t == 12: out += struct.pack('>I', 0xFFFFFFFF) if v is None else struct.pack('>I', len(v)) + v
    elif t == 8: out += _wmap(v)
    elif t == 9: out += struct.pack('>I', len(v)) + b''.join(_wvar(e) for e in v)
    else: raise ValueError(t)
    return out

def _wmap(m):
    return struct.pack('>I', len(m)) + b''.join(_wstr(k) + _wvar(v) for k, v in m)

def dumps(m): return _wmap(m)
