#!/usr/bin/env python3
"""向 Android boot image header v0-v4 的 cmdline 追加参数。

用法:
    patch_boot_cmdline.py <boot.img> <token> [<token> ...]

v0/v1/v2 的 cmdline 位于 offset 64，长度 512 字节。
v3/v4 的 cmdline 位于 offset 44，长度 1536 字节。
不支持其他 header 版本；失败时返回非零，调用方必须中止打包。
"""
import sys

MAGIC = b"ANDROID!"
HEADER_VERSION_OFF = 40
LEGACY_CMDLINE_OFF = 64
LEGACY_CMDLINE_LEN = 512
MODERN_CMDLINE_OFF = 44
MODERN_CMDLINE_LEN = 1536


def cmdline_layout(header_version: int):
    if 0 <= header_version <= 2:
        return LEGACY_CMDLINE_OFF, LEGACY_CMDLINE_LEN
    if header_version in (3, 4):
        return MODERN_CMDLINE_OFF, MODERN_CMDLINE_LEN
    return None


def read_cmdline(data: bytearray, offset: int, length: int) -> str:
    raw = bytes(data[offset:offset + length])
    return raw.split(b"\x00", 1)[0].decode("latin-1")


def main() -> int:
    if len(sys.argv) < 3:
        print("用法: patch_boot_cmdline.py <boot.img> <token> [<token> ...]", file=sys.stderr)
        return 2

    path, tokens = sys.argv[1], sys.argv[2:]
    with open(path, "rb") as f:
        data = bytearray(f.read())

    if len(data) < 1024 or bytes(data[:8]) != MAGIC:
        print(f"不是 Android boot image: {path}", file=sys.stderr)
        return 1

    header_version = int.from_bytes(
        data[HEADER_VERSION_OFF:HEADER_VERSION_OFF + 4], "little"
    )
    layout = cmdline_layout(header_version)
    if layout is None:
        print(f"不支持的 boot header v{header_version}", file=sys.stderr)
        return 1

    offset, length = layout
    if len(data) < offset + length:
        print(f"boot image 长度不足，header v{header_version}", file=sys.stderr)
        return 1

    current = read_cmdline(data, offset, length)
    have = set(current.split())
    missing = []
    seen = set()
    for token in tokens:
        if token and token not in have and token not in seen:
            missing.append(token)
            seen.add(token)
    if not missing:
        print(f"cmdline 已包含所需参数: {current}")
        return 0

    updated = current + (" " if current else "") + " ".join(missing)
    if len(updated) > length - 1:
        print(f"cmdline 太长（{len(updated)} > {length - 1}），拒绝写回", file=sys.stderr)
        return 1

    field = updated.encode("latin-1") + b"\x00" * (length - len(updated))
    data[offset:offset + length] = field
    with open(path, "r+b") as f:
        f.seek(0)
        f.write(data)

    with open(path, "rb") as f:
        verify = bytearray(f.read())
    verified = set(read_cmdline(verify, offset, length).split())
    if any(token not in verified for token in tokens):
        print("cmdline 写回后校验失败", file=sys.stderr)
        return 1

    print(f"cmdline 旧: {current}")
    print(f"cmdline 新: {updated}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
