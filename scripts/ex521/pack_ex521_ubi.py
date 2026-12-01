#!/usr/bin/env python3
"""Monta a ex521-full-ubi.img (UBI crua para o U-Boot) a partir do
*-squashfs-sysupgrade.bin, e reprova se o precheck offline falhar.

usage: pack_ex521_ubi.py SYSUPGRADE.bin OUTDIR [--stage2 uboot_stage2.bin]

Componentes (o bug da v2 foi recortar dd do byte 0 e levar o header de metadata
para dentro do volume kernel, ver ubi-repack-forensics.md):
  kernel-fit.bin  : FIT em 0x800 (metadado do sysupgrade 25.12), len = totalsize
  rootfs.squashfs : 'hsqs' ate o fim do membro root

Nao flasheia nada. Falha se o ubi_precheck.py reprovar (checklist de 6 itens).
"""
import argparse
import os
import struct
import subprocess
import sys
import tarfile

HDR = 0x800                 # header de metadata do sysupgrade.bin do 25.12
PEB, SUB, VID_OFF = 0x20000, 2048, 2048
FIT_MAGIC = b"\xd0\x0d\xfe\xed"
HERE = os.path.dirname(os.path.abspath(__file__))
INIT = """[uboot]
mode=ubi
image={stage2}
vol_id=0
vol_type=static
vol_name=uboot
vol_alignment=1

[kernel]
mode=ubi
image={kernel}
vol_id=1
vol_type=static
vol_name=kernel
vol_alignment=1

[rootfs]
mode=ubi
image={rootfs}
vol_id=2
vol_type=static
vol_name=rootfs
vol_alignment=1

[rootfs_data]
mode=ubi
vol_id=3
vol_type=dynamic
vol_name=rootfs_data
vol_size=1MiB
vol_alignment=1
vol_flags=autoresize
"""


def tar_members(path):
    """O bin do 25.12 e um tar: {kernel|root: (offset do dado, tamanho)}."""
    try:
        with tarfile.open(path) as t:
            return {m.name.rsplit("/", 1)[-1]: (m.offset_data, m.size)
                    for m in t.getmembers() if m.isfile()}
    except tarfile.TarError:
        return {}


def extract(path):
    """Devolve (kernel_fit, rootfs_squashfs) nos limites exatos do build."""
    d = open(path, "rb").read()
    off = HDR if d.startswith(b"sysupgrade-") else 0
    if d[off:off + 4] != FIT_MAGIC:
        sys.exit("erro: sem FIT magic em 0x%x de %s (head=%r)" % (off, path, d[off:off + 16]))
    klen = struct.unpack(">I", d[off + 4:off + 8])[0]          # totalsize do FIT
    if not 0 < klen <= len(d) - off:
        sys.exit("erro: FIT totalsize 0x%x nao cabe no arquivo" % klen)
    r = d.find(b"hsqs", off + klen)
    if r < 0:
        sys.exit("erro: squashfs ('hsqs') ausente depois do FIT")
    used = struct.unpack("<Q", d[r + 40:r + 48])[0]
    rlen = -(-used // 512) * 512                             # squashfs padded 512 B no build
    if not 0 < used <= rlen <= len(d) - r:
        sys.exit("erro: bytes_used do squashfs 0x%x invalido" % used)
    memb = tar_members(path)
    koff, ksz = memb.get("kernel", (off, klen))
    roff, rsz = memb.get("root", (r, rlen))
    if (koff, ksz) != (off, klen) or roff != r:
        sys.exit("erro: recorte manual (0x%x/+0x%x, hsqs 0x%x) != membros do tar %r"
                 % (off, klen, r, memb))
    return d[off:off + ksz], d[r:r + rsz]


def main(argv=None):
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("sysupgrade")
    p.add_argument("outdir")
    p.add_argument("--stage2", default=os.path.expanduser(
        "~/csi-rebase/ex521-csi-out/components/uboot_stage2.bin"))
    p.add_argument("--ubinize", default=os.path.expanduser(
        "~/csi-rebase/openwrt/staging_dir/host/bin/ubinize"))
    p.add_argument("--image-seq", type=lambda s: int(s, 0),
                   help="fixa o image_seq do EC header (-Q); sem isso o ubinize sorteia")
    a = p.parse_args(argv)

    kernel, rootfs = extract(a.sysupgrade)
    if not os.access(a.ubinize, os.X_OK):
        sys.exit("erro: %s nao executavel" % a.ubinize)
    stage2 = open(a.stage2, "rb").read()
    for name, data in (("stage2", stage2), ("kernel", kernel), ("rootfs", rootfs)):
        print("  %-8s %9d B  head=%s" % (name, len(data), data[:4].hex()))

    comp = os.path.join(a.outdir, "components")
    os.makedirs(comp, exist_ok=True)
    kpath, rpath = os.path.join(comp, "kernel-fit.bin"), os.path.join(comp, "rootfs.squashfs")
    open(kpath, "wb").write(kernel)
    open(rpath, "wb").write(rootfs)
    mkimage = os.path.join(os.path.dirname(a.ubinize), "mkimage")   # item 3 do checklist
    if os.access(mkimage, os.X_OK):
        out = subprocess.run([mkimage, "-l", kpath], capture_output=True, text=True)
        if out.returncode or "config-1" not in out.stdout:
            sys.exit("erro: mkimage -l em %s nao lista kernel-1/fdt-1/config-1:\n%s"
                     % (kpath, (out.stdout + out.stderr).strip()))
        print("  OK mkimage -l: FIT lista config-1")

    ini = os.path.join(a.outdir, "ubinize-ex521.ini")
    with open(ini, "w") as fh:
        fh.write(INIT.format(stage2=a.stage2, kernel=kpath, rootfs=rpath))

    img = os.path.join(a.outdir, "ex521-full-ubi.img")
    if os.path.exists(img):
        sys.exit("erro: %s ja existe (apague ou use outro outdir)" % img)
    cmd = [a.ubinize, "-o", img, "-p", str(PEB), "-m", str(SUB), "-s", str(SUB),
           "-O", str(VID_OFF), ini]
    if a.image_seq is not None:
        cmd[1:1] = ["-Q", str(a.image_seq)]
    subprocess.run(cmd, check=True)

    # checklist offline: magic FIT/squashfs, totalsize, vtbl+CRC, soma dos data_size
    return subprocess.run([sys.executable, os.path.join(HERE, "ubi_precheck.py"),
                           img, a.sysupgrade]).returncode


if __name__ == "__main__":
    sys.exit(main())
