#!/usr/bin/env bash
# run-bench.sh — CSI capacity bench on the LAND-BH5 802.11s mesh bench (3x OpenWrt 25.12, ch36/HE80).
#
# Runs ON the notebook 192.168.42.7 (Ubuntu, bash). Nothing is installed on the nodes:
# every remote action is a POSIX-sh snippet (busybox ash) piped over ssh -o BatchMode=yes.
# Access: local -> guscuri@192.168.42.7 -> root@<node> (keys). w6x may be unreachable
# directly; then the hop falls back to "ssh root@ex521 -> ssh root@w6x" over the mesh.
#
# See README.md. Nothing here touches hardware state except iperf3 processes it starts.

set -uo pipefail

PROG=${0##*/}

# ---------------- defaults ----------------
PHASE=""
OUTDIR=""
DUR=30
SETTLE=10
RATES="100 250 500 1000 2000"
RATES_P2="250 500 1000 2000"
P3_PPS=500
P3_DUR=60
P2_RECV="w6x"
MESH_IF="phy1-mesh0"
TXBUF_WARN=8192
DRY=0

# ---------------- node table ----------------
NODES="ex521 cudy w6x"
declare -A IP=( [ex521]=192.168.69.5 [cudy]=192.168.69.3 [w6x]=192.168.69.6 )
declare -A JUMP=( [w6x]=ex521 )
declare -A SSH_MODE=( [ex521]="" [cudy]="" [w6x]="" )
P1_PORT=5201
P2_PORT_A=5201
P2_PORT_B=5202
P3_PORT_A=5201
P3_PORT_B=5202
P3_PORT_C=5203

SSH_BASE=(-o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new -o LogLevel=ERROR)
SSH_INSECURE=(-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)

usage() {
	cat <<EOF
usage: $PROG --phase <1|2|3> [--outdir DIR] [--duration SEC] [options]

  --phase 1|2|3        phase to run (required unless --dry-run)
  --outdir DIR         output dir (default bench-out/<timestamp>)
  --duration SEC       per-point window (default $DUR)
  --settle SEC         idle between points (default $SETTLE)
  --rates "L"          phase 1 pps ramp (default "$RATES")
  --rates-p2 "L"       phase 2 total pps ramp (default "$RATES_P2")
  --p3-pps N           phase 3 per-flow pps (default $P3_PPS)
  --p3-duration SEC    phase 3 window (default $P3_DUR)
  --p2-recv NODE       phase 2 receiver (default $P2_RECV)
  --mesh-if IF         mesh interface for station dump (default $MESH_IF)
  --txbuf-warn N       txbuf_cap considered saturated above N (default $TXBUF_WARN)
  --dry-run            print the plan + derived pps/-b values, touch no hardware
  -h, --help           this text
EOF
}

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
ts() { date -Iseconds; }

# ---------------- arg parsing ----------------
while [ $# -gt 0 ]; do
	case "$1" in
	--phase) PHASE=${2:-}; shift 2 ;;
	--outdir) OUTDIR=${2:-}; shift 2 ;;
	--duration) DUR=${2:-}; shift 2 ;;
	--settle) SETTLE=${2:-}; shift 2 ;;
	--rates) RATES=${2:-}; shift 2 ;;
	--rates-p2) RATES_P2=${2:-}; shift 2 ;;
	--p3-pps) P3_PPS=${2:-}; shift 2 ;;
	--p3-duration) P3_DUR=${2:-}; shift 2 ;;
	--p2-recv) P2_RECV=${2:-}; shift 2 ;;
	--mesh-if) MESH_IF=${2:-}; shift 2 ;;
	--txbuf-warn) TXBUF_WARN=${2:-}; shift 2 ;;
	--dry-run) DRY=1; shift ;;
	-h|--help) usage; exit 0 ;;
	*) echo "unknown arg: $1" >&2; usage >&2; exit 2 ;;
	esac
done

