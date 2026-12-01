# bench-capacity — CSI capacity bench (LAND-BH5 mesh, ch36/HE80)

Mede **até quantos pacotes por segundo o csidump consegue processar sem perder CSI**
nos 3 roteadores mesh 802.11s de bancada, gerando tráfego UDP de tamanho fixo
(64 B) com iperf3 e amostrando os contadores `CSI diag` antes/depois de cada janela.

- Orquestrador: `run-bench.sh` — roda **no notebook** (`192.168.42.7`), bash.
- Nós: OpenWrt 25.12, busybox ash, **nada é instalado nos nós**. Cada ação remota é
  um snippet POSIX enviado por stdin (`ssh ... 'sh -s'`).
- Nenhum script altera config dos nós (canal, interface, csidump). Só sobe/derruba
  `iperf3` e lê `/sys`, `logread`, `top`, `free`, `iw`.

## Bancada

| nó | IP LAN | papel |
|---|---|---|
| EX521  | 192.168.69.5 | nó A (bridge com `br-lan`, `enp2s0` do notebook em 192.168.69.50/24) |
| CUDY   | 192.168.69.3 | nó B (Cudy WR3000v1) |
| W6X    | 192.168.69.6 | nó C (hostname `LandWrt-W6x`) |

Mesh: `phy1-mesh0`, canal **36 / HE80** (o mesmo do gateway da casa — ver ressalvas).

### Acesso (3 saltos)

```
máquina local → guscuri@192.168.42.7 (notebook, sem senha)
              → root@<nó>           (chave autorizada, sem senha)
```

`run-bench.sh` usa `ssh -o BatchMode=yes` e testa, por nó, 4 transportes na ordem:

1. `direct` — `ssh root@<ip>`
2. `insecure` — mesmo, com `StrictHostKeyChecking=no UserKnownHostsFile=/dev/null`
   (para host-key alterada depois de reflash)
3. `jump` — **fallback do W6X**: `ssh root@192.168.69.5 "ssh root@192.168.69.6 'sh -s'"`
   (o EX521 bridgeia o mesh em `br-lan`, então o W6X responde pelo mesh)
4. `jump_insecure` — o mesmo com host-key desabilitada

O transporte escolhido aparece no stderr (`ssh w6x via jump`). Se um nó não responder
em nenhum modo, ele sai da amostragem e os pontos que dependem dele são pulados
(`phase1 skip pair ...`), sem abortar a fase inteira; com menos de 2 nós o script aborta
antes de gerar tráfego.

Nenhum sudo é necessário: o notebook só precisa de `ssh`, `iperf3` **não** é usado
localmente (quem gera tráfego são os nós).

## Ordem física (antes de rodar)

1. Posicionar os 3 nós na bancada, distâncias fixas e anotadas (a capacidade de CSI
   depende de MCS/retransmissão, logo de posição). Não mover entre fases.
2. Ligar EX521 → CUDY → W6X e esperar 60 s; confirmar mesh de 3 nós **antes** de medir:
   ```sh
   ssh root@192.168.69.5 'iw dev phy1-mesh0 station dump | grep -E "Station|plink"'
   ```
   Devem aparecer 2 estações `ESTAB` (uma por vizinho).
3. Conferir csidump ativo nos 3 nós (é ele que gera os logs `CSI diag`):
   ```sh
   ssh root@192.168.69.5 'logread | grep "CSI diag" | tail -1'
   ```
   Sem linha `CSI diag:` em 5 s, a fase mede nada — ver ressalvas (`diag_log_interval`).
4. Cabo/enlace do notebook em `enp2s0` (192.168.69.50/24) no EX521.

## Como rodar

Do notebook (`ssh guscuri@192.168.42.7`):

```sh
cd ~/bench-capacity            # ou onde este diretório estiver no notebook

# validação sem tocar hardware: imprime os pontos, -b e portas
./run-bench.sh --phase 1 --dry-run

./run-bench.sh --phase 1 --outdir bench-out/p1
./run-bench.sh --phase 2 --outdir bench-out/p2
./run-bench.sh --phase 3 --outdir bench-out/p3 --p3-pps 500 --p3-duration 60
```

Uma fase por invocação; a conectividade SSH é re-verificada no início de cada uma.
A partir da máquina local, tudo em um comando:

```sh
scp -r bench-capacity guscuri@192.168.42.7:~/ && \
ssh guscuri@192.168.42.7 'cd ~/bench-capacity && ./run-bench.sh --phase 1 --outdir bench-out/p1'
```

