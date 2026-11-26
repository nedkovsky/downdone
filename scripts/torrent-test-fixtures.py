#!/usr/bin/env python3
"""Готовит легальные локальные данные для интеграционной проверки этапа 10.

Создаёт два торрента (маленький многофайловый и большой для паузы) и
раскладку файлов для сидирующего aria2. Никаких внешних загрузок.
"""
import hashlib
import os
import sys


def bstr(value):
    data = value.encode() if isinstance(value, str) else value
    return str(len(data)).encode() + b":" + data


def bint(value):
    return b"i" + str(value).encode() + b"e"


def blist(values):
    return b"l" + b"".join(values) + b"e"


def bdict(values):
    return b"d" + b"".join(bstr(key) + values[key] for key in sorted(values)) + b"e"


def write_torrent(lab, name, seed_root, files, piece_length, announce):
    info = {
        "name": bstr(name),
        "piece length": bint(piece_length),
        "private": bint(0),
        "files": blist([
            bdict({
                "length": bint(os.path.getsize(os.path.join(seed_root, *parts))),
                "path": blist([bstr(part) for part in parts]),
            })
            for parts in files
        ]),
    }
    blob = b"".join(
        open(os.path.join(seed_root, *parts), "rb").read() for parts in files
    )
    pieces = b"".join(
        hashlib.sha1(blob[offset:offset + piece_length]).digest()
        for offset in range(0, len(blob), piece_length)
    )
    info["pieces"] = bstr(pieces)
    info_bytes = bdict(info)
    torrent = bdict({"announce": bstr(announce), "info": info_bytes})
    torrent_path = os.path.join(lab, name + ".torrent")
    with open(torrent_path, "wb") as handle:
        handle.write(torrent)
    with open(os.path.join(lab, name + ".infohash"), "w") as handle:
        handle.write(hashlib.sha1(info_bytes).hexdigest())
    print(f"{name}: {torrent_path} ({os.path.getsize(torrent_path)} bytes)")


def main():
    if len(sys.argv) != 2:
        print("usage: torrent-test-fixtures.py LAB", file=sys.stderr)
        sys.exit(2)
    lab = os.path.abspath(sys.argv[1])
    os.makedirs(lab, exist_ok=True)

    small_root = os.path.join(lab, "small-seed", "DownDoneSmall")
    os.makedirs(os.path.join(small_root, "sub"), exist_ok=True)
    with open(os.path.join(small_root, "a.txt"), "w") as handle:
        handle.write("DownDone torrent A\n" * 12)
    with open(os.path.join(small_root, "c.md"), "w") as handle:
        handle.write("unselected file\n")
    with open(os.path.join(small_root, "sub", "b.bin"), "wb") as handle:
        handle.write(bytes(range(256)) * 80)

    big_root = os.path.join(lab, "big-seed", "DownDoneBig")
    os.makedirs(big_root, exist_ok=True)
    with open(os.path.join(big_root, "big.bin"), "wb") as handle:
        for index in range(48):
            handle.write(hashlib.sha256(f"chunk-{index}".encode()).digest() * 4096)
    with open(os.path.join(big_root, "readme.txt"), "w") as handle:
        handle.write("DownDone big torrent\n")

    announce = "http://127.0.0.1:6969/announce"
    write_torrent(
        lab,
        "DownDoneSmall",
        small_root,
        [["a.txt"], ["c.md"], ["sub", "b.bin"]],
        16 * 1024,
        announce,
    )
    write_torrent(
        lab,
        "DownDoneBig",
        big_root,
        [["big.bin"], ["readme.txt"]],
        256 * 1024,
        announce,
    )
    print("LAB=" + lab)


if __name__ == "__main__":
    main()