is_uint() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) return 0 ;; esac; }
is_uint "$DUR" || { echo "--duration must be an integer" >&2; exit 2; }
is_uint "$SETTLE" || { echo "--settle must be an integer" >&2; exit 2; }
[ "$DUR" -ge 10 ] || { echo "--duration < 10s cannot resolve 5s csidump deltas" >&2; exit 2; }
[ -n "$PHASE" ] || [ "$DRY" -eq 1 ] || { usage >&2; exit 2; }

# pps -> iperf3 -b in plain bits/sec. 64B payload + 20B IP + 8B UDP = 92B = 736 bit/pkt.
pps_to_bps() { echo $(( $1 * 736 )); }

# ---------------- ssh layer ----------------
node_ip() { printf '%s' "${IP[$1]:-}"; }

# node_ssh_raw <node> <remote-command>  (stdin is forwarded to the remote command)
node_ssh_raw() {
	local node="$1" cmd="$2" ip jump
	ip=$(node_ip "$node")
	[ -n "$ip" ] || return 2
	case "${SSH_MODE[$node]:-direct}" in
	direct)
		ssh "${SSH_BASE[@]}" "root@$ip" "$cmd" ;;
	insecure)
		ssh "${SSH_BASE[@]}" "${SSH_INSECURE[@]}" "root@$ip" "$cmd" ;;
	jump)
		jump=${JUMP[$node]:-}
		[ -n "$jump" ] || return 2
		ssh "${SSH_BASE[@]}" "root@$(node_ip "$jump")" \
			"ssh -o BatchMode=yes -o ConnectTimeout=8 root@$ip $(printf '%q' "$cmd")" ;;
	jump_insecure)
		jump=${JUMP[$node]:-}
		[ -n "$jump" ] || return 2
		ssh "${SSH_BASE[@]}" "${SSH_INSECURE[@]}" "root@$(node_ip "$jump")" \
			"ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@$ip $(printf '%q' "$cmd")" ;;
	*)
		return 2 ;;
	esac
}

# node_sh <node>  — pipe a POSIX-sh script to the node on stdin
node_sh() { node_ssh_raw "$1" 'sh -s'; }

# node_connect <node> — pick the first working transport, record it in SSH_MODE
node_connect() {
	local node="$1" mode out
	for mode in direct insecure jump jump_insecure; do
		case "$mode" in
		jump|jump_insecure) [ -n "${JUMP[$node]:-}" ] || continue ;;
		esac
		SSH_MODE[$node]="$mode"
		out=$(printf 'echo ok\n' | node_ssh_raw "$node" 'sh -s' 2>/dev/null | tr -d '\r')
		if [ "$out" = "ok" ]; then
			log "ssh $node via $mode"
			return 0
		fi
	done
	SSH_MODE[$node]=""
	log "ssh $node FAILED (direct, insecure, jump)"
	return 1
}

# ---------------- remote sampler (busybox ash, no packages) ----------------
# @IF@ is replaced with $MESH_IF. Counters are cumulative since csidump start;
# the orchestrator diffs the before/after samples.
COLLECT_SCRIPT=$(cat <<'EOS'
echo "--- diag"
logread | grep "CSI diag" | tail -2
echo "--- thermal"
for z in /sys/class/thermal/thermal_zone*/temp; do
	[ -r "$z" ] || continue
	echo "zone $z $(cat "$z" 2>/dev/null)"
done
echo "--- top"
top -b -n1 2>/dev/null | head -5
echo "--- free"
free 2>/dev/null
echo "--- stations"
iw dev @IF@ station dump 2>/dev/null | grep -E "Station|signal|rx packets|tx packets|plink"
echo "--- end"
EOS
)

collect_script() { printf '%s\n' "${COLLECT_SCRIPT//@IF@/$MESH_IF}"; }

