#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Report the stalls that veth_bench.sh --trace recorded under DIR/trace,
# with DIR a results directory of vng.sh.
#
# First the runs per kernel and case with a ping reply of --stall-ms or
# more, and their longest RTT. A stall shows as one ping that waited the
# whole stall and the ones after it, so the longest RTT is about the
# length of the stall.
#
# Then for every run with a stall trace: the state of txq 0 at both ends
# every 10 ms from just before the stalled ping went out until its reply,
# and the events at the start, during and at the end of the stall. The
# columns of the state:
#
#   txq     D: stopped by the driver (ring full), S: stopped by BQL
#   inflt   BQL num_queued - num_completed, lim its limit, pend the
#           completions held by the coalescing
#   qdisc   packets in the qdisc + requeued ones, S: scheduled,
#           M: missed, R: running
#   ring    entries in the peer's ptr_ring (0 can also mean full),
#           m: rx_notify_masked
#   napi    the peer NAPI: S: scheduled, M: missed, T: scheduled in its
#           thread; then the thread: R running or runnable, S sleeping,
#           and * when it is on a CPU
#   pkts    packets the peer NAPI took since the line before
#
# Usage: stall_report.sh DIR [MAX_TRACES]

set -u

D=${1:?usage: $0 DIR [MAX_TRACES]}
MAX=${2:-20}
T=$D/trace
[ -d "$T" ] || { echo "$T: no such directory" >&2; exit 1; }

echo "Runs with a stall per kernel and case (longest RTT per stalled run, ms)"
printf "%-12s %-40s %5s %7s  %s\n" kernel case runs stalls "longest RTTs"
awk -F, '
FNR == 1 { next }
{
	id = $1; sub("^" $2 "_" $3 "_", "", id); sub(/_r[0-9]+$/, "", id)
	k = $2 " " id
	if (!(k in runs)) order[++n] = k
	runs[k]++
	if ($5 > 0) { st[k]++; lst[k] = lst[k] " " $4 }
}
END {
	for (i = 1; i <= n; i++) {
		k = order[i]; split(k, f, " ")
		printf "%-12s %-40s %5d %7d %s\n", f[1], f[2], runs[k], st[k], lst[k]
	}
}' "$T"/runs.*.csv | sort -k1,1 -k2,2
echo

traces=$(awk -F, 'FNR > 1 && $6 != "-" { print $6 }' "$T"/runs.*.csv)
[ -n "$traces" ] || { echo "No stall traces."; exit 0; }
echo "$(echo "$traces" | wc -l) stall traces, showing up to $MAX"

for t in $(echo "$traces" | head -n "$MAX"); do
	echo
	echo "=== $t"
	awk '
