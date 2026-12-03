#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# veth-bench: veth benchmark and stress check. Run as root on the kernel
# under test, in a VM or under virtme-ng (see vng.sh).
#
# Sets up a veth pair with GRO on and TSO off, so that every packet takes
# the NAPI ptr_ring path. When the ring is full, veth stops the txq of the
# sender and its NAPI wakes it again. pktgen floods the qdisc of veth_tw0,
# and ping measures the latency through the same qdisc, 100 times per
# second. On kernels with BQL on veth its limit and inflight are sampled.
#
# Every combination of --napi mode, --nrules and --coal-usecs is run
# --runs times and gives one result line. --iperf measures iperf3 TCP and
# 64 byte UDP throughput instead, with noqueue in softirq NAPI and with
# --qdisc in each --napi mode. At the end of every run the peer's NAPI is
# deleted and re-added under traffic, and ping must still get through.
#
# --nrules N puts N iptables rules into the peer netns, which slows down
# the consumer. --coal-usecs sets the BQL coal_usecs of every txq, in a
# new order for every run. "off" keeps the default coal_usecs but raises
# limit_min to 100000 packets, so that BQL counts but never stops the txq.
#
# --proto limits --iperf to TCP or UDP. --sockbuf raises the socket buffer
# limits net.core.wmem_max and rmem_max and gives every iperf3 socket
# buffers of that size (iperf3 -w). Without it iperf3 keeps the defaults,
# where a single UDP stream rarely fills the ring.
#
# --queues N gives the pair N queues, an mq root with --qdisc per queue and
# one pktgen thread per queue. XPS sends each pktgen thread through a txq
# of its own and ping through txq 0. --streams S runs S iperf3 clients and
# servers, by default one per queue.
#
# --stress changes qdisc, channels, the peer's NAPI and, with BQL on veth,
# coal_usecs under traffic, then deletes the link with packets in flight.
#
# --trace keeps the ping log of every run in trace/ next to the --csv file.
# It also samples the state of txq 0 at both ends about every ms with a
# kprobe: txq and qdisc state, BQL counters, the peer's ring, NAPI and NAPI
# thread. With NAPI polls, NAPI thread and ksoftirqd scheduling, txq wakes
# and qdisc schedules, that goes into an ftrace buffer, which stops at the
# first ping reply of --stall-ms or more. The events around that stall go
# to trace/ too, see stall_report.sh. The offsets for the kprobe come from
# the vmlinux of the kernel (--vmlinux), with gdb. The kernel log of every
# run moves to trace/ as well.
#
# --backtrace MS adds a watcher to --trace, on the trace CPU, which reads
# the packets the NAPI of veth_tw1 took from its ring every ms. When they
# stand still for MS ms in the middle of a run, it marks that in the trace
# and the kernel log and sends an NMI to every CPU for a backtrace (sysrq
# l), again after 2 and 4 times MS, up to 6 times per run. The console
# gets no messages below KERN_EMERG meanwhile, as printing the backtraces
# on a serial console takes long and would lengthen the stall. --backtrace
# 0 sends one NMI per run, 1.5 s in, to test it. See backtrace_report.sh.
#
# All modes fail on a stall or a kernel BUG/WARNING.

set -u
# vng loses stderr without a terminal
exec 2>&1

DURATION=20
QDISC=fq_codel
NAPI="threaded softirq"
NRULES=0
COAL_USECS=-
# limit_min for --coal-usecs off. veth counts BQL in packets, and the ring
# holds 256, so the inflight never gets near it. With a limit this high
# dql_completed_batched() reads the clock only every 8192 completions, so
# it also passes them to DQL far less often than with its own limit.
BQL_OFF_LIMIT=100000
RUNS=1
QUEUES=1
STREAMS=
PROTO="tcp udp"
SOCKBUF=
OLD_WMEM_MAX=
OLD_RMEM_MAX=
PKT_SIZE=64
LABEL=$(uname -r)
CSV=
MODE=benchmark
PIN=1
TRACE=0
STALL_MS=20
BACKTRACE=
CONSOLE_LEVEL=
VMLINUX=./vmlinux

NS=tw_ns
A=veth_tw0
B=veth_tw1
IP_B=10.99.0.2
PG=/proc/net/pktgen
TMP=
BOOT=$(cut -c1-8 /proc/sys/kernel/random/boot_id)
PG_PID=
PING_PID=
SAMPLER=
FAIL=0
TRACEFS=/sys/kernel/tracing
TDIR=
RUN_ID=
TSAMPLERS=
declare -A OFF

# CPUs when pinned, for N queues and S iperf3 streams: ping and the NAPI
# of veth_tw0 (replies) on 0, the producers on 1..S (pktgen: 1..N), the
# iperf3 servers on S+1..2S and the NAPI threads of veth_tw1 on 2S+1..2S+N.
# Softirq NAPI runs on the producer's CPU. --trace samples on 2S+N+1.
CPU_PING=0
CPU_TX=1

usage() {
	cat <<EOF
Usage: $0 [options]
  --duration SEC      traffic time per run (default $DURATION)
  --qdisc NAME        qdisc on both ends (default $QDISC)
  --napi "MODE ..."   threaded and/or softirq NAPI (default "$NAPI")
  --nrules "N ..."    iptables rules in the peer netns (default $NRULES)
  --coal-usecs "C .." BQL coal_usecs: a number, - for the kernel default
                      or off for no BQL limit (default $COAL_USECS)
  --runs N            runs of every combination (default $RUNS)
  --queues N          queues and pktgen threads (default 1)
  --streams N         iperf3 streams, each with its own client and server
                      (default: one per queue)
  --size N            pktgen packet size (default $PKT_SIZE)
  --no-pin            do not pin producer, consumer and ping to CPUs
  --label STR         kernel name in the results (default uname -r)
  --csv FILE          append one line per run to FILE
  --iperf             iperf3 throughput instead of pktgen
  --proto "P ..."     iperf3 protocols, tcp and/or udp (default "$PROTO")
  --sockbuf BYTES     raise net.core.wmem_max and rmem_max to BYTES and
                      use iperf3 -w BYTES (the kernel doubles it)
  --stress            stress check instead of benchmark
  --trace             keep ping logs and an ftrace of the first stall of
                      every run in trace/ next to --csv
  --stall-ms N        RTT in ms that counts as a stall for --trace
                      (default $STALL_MS)
  --backtrace MS      with --trace, NMI backtraces of all CPUs when the
                      NAPI of veth_tw1 takes nothing for MS ms
  --vmlinux FILE      vmlinux of the running kernel, for --trace
                      (default $VMLINUX)
  --summary FILE      print the averages of a CSV file and exit
EOF
	exit 1
}

die() {
	echo "ERROR: $*" >&2
	exit 1
}

nsx() {
	ip netns exec "$NS" "$@"
}