# ---------------- parsers ----------------
# parse_diag <file> -> "dumped parsed sent txbuf_cap" from the last "CSI diag" line
parse_diag() {
	awk '
	/dumped=/ {
		for (i = 1; i <= NF; i++) {
			if ($i ~ /^dumped=/) d = substr($i, 8)
			else if ($i ~ /^parsed=/) p = substr($i, 8)
			else if ($i ~ /^sent=/) s = substr($i, 6)
			else if ($i ~ /^txbuf_cap=/) t = substr($i, 11)
		}
	}
	END { print (d == "" ? "" : d), (p == "" ? "" : p), (s == "" ? "" : s), (t == "" ? "" : t) }
	' "$1"
}

# parse_temp_max <file> -> max thermal zone in Celsius, 1 decimal ("" if none)
parse_temp_max() {
	awk '
	/^zone .*\/temp / {
		v = $NF + 0
		if (v > 0 && v > max) max = v
	}
	END { if (max > 0) printf "%.1f", max / 1000; }
	' "$1"
}

# parse_load1 <file> — first field of "Load average:" inside the top block
parse_load1() {
	awk '/Load average:/ { print $3; exit }' "$1"
}

# parse_memfree <file> — free column of the Mem: line (kB)
parse_memfree() {
	awk '/^--- free/ { inblk = 1; next } /^--- / { inblk = 0 }
	     inblk && /^Mem:/ { v = $4; gsub(/[^0-9]/, "", v); print v; exit }' "$1"
}

# parse_udp <server-log> <client-log> -> "lost total jitter_ms src"
# Loss is measured at the receiver: prefer the iperf3 server stdout, fall back to the client.
parse_udp() {
	local srv="$1" cli="$2" f="" src=""
	if [ -s "$srv" ] && grep -qE '[0-9]+/[0-9]+' "$srv"; then
		f="$srv"; src=srv
	elif [ -s "$cli" ] && grep -qE '[0-9]+/[0-9]+' "$cli"; then
		f="$cli"; src=cli
	fi
	if [ -z "$f" ]; then
		printf '0 0 -1 none\n'
		return 0
	fi
	awk -v src="$src" '
	/[0-9]+\/[0-9]+/ {
		if (match($0, /[0-9]+\/[0-9]+/)) {
			split(substr($0, RSTART, RLENGTH), a, "/")
			l = a[1]; t = a[2]
		}
		if (match($0, /[0-9]+\.[0-9]+ *ms/)) {
			j = substr($0, RSTART, RLENGTH)
			sub(/ *ms$/, "", j)
		}
		found = 1
	}
	END { if (!found) print "0 0 -1 none"; else print l, t, j, src }
	' "$f"
}

# ---------------- process control ----------------
SRV_PID=""
CLI_PID=""

start_server() { # node port logfile
	printf 'exec iperf3 -s -1 -p %s\n' "$2" | node_sh "$1" >"$3" 2>&1 &
	SRV_PID=$!
}

start_client() { # node dstip port bps dur logfile
	printf 'exec iperf3 -u -c %s -p %s -l 64 -b %s -t %s -P 1\n' "$2" "$3" "$4" "$5" |
		node_sh "$1" >"$6" 2>&1 &
	CLI_PID=$!
}

# wait_pid_timeout <pid> <seconds> -> 0 done, 124 killed
wait_pid_timeout() {
	local pid="$1" tmo="$2" i=0
	while kill -0 "$pid" 2>/dev/null; do
		if [ "$i" -ge "$tmo" ]; then
			kill -TERM "$pid" 2>/dev/null
			sleep 1
			kill -KILL "$pid" 2>/dev/null
			wait "$pid" 2>/dev/null
			return 124
		fi
		sleep 1
		i=$((i + 1))
	done
	wait "$pid" 2>/dev/null
	return 0
}

