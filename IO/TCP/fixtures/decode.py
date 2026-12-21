"""Decode and check the independent v2 fixtures with Python's standard library."""
import json
import struct
from pathlib import Path

def fnv(data, bits):
    h, prime = {32: (2166136261, 16777619), 64: (14695981039346656037, 1099511628211)}[bits]
    for b in data:
        h = ((h ^ b) * prime) % (1 << bits)
    return h

def decode(data):
    magic, version, direction, schema, session, n, size = struct.unpack_from("<4sBBQQII", data)
    assert (magic, version, direction) == (b"SRT2", 2, 2)
    assert session and 0 < n <= 10000 and 0 < size <= 8388608
    raw = data[30:30+size]
    assert len(raw) == size and schema == fnv(raw, 64)
    meta = json.loads(raw)
    assert len(meta["signals"]) == n
    for field in meta["signals"]:
        assert fnv(field["name"].encode(), 32) == field["id"]
    step, t, count, length = struct.unpack_from("<QdII", data, 30+size)
    assert 0 < count <= meta["batch"] <= 65536 and length == count*n*8 <= 2**24
    payload = data[54+size:]
    assert len(payload) == length
    return schema, session, step, t, list(struct.iter_unpack(f"<{n}d", payload))

if __name__ == "__main__":
    stream, patch, ack = [bytes.fromhex(line) for line in Path(__file__).with_name("v2.hex").read_text().splitlines()]
    schema, session, step, t, rows = decode(stream)
    assert (step, t, rows) == (100, 0.1, [(1.0,), (2.0,)])
    assert struct.unpack("<QQQBIId", patch) == (schema, session, 1, 0, 1, fnv("μ".encode(), 32), 1.5)
    assert struct.unpack("<QQB", ack) == (session, 1, 1)
    print("v2 fixtures OK")
