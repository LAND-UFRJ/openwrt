#!/usr/bin/env python3
"""Verifica uma imagem UBI crua (tipo 2 do AGC) offline.

usage: ubi_verify.py IMG [nome=arquivo ...]

Aplica as mesmas checagens do U-Boot do EX521 (0x41e04084/0x41e03fb0): cada PEB
comeca com "UBI#", CRC do EC header (0x3c B) == ~zlib.crc32(...) truncado em 32b,
VID header em vid_hdr_offset e dados em vid_hdr_offset+min_io. Extrai cada volume
static/dynamic por lnum e confere o md5 contra os arquivos passados.
"""
import hashlib
import struct
import sys
import zlib

PEB = 0x20000
LAYOUT_VOL = 0x7FFFEFFF


def ec_crc_ok(ec):
    """CRC do EC header como o U-Boot faz: ~zlib.crc32(0x3c B) & 0xffffffff."""
    if ec[:4] != b"UBI#":
        return False
    want = struct.unpack(">I", ec[0x3C:0x40])[0]
    return want == (~zlib.crc32(ec[:0x3C])) & 0xFFFFFFFF


def parse(path):
    d = open(path, "rb").read()
    if len(d) % PEB:
        sys.exit("erro: imagem nao e multipla de PEB (%d B)" % len(d))
    vols, layout = {}, {}
    for off in range(0, len(d), PEB):
        ec = d[off:off + 0x40]
        if not ec_crc_ok(ec):
            sys.exit("erro: EC header invalido/CRC ruim no PEB %d" % (off // PEB))
        vid_off, data_off = struct.unpack(">II", ec[16:24])
        vid = d[off + vid_off:off + vid_off + 64]
        if vid[:4] != b"UBI!":
            sys.exit("erro: VID header ausente no PEB %d" % (off // PEB))
        vol_type = vid[5]
        vol_id, lnum = struct.unpack(">II", vid[8:16])
        dsize = struct.unpack(">I", vid[20:24])[0]  # vid[8:20] era padding1 (sempre 0)
        vols.setdefault(vol_id, {})[lnum] = (off + data_off, dsize, vol_type)
        if vol_id == LAYOUT_VOL:
            layout[lnum] = off + data_off
    names = {}
    vtbl = {}
    for lnum in sorted(layout):
        base = layout[lnum]
        for idx in range(4):
            r = d[base + idx * 172:base + (idx + 1) * 172]
            res, nl = struct.unpack(">I", r[:4])[0], struct.unpack(">H", r[14:16])[0]
            if res == 0 or nl > 127:
                continue
            name = r[16:16 + nl].decode()
            vt = r[12]
            flags = r[16 + 128]
            names[idx] = (name, vt)
            vtbl[name] = (idx, res, vt, flags)
    out = {}
    for vol_id, lebs in vols.items():
        if vol_id == LAYOUT_VOL:
            continue
        chunks = []
        for lnum in range(max(lebs) + 1):
            doff, dsize, vt = lebs[lnum]
            chunks.append(d[doff:doff + dsize])
        name, vt = names.get(vol_id, ("vol%d" % vol_id, 0))
        out[name] = (b"".join(chunks), "static" if vt == 2 else "dynamic")
    print("PEBs: %d (%d B)" % (len(d) // PEB, len(d)))
    for name, (data, vt) in out.items():
        print("  %-11s %-8s %8d B  md5 %s" % (name, vt, len(data),
                                                hashlib.md5(data).hexdigest()))
    for name, (idx, res, vt, flags) in vtbl.items():
        if name not in out:
            vts = "static" if vt == 2 else "dynamic"
            fls = "autoresize" if (flags & 1) else ("0x%02x" % flags)
            print("  %-11s %-8s        0 B  (vtbl vol_id=%d res_pebs=%d flags=%s)"
                  % (name, vts, idx, res, fls))
    return out, vtbl


def main(argv):
    if len(argv) < 2:
        sys.exit(__doc__)
    out, vtbl = parse(argv[1])
    errs = 0
    for spec in argv[2:]:
        name, path = spec.split("=", 1)
        if path == "autoresize":
            ok = name in vtbl and vtbl[name][2] == 1 and (vtbl[name][3] & 1) == 1
            errs += not ok
            print("  %s %s: dynamic + autoresize na vtbl (%s)"
                  % ("OK  " if ok else "FAIL", name,
                     "vol_id=%d res_pebs=%d flags=0x%02x" % (vtbl[name][0], vtbl[name][1], vtbl[name][3])
                     if name in vtbl else "ausente"))
            continue
        raw = open(path, "rb").read()
        data = out[name][0] if name in out else b""
        padok = data[len(raw):] == b"\xff" * (len(data) - len(raw))
        ok = data[:len(raw)] == raw and padok
        errs += not ok
        print("  %s %s: prefixo md5 %s, %d B de padding 0xff %s"
              % ("OK  " if ok else "FAIL", name,
                 hashlib.md5(data[:len(raw)]).hexdigest(), len(data) - len(raw),
                 "ok" if padok else "RUIM"))
    sys.exit(1 if errs else 0)


if __name__ == "__main__":
    main(sys.argv)