# Mean of every metric per kernel and coal_usecs, and the difference to the
# first line of its table with its 95% confidence interval (Welch). The
# lines are in the order the kernels first appear, each with -, off and
# then rising coal_usecs. The boots are the samples when both sides have
# two or more, else the runs.
summary() {
	[ -s "$1" ] || die "no results in $1"
	awk -F, '
	function stats(k, boots,    i, b, s, q, x) {
		if (boots) {
			N = nb[k]; s = q = 0
			for (i = 1; i <= N; i++) {
				b = bl[k, i]; x = bs[b] / bc[b]
				s += x; q += x * x
			}
		} else {
			N = rn[k]; s = rs[k]; q = rq[k]
		}
		M = s / N
		V = N > 1 ? (q - N * M * M) / (N - 1) : 0
		if (V < 0)
			V = 0
	}
	function tq(df) {
		if (df <= 30)
			return tt[df < 1 ? 1 : int(df)]
		return df <= 60 ? 2.0 : df <= 120 ? 1.98 : 1.96
	}
	function fmt(name, x) {
		if (name ~ /_ms$/)
			return sprintf("%.3f", x)
		if (name ~ /_pct$/)
			return sprintf("%.2f", x)
		return sprintf("%.0f", x)
	}
	# Sort key of a line: kernel, then coal_usecs -, off, 0, 1, ...
	function rank(v,    kv, r) {
		split(v, kv, FS)
		r = kord[kv[1]] * 1000000
		if (kv[2] == "off")
			r += 1
		else if (kv[2] ~ /^[0-9]+$/)
			r += 2 + kv[2]
		return r
	}
	BEGIN {
		split("pps mbps tx_mbps udp_lost_pct tcp_retr rtt_avg_ms rtt_p99_ms loss_pct limit_p50 inflight_p50 requeues", want, " ")
		split("12.706 4.303 3.182 2.776 2.571 2.447 2.365 2.306 2.262 2.228 " \
		      "2.201 2.179 2.160 2.145 2.131 2.120 2.110 2.101 2.093 2.086 " \
		      "2.080 2.074 2.069 2.064 2.060 2.056 2.052 2.048 2.045 2.042", tt, " ")
	}
	NR == 1 {
		for (i = 1; i <= NF; i++) {
			col[$i] = i; name[i] = $i
		}
		for (j = 1; j in want; j++)
			if (want[j] in col)
				mc[++nm] = col[want[j]]
		cc = ("coal_usecs" in col) ? col["coal_usecs"] : 0
		next
	}
	{
		g = $2
		for (i = 3; i < col["run"]; i++)
			if (i != cc)
				g = g " " name[i] "=" $i
		v = cc ? $1 FS $cc : $1
		if (!($1 in kord))
			kord[$1] = ++nk
		if (!((g, v) in seen)) {
			seen[g, v]; nv[g]++; vo[g, nv[g]] = v
			if (!(g in gseen)) { gseen[g]; go[++ng] = g }
		}
		runs[g, v]++
		if (!((g, v, $col["boot"]) in bseen)) {
			bseen[g, v, $col["boot"]]; boots[g, v]++
		}
		for (j = 1; j <= nm; j++) {
			x = $mc[j]
			if (x == "")
				continue
			k = g SUBSEP v SUBSEP j
			rn[k]++; rs[k] += x; rq[k] += x * x
			b = k SUBSEP $col["boot"]
			if (!(b in bc)) { nb[k]++; bl[k, nb[k]] = b }
			bs[b] += x; bc[b]++
		}
	}
	END {
		for (gi = 1; gi <= ng; gi++) {
			g = go[gi]
			for (si = 2; si <= nv[g]; si++) {
				sv = vo[g, si]; sr = rank(sv)
				for (sj = si - 1; sj >= 1 && rank(vo[g, sj]) > sr; sj--)
					vo[g, sj + 1] = vo[g, sj]
				vo[g, sj + 1] = sv
			}
			printf "%s\n  %-20s", g, "kernel"
			if (cc)
				printf " %5s", "coal"
			printf " %5s %4s", "boots", "runs"
			for (j = 1; j <= nm; j++)
				printf "  %-22s", name[mc[j]]
			printf "\n"
			ref = vo[g, 1]
			for (vi = 1; vi <= nv[g]; vi++) {
				v = vo[g, vi]; split(v, kv, FS)
				printf "  %-20s", kv[1]
				if (cc)
					printf " %5s", kv[2]
				printf " %5d %4d", boots[g, v], runs[g, v]
				for (j = 1; j <= nm; j++) {
					k = g SUBSEP v SUBSEP j; r = g SUBSEP ref SUBSEP j
					if (!rn[k]) { printf "  %-22s", "-"; continue }
					cell = ""
					if (vi > 1 && rn[r]) {
						ub = nb[k] > 1 && nb[r] > 1
						stats(r, ub); m1 = M; v1 = V; n1 = N
						stats(k, ub); m2 = M; v2 = V; n2 = N
						if (m1 != 0) {
							cell = sprintf(" %+.1f", 100 * (m2 - m1) / m1)
							a = v1 / n1; c = v2 / n2
							if (n1 > 1 && n2 > 1 && a + c > 0) {
								df = (a + c) ^ 2 / (a * a / (n1 - 1) + c * c / (n2 - 1))
								cell = cell sprintf("±%.1f", 100 * tq(df) * sqrt(a + c) / (m1 < 0 ? -m1 : m1))
							}
							cell = cell "%"
						}
					}
					stats(k, 0)
					printf "  %-22s", fmt(name[mc[j]], M) cell
				}
				printf "\n"
			}
			printf "\n"
		}
		printf "Differences are to the first line of each table with a 95%% confidence interval.\n"
	}' "$1"
}

# Write the CSV header, or check that an existing file has the same one
csv_header() {
	[ -n "$CSV" ] || return 0
	if [ -s "$CSV" ]; then
		[ "$(head -1 "$CSV")" = "$1" ] ||
			die "$CSV holds results of another mode"
	else
		echo "$1" > "$CSV"
	fi
}

# Value at percentile $3 of column $2 in file $1, nearest rank
pct() {
	awk -v c="$2" '{ print $c }' "$1" | sort -n |
		awk -v p="$3" '{ a[NR] = $1 } END {
			if (!NR) exit
			i = int(NR * p / 100 + 0.999); if (i < 1) i = 1
			print a[i]
		}'
}

# Ping 100 times per second for $1 seconds into $TMP/ping
ping_start() {
	: > "$TMP/ping"
	if [ "$TRACE" -eq 1 ]; then
		trace_rearm
		tsamplers_start "$1"
		# so that the trace has samples before the first ping
		sleep 0.1
		taskset -c $CPU_PING ping -D -n -i 0.01 -w "$1" "$IP_B" 2>&1 |
			ping_watch &
		PING_PID=$!
		return
	fi
	if [ "$PIN" -eq 1 ]; then
		taskset -c $CPU_PING ping -n -i 0.01 -w "$1" "$IP_B"
	else
		ping -n -i 0.01 -w "$1" "$IP_B"
	fi > "$TMP/ping" 2>&1 &
	PING_PID=$!
}

ping_wait() {
	[ -n "$PING_PID" ] || return 0
	wait "$PING_PID"
	PING_PID=
}

# Sets RTT_AVG, RTT_P99 and LOSS from $TMP/ping
ping_stats() {
	sed -n 's/.*time=\([0-9.]*\).*/\1/p' "$TMP/ping" > "$TMP/rtt"
	RTT_AVG=$(awk '{ s += $1 } END { if (NR) printf "%.3f", s / NR }' "$TMP/rtt")
	RTT_P99=$(pct "$TMP/rtt" 1 99)
	LOSS=$(sed -n 's/.* \([0-9.]*\)% packet loss.*/\1/p' "$TMP/ping")
}