Flags principais (`--help` lista todas): `--duration` (janela, default 30 s, mínimo 10 s),
`--settle` (10 s), `--rates` (rampa fase 1), `--rates-p2`, `--p2-recv` (default `w6x`),
`--mesh-if` (default `phy1-mesh0`), `--txbuf-warn` (heurística de saturação, default 8192).

Duração aproximada: fase 1 (30 pontos) ~25 min, fase 2 (8 pontos) ~8 min, fase 3 (1 ponto)
~2 min.

## Fases

### Fase 1 — 6 pares ordenados, rampa por par
`ex521→cudy, ex521→w6x, cudy→ex521, cudy→w6x, w6x→ex521, w6x→cudy`; para cada par a
rampa `100 250 500 1000 2000` pps, 30 s por ponto, 10 s de settle entre pontos.

Por ponto: receptor `iperf3 -s -1 -p 5201` → emissor
`iperf3 -u -c <ip_receptor> -p 5201 -l 64 -b <bps> -t <dur> -P 1`.

### Fase 2 — dois emissores simultâneos
Receptor fixo (`--p2-recv`, default W6X), emissores `ex521` (porta 5201) e `cudy`
(porta 5202), cada um com seu próprio servidor no receptor. Rampa de **total**
`250 500 1000 2000` pps em duas combinações: `eq` (50/50) e `mix70` (70/30, o 70% no
`ex521`). Divisões por total em pps:

| total pps | eq (cada) | mix70 (ex521 / cudy) |
|---|---|---|
| 250  | 125 / 125 | 175 / 75 |
| 500  | 250 / 250 | 350 / 150 |
| 1000 | 500 / 500 | 700 / 300 |
| 2000 | 1000 / 1000 | 1400 / 600 |

### Fase 3 — circular A→B→C→A
`ex521→cudy` (5201), `cudy→w6x` (5202), `w6x→ex521` (5203), simultâneos, taxa fixa
`--p3-pps` (default 500 pps cada = 1500 pps no ar), `--p3-duration` (default 60 s).
Nesta fase o CSV agrega os deltas de csidump dos **três** nós (todos enviam e recebem).

## Mapa pps → `-b` do iperf3

Payload `-l 64`; no ar cada datagrama ocupa 64 + 20 (IP) + 8 (UDP) = **92 B = 736 bits**.
Logo `bps = pps × 736`. O script passa `-b` **em bits/s, sem sufixo** (evita a ambiguidade
de `K/M` = 1000 ou 1024 entre versões do iperf3).

| pps | `-b` (bits/s) | datagramas em 30 s | em 60 s |
|---|---|---|---|
| 100  | 73 600    | 3 000  | 6 000  |
| 250  | 184 000   | 7 500  | 15 000 |
| 500  | 368 000   | 15 000 | 30 000 |
| 1000 | 736 000   | 30 000 | 60 000 |
| 2000 | 1 472 000 | 60 000 | 120 000 |

Conferência: 2 000 pps × 736 = 1 472 000 bits/s ≈ 1,47 Mbit/s (o gargalo medido é
processamento de CSI, não banda). Na fase 2/3 o `-b` de cada emissor é a fração
correspondente do total.

## Saídas

```
<outdir>/points.csv     1 linha por ponto de teste
<outdir>/raw/<testid>.log  bruto: amostras antes/depois de todos os nós + stdout de
                           cliente e servidor iperf3 + ts do notebook
<outdir>/summary.txt    pico por fase/receptor + todas as linhas daquela combinação
```

`points.csv`:

