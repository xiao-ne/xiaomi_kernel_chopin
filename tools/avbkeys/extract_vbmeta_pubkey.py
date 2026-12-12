#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0
"""Extract the AVB public key from the vbmeta footer of a raw disk image.

Usage:
    python3 -I tools/avbkeys/extract_vbmeta_pubkey.py <image> <out.avbpubkey>

The output is the avbtool-compatible public key blob (e.g. 520 bytes for
RSA-2048), suitable for /avb/*.avbpubkey in a boot ramdisk.  Only the AVB
footer, header and public key are read, so a multi-GB GSI is not loaded.

Layout (all integers big-endian, see external/avb/libavb/avb_footer.h and
avb_vbmeta_image.h):

    footer (last 64 bytes): magic "AVBf", version, original_image_size,
        vbmeta_offset, vbmeta_size, reserved[28]
    vbmeta header (256 bytes): magic "AVB0", version, auth_block_size,
        aux_block_size, algorithm_type, hash/signature/public_key/descriptor
        offsets and sizes ...
    public key: vbmeta_offset + 256 + auth_block_size + public_key_offset
"""

import hashlib
import struct
import sys

FOOTER_MAGIC = b"AVBf"
HEADER_MAGIC = b"AVB0"
FOOTER_FMT = ">4sIIQQQ"
HEADER_FMT = ">4sIIQQI" + "Q" * 11 + "II48s80s"
HEADER_SIZE = 256


def die(msg):
    sys.stderr.write("error: %s\n" % msg)
    sys.exit(1)


def main():
    if len(sys.argv) != 3:
        die("usage: %s <image> <out.avbpubkey>" % sys.argv[0])
    image_path, out_path = sys.argv[1], sys.argv[2]

    with open(image_path, "rb") as f:
        f.seek(0, 2)
        file_size = f.tell()
        if file_size < 64:
            die("image too small to contain an AVB footer")

        f.seek(-64, 2)
        magic, ver_major, ver_minor, orig_size, vb_off, vb_size = \
            struct.unpack(FOOTER_FMT, f.read(36))
        if magic != FOOTER_MAGIC:
            die("no AVB footer (magic %r), not a vbmeta-signed image" % magic)
        if ver_major != 1:
            die("unsupported AVB footer version %d.%d" % (ver_major, ver_minor))
        if vb_size < HEADER_SIZE or vb_off + vb_size > file_size:
            die("invalid vbmeta range: offset=%d size=%d file=%d"
                % (vb_off, vb_size, file_size))

        f.seek(vb_off)
        header = f.read(HEADER_SIZE)
        if len(header) != HEADER_SIZE:
            die("short vbmeta header")
        (h_magic, h_major, h_minor, auth_size, aux_size, algorithm,
         hash_off, hash_size, sig_off, sig_size, pk_off, pk_size,
         pkm_off, pkm_size, desc_off, desc_size, rollback,
         flags, rollback_location, release_string, reserved) = \
            struct.unpack(HEADER_FMT, header)

        if h_magic != HEADER_MAGIC:
            die("bad vbmeta header magic %r" % h_magic)
        if pk_size == 0 or pk_size > 8192:
            die("implausible public key size: %d" % pk_size)
        if pk_off + pk_size > aux_size:
            die("public key outside aux block: off=%d size=%d aux=%d"
                % (pk_off, pk_size, aux_size))

        f.seek(vb_off + HEADER_SIZE + auth_size + pk_off)
        pubkey = f.read(pk_size)
        if len(pubkey) != pk_size:
            die("short read for public key")

    # AVB public key blob: key_bits (u32), n0inv (u32), modulus, rr.
    if len(pubkey) < 8:
        die("public key blob too small")
    key_bits, _n0inv = struct.unpack(">II", pubkey[:8])

    with open(out_path, "wb") as out:
        out.write(pubkey)

    sys.stdout.write(
        "extracted %d-byte public key (RSA-%d, sha1 %s) -> %s\n"
        % (len(pubkey), key_bits, hashlib.sha1(pubkey).hexdigest(), out_path))


if __name__ == "__main__":
    main()
