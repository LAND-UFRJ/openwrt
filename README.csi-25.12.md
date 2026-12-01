# csi-25.12 — OpenWrt 25.12 + CSI (mt76)

Branch de trabalho do rebase CSI: **OpenWrt 24.10.1 → 25.12** (kernel 6.12.94), validado em hardware
(2026-11-30): Cudy WR3000 v1 (MT7916 2x2), TP-Link EX521 v1 (MT7976 DBDC) e Acer Predator W6x
(MT7976 4x4, profile stock), mesh 802.11s LAND-BH5 (canal 36/HE80, wpad-mesh-mbedtls) e coleta
de CSI real end-to-end nos três dispositivos.

## O que tem neste branch (sobre a base `openwrt-25.12`)

| Item | Onde |
|---|---|
| Patches CSI do mt76 (base `39c960c3`, kernel 6.12) | `package/kernel/mt76/patches/1000-*.patch` (debug tools MTK + sku), `1001-*.patch` (CSI: vendor.c/h, data_i/data_q), `1002-*.patch` (ch_bw/data_num nos dumps) |
| Coletor CSIdump (C++17, pin `GustavoCuri1501/MtkCSIdump@a0ef980`) | `package/utils/csidump/` (CMake + procd + UCI; defaults `enabled=0`; init.d espera as ifaces mesh no boot, 60 s) |
| Device TP-Link EX521 v1 (MT7981 + switch AN8855, A/B slots UBI) | `target/linux/mediatek/dts/mt7981b-tplink-ex521-v1.dts` + board files + `platform_do_upgrade` A/B em `base-files/lib/upgrade/platform.sh` |
| iperf3 nos 4 devices (geração de tráfego p/ CSI) | `target/linux/mediatek/image/filogic.mk` (`DEVICE_PACKAGES`) |
| Pipeline UBI do EX521 (pack + verificação) | `scripts/ex521/` (ver README lá) |
| Harness de testes de capacidade CSI | `scripts/csi-bench/` (ver README lá) |

W6x e Cudy WR3000 v1 são suporte **upstream** — o branch só adiciona `iperf3` aos perfis deles.

## Como buildar

**Um profile por build** (conflito conhecido de apk entre profiles: `wpad-mesh-mbedtls` ×
`wpad-basic-mbedtls`; MULTI_PROFILE falha):

```sh
# exemplo: EX521 (config pronto na VM de build: .config.csi-ex521-only)
make defconfig && make -j$(nproc)
# artefatos: bin/targets/mediatek/filogic/openwrt-mediatek-filogic-tplink_ex521-v1-*.bin
```

Pegadinhas de config (já corrigidas nos `.config.csi-*` da VM, recriar do zero exige rever):
- `# CONFIG_PACKAGE_iperf3 is not set` herdado **vence** o default de `DEVICE_PACKAGES` — precisa `=y` explícito;
- o mesmo vale para os kmods do device (`kmod-mt7915e`, `kmod-mt7986-firmware`, `mt7986-wo-firmware`, `kmod-usb3`, `kmod-leds-ws2812b`);
- `csidump` e `wpad-mesh-mbedtls` devem estar `=y` no config.

## Como cada device flashea

| Device | Método | Nota |
|---|---|---|
| cudy_wr3000-v1 | `sysupgrade` (tar concat kernel+rootfs, 16 MiB NOR) | usar `-n` em installs limpos (padrão da bancada) |
| tplink_ex521-v1 | `sysupgrade` A/B (grava slot INATIVO + flipa `tp_boot_idx` via `fw_setenv`) **ou** UBI raw via U-Boot (`scripts/ex521/`) | primeiro sysupgrade real sobrescreve o slot inativo — backup antes |
| acer_predator-w6x-stock | `sysupgrade` (grava o slot ATIVO, **sem rollback**) | serial + backup de todas as partições obrigatórios |
| acer_predator-w6x-ubootmod | `.itb` para u-boot modificado | somente para unidades já convertidas |

## Estado / pendências conhecidas

- CSI validado nos 3 hardwares (dumped/parsed/sent sem perda com tráfego mesh; fix do boot testado);
- W6x 4x4: ~24% dos frames não parseiam no CSIdump (payload 4x4 > esperado pelo app 2x2) — investigação pendente;
- CSIdump não re-attacha se o peer mesh cair pós-boot (limitação do app, fix futuro no fork MtkCSIdump);
- E2E com coletor/RPi/QuestDB: pendente (lab).

Documentação operacional detalhada (recon/exec/forense dos flashes) vive no vault interno do
projeto (`firmware/csi-25.12/`), não no repo.