| coluna | origem |
|---|---|
| `phase`, `pair`, `rate_pps`, `dur_s` | parâmetros do ponto |
| `csidump_dumped_delta`, `..._parsed_delta`, `..._sent_delta` | diferença dos contadores entre as amostras antes/depois (`logread \| grep "CSI diag" \| tail -1`); na fase 3 soma dos 3 nós, nas fases 1/2 só do receptor |
| `txbuf_cap` | maior `txbuf_cap=` observado nas duas amostras (capacidade do buffer de saída, indicador de saturação) |
| `datagrams_total`, `datagrams_lost` | soma dos fluxos, lidos do **stdout do servidor** (`iperf3 -s -1`); se o servidor não reportar, cai para o relatório do cliente (nota no `raw`) |
| `jitter_ms` | maior jitter entre os fluxos (-1 = não reportado) |
| `temp_max_c` | maior zona térmica entre os nós amostrados, pós-janela |
| `load1`, `memfree_kb` | `top -b -n1` / `free` do **receptor** após a janela (fase 3: `cudy`, o nó do meio) |
| `rx_pps_real` | `(datagrams_total - datagrams_lost) / dur_s` — pps efetivamente entregues |
| `notes` | falhas do ponto; códigos: `server_down:<flow>`, `client_timeout:<flow>`, `server_timeout:<flow>`, `no_loss_report:<fluxo>`, `loss_from_client_report`, `no_diag:<nó>`, `no_env_sample:<nó>`, `counter_reset_or_instance_interleave` (separados por `;`) |

`summary.txt`: `peak_pps` por (fase, receptor) = **maior taxa com `dumped_delta > 0`,
`parsed/dumped ≥ 0,98` e `txbuf_cap ≤ --txbuf-warn`** (default 8192). `txbuf_cap` é
capacidade de buffer, não ocupação, então o critério é heurístico: ajuste
`--txbuf-warn` se a sua build estagnar em outro patamar. Cada linha traz os deltas
completos para reinterpretar.

## Robustez embutida

- `killall iperf3` (+`-9`) em **todos** os nós no início e no fim de cada janela.
- Cada cliente tem timeout `dur+25 s`; cada servidor `20 s` após o cliente. Estourou,
  mata o ssh local e o `killall` seguinte limpa o órfão.
- Servidor que morre antes do cliente começar → ponto marcado
  `server_down:<node>:<port>` e segue para o próximo.
- Amostras que falham → `no_diag:<node>` em `notes`, ponto continua no CSV.
- Deltas negativos → `counter_reset_or_instance_interleave` em `notes`.

## Ressalvas (leia antes de concluir qualquer número)

1. **Canal 36 compartilhado com o gateway da casa.** Todo tráfego da casa no mesmo
   canal entra como CCA/interferência na bancada. Rode as fases com a casa em regime
   normal e anote no log; comparações entre execuções só valem se a carga da casa for
   parecida. Se possível, repita a fase 1 inteira uma segunda vez.
2. **Clocks dos nós sem NTP.** Toda correlação usa os timestamps do **notebook**
   (`date -Iseconds` nas amostras). Não compare horários entre nós.
3. **`CSI diag` a cada 5 s** (`diag_log_interval=5`). Janelas curtas (<10 s) não
   resolvem os deltas; por isso `--duration` < 10 s é rejeitado. A amostra "depois"
   pode estar até 5 s defasada do fim real da janela.
4. **`tail -1` pega só a última instância** que logou. Com `csidump.phy0` e
   `csidump.phy1` habilitados, as duas escrevem a mesma linha sem tag de phy e o
   `tail -1` pode alternar entre instâncias — isso aparece como delta negativo e é
   anotado no CSV. Para números limpos, desabilite a instância que não interessa
   (`uci set csidump.phy0.enabled=0; /etc/init.d/csidump restart`) — **o script não faz
   isso**, é decisão de bancada.
5. **Emissores não são sincronizados.** Cada cliente é lançado num ssh separado;
   skew de ~0,5–1 s. Irrelevante para janelas de 30–60 s, não para rajadas curtas.
6. **Perda medida no receptor.** O relatório do cliente UDP conta o que ele *enviou*;
   a perda real vem do servidor (`iperf3 -s -1` imprime no stdout, capturado no `raw`).
   Sem servidor o CSV fica com `datagrams_total/lost` vazios e `rx_pps_real = -`.
7. **`iperf3 -s -1` aceita um único teste**, por isso a fase 2/3 usa um servidor por
   fluxo em portas distintas (5201/5202/5203) em vez de um servidor persistente.
8. Nada aqui instala pacotes nem flasheia nada; ao terminar, os nós ficam sem `iperf3`
   rodando (último `killall`).

## Verificação sem hardware

```sh
bash -n run-bench.sh                     # sintaxe
./run-bench.sh --phase 1 --dry-run       # 30 pontos + -b calculados
./run-bench.sh --phase 2 --dry-run       # 8 pontos, divisões eq/mix70
./run-bench.sh --phase 3 --dry-run       # 3 fluxos, 3 portas
```

`--dry-run` também confirma os IPs de destino e qual nó hospeda cada servidor.
