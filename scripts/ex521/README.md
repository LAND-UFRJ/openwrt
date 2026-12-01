# scripts/ex521 — pipeline UBI do TP-Link EX521

Gera `ex521-full-ubi.img` (flash cru via U-Boot: `tftpboot` + `mtd erase ubi1` + `mtd write`)
a partir do `*-tplink_ex521-v1-squashfs-sysupgrade.bin` do build.

## Uso

```sh
python3 pack_ex521_ubi.py <sysupgrade.bin> <saida.img>   # roda ubi_precheck no final e falha se reprovar
python3 ubi_precheck.py <img.ubi>                        # check standalone: FIT magic, data sizes, volume table
python3 ubi_verify.py <img.ubi>                          # dump da volume table (APÓS o fix abaixo)
```

`--image-seq 0x...` fixa o seq p/ build reproduzível (sem ele, EC/hdr_crc variam ~696 B por build,
nenhum byte de dado).

## Lição registrada (bug da imagem v2, 2026-11-30)

A v2 bootava em loop (`Reading from volume 'kernel' ... size 0x0`) porque o kernel-fit era
cortado no **byte 0** do sysupgrade.bin — o payload do volume começava com o header de metadata
ustar em vez do magic FIT `d0 0d fe ed`. Correções deste diretório:

1. `pack_ex521_ubi.py`: recorta o kernel em `0x800` com `len = totalsize` (u32 BE em +4) e o
   rootfs do magic `hsqs` até o fim; confere ambos contra os membros do tar interno;
2. `ubi_verify.py`: `data_size` é `vid[20:24]` (não `vid[8:20]`, que lia padding e dava PASS
   falso na imagem bugada).

**Regra: nunca flashear UBI do EX521 sem o `ubi_precheck` dar PASS.**