function hx(s,   i, c, v) {
	v = 0; s = tolower(s); sub(/^0x/, "", s)
	for (i = 1; i <= length(s); i++) {
		c = index("0123456789abcdef", substr(s, i, 1)) - 1
		if (c < 0) break
		v = v * 16 + c
	}
	return v
}
function bit(v, b) { return int(v / 2 ^ b) % 2 }
function ts_of(   i) {
	for (i = 1; i <= NF; i++)
		if ($i ~ /^[0-9]+\.[0-9]+:$/) { EV = $(i + 1); EI = i + 1; return $i + 0 }
	return -1
}
function val(k,   i, n) {
	n = length(k) + 1
	for (i = EI + 1; i <= NF; i++)
		if (substr($i, 1, n) == k "=") return substr($i, n + 1)
	return ""
}
function row(d, j, pj,   s, q, r, ns, th, infl, occ) {
	s = hx(st[d, j]); q = hx(qst[d, j]); ns = hx(nst[d, j])
	infl = (nq[d, j] - nc[d, j] + 4294967296) % 4294967296
	occ = (prod[d, j] - ch[d, j] + size[d, j]) % size[d, j]
	th = tst[d, j] == "0x0" ? "R" : tst[d, j] == "0x1" ? "S" : tst[d, j]
	printf "  %8.1f %-8s %-3s %6d %6d %5s %6d+%-4d %-3s %4d%-1s %-3s %-3s %8d\n",
		(t[d, j] - T0) * 1000, d,
		(bit(s, 0) ? "D" : "") (bit(s, 1) ? "S" : "") (bit(s, 2) ? "F" : ""),
		infl, lim[d, j], cp[d, j] == "" ? "-" : cp[d, j],
		qlen[d, j], gso[d, j],
		(bit(q, 0) ? "S" : "") (bit(q, 2) ? "M" : "") (qrun[d, j] == 1 ? "R" : ""),
		occ, masked[d, j] == 1 ? "m" : "",
		(bit(ns, 0) ? "S" : "") (bit(ns, 1) ? "M" : "") (bit(ns, 9) ? "T" : ""),
		th (oncpu[d, j] == 1 ? "*" : ""),
		pj ? pkts[d, j] - pkts[d, pj] : 0
}
function show(a, b, max,   i, n) {
	n = 0
	for (i = 1; i <= ne; i++) {
		if (et[i] < a || et[i] > b) continue
		if (++n > max) { printf "  ... more\n"; break }
		printf "  %8.3f %s\n", (et[i] - T0) * 1000, substr(el[i], 1, 150)
	}
	if (!n) print "  (none)"
}
{
	ts = ts_of()
	if (ts < 0) next
	if (EV == "tracing_mark_write:") {
		if ($(EI + 1) == "stall") {
			TE = ts; RTT = substr($(EI + 3), 5) + 0; T0 = TE - RTT / 1000
		}
		next
	}
	if (EV == "txq:") {
		d = val("dev"); gsub(/"/, "", d)
		j = ++ns_[d]; if (!(d in seen)) { seen[d] = 1; devs[++nd] = d }
		t[d, j] = ts; st[d, j] = val("st"); nq[d, j] = val("nq") + 0
		nc[d, j] = val("nc") + 0; lim[d, j] = val("lim") + 0; cp[d, j] = val("cp")
		qlen[d, j] = val("qlen") + 0; gso[d, j] = val("gso") + 0
		qst[d, j] = val("qst"); qrun[d, j] = val("qrun") + 0
		prod[d, j] = val("prod") + 0; ch[d, j] = val("ch") + 0
		size[d, j] = val("size") + 0; if (!size[d, j]) size[d, j] = 1
		masked[d, j] = val("masked") + 0; nst[d, j] = val("nst")
		pkts[d, j] = val("pkts") + 0; tst[d, j] = val("tst"); oncpu[d, j] = val("oncpu") + 0
		next
	}
	et[++ne] = ts
	line = $0; sub(/^ */, "", line); el[ne] = line
	cnt[EV]++
}
END {
	if (!TE) { print "  no stall marker"; exit }
	printf "stall: RTT %.1f ms, the ping went out at 0 ms (times in ms)\n", RTT
	printf "  %8s %-8s %-3s %6s %6s %5s %11s %-3s %5s %-3s %-3s %8s\n",
		"ms", "dev", "txq", "inflt", "lim", "pend", "qdisc", "", "ring", "napi", "thr", "pkts"
	for (k = 1; k <= nd; k++) {
		d = devs[k]; pj = 0; step = T0 - 0.010
		for (j = 1; j <= ns_[d]; j++) {
			if (t[d, j] < step) continue
			row(d, j, pj); pj = j
			while (step <= t[d, j]) step += 0.010
			if (t[d, j] > TE + 0.002) break
		}
	}
	print "events from -2 to +2 ms:"
	show(T0 - 0.002, T0 + 0.002, 40)
	print "events during the stall, from +2 ms to 2 ms before the reply:"
	show(T0 + 0.002, TE - 0.002, 40)
	print "events in the last 2 ms before the reply:"
	show(TE - 0.002, TE, 60)
}' "$T/$t"
done