# usage: ms_us <ms>, e.g. 0.152, 12.3 or 152, in whole microseconds
ms_us() {
	local i=${1%%.*} f=

	[[ $1 == *.* ]] && f=${1#*.}
	f=${f}000
	echo $((10#${i:-0} * 1000 + 10#${f:0:3}))
}

# --trace: offsets of the members that the kprobes read, as "name offset"
# lines, from the DWARF of $VMLINUX. Members the kernel lacks, such as
# dql.coal_pending without BQL coalescing, are left out.
trace_offsets() {
	local args=()

	set -- \
		q_dev "struct netdev_queue" dev \
		q_state "struct netdev_queue" state \
		q_qdisc "struct netdev_queue" qdisc \
		q_nq "struct netdev_queue" dql.num_queued \
		q_nc "struct netdev_queue" dql.num_completed \
		q_lim "struct netdev_queue" dql.limit \
		q_cp "struct netdev_queue" dql.coal_pending \
		d_name "struct net_device" name \
		d_priv "struct net_device" priv \
		qd_dq "struct Qdisc" dev_queue \
		qd_qlen "struct Qdisc" q.qlen \
		qd_gso "struct Qdisc" gso_skb.qlen \
		qd_state "struct Qdisc" state \
		qd_run "struct Qdisc" running \
		vp_peer "struct veth_priv" peer \
		vp_rq "struct veth_priv" rq \
		rq_nst "struct veth_rq" xdp_napi.state \
		rq_nth "struct veth_rq" xdp_napi.thread \
		rq_mask "struct veth_rq" rx_notify_masked \
		rq_prod "struct veth_rq" xdp_ring.producer \
		rq_ch "struct veth_rq" xdp_ring.consumer_head \
		rq_size "struct veth_rq" xdp_ring.size \
		rq_pkts "struct veth_rq" stats.vs.xdp_packets \
		t_state "struct task_struct" __state \
		t_oncpu "struct task_struct" on_cpu
	while [ $# -ge 3 ]; do
		args+=(-ex "printf \"$1 %lu\\n\", (unsigned long)&(($2 *)0)->$3")
		shift 3
	done
	gdb -nx -batch "${args[@]}" "$VMLINUX" 2>/dev/null
}

# usage: trace_event <group/event> [filter]. An event whose filter the
# kernel rejects stays off, as it could flood the buffer.
trace_event() {
	local d=$TRACEFS/events/$1

	[ -d "$d" ] || die "--trace: no event $1"
	if [ -n "${2:-}" ] && ! echo "$2" > "$d/filter"; then
		echo "--trace: filter of $1 rejected, leaving it off: $2"
		return 0
	fi
	echo 1 > "$d/enable" || die "--trace: cannot enable $1"
}

# Set up the kprobes and events of --trace, stopped. The offsets are
# cached per kernel label in trace/, as gdb reads all of vmlinux.
trace_setup() {
	local f k o q='$arg3' dev qd peer rq th txq sched wake

	TDIR=$(dirname "$CSV")/trace
	mkdir -p "$TDIR" || die "cannot create $TDIR"
	f=$TDIR/offsets.$LABEL
	if [ ! -s "$f" ]; then
		[ -r "$VMLINUX" ] || die "--trace: no $VMLINUX, see --vmlinux"
		trace_offsets > "$f.tmp" && mv "$f.tmp" "$f"
	fi
	while read -r k o; do
		OFF[$k]=$o
	done < "$f"
	for k in q_dev q_state q_qdisc q_nq q_nc q_lim d_name d_priv qd_dq \
		 qd_qlen qd_gso qd_state qd_run vp_peer vp_rq rq_nst rq_nth \
		 rq_mask rq_prod rq_ch rq_size rq_pkts t_state t_oncpu; do
		[ -n "${OFF[$k]:-}" ] || die "--trace: no offset for $k in $f"
	done

	mountpoint -q "$TRACEFS" || mount -t tracefs nodev "$TRACEFS" ||
		die "--trace: cannot mount tracefs"
	echo 0 > "$TRACEFS/tracing_on"
	echo nop > "$TRACEFS/current_tracer"
	echo mono > "$TRACEFS/trace_clock" || die "--trace: no mono trace clock"
	echo 8192 > "$TRACEFS/buffer_size_kb" || die "--trace: cannot size the buffer"
	echo > "$TRACEFS/kprobe_events" || die "--trace: kprobe_events busy"

	# tx_timeout_show(kobj, attr, queue, buf): the txq, its qdisc, and
	# rq 0 of the peer with its ring, NAPI and NAPI thread
	dev="+${OFF[q_dev]}($q)"
	qd="+${OFF[q_qdisc]}($q)"
	peer="+$((OFF[d_priv] + OFF[vp_peer]))($dev)"
	rq="+$((OFF[d_priv] + OFF[vp_rq]))($peer)"
	th="+${OFF[rq_nth]}($rq)"
	txq="dev=+${OFF[d_name]}($dev):string st=+${OFF[q_state]}($q):x64"
	txq+=" nq=+${OFF[q_nq]}($q):u32 nc=+${OFF[q_nc]}($q):u32 lim=+${OFF[q_lim]}($q):u32"
	[ -n "${OFF[q_cp]:-}" ] && txq+=" cp=+${OFF[q_cp]}($q):u32"
	txq+=" qlen=+${OFF[qd_qlen]}($qd):u32 gso=+${OFF[qd_gso]}($qd):u32"
	txq+=" qst=+${OFF[qd_state]}($qd):x64 qrun=+${OFF[qd_run]}($qd):u8"
	txq+=" prod=+${OFF[rq_prod]}($rq):s32 ch=+${OFF[rq_ch]}($rq):s32"
	txq+=" size=+${OFF[rq_size]}($rq):s32 masked=+${OFF[rq_mask]}($rq):u8"
	txq+=" nst=+${OFF[rq_nst]}($rq):x64 pkts=+${OFF[rq_pkts]}($rq):u64"
	txq+=" tst=+${OFF[t_state]}($th):x32 oncpu=+${OFF[t_oncpu]}($th):s32"
	# __netif_schedule(qdisc) and netif_tx_wake_queue(txq)
	sched="dev=+${OFF[d_name]}(+${OFF[q_dev]}(+${OFF[qd_dq]}(\$arg1))):string"
	sched+=" qlen=+${OFF[qd_qlen]}(\$arg1):u32 qst=+${OFF[qd_state]}(\$arg1):x64"
	wake="dev=+${OFF[d_name]}(+${OFF[q_dev]}(\$arg1)):string st=+${OFF[q_state]}(\$arg1):x64"
	echo "p:veth/txq tx_timeout_show $txq" >> "$TRACEFS/kprobe_events" ||
		die "--trace: kprobe on tx_timeout_show failed: $txq"
	echo "p:veth/sched __netif_schedule $sched" >> "$TRACEFS/kprobe_events" ||
		die "--trace: kprobe on __netif_schedule failed"
	echo "p:veth/wake netif_tx_wake_queue $wake" >> "$TRACEFS/kprobe_events" ||
		die "--trace: kprobe on netif_tx_wake_queue failed"

	trace_event veth/txq
	trace_event veth/sched 'dev ~ "veth_tw*"'
	trace_event veth/wake 'dev ~ "veth_tw*"'
	trace_event napi/napi_poll 'dev_name ~ "veth_tw*"'
	trace_event sched/sched_wakeup 'comm ~ "napi/veth*" || comm ~ "ksoftirqd*"'
	trace_event sched/sched_switch 'prev_comm ~ "napi/veth*" || next_comm ~ "napi/veth*" || prev_comm ~ "ksoftirqd*" || next_comm ~ "ksoftirqd*"'
	trace_event irq/softirq_entry 'vec == 2'
	echo "run_id,label,boot,max_rtt_ms,stalls,trace" > "$TDIR/runs.$LABEL.$BOOT.csv"
	# The kernel log of every run goes to trace/, and the boot log here,
	# without the check of dmesg_check
	dmesg -c > "$TDIR/boot.$LABEL.$BOOT.dmesg"
}

trace_rearm() {
	echo > "$TRACEFS/trace"
	echo 1 > "$TRACEFS/tracing_on"
}

# The watcher of --backtrace, for bash -c with the tick FIFO, the packets
# file, --backtrace, the run time in s and trace_marker. With NAPI the tx
# packets of veth_tw0 are what the NAPI of veth_tw1 took from its ring,
# counted at the end of every poll. It only fires from 1.5 s into the run
# until 1 s before its end, when iperf3 or pktgen surely send, as ping
# alone leaves 10 ms between packets.
BT_WATCH='exec 9<>"$1" 7> "$5" 6> /dev/kmsg
t0=${EPOCHREALTIME//[!0-9]/}
arm=$((t0 + 1500000)) end=$((t0 + ($4 - 1) * 1000000))
n=0 d=0 since=$t0
read -r last < "$2" || exit 0
while :; do
	read -r -t 0.001 -u 9 _
	read -r v < "$2" || exit 0
	now=${EPOCHREALTIME//[!0-9]/}
	if [ "$v" != "$last" ]; then
		last=$v since=$now d=0
		[ "$3" -eq 0 ] || continue
	fi
	[ "$now" -ge "$arm" ] && [ "$now" -lt "$end" ] && [ "$n" -lt 6 ] && [ "$d" -lt 3 ] || continue
	idle=$(((now - since) / 1000))
	if [ "$3" -eq 0 ]; then
		[ "$n" -eq 0 ] || exit 0
	else
		[ "$idle" -ge $(($3 << d)) ] || continue
	fi
	n=$((n + 1)) d=$((d + 1))
	echo "backtrace $n: no rx for $idle ms" >&7
	echo "<6>veth_bench: backtrace $n: no rx on veth_tw1 for $idle ms" >&6
	echo l > /proc/sysrq-trigger
done 2> /dev/null'

# Read tx_timeout of txq 0 at both ends about once per ms, which fires the
# veth/txq kprobe. A read with a timeout on a FIFO without writers sleeps
# without a fork. With --backtrace also start its watcher, for a run of $1
# s.
tsamplers_start() {
	local f=queues/tx-0/tx_timeout
	local s='exec 9<>"$1"; while read -r _ < "$2"; do read -r -t 0.001 -u 9 _; done 2> /dev/null'

	[ -p "$TMP/tick" ] || mkfifo "$TMP/tick"
	taskset -c $CPU_TRACE bash -c "$s" - "$TMP/tick" "/sys/class/net/$A/$f" &
	TSAMPLERS=$!
	# Not nsx: as a function it forks, and kill $! would leave the sampler
	# running after the run.
	ip netns exec "$NS" taskset -c $CPU_TRACE bash -c "$s" - "$TMP/tick" "/sys/class/net/$B/$f" &
	TSAMPLERS="$TSAMPLERS $!"
	[ -n "$BACKTRACE" ] || return 0
	taskset -c $CPU_TRACE bash -c "$BT_WATCH" - "$TMP/tick" \
		"/sys/class/net/$A/statistics/tx_packets" "$BACKTRACE" "$1" \
		"$TRACEFS/trace_marker" &
	TSAMPLERS="$TSAMPLERS $!"
}

tsamplers_stop() {
	[ -n "$TSAMPLERS" ] || return 0
	# shellcheck disable=SC2086
	kill $TSAMPLERS 2>/dev/null
	# shellcheck disable=SC2086
	wait $TSAMPLERS 2>/dev/null
	TSAMPLERS=
}

# Copy ping's output to $TMP/ping and mark every reply in the trace. Stop
# the trace at the first reply of --stall-ms or more, so that the buffer
# keeps that stall. Bash, as mawk reads a pipe in blocks.
ping_watch() {
	local line rtt seq stall frozen=0

	taskset -pc $CPU_TRACE $BASHPID >/dev/null
	stall=$(ms_us "$STALL_MS")
	exec 7> "$TRACEFS/trace_marker" 8>> "$TMP/ping"
	while IFS= read -r line; do
		echo "$line" >&8
		[ "$frozen" -eq 0 ] || continue
		[[ $line =~ icmp_seq=([0-9]+).*time=([0-9.]+) ]] || continue
		seq=${BASH_REMATCH[1]}
		rtt=${BASH_REMATCH[2]}
		if [ "$(ms_us "$rtt")" -ge "$stall" ]; then
			echo "stall seq=$seq rtt=$rtt" >&7
			echo 0 > "$TRACEFS/tracing_on"
			frozen=1
		else
			echo "ping seq=$seq rtt=$rtt" >&7
		fi
	done
}

# After the ping of a run with --trace: keep its ping log, and if the trace
# stopped at a stall, the events from 50 ms before the stalled ping went
# out until 5 ms after its reply.
trace_collect() {
	local on max stalls ts rtt file=-

	[ "$TRACE" -eq 1 ] || return 0
	tsamplers_stop
	cp "$TMP/ping" "$TDIR/$RUN_ID.ping"
	dmesg_save "$TDIR/$RUN_ID.dmesg"
	read -r max stalls <<< "$(sed -n 's/.*time=\([0-9.]*\).*/\1/p' "$TMP/ping" |
		awk -v t="$STALL_MS" '{ if ($1 + 0 > m) m = $1 + 0; if ($1 + 0 >= t) n++ }
			END { printf "%s %d\n", m + 0, n }')"
	read -r on < "$TRACEFS/tracing_on"
	if [ "$on" = 0 ]; then
		# ping_watch writes the marker on its own CPU
		read -r ts rtt <<< "$(awk '/tracing_mark_write: stall / {
				for (i = 1; i <= NF; i++) {
					if ($i ~ /^[0-9]+\.[0-9]+:$/) t = $i + 0
					if ($i ~ /^rtt=/) r = substr($i, 5)
				}
				print t, r; exit
			}' "$TRACEFS/per_cpu/cpu$CPU_TRACE/trace")"
		if [ -n "$ts" ]; then
			file=$RUN_ID.trace
			awk -v from="$ts" -v r="$rtt" -v to="$ts" '
				BEGIN { from -= r / 1000 + 0.05; to += 0.005 }
				/^#/ { next }
				{
					for (i = 1; i <= NF; i++)
						if ($i ~ /^[0-9]+\.[0-9]+:$/) { t = $i + 0; break }
					if (t > to) exit
					if (t >= from) print
				}' "$TRACEFS/trace" > "$TDIR/$file"
			echo "  trace: stall of $rtt ms, $(wc -l < "$TDIR/$file") events in $file"
		else
			echo "  trace: stopped without a stall marker"
		fi
	fi
	echo "$RUN_ID,$LABEL,$BOOT,$max,$stalls,$file" >> "$TDIR/runs.$LABEL.$BOOT.csv"
}

pg() {
	echo "$2" > "$PG/$1" || die "pktgen: $1: $2"
}

pktgen_start() {
	local mac t dev c

	modprobe pktgen 2>/dev/null
	[ -d "$PG" ] || die "pktgen not available (CONFIG_NET_PKTGEN)"
	pg pgctrl reset
	mac=$(nsx cat /sys/class/net/$B/address)
	for ((t = CPU_TX; t < CPU_TX + QUEUES; t++)); do
		dev=$A@$t
		pg kpktgend_$t rem_device_all
		pg kpktgend_$t "add_device $dev"
		# Inject into the qdisc like samples/pktgen queue_xmit, one
		# flow per thread
		for c in "flag QUEUE_MAP_CPU" "flag NO_TIMESTAMP" "count 0" \
			 "pkt_size $PKT_SIZE" "delay 0" "dst_mac $mac" \
			 "dst $IP_B" "udp_dst_min $((9000 + t))" \
			 "udp_dst_max $((9000 + t))" "xmit_mode queue_xmit"; do
			pg "$dev" "$c"
		done
	done
	# Blocks until stopped
	echo start > "$PG/pgctrl" &
	PG_PID=$!
	# A stop before a thread runs is lost and it would never end, so wait
	for ((t = CPU_TX; t < CPU_TX + QUEUES; t++)); do
		for ((c = 0; c < 200; c++)); do
			grep -q "^Running:.* $A@$t " "$PG/kpktgend_$t" && break
			sleep 0.01
		done
	done
}

# With several queues, give each pktgen thread a txq of its own with XPS,
# and ping txq 0. pktgen's queue_xmit goes through dev_queue_xmit(), which
# without XPS hashes each flow to a txq, with a seed that changes every
# boot. In some boots all threads then shared one queue.
pktgen_xps() {
	local i m

	[ "$QUEUES" -gt 1 ] || return 0
	for ((i = 0; i < QUEUES; i++)); do
		m=$((1 << (CPU_TX + i)))
		[ "$i" -eq 0 ] && m=$((m | 1 << CPU_PING))
		printf '%x\n' "$m" > "/sys/class/net/$A/queues/tx-$i/xps_cpus" ||
			die "cannot set XPS of $A tx-$i"
	done
}

# Packets the peer's NAPI took from each of its rx queues so far
rxq_packets() {
	nsx ethtool -S "$B" 2>/dev/null |
		awk '/rx_queue_[0-9]+_xdp_packets:/ { printf "%s%s", s, $2; s = " " }'
}

# usage: rxq_check <packets before> <packets after>, per rx queue. Notes a
# queue with less than half the packets of the busiest one.
rxq_check() {
	local a b d i max=0 min= all=

	read -r -a a <<< "$1"
	read -r -a b <<< "$2"
	for i in "${!b[@]}"; do
		d=$(( b[i] - ${a[i]:-0} ))
		all="$all $d"
		[ "$d" -gt "$max" ] && max=$d
		[ -z "$min" ] || [ "$d" -lt "$min" ] && min=$d
	done
	echo "  packets per rx queue:$all"
	[ -n "$min" ] && [ $((2 * min)) -lt "$max" ] &&
		echo "  note: the rx queues are unbalanced"
	return 0
}

pktgen_stop() {
	[ -n "$PG_PID" ] || return 0
	echo stop > "$PG/pgctrl" 2>/dev/null
	wait "$PG_PID" 2>/dev/null
	PG_PID=
	echo reset > "$PG/pgctrl" 2>/dev/null
}

# Sample BQL limit and inflight 10 times per second, summed over the TX
# queues, into $TMP/bql. Empty if veth has no BQL.
sampler_start() {
	local d=/sys/class/net/$A/queues

	: > "$TMP/bql"
	[ -r "$d/tx-0/byte_queue_limits/inflight" ] || return 0
	while :; do
		sl=0; si=0
		for q in "$d"/tx-*/byte_queue_limits; do
			read -r l < "$q/limit" && read -r i < "$q/inflight" &&
				sl=$((sl + l)) && si=$((si + i))
		done
		echo "$sl $si"
		sleep 0.1
	done > "$TMP/bql" 2>/dev/null &
	SAMPLER=$!
}

sampler_stop() {
	[ -n "$SAMPLER" ] || return 0
	kill "$SAMPLER" 2>/dev/null
	wait "$SAMPLER" 2>/dev/null
	SAMPLER=
}

# Sets LIM50, LIM95, INF50 and INF95 from $TMP/bql
bql_stats() {
	LIM50=$(pct "$TMP/bql" 1 50); LIM95=$(pct "$TMP/bql" 1 95)
	INF50=$(pct "$TMP/bql" 2 50); INF95=$(pct "$TMP/bql" 2 95)
}

# usage: bql_write <file> <value>, on all TX queues of both ends
bql_write() {
	local f

	for f in /sys/class/net/$A/queues/tx-*/byte_queue_limits/$1; do
		echo "$2" > "$f" || return 1
	done 2>/dev/null
	nsx sh -c "for f in /sys/class/net/$B/queues/tx-*/byte_queue_limits/$1; do
		echo $2 > \$f || exit 1; done" 2>/dev/null
}

# usage: set_coal <usecs|-|off>
set_coal() {
	case $1 in
	-)	return 0 ;;
	off)	bql_write limit_min "$BQL_OFF_LIMIT" ;;
	*)	bql_write coal_usecs "$1" ;;
	esac
}

# The coal_usecs of the run: off, the value of txq 0, or - without
# coalescing in the kernel
get_coal() {
	local f=/sys/class/net/$A/queues/tx-0/byte_queue_limits

	if [ "$1" = off ]; then
		echo off
	else
		cat "$f/coal_usecs" 2>/dev/null || echo -
	fi
}

# Each NAPI thread on its CPU. Threads come and go with threaded NAPI.
pin_napi() {
	local t c=$CPU_NAPI

	[ "$PIN" -eq 1 ] || return 0
	for t in $(pgrep '^napi/veth_tw0'); do taskset -pc $CPU_PING "$t"; done
	for t in $(pgrep '^napi/veth_tw1'); do
		taskset -pc $c "$t"
		c=$((c + 1))
	done
} >/dev/null

# usage: set_qdisc <dev> <qdisc> [netns]. More than one queue gets an mq
# root with the qdisc per queue.
set_qdisc() {
	local n=${3:+-n $3} i

	[ "$2" = noqueue ] && return 0
	if [ "$QUEUES" -eq 1 ]; then
		tc $n qdisc replace dev "$1" root $2
		return
	fi
	tc $n qdisc replace dev "$1" root handle 1: mq || return 1
	for ((i = 1; i <= QUEUES; i++)); do
		tc $n qdisc replace dev "$1" parent 1:$i $2 || return 1
	done
}

# usage: setup <queues> <threaded|softirq> <nrules> <coal_usecs> [qdisc]
setup() {
	local qdisc=${5:-$QDISC} threaded=0 i

	[ "$2" = threaded ] && threaded=1
	ip netns add "$NS" || die "cannot create netns"
	ip link add "$A" numtxqueues "$1" numrxqueues "$1" type veth \
		peer name "$B" numtxqueues "$1" numrxqueues "$1" netns "$NS" ||
		die "cannot create veth pair"
	ip addr add 10.99.0.1/24 dev "$A"
	ip -n "$NS" addr add "$IP_B/24" dev "$B"
	ip link set "$A" up
	ip -n "$NS" link set "$B" up

	# GRO enables veth NAPI. Without TSO every skb is eligible for it.
	ethtool -K "$A" gro on tso off >/dev/null || die "ethtool -K $A"
	nsx ethtool -K "$B" gro on tso off >/dev/null || die "ethtool -K $B"
	echo "$threaded" > /sys/class/net/$A/threaded
	nsx sh -c "echo $threaded > /sys/class/net/$B/threaded"
	pin_napi

	set_qdisc "$A" "$qdisc" || die "cannot install $qdisc"
	set_qdisc "$B" "$qdisc" "$NS"
	set_coal "$4" || die "cannot set coal_usecs $4"

	# Rules that match every packet to the peer, to slow down its NAPI
	[ "$3" -gt 0 ] || return 0
	{
		echo "*filter"
		for ((i = 0; i < $3; i++)); do
			echo "-A INPUT -d $IP_B"
		done
		echo COMMIT
	} | nsx iptables-restore || die "iptables-restore failed"
}

teardown() {
	pktgen_stop
	sampler_stop
	tsamplers_stop
	[ -n "$PING_PID" ] && kill "$PING_PID" 2>/dev/null
	PING_PID=
	for f in "$TMP"/iperf*.pid; do
		[ -s "$f" ] && kill "$(cat "$f")" 2>/dev/null
		rm -f "$f"
	done
	ip link del "$A" 2>/dev/null
	ip netns del "$NS" 2>/dev/null
}

# Undo --sockbuf, which changes global limits
restore_sockbuf() {
	[ -n "$OLD_WMEM_MAX" ] && sysctl -q -w net.core.wmem_max="$OLD_WMEM_MAX"
	[ -n "$OLD_RMEM_MAX" ] && sysctl -q -w net.core.rmem_max="$OLD_RMEM_MAX"
	return 0
}

# Undo the console log level of --backtrace
restore_console() {
	[ -n "$CONSOLE_LEVEL" ] && dmesg -n "$CONSOLE_LEVEL"
	return 0
}

dmesg_mark() {
	DMESG_LINES=$(dmesg | wc -l)
}

DMESG_BAD='BUG|WARNING|Oops|Out of memory|NETDEV WATCHDOG|asks to queue packet'

dmesg_check() {
	local bad

	bad=$(dmesg | tail -n +$((DMESG_LINES + 1)) | grep -E "$DMESG_BAD")
	[ -z "$bad" ] && return 0
	echo "FAIL: kernel reported:" >&2
	echo "$bad" | head -20 >&2
	FAIL=1
	return 1
}

# Move the kernel log so far to $1, with the check of dmesg_check, which
# then only checks what comes after. Keeps the backtraces of --backtrace
# from wrapping the log.
dmesg_save() {
	local bad

	dmesg -c > "$1" || return 0
	DMESG_LINES=0
	bad=$(grep -E "$DMESG_BAD" "$1")
	[ -z "$bad" ] && return 0
	echo "FAIL: kernel reported:" >&2
	echo "$bad" | head -20 >&2
	FAIL=1
}

tx_packets() {
	cat /sys/class/net/$A/statistics/tx_packets 2>/dev/null || echo 0
}

# Changes to the peer that delete and re-add its NAPI
peer_gro() {
	nsx ethtool -K "$B" gro "$1" >/dev/null
}

peer_threaded() {
	nsx sh -c "echo $1 > /sys/class/net/$B/threaded" && pin_napi
}

# The carrier goes off with the peer, which stops pktgen
peer_bounce() {
	ip -n "$NS" link set "$B" down && ip -n "$NS" link set "$B" up || return 1
	pktgen_stop
	pktgen_start
}

# Change channels under traffic. pktgen stops itself while veth has the
# carrier off for that, so start it again.
channels() {
	ethtool -L "$A" rx "$1" tx "$1" || return 1
	pktgen_stop
	pktgen_start
}

pktgen_sofar() {
	sed -n 's/.*pkts-sofar: \([0-9]*\).*/\1/p' "$PG/$A@$CPU_TX" 2>/dev/null |
		head -1
}

# Why ping failed. If pktgen still sends but the peer receives nothing
# while the qdisc holds a backlog, the txq stays stopped. If the peer
# still receives, look at the neighbor entries for ping and its replies.
ping_diag() {
	local rx0 rx1 pg0 pg1

	rx0=$(nsx cat /sys/class/net/$B/statistics/rx_packets)
	pg0=$(pktgen_sofar)
	sleep 1
	rx1=$(nsx cat /sys/class/net/$B/statistics/rx_packets)
	pg1=$(pktgen_sofar)
	echo "  peer rx: $((rx1 - rx0)) packets/s," \
	     "pktgen sent: $(( ${pg1:-0} - ${pg0:-0} )) packets/s"
	echo "  link: $(ip -br link show dev "$A" | awk '{print $1, $2}')," \
	     "peer $(nsx ip -br link show dev "$B" | awk '{print $1, $2}')"
	tc -s qdisc show dev "$A" | sed 's/^/  qdisc: /'
	ip neigh show dev "$A" | sed 's/^/  neigh: /'
	nsx ip neigh show dev "$B" | sed 's/^/  peer neigh: /'
	echo "  peer NAPI threads: $(pgrep -c '^napi/veth_tw1')"
	if ping -n -q -c 1 -i 0.05 -w 20 "$IP_B" >/dev/null 2>&1; then
		echo "  ping got a reply within another 20 s"
	else
		echo "  still no ping reply after another 20 s"
	fi
}

# Delete and re-add the peer's NAPI under a pktgen flood. Ping must still
# get a reply within 10 s after every step, so the txq must not stay
# stopped. A tail drop qdisc like pfifo drops most pings and the ARP after
# peer down, so a short burst is not enough.
end_checks() {
	local step

	[ -n "$PG_PID" ] || pktgen_start
	for step in "peer_gro off" "peer_gro on" "peer_bounce"; do
		# shellcheck disable=SC2086
		$step || echo "  (failed: $step)"
		if ! ping -n -q -c 1 -i 0.05 -w 10 "$IP_B" >/dev/null 2>&1; then
			echo "FAIL: no ping reply after $step" >&2
			ping_diag >&2
			FAIL=1
		fi
	done
	pktgen_stop
}

# Requeues of the root qdisc of veth_tw0 so far. Each one is an skb that
# the driver refused with NETDEV_TX_BUSY, or a GSO segment behind it.
qdisc_requeues() {
	tc -s qdisc show dev "$A" | sed -n 's/.* requeues \([0-9]*\)).*/\1/p' | head -1
}

# Drops of the root qdisc of veth_tw0 so far
qdisc_drops() {
	tc -s qdisc show dev "$A" | sed -n 's/.*(dropped \([0-9]*\),.*/\1/p' | head -1
}

BENCH_FMT="%-20s %-9s %2s %-8s %6s %5s %4s %10s %8s %8s %6s %10s %9s %6s %6s %6s %6s\n"

# usage: run_one <run> <threaded|softirq> <nrules> <coal_usecs>
run_one() {
	local rx0 rx1 t0 t1 pps dr0 drops rq0 requeues coal qp0 qp1

	setup "$QUEUES" "$2" "$3" "$4"
	pktgen_xps
	coal=$(get_coal "$4")
	RUN_ID=${LABEL}_${BOOT}_${QDISC}_q${QUEUES}_$2_nr$3_c$4_r$1
	dmesg_mark
	pktgen_start
	sleep 1
	# Everything over the same --duration, without the start
	sampler_start
	rx0=$(nsx cat /sys/class/net/$B/statistics/rx_packets)
	[ "$QUEUES" -gt 1 ] && qp0=$(rxq_packets)
	t0=$(date +%s%N)
	dr0=$(qdisc_drops)
	rq0=$(qdisc_requeues)
	ping_start "$DURATION"
	ping_wait
	rx1=$(nsx cat /sys/class/net/$B/statistics/rx_packets)
	t1=$(date +%s%N)
	drops=$(qdisc_drops)
	requeues=$(qdisc_requeues)
	sampler_stop
	trace_collect
	[ "$QUEUES" -gt 1 ] && qp1=$(rxq_packets) && rxq_check "$qp0" "$qp1"
	[ -n "$dr0" ] && [ -n "$drops" ] && drops=$((drops - dr0))
	[ -n "$rq0" ] && [ -n "$requeues" ] && requeues=$((requeues - rq0))
	end_checks
	teardown
	dmesg_check

	pps=$(( (rx1 - rx0) * 1000000000 / (t1 - t0) ))
	ping_stats
	bql_stats
	# shellcheck disable=SC2059
	printf "$BENCH_FMT" "$LABEL" "$QDISC" "$QUEUES" "$2" "$3" "$coal" "$1" \
		"$pps" "${RTT_AVG:--}" "${RTT_P99:--}" "${LOSS:--}" "${drops:--}" \
		"${requeues:--}" "${LIM50:--}" "${LIM95:--}" "${INF50:--}" "${INF95:--}"
	[ -n "$CSV" ] && echo "$LABEL,$QDISC,$QUEUES,$2,$3,$coal,$1,$BOOT,$pps,$RTT_AVG,$RTT_P99,$LOSS,$drops,$requeues,$LIM50,$LIM95,$INF50,$INF95" >> "$CSV"
	return 0
}

# coal_usecs exists only with BQL coalescing on veth. Run once with the
# kernel default elsewhere.
probe_coal() {
	setup "$QUEUES" threaded 0 -
	[ -e /sys/class/net/$A/queues/tx-0/byte_queue_limits/coal_usecs ] || {
		[ "$COAL_USECS" != - ] && echo "no BQL coalescing on veth, ignoring --coal-usecs"
		COAL_USECS=-
	}
	teardown
}

# --coal-usecs in a new order, so that no value always runs first
coal_order() {
	shuf -e -- $COAL_USECS
}

benchmark() {
	local r n nr cu

	probe_coal
	csv_header "kernel,qdisc,queues,napi,nrules,coal_usecs,run,boot,pps,rtt_avg_ms,rtt_p99_ms,loss_pct,qdisc_drops,requeues,limit_p50,limit_p95,inflight_p50,inflight_p95"
	# shellcheck disable=SC2059
	printf "$BENCH_FMT" kernel qdisc q napi nrules coal run pps "avg ms" \
		"p99 ms" loss% drops requeues lim50 lim95 inf50 inf95
	for ((r = 1; r <= RUNS; r++)); do
		for n in $NAPI; do
			for nr in $NRULES; do
				for cu in $(coal_order); do
					run_one "$r" "$n" "$nr" "$cu"
				done
			done
		done
	done
}

# usage: xps <dev> <queue> <cpu>, dev may be in the netns
xps() {
	local f=/sys/class/net/$1/queues/tx-$2/xps_cpus m

	m=$(printf %x $((1 << $3)))
	if [ "$1" = "$B" ]; then
		nsx sh -c "echo $m > $f"
	else
		echo "$m" > "$f"
	fi
}

# Sum over the iperf3 outputs of all streams: receiver and sender Mbit/s,
# lost UDP datagrams in percent and TCP retransmits. Prints nothing when
# a stream has no result.
iperf_sum() {
	awk -v n=$# '
	function mb(line,   f, i, k) {
		k = split(line, f)
		for (i = 2; i <= k; i++)
			if (f[i] == "Mbits/sec")
				return i
		return 0
	}
	/receiver$/ { rx[FILENAME] = $0 }
	/sender$/ { txl[FILENAME] = $0 }
	END {
		for (file in rx) {
			got++
			k = split(rx[file], f); i = mb(rx[file])
			mbps += f[i - 1]
			for (j = i + 1; j <= k; j++)
				if (f[j] ~ /^[0-9]+\/[0-9]+$/) {
					split(f[j], lt, "/"); lost += lt[1]; total += lt[2]; udp = 1
				}
			k = split(txl[file], f); i = mb(txl[file])
			tx += f[i - 1]
			if (f[i + 2] == "sender") {
				retr += f[i + 1]; tcp = 1
			}
		}
		if (got < n)
			exit
		printf "%.0f %.0f %s %s\n", mbps, tx,
			udp ? sprintf("%.4g", total ? 100 * lost / total : 0) : "-",
			tcp ? retr : "-"
	}' "$@"
}

IPERF_FMT="%-20s %-9s %2s %2s %-8s %-5s %6s %5s %4s %10s %10s %6s %6s %9s %8s %8s %6s %6s %6s\n"

# usage: iperf_one <run> <qdisc> <threaded|softirq> <nrules> <coal_usecs>
#
# One iperf3 server and client per stream. When pinned, each client and
# server has its own CPU. With several queues XPS sends stream i through
# txq i modulo the queues, so that it reaches the peer's rq and NAPI
# thread of that queue. The replies take the same queue back from the
# server's CPU.
iperf_one() {
	local proto opts mbps tx lost retr rq0 requeues i pin res pids coal

	setup "$QUEUES" "$3" "$4" "$5" "$2"
	coal=$(get_coal "$5")
	# Without a qdisc veth does no BQL
	[ "$2" = noqueue ] && coal=-
	for ((i = 0; i < STREAMS; i++)); do
		pin=
		if [ "$PIN" -eq 1 ]; then
			pin="-A $((CPU_SRV + i))"
			if [ "$QUEUES" -gt 1 ]; then
				xps "$A" $((i % QUEUES)) $((CPU_TX + i))
				xps "$B" $((i % QUEUES)) $((CPU_SRV + i))
			fi
		fi
		# shellcheck disable=SC2086
		nsx iperf3 -s -D -p $((5201 + i)) $pin -I "$TMP/iperf$i.pid" ||
			die "cannot start iperf3 server"
	done
	sleep 0.5
	dmesg_mark
	for proto in $PROTO; do
		opts=
		[ $proto = udp ] && opts="-u -b 0 -l 64"
		[ -n "$SOCKBUF" ] && opts="$opts -w $SOCKBUF"
		rq0=$(qdisc_requeues)
		pids=()
		rm -f "$TMP"/out*
		RUN_ID=${LABEL}_${BOOT}_$2_q${QUEUES}_s${STREAMS}_$3_${proto}_nr$4_c$5_r$1
		sampler_start
		ping_start "$DURATION"
		for ((i = 0; i < STREAMS; i++)); do
			pin=
			[ "$PIN" -eq 1 ] && pin="-A $((CPU_TX + i))"
			# shellcheck disable=SC2086
			iperf3 -c "$IP_B" -p $((5201 + i)) -t "$DURATION" -f m $pin \
				$opts > "$TMP/out$i" 2>&1 &
			pids+=($!)
		done
		wait "${pids[@]}"
		ping_wait
		sampler_stop
		trace_collect
		ping_stats
		bql_stats
		requeues=$(qdisc_requeues)
		[ -n "$rq0" ] && [ -n "$requeues" ] && requeues=$((requeues - rq0))
		res=$(iperf_sum "$TMP"/out*)
		read -r mbps tx lost retr <<< "${res:-- - - -}"
		[ "$proto" = udp ] && retr=
		[ "$proto" = tcp ] && lost=
		if [ -z "$res" ]; then
			echo "FAIL: iperf3 $proto:" >&2
			tail -n 3 "$TMP"/out* >&2
			mbps= tx=
			FAIL=1
		fi
		# shellcheck disable=SC2059
		printf "$IPERF_FMT" "$LABEL" "$2" "$QUEUES" "$STREAMS" "$3" $proto \
			"$4" "$coal" "$1" "${mbps:--}" "${tx:--}" "${lost:--}" \
			"${retr:--}" "${requeues:--}" "${RTT_AVG:--}" "${RTT_P99:--}" \
			"${LOSS:--}" "${LIM50:--}" "${INF50:--}"
		[ -n "$CSV" ] && echo "$LABEL,$2,$QUEUES,$STREAMS,$3,$proto,$4,$coal,$1,$BOOT,$mbps,$tx,$lost,$retr,$requeues,$RTT_AVG,$RTT_P99,$LOSS,$LIM50,$LIM95,$INF50,$INF95" >> "$CSV"
	done
	end_checks
	# the kernel log of the pktgen flood of end_checks
	[ "$TRACE" -eq 1 ] &&
		dmesg_save "$TDIR/${LABEL}_${BOOT}_$2_q${QUEUES}_s${STREAMS}_$3_end_nr$4_c$5_r$1.dmesg"
	teardown
	dmesg_check
	return 0
}

iperf() {
	local r c nr cu

	command -v iperf3 >/dev/null || die "iperf3 not found"
	probe_coal
	csv_header "kernel,qdisc,queues,streams,napi,proto,nrules,coal_usecs,run,boot,mbps,tx_mbps,udp_lost_pct,tcp_retr,requeues,rtt_avg_ms,rtt_p99_ms,loss_pct,limit_p50,limit_p95,inflight_p50,inflight_p95"
	# shellcheck disable=SC2059
	printf "$IPERF_FMT" kernel qdisc q s napi proto nrules coal run Mbit/s \
		"tx Mbit/s" lost% retr requeues "avg ms" "p99 ms" loss% lim50 inf50
	for ((r = 1; r <= RUNS; r++)); do
		for c in "noqueue softirq" "$QDISC softirq" "$QDISC threaded"; do
			[[ " $NAPI " == *" ${c#* } "* ]] || continue
			for nr in $NRULES; do
				if [ "${c% *}" = noqueue ]; then
					# shellcheck disable=SC2086
					iperf_one "$r" $c "$nr" -
					continue
				fi
				for cu in $(coal_order); do
					# shellcheck disable=SC2086
					iperf_one "$r" $c "$nr" "$cu"
				done
			done
		done
	done
}

# Apply one change under traffic, then check that traffic still flows
stress_step() {
	local tx

	echo "stress: $*"
	"$@" >/dev/null 2>&1 || echo "  (failed: $*)"
	sleep 1
	tx=$(tx_packets)
	sleep 0.5
	if [ "$(tx_packets)" -le "$tx" ]; then
		echo "FAIL: traffic stalled after: $*" >&2
		FAIL=1
	fi
	dmesg_check
}

stress() {
	local end i steps

	# Not a measurement, so four queues and no pinning
	PIN=0
	CPU_TX=0
	QUEUES=$(( $(nproc) < 4 ? $(nproc) : 4 ))
	setup 4 threaded "${NRULES%% *}" -
	dmesg_mark
	pktgen_start
	end=$((SECONDS + DURATION))
	steps=("tc qdisc replace dev $A root sfq"
	       "tc qdisc replace dev $A root pfifo"
	       "tc qdisc del dev $A root"
	       "tc qdisc replace dev $A root $QDISC"
	       "channels 1" "channels 4"
	       "peer_gro off" "peer_gro on" "peer_threaded 0" "peer_threaded 1"
	       "peer_bounce")
	# With BQL on veth, coalescing off, long and back to the default
	[ "$(get_coal -)" != - ] &&
		steps+=("set_coal 0" "set_coal 1000" "set_coal $(get_coal -)")
	while [ "$SECONDS" -lt "$end" ] && [ "$FAIL" -eq 0 ]; do
		for i in "${steps[@]}"; do
			# shellcheck disable=SC2086
			stress_step $i
		done
	done

	echo "stress: ip link del $A under traffic"
	ip link del "$A"
	for ((i = 0; i < 50; i++)); do
		kill -0 "$PG_PID" 2>/dev/null || break
		sleep 0.1
	done
	kill -0 "$PG_PID" 2>/dev/null && { echo "FAIL: pktgen hangs" >&2; FAIL=1; }
	pktgen_stop
	ip netns del "$NS"
	sleep 1
	dmesg_check
	[ "$FAIL" -eq 0 ] && echo "stress: PASS" || echo "stress: FAIL"
}

while [ $# -gt 0 ]; do
	case "$1" in
	--duration)	DURATION=$2; shift ;;
	--qdisc)	QDISC=$2; shift ;;
	--napi)		NAPI=$2; shift ;;
	--nrules)	NRULES=$2; shift ;;
	--coal-usecs)	COAL_USECS=$2; shift ;;
	--runs)		RUNS=$2; shift ;;
	--queues)	QUEUES=$2; shift ;;
	--streams)	STREAMS=$2; shift ;;
	--size)		PKT_SIZE=$2; shift ;;
	--no-pin)	PIN=0 ;;
	--label)	LABEL=$2; shift ;;
	--csv)		CSV=$2; shift ;;
	--iperf)	MODE=iperf ;;
	--proto)	PROTO=$2; shift ;;
	--sockbuf)	SOCKBUF=$2; shift ;;
	--stress)	MODE=stress ;;
	--trace)	TRACE=1 ;;
	--stall-ms)	STALL_MS=$2; shift ;;
	--backtrace)	BACKTRACE=$2; shift ;;
	--vmlinux)	VMLINUX=$2; shift ;;
	--summary)	summary "$2"; exit ;;
	*)		usage ;;
	esac
	shift
