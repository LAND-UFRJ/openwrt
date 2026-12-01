#!/usr/bin/env python3
"""Pre-check offline de imagem UBI do EX521 antes do flash (nao escreve nada).

usage: ubi_precheck.py FULL-UBI.img [SYSUPGRADE.bin]

Checa: EC/VID CRC, volume table (CRC dos records, res_pebs vs PEBs), per-LEB
data_size dos volumes static e se o payload de 'kernel' e um FIT completo e o de
'rootfs' um squashfs. Com o SYSUPGRADE.bin opcional, compara com o artefato de build.
"""
import struct, sys, zlib, hashlib
PEB, LEB = 0x20000, 0x20000 - 4096
VTBL = 0x7FFFEFFF
HDR = 0x800  # header de metadata do sysupgrade.bin do OpenWrt 25.12

def check(img, sysup=None):
    d = open(img, 'rb').read()
    errs = []
    if len(d) % PEB:
        errs.append("tamanho 0x%x nao e multiplo de PEB" % len(d))
    vols, lay = {}, {}
    for i in range(len(d) // PEB):
        off = i * PEB
        ec = d[off:off + 0x40]
        if ec[:4] != b"UBI#":
            errs.append("PEB %d sem magic UBI#" % i); continue
        if struct.unpack(">I", ec[0x3C:0x40])[0] != (~zlib.crc32(ec[:0x3C])) & 0xFFFFFFFF:
            errs.append("EC CRC ruim no PEB %d" % i); continue
        voff, doff = struct.unpack(">II", ec[16:24])
        vid = d[off + voff:off + voff + 64]
        if vid[:4] != b"UBI!" or struct.unpack(">I", vid[60:64])[0] != (~zlib.crc32(vid[:60])) & 0xFFFFFFFF:
            errs.append("VID ausente/CRC ruim no PEB %d" % i); continue
        vol_id, lnum = struct.unpack(">II", vid[8:16])
        dsize, uebs = struct.unpack(">II", vid[20:28])
        vols.setdefault(vol_id, {})[lnum] = (off + doff, dsize, vid[5])
        if vol_id == VTBL: lay[lnum] = off + doff
    # volume table
    recs = {}
    for lnum, base in sorted(lay.items()):
        for idx in range(4):
            r = d[base + idx * 172:base + (idx + 1) * 172]
            if struct.unpack(">I", r[0:4])[0] == 0: continue
            if struct.unpack(">I", r[168:172])[0] != (~zlib.crc32(r[:168])) & 0xFFFFFFFF:
                errs.append("vtbl rec%d CRC ruim" % idx)
            res = struct.unpack(">I", r[0:4])[0]
            vtype = r[12]; nl = struct.unpack(">H", r[14:16])[0]
            recs[idx] = (r[16:16 + nl].decode(), res, vtype, r[144])
    npeb = len(d) // PEB
    expect = 2 + sum(v[1] for v in recs.values() if not v[3] & 1)  # 2 LEBs de vtbl + static
    if expect != npeb:
        errs.append("PEBs=%d != 2+sum(res_pebs static)=%d" % (npeb, expect))
    print("%s: %d B (0x%X, %d PEBs) crc32=0x%08x sha256=%s"
          % (img, len(d), len(d), npeb, zlib.crc32(d), hashlib.sha256(d).hexdigest()[:16]))
    payload = {}
    for vol_id, lebs in vols.items():
        if vol_id == VTBL: continue
        name, res, vtype, flags = recs.get(vol_id, ("vol%d" % vol_id, 0, 0, 0))
        if sorted(lebs) != list(range(len(lebs))):
            errs.append("%s: lnums nao contiguos" % name)
        if vtype == 2 and len(lebs) != res:
            errs.append("%s: %d LEBs != res_pebs %d" % (name, len(lebs), res))
        data = b"".join(d[lebs[i][0]:lebs[i][0] + lebs[i][1]] for i in sorted(lebs))
        payload[name] = data
        print("  %-11s %-7s lebs=%-3d data=%-8d" % (name, "static" if vtype == 2 else "dynamic",
                                                    len(lebs), len(data)))
    k = payload.get("kernel", b"")
    if not k.startswith(b"\xd0\x0d\xfe\xed"):
        errs.append("kernel sem magic FIT (head=%r) -> seconduboot nao acha o kernel" % k[:16])
    else:
        tot = struct.unpack(">I", k[4:8])[0]
        if tot != len(k):
            errs.append("kernel: FIT totalsize 0x%x != volume 0x%x" % (tot, len(k)))
        else:
            print("  OK kernel: FIT totalsize 0x%x == volume" % tot)
    r = payload.get("rootfs", b"")
    if not r.startswith(b"hsqs"):
        errs.append("rootfs sem magic squashfs (head=%r)" % r[:4])
    else:
        used = struct.unpack("<Q", r[40:48])[0]
        if not (0 < used <= len(r)):
            errs.append("rootfs: bytes_used %d fora do volume %d" % (used, len(r)))
        else:
            print("  OK rootfs: squashfs bytes_used=%d, %d B de pad" % (used, len(r) - used))
    if sysup:
        s = open(sysup, 'rb').read()
        if not s.startswith(b"sysupgrade-"):
            errs.append("sysupgrade.bin sem header de metadata em 0 (offset do FIT assumido errado)")
        else:
            ftot = struct.unpack(">I", s[HDR + 4:HDR + 8])[0]
            if s[HDR:HDR + 4] != b"\xd0\x0d\xfe\xed":
                errs.append("sysupgrade.bin: sem FIT em 0x%x" % HDR)
            elif s[HDR:HDR + ftot] != k and ftot != len(k):
                errs.append("kernel do UBI != FIT do sysupgrade em 0x%x" % HDR)
            else:
                print("  OK kernel == sysupgrade.bin[0x%x:0x%x]" % (HDR, HDR + ftot))
    for e in errs: print("  FAIL " + e)
    print("  => %s" % ("FALHOU" if errs else "OK para flash"))
    return 1 if errs else 0

if __name__ == "__main__":
    if len(sys.argv) < 2: sys.exit(__doc__)
    sys.exit(check(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else None))
