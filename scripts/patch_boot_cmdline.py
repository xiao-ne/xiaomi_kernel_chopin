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


def token_key(token: str):
    """key=value 形式返回 key，纯 flag 返回 None。"""
    if "=" in token:
        return token.split("=", 1)[0]
    return None


def merge_cmdline(current: str, wanted) -> str:
    """追加 wanted，并把同名 key 的旧值去掉。

    只追加不覆盖是有害的：底包已经写了 androidboot.selinux=permissive 时再
    追加 androidboot.selinux=enforcing，两个会并存；而 ro.boot.* 只认第一个，
    于是脚本报成功、实际值没生效。
    """
    wanted = [t for t in wanted if t]
    wanted_keys = {k for k in (token_key(t) for t in wanted) if k}

    kept = [t for t in current.split() if token_key(t) not in wanted_keys]
    seen = set(kept)
    for token in wanted:
        if token not in seen:
            kept.append(token)
            seen.add(token)
    return " ".join(kept)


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
    updated = merge_cmdline(current, tokens)
    if updated.split() == current.split():
        print(f"cmdline 已包含所需参数: {current}")
        return 0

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
    verified = read_cmdline(verify, offset, length).split()
    if any(token not in verified for token in tokens):
        print("cmdline 写回后校验失败：缺少参数", file=sys.stderr)
        return 1
    for token in tokens:
        key = token_key(token)
        if key and sum(1 for t in verified if token_key(t) == key) != 1:
            print(f"cmdline 写回后校验失败：{key} 出现多次", file=sys.stderr)
            return 1

    print(f"cmdline 旧: {current}")
    print(f"cmdline 新: {updated}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
