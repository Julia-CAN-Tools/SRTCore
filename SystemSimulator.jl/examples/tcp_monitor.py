"""Read one batch and change Kp on the local synthetic tcp_monitor.jl demo."""
import json
import socket
import struct


def exact(stream, size):
    data = stream.read(size)
    if len(data) != size:
        raise EOFError("Incomplete monitor message")
    return data


def handshake(stream, direction):
    header = struct.unpack("<4sBBQQII", exact(stream, 30))
    magic, version, side, schema, session, n, size = header
    if (magic, version, side) != (b"SRT2", 2, direction) or not session:
        raise ValueError("Unexpected protocol, direction or session")
    if not (0 < n <= 10000 and 0 < size <= 8388608):
        raise ValueError("Invalid schema size")
    raw = exact(stream, size)
    fingerprint = 14695981039346656037
    for byte in raw:
        fingerprint = ((fingerprint ^ byte) * 1099511628211) % (1 << 64)
    if schema != fingerprint:
        raise ValueError("Schema ID mismatch")
    metadata = json.loads(raw.decode())
    signals = metadata["signals"]
    names = [field["name"] for field in signals]
    if len(names) != n or len(set(names)) != n or any(len(k.encode()) > 256 for k in names):
        raise ValueError("Invalid names")
    return schema, session, metadata


def main():
    with socket.create_connection(("127.0.0.1", 9001), timeout=10) as sock, sock.makefile("rb") as stream:
        schema, _, meta = handshake(stream, 2)
        names = [signal["name"] for signal in meta["signals"]]
        step, time, count, size = struct.unpack("<QdII", exact(stream, 24))
        if not (0 < count <= meta["batch"] <= 65536 and size == 8 * len(names) * count <= 2**24):
            raise ValueError("Invalid batch size")
        rows = struct.iter_unpack(f"<{len(names)}d", exact(stream, size))
        for i, row in enumerate(rows):
            print(step + i * meta["stride"], dict(zip(names, row)))

    with socket.create_connection(("127.0.0.1", 9000), timeout=10) as sock, sock.makefile("rb") as stream:
        control, session, meta = handshake(stream, 1)
        fields = {f["name"]: f["id"] for f in meta["signals"] if f["writable"]}
        if control != schema or set(fields) != {"Kp", "setpoint"}:
            raise ValueError("Unexpected demo schema")
        sock.sendall(struct.pack("<QQQBIId", schema, session, 1, 0, 1, fields["Kp"], 1.5))
        ack = struct.unpack("<QQB", exact(stream, 17))
        if ack != (session, 1, 1):
            raise RuntimeError(f"Update rejected or unconfirmed: {ack}")
        print("Kp applied")


if __name__ == "__main__":
    main()