# Every node gets a killall before and after each window: no orphan iperf3 may survive
# and poison the next point.
cleanup_nodes() {
	local n
	for n in $NODES; do
		[ -n "${SSH_MODE[$n]:-}" ] || continue
		printf 'killall iperf3 >/dev/null 2>&1\nsleep 1\nkillall -9 iperf3 >/dev/null 2>&1\nexit 0\n' |
			node_sh "$n" >/dev/null 2>&1
	done
}

# sample_all <dir> <before|after> — one file per node, tagged with notebook timestamps
sample_all() {
	local dir="$1" tag="$2" n rc
	for n in $NODES; do
		{
			printf '##### collect node=%s tag=%s ts=%s\n' "$n" "$tag" "$(ts)"
			collect_script | node_sh "$n" 2>&1
			rc=$?
			printf '##### collect_end node=%s ts=%s rc=%s\n' "$n" "$(ts)" "$rc"
		} >"$dir/$tag.$n.txt"
	done
}

# ---------------- one test point ----------------
# run_window <testid> <phase> <pairlabel> <rate_pps> <dur> <recvlabel> <agg-nodes> <flows...>
# flow spec: node:port:bps:dstnode
run_window() {
	local testid="$1" phase="$2" pair="$3" pps="$4" dur="$5" recv="$6" agg="$7"
	shift 7
	local flows=("$@")
	local raw="$RAW_DIR/$testid.log" samp="${TMPD:-/tmp}/samp"
	local notes="" i f fnode fport fbps fdst n
	local spids=() cpids=() clog=() up=()

	if [ "$DRY" -eq 1 ]; then
		printf 'point %-28s phase=%s pps=%-4s dur=%-3s pair=%s agg=%s\n' \
			"$testid" "$phase" "$pps" "$dur" "$pair" "$agg"
		for f in "${flows[@]}"; do
			IFS=: read -r fnode fport fbps fdst <<<"$f"
			printf '   %-6s: iperf3 -u -c %-13s -p %s -l 64 -b %-8s -t %s -P 1\n' \
				"$fnode" "$(node_ip "$fdst")" "$fport" "$fbps" "$dur"
			printf '   %-6s: iperf3 -s -1 -p %s\n' "$fdst" "$fport"
		done
		return 0
	fi

	cleanup_nodes
	mkdir -p "$samp"
	rm -f "$samp"/*.txt 2>/dev/null
	{
		printf '===== testid=%s phase=%s rate_pps=%s dur_s=%s recv=%s\n' "$testid" "$phase" "$pps" "$dur" "$recv"
		printf '===== pair=%s agg_nodes=%s mesh_if=%s start=%s\n' "$pair" "$agg" "$MESH_IF" "$(ts)"
		for f in "${flows[@]}"; do printf '===== flow=%s dst_ip=%s\n' "$f" "$(node_ip "${f##*:}")"; done
	} >"$raw"

	sample_all "$samp" before
	for n in $NODES; do cat "$samp/before.$n.txt" >>"$raw"; done

	# 1) receivers first, one iperf3 -s -1 per flow on its own port
	for f in "${flows[@]}"; do
		IFS=: read -r fnode fport fbps fdst <<<"$f"
		start_server "$fdst" "$fport" "$TMPD/srv_${testid}_${fport}.log"
		spids+=("$SRV_PID")
	done
	sleep 2
	for i in "${!spids[@]}"; do
		if kill -0 "${spids[$i]}" 2>/dev/null; then
			up+=("${flows[$i]}")
		else
			notes="$notes server_down:${flows[$i]};"
		fi
	done

	# 2) senders, all in parallel (ssh stagger ~1s; covered by the window length)
	for f in "${up[@]}"; do
		IFS=: read -r fnode fport fbps fdst <<<"$f"
		start_client "$fnode" "$(node_ip "$fdst")" "$fport" "$fbps" "$dur" \
			"$TMPD/cli_${testid}_${fnode}_${fport}.log"
		cpids+=("$CLI_PID")
		clog+=("$TMPD/cli_${testid}_${fnode}_${fport}.log")
		printf '===== client ts=%s node=%s dst=%s port=%s bps=%s dur=%s\n' \
			"$(ts)" "$fnode" "$(node_ip "$fdst")" "$fport" "$fbps" "$dur" >>"$raw"
	done
	for i in "${!cpids[@]}"; do
		wait_pid_timeout "${cpids[$i]}" $((dur + 25)) || notes="$notes client_timeout:${up[$i]%%:*}:${up[$i]#*:};"
	done
	for i in "${!spids[@]}"; do
		wait_pid_timeout "${spids[$i]}" 20 || notes="$notes server_timeout:${flows[$i]};"
	done

	sample_all "$samp" after
	for n in $NODES; do cat "$samp/after.$n.txt" >>"$raw"; done

	# 3) raw iperf output, then make sure no iperf3 survives anywhere
	for f in "${flows[@]}"; do
		IFS=: read -r fnode fport fbps fdst <<<"$f"
		for x in "$TMPD/srv_${testid}_${fport}.log" "$TMPD/cli_${fnode}_${fport}.log"; do
			[ -s "$x" ] || continue
			printf '===== iperf log=%s\n' "${x##*/}" >>"$raw"
			cat "$x" >>"$raw"
		done
	done
	cleanup_nodes

	# 4) reduce: csidump deltas (summed over the CSV nodes), loss, environment
	local have_diag=1 d_dump=0 d_parsed=0 d_sent=0 txb=0 neg=0
	local bd bp bs bt ad ap as at b a
	for n in $agg; do
		b=$(parse_diag "$samp/before.$n.txt")
		a=$(parse_diag "$samp/after.$n.txt")
		read -r bd bp bs bt <<<"$b"
		read -r ad ap as at <<<"$a"
		if [ -z "${bd:-}" ] || [ -z "${ad:-}" ]; then
			have_diag=0
			notes="$notes no_diag:$n;"
			continue
		fi
		[ $((ad - bd)) -lt 0 ] && neg=1
		[ $((ap - bp)) -lt 0 ] && neg=1
		[ $((as - bs)) -lt 0 ] && neg=1
		d_dump=$((d_dump + ad - bd))
		d_parsed=$((d_parsed + ap - bp))
		d_sent=$((d_sent + as - bs))
		[ "${bt:-0}" -gt "$txb" ] 2>/dev/null && txb=$bt
		[ "${at:-0}" -gt "$txb" ] 2>/dev/null && txb=$at
	done
	[ "$neg" -eq 1 ] && notes="$notes counter_reset_or_instance_interleave;"

	local total=0 lost=0 jit=-1 have_loss=1 losssrc="" nflows=0
	local l t j src
	for f in "${flows[@]}"; do
		IFS=: read -r fnode fport fbps fdst <<<"$f"
		read -r l t j src <<<"$(parse_udp "$TMPD/srv_${testid}_${fport}.log" "$TMPD/cli_${fnode}_${fport}.log")"
		if [ "$src" = none ]; then
			notes="$notes no_loss_report:${fnode}:${fport};"
			continue
		fi
		nflows=$((nflows + 1))
		total=$((total + t))
		lost=$((lost + l))
		awk -v a="$j" -v b="$jit" 'BEGIN{ exit !(a+0 > b+0) }' && jit=$j
		losssrc="${losssrc:+$losssrc,}$src"
	done
	[ "$nflows" -eq 0 ] && have_loss=0
	case "$losssrc" in *cli*) notes="$notes loss_from_client_report;" ;; esac

	local tmax="" load="" mfree="" rxp=""
	for n in $NODES; do
		t=$(parse_temp_max "$samp/after.$n.txt")
		[ -n "$t" ] && awk -v a="$t" -v b="$tmax" 'BEGIN{ exit !(a+0 > b+0) }' && tmax=$t
	done
	if [ -s "$samp/after.$recv.txt" ]; then
		load=$(parse_load1 "$samp/after.$recv.txt")
		mfree=$(parse_memfree "$samp/after.$recv.txt")
	else
		notes="$notes no_env_sample:$recv;"
	fi
	if [ "$have_loss" -eq 1 ] && [ "$total" -gt 0 ]; then
		rxp=$(awk -v t="$total" -v l="$lost" -v d="$dur" 'BEGIN{ printf "%.1f", (t - l) / d }')
	fi

	# 5) one CSV row per point
	printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
		"$phase" "${pair//,/;}" "$pps" "$dur" \
		"$([ "$have_diag" -eq 1 ] && echo "$d_dump")" \
		"$([ "$have_diag" -eq 1 ] && echo "$d_parsed")" \
		"$([ "$have_diag" -eq 1 ] && echo "$d_sent")" \
		"$([ "$have_diag" -eq 1 ] && echo "$txb")" \
		"$([ "$have_loss" -eq 1 ] && echo "$total")" \
		"$([ "$have_loss" -eq 1 ] && echo "$lost")" \
		"$jit" "${tmax:--}" "${load:--}" "${mfree:--}" "${rxp:--}" \
		"${notes//,/;}" >>"$OUTDIR/points.csv"

	log "$testid dumped=$d_dump parsed=$d_parsed sent=$d_sent txbuf=$txb loss=$lost/$total rx_pps=${rxp:--}${notes:+ |$notes}"
}