done

for n in $NAPI; do
	case $n in
	threaded|softirq) ;;
	*) die "--napi: unknown mode $n" ;;
	esac
done
for p in $PROTO; do
	case $p in
	tcp|udp) ;;
	*) die "--proto: unknown protocol $p" ;;
	esac
done
NEED_IPT=
for n in $NRULES; do
	[[ "$n" =~ ^[0-9]+$ ]] || die "--nrules: not a number: $n"
	[ "$n" -gt 0 ] && NEED_IPT=iptables-restore
done
[ -n "$NRULES" ] || die "--nrules: no value"
for c in $COAL_USECS; do
	case $c in
	-|off) ;;
	*) [[ "$c" =~ ^[0-9]+$ ]] && [ "$c" -le 65535 ] ||
		die "--coal-usecs: not 0..65535, - or off: $c" ;;
	esac
done
[ -n "$COAL_USECS" ] || die "--coal-usecs: no value"
[ -z "$SOCKBUF" ] || [[ "$SOCKBUF" =~ ^[0-9]+$ ]] || die "--sockbuf: not a number of bytes"
[ -z "$SOCKBUF" ] || [ "$MODE" = iperf ] || die "--sockbuf needs --iperf"
[[ "$STALL_MS" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--stall-ms: not a number: $STALL_MS"
NEED_TRACE=
if [ "$TRACE" -eq 1 ]; then
	[ "$MODE" != stress ] || die "--trace does not work with --stress"
	[ "$PIN" -eq 1 ] || die "--trace needs pinning"
	[ -n "$CSV" ] || die "--trace needs --csv"
	NEED_TRACE="gdb mountpoint mkfifo"
fi
if [ -n "$BACKTRACE" ]; then
	[[ "$BACKTRACE" =~ ^[0-9]+$ ]] || die "--backtrace: not a number of ms: $BACKTRACE"
	[ "$TRACE" -eq 1 ] || die "--backtrace needs --trace"
	[ -w /proc/sysrq-trigger ] || die "--backtrace needs CONFIG_MAGIC_SYSRQ"
	[ "$DURATION" -ge 3 ] || die "--backtrace needs a --duration of 3 s or more"
fi
[ "$(id -u)" -eq 0 ] || die "must run as root"
for c in ip tc ethtool ping modprobe pgrep taskset shuf $NEED_IPT $NEED_TRACE; do
	command -v $c >/dev/null || die "$c not found"
done
STREAMS=${STREAMS:-$QUEUES}
[ "$MODE" = iperf ] && NPROD=$STREAMS || NPROD=$QUEUES
CPU_SRV=$((CPU_TX + NPROD))
CPU_NAPI=$((CPU_SRV + NPROD))
CPU_TRACE=$((CPU_NAPI + QUEUES))
if [ "$PIN" -eq 1 ] && [ "$MODE" != stress ]; then
	[ "$(nproc)" -ge $((CPU_TRACE + TRACE)) ] ||
		die "pinning $QUEUES queue(s)$([ "$TRACE" -eq 1 ] && echo " with --trace") needs $((CPU_TRACE + TRACE)) CPUs, use --no-pin"
fi
[ "$PIN" -eq 1 ] || [ "$(nproc)" -ge $((CPU_TX + QUEUES)) ] ||
	die "$QUEUES pktgen threads need $((CPU_TX + QUEUES)) CPUs"
TMP=$(mktemp -d) || die "mktemp failed"
trap 'teardown; restore_sockbuf; restore_console; rm -rf "$TMP"' EXIT
teardown
if [ -n "$SOCKBUF" ]; then
	OLD_WMEM_MAX=$(sysctl -n net.core.wmem_max)
	OLD_RMEM_MAX=$(sysctl -n net.core.rmem_max)
	sysctl -q -w net.core.wmem_max="$SOCKBUF" net.core.rmem_max="$SOCKBUF" ||
		die "cannot set net.core.wmem_max and rmem_max"
fi

[ "$MODE" = stress ] && PIN=0
echo "kernel $(uname -r), $(nproc) CPUs, $QDISC, ${DURATION}s per run, pinning $([ "$PIN" -eq 1 ] && echo on || echo off)${SOCKBUF:+, socket buffers $SOCKBUF}, nrules $NRULES, coal_usecs $COAL_USECS$([ "$TRACE" -eq 1 ] && echo ", trace stalls from $STALL_MS ms")$([ -n "$BACKTRACE" ] && echo ", backtraces after $BACKTRACE ms without rx")"
[ "$TRACE" -eq 1 ] && trace_setup
if [ -n "$BACKTRACE" ]; then
	read -r CONSOLE_LEVEL _ < /proc/sys/kernel/printk
	dmesg -n 1 || die "--backtrace: cannot lower the console log level"
fi
$MODE
exit $FAIL
