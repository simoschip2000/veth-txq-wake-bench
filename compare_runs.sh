#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Means per case and kernel of a results.csv of veth_bench.sh, next to
# those of older ones, e.g. from another host kernel.
#
# Usage: compare_runs.sh NEW_CSV OLD_CSV...
#
# A case is qdisc, streams, NAPI mode, nrules and proto, as far as the CSV
# has them, then the kernel and, with BQL, coal_usecs. A CSV from before
# --nrules and --coal-usecs counts as 0 rules and no coal_usecs. Only the
# cases of NEW_CSV are shown. Per case and side: runs, mean throughput
# (pps or Mbit/s, as in the CSV), mean requeues, mean ping RTT avg and p99
# in ms, the largest p99 and the runs with a p99 of 1 ms or more. CSVs
# from before ping RTT was recorded show - there.

set -u

[ $# -ge 2 ] || { echo "usage: compare_runs.sh NEW_CSV OLD_CSV..."; exit 1; }

awk -F, '
FNR == 1 {
	delete col
	for (i = 1; i <= NF; i++)
		col[$i] = i
	side = FILENAME == ARGV[1] ? "new" : "old"
	thr = ("pps" in col) ? "pps" : "mbps"
	next
}
function v(name, dflt) {
	return (name in col) ? $col[name] : dflt
}
{
	key = $col["qdisc"]
	if ("streams" in col)
		key = key " s" $col["streams"]
	key = key " " $col["napi"] " nr" v("nrules", 0)
	if ("proto" in col)
		key = key " " $col["proto"]
	key = key " " $col["kernel"]
	if (v("coal_usecs", "-") != "-")
		key = key " c" $col["coal_usecs"]
	n[side, key]++
	t[side, key] += $col[thr]
	r[side, key] += v("requeues", 0)
	if ("rtt_p99_ms" in col) {
		p99 = $col["rtt_p99_ms"] + 0
		nr[side, key]++
		a[side, key] += $col["rtt_avg_ms"]
		p[side, key] += p99
		if (p99 > mx[side, key])
			mx[side, key] = p99
		if (p99 >= 1)
			s[side, key]++
	}
	if (side == "new")
		keys[key] = 1
}
function cols(side, key,   k, j, rtt) {
	k = n[side, key]
	if (!k)
		return sprintf("%3s %9s %9s %7s %7s %7s %5s", "-", "-", "-", "-", "-", "-", "-")
	j = nr[side, key]
	if (j)
		rtt = sprintf("%7.3f %7.3f %7.2f %5d", a[side, key] / j, p[side, key] / j,
			      mx[side, key], s[side, key])
	else
		rtt = sprintf("%7s %7s %7s %5s", "-", "-", "-", "-")
	return sprintf("%3d %9.0f %9.0f %s", k, t[side, key] / k, r[side, key] / k, rtt)
}
END {
	h = sprintf("%3s %9s %9s %7s %7s %7s %5s", "n", thr, "requeues", "avg", "p99", "maxp99", ">=1ms")
	printf "%-44s | old: %s | new: %s\n", "case", h, h
	for (key in keys)
		printf "%-44s |      %s |      %s\n", key, cols("old", key), cols("new", key)
}' "$@" | { read -r h; echo "$h"; sort; }