# ---------------- phases ----------------
node_ok() { case " $NODES " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }

phase1() {
	local a b r bps tid
	for p in "ex521 cudy" "ex521 w6x" "cudy ex521" "cudy w6x" "w6x ex521" "w6x cudy"; do
		set -- $p
		a=$1
		b=$2
		if ! node_ok "$a" || ! node_ok "$b"; then
			log "phase1 skip pair $a->$b (node unreachable)"
			continue
		fi
		for r in $RATES; do
			bps=$(pps_to_bps "$r")
			tid="p1_${a}_to_${b}_${r}pps"
			run_window "$tid" 1 "${a}->${b}" "$r" "$DUR" "$b" "$b" "${a}:${P1_PORT}:${bps}:${b}"
			sleep "$SETTLE"
		done
	done
}

phase2() {
	local name sa sb r bps b1 tid
	for combo in "50 50 eq" "70 30 mix70"; do
		set -- $combo
		sa=$1
		sb=$2
		name=$3
		if ! node_ok ex521 || ! node_ok cudy || ! node_ok "$P2_RECV"; then
			log "phase2 skip combo $name (node unreachable)"
			continue
		fi
		for r in $RATES_P2; do
			bps=$(pps_to_bps "$r")
			b1=$((bps * sa / 100))
			tid="p2_${name}_${r}pps"
			run_window "$tid" 2 "ex521+cudy->${P2_RECV}(${name})" "$r" "$DUR" "$P2_RECV" "$P2_RECV" \
				"ex521:${P2_PORT_A}:${b1}:${P2_RECV}" \
				"cudy:${P2_PORT_B}:$((bps - b1)):${P2_RECV}"
			sleep "$SETTLE"
		done
	done
}

