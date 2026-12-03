#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Find where vCPU threads spend long stretches in the host, from a perf
# record -C <vCPU CPUs> -e cycles:H -c N -g of a vng.sh run, as in job 62.
# Samples of the idle task are left out, and so are those of KVM halt
# polling (kvm_vcpu_halt): a halted vCPU is idle in the guest and takes
# an NMI at once. What is left is the host work of vCPU threads: VM exits
# and whatever keeps them from re-entering the guest.
#
# Usage: hostperf_report.sh PERF_DATA KALLSYMS [MIN_MS] [GAP_MS]
#
# An episode is a run of such samples on one CPU at most GAP_MS apart
# (default 1.5, for one sample per about 1 ms of host time) that lasts
# MIN_MS or more (default 5). Per episode: CPU, start in perf time
# (monotonic s), length, samples and the most common stack of its samples.
# Then the count of all non-halt samples by stack.

set -u

P=${1:?usage: hostperf_report.sh PERF_DATA KALLSYMS [MIN_MS] [GAP_MS]}
KS=${2:?usage: hostperf_report.sh PERF_DATA KALLSYMS [MIN_MS] [GAP_MS]}
MIN_MS=${3:-5}
GAP_MS=${4:-1.5}
DIR=$(cd "$(dirname "$0")" && pwd)

perf script -i "$P" --comms qemu-system-x86 -F tid,cpu,time,ip,sym 2> /dev/null |
	python3 -I "$DIR/ksym.py" "$KS" |
	awk -v minms="$MIN_MS" -v gapms="$GAP_MS" '
function endsample(   i, sig, halt) {
	if (t == "")
		return
	halt = 0
	sig = ""
	for (i = 1; i <= nf; i++) {
		if (f[i] ~ /^kvm_vcpu_(halt|block|check_block)$/)
			halt = 1
		if (i <= 8)
			sig = sig (i > 1 ? " < " : "") f[i]
	}
	if (sig == "")
		sig = "(user) " uleaf
	if (halt)
		nhalt++
	else {
		nother++
		bysig[sig]++
		sample(c, t + 0, sig)
	}
	t = ""; nf = 0; uleaf = ""
}
# Episodes of non-halt samples per CPU
function sample(c, t, sig) {
	if ((c in last) && t - last[c] <= gapms / 1000) {
		if (!(c in st)) {
			st[c] = last[c]; ns[c] = 1
			delete esig
			esig[lastsig[c]] = 1
		}
		ns[c]++
		esig[sig]++
		if (esig[sig] > best[c]) { best[c] = esig[sig]; bsig[c] = sig }
	} else
		endepisode(c)
	last[c] = t
	lastsig[c] = sig
}
function endepisode(c) {
	if ((c in st) && (last[c] - st[c]) * 1000 >= minms)
		printf "cpu %s %.6f %6.1f ms %4d samples: %s\n", c, st[c], (last[c] - st[c]) * 1000, ns[c], bsig[c]
	delete st[c]; best[c] = 0; bsig[c] = ""
}
/^ *[0-9]+ +\[[0-9]+\] +[0-9.]+:/ {
	endsample()
	c = $2; gsub(/[^0-9]/, "", c)
	t = $3; sub(/:$/, "", t)
	next
}
/^\t/ {
	if ($1 ~ /^ffff/) {
		s = $2
		sub(/\+0x.*/, "", s)
		f[++nf] = s
	} else if (uleaf == "")
		uleaf = $2
	next
}
/^$/ { endsample() }
END {
	endsample()
	for (c in st)
		endepisode(c)
	printf "\n%d samples of vCPU threads in the host: %d halt polling, %d other\n", nhalt + nother, nhalt, nother
	for (s in bysig)
		printf "%8d  %s\n", bysig[s], s | "sort -rn | head -25"
}'