phase3() {
	local bps
	bps=$(pps_to_bps "$P3_PPS")
	if ! node_ok ex521 || ! node_ok cudy || ! node_ok w6x; then
		log "phase3 needs all three nodes, aborting"
		return 1
	fi
	run_window "p3_circular_${P3_PPS}pps" 3 "ex521->cudy+cudy->w6x+w6x->ex521" \
		"$P3_PPS" "$P3_DUR" "cudy" "$NODES" \
		"ex521:${P3_PORT_A}:${bps}:cudy" \
		"cudy:${P3_PORT_B}:${bps}:w6x" \
		"w6x:${P3_PORT_C}:${bps}:ex521"
}

# ---------------- summary ----------------
# Peak = highest pps whose window kept CSI complete (parsed/dumped >= 0.98) with
# txbuf_cap below the saturation heuristic.
write_summary() {
	local csv="$OUTDIR/points.csv" tmax="${TXBUF_WARN}"
	{
		printf '# summary %s\n' "$(ts)"
		printf '# phase/receiver peaks: dumped_delta>0, parsed/dumped>=0.98, txbuf_cap<=%s\n' "$tmax"
		printf '# columns: pps dumped_delta parsed_delta sent_delta txbuf_cap lost/total status notes\n'
		awk -F, -v warn="$tmax" '
		function receiver(p,   x) {
			if (match(p, /->/)) {
				x = substr(p, RSTART + 2)
				sub(/[ (+].*$/, "", x)
				return x
			}
			return p
		}
		NR == 1 { next }
		{
			r = receiver($2)
			d = $5 + 0; p = $6 + 0; tb = $8 + 0; pps = $3 + 0
			ok = (d > 0 && p > 0 && (p / d) >= 0.98 && tb <= warn)
			key = $1 "|" r
			if (!(key in seen)) { seen[key] = 1; order[++n] = key }
			cnt[key]++
			if (ok) { okc[key]++; if (pps > peak[key]) peak[key] = pps }
			rows[key] = rows[key] sprintf("  pps=%-5s dumped=%-6s parsed=%-6s sent=%-6s txbuf=%-5s lost=%-5s/%-6s %-2s %s\n",
				$3, $5, $6, $7, $8, $10, $9, (ok ? "OK" : "-"), $16)
		}
		END {
			for (i = 1; i <= n; i++) {
				k = order[i]
				split(k, a, "|")
				printf "\nphase %s  receiver %-6s  peak_pps=%s  (%d/%d clean windows)\n",
					a[1], a[2], (k in peak ? peak[k] : "none"), okc[k], cnt[k]
				printf "%s", rows[k]
			}
		}' "$csv"
	} >"$OUTDIR/summary.txt"
	log "summary -> $OUTDIR/summary.txt"
}

# ---------------- main ----------------
main() {
	local n reachable="" missing=0

	if [ "$DRY" -eq 1 ]; then
		OUTDIR="${OUTDIR:-dry-run}"
		RAW_DIR="$OUTDIR/raw"
		case "$PHASE" in
		1) phase1 ;;
		2) phase2 ;;
		3) phase3 ;;
		*) usage >&2; exit 2 ;;
		esac
		exit 0
	fi

	OUTDIR=${OUTDIR:-"bench-out/$(date +%Y%m%d-%H%M%S)"}
	RAW_DIR="$OUTDIR/raw"
	mkdir -p "$RAW_DIR" || exit 2
	if [ ! -s "$OUTDIR/points.csv" ]; then
		printf 'phase,pair,rate_pps,dur_s,csidump_dumped_delta,csidump_parsed_delta,csidump_sent_delta,txbuf_cap,datagrams_total,datagrams_lost,jitter_ms,temp_max_c,load1,memfree_kb,rx_pps_real,notes\n' \
			>"$OUTDIR/points.csv"
	fi
	TMPD=$(mktemp -d)
	trap 'rm -rf "$TMPD"' EXIT

	# connectivity gate before any traffic
	for n in $NODES; do
		if node_connect "$n"; then reachable="$reachable $n"; else missing=$((missing + 1)); fi
	done
	NODES=${reachable# }
	if [ "$missing" -gt 0 ]; then
		log "unreachable node(s): $missing -> continuing with:$NODES"
	fi
	if [ "$(printf '%s' "$NODES" | wc -w)" -lt 2 ]; then
		log "fewer than two nodes reachable, aborting"
		exit 3
	fi

	case "$PHASE" in
	1) phase1 ;;
	2) phase2 ;;
	3) phase3 ;;
	*) usage >&2; exit 2 ;;
	esac

	cleanup_nodes
	write_summary
	log "done: $OUTDIR/points.csv + $OUTDIR/summary.txt"
}

main "$@"
