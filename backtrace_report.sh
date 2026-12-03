#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Decode the NMI backtraces of veth_bench.sh --backtrace in a vng.sh
# results directory: per backtrace the frames of every CPU that was not
# idle, from the interrupted instruction (RIP) outwards, and at the end how
# often CPU was where, by its RIP and the first 3 callers.
#
# Usage: backtrace_report.sh RESULTS_DIR [CPU] [FRAMES]
#
# CPU is the one with the NAPI thread of veth_tw1, 5 with 2 iperf3 streams
# (default 5). FRAMES is the number of frames per CPU (default 12).

set -u

DIR=${1:?usage: backtrace_report.sh RESULTS_DIR [CPU] [FRAMES]}
CPU=${2:-5}
FRAMES=${3:-12}
[ -d "$DIR/trace" ] || { echo "$DIR/trace: no such directory" >&2; exit 1; }

shopt -s nullglob
files=()
for f in "$DIR"/trace/*.dmesg; do
	case ${f##*/} in
	boot.*) ;;
	*) grep -q 'veth_bench: backtrace ' "$f" && files+=("$f") ;;
	esac
done
if [ ${#files[@]} -eq 0 ]; then
	echo "no backtraces in $DIR/trace"
	exit 0
fi

# The longest ping of every run, from the run lists of --trace
cat "$DIR"/trace/runs.*.csv | awk -F, '$1 != "run_id" { print $1, $4 }' > "$DIR/trace/.maxrtt"

awk -v cpu="$CPU" -v nf="$FRAMES" -v rtts="$DIR/trace/.maxrtt" '
BEGIN {
	while ((getline l < rtts) > 0) {
		split(l, a, " ")
		maxrtt[a[1]] = a[2]
	}
}
function flush_cpu() {
	if (c == "")
		return
	if (idle != "")
		line = sprintf("    cpu %s idle at %s", c, idle)
	else
		line = sprintf("    cpu %s %s: %s", c, comm, chain)
	print line
	if (c == cpu && dump != "") {
		n_dumps_cpu++
		key = idle != "" ? "idle at " idle : first3
		count[key]++
	}
	c = ""; idle = ""; comm = "?"; chain = ""; first3 = ""; nfr = 0; nkey = 0
	lastf = ""; innmi = 0
}
# The unwinder repeats the function of RIP as the first frame
function frame(f) {
	if (nfr >= nf)
		return
	if (f !~ /^\[/) {
		if (f == lastf)
			return
		lastf = f
		if (nkey < 4) {
			first3 = first3 (nkey ? " < " : "") f
			nkey++
		}
	}
	chain = chain (nfr ? " < " : "") f
	nfr++
}
FNR == 1 {
	flush_cpu()
	run = FILENAME
	sub(/.*\//, "", run)
	sub(/\.dmesg$/, "", run)
	dump = ""
}
{
	sub(/^\[[ 0-9.]+\] ?/, "")
}
/^veth_bench: backtrace [0-9]+: / {
	flush_cpu()
	dump = $3
	sub(/:$/, "", dump)
	ms = $(NF - 1)
	r = run
	sub(/_fq_codel_q1_s2_threaded/, "", r)
	printf "%s, max RTT %s ms: backtrace %s after %s ms without rx\n", r, maxrtt[run] == "" ? "?" : maxrtt[run], dump, ms
	n_dumps++
	next
}
dump == "" { next }
/^NMI backtrace for cpu [0-9]+ skipped: idling at / {
	flush_cpu()
	c = $5
	idle = $NF
	sub(/\+0x.*/, "", idle)
	flush_cpu()
	next
}
/^NMI backtrace for cpu [0-9]+/ {
	flush_cpu()
	c = $5
	next
}
c == "" { next }
/^CPU: [0-9]+ / {
	for (i = 1; i < NF; i++)
		if ($i == "Comm:")
			comm = $(i + 1)
	next
}
/^RIP: [0-9a-f]+:/ {
	f = $2
	sub(/^[0-9a-f]+:/, "", f)
	sub(/\+0x.*/, "", f)
	frame(f)
	next
}
/^ *<NMI>/ { innmi = 1; next }
/^ *<\/NMI>/ { innmi = 0; next }
/^ *<(IRQ|SOFTIRQ|TASK)>/ { t = $1; gsub(/[<>]/, "", t); if (!innmi) frame("[" t "]"); next }
/^ *<\/(IRQ|SOFTIRQ|TASK)>/ { next }
/^ *\? / { next }
/^ +[A-Za-z_][A-Za-z0-9_.]*\+0x[0-9a-f]+\/0x[0-9a-f]+/ {
	if (innmi)
		next
	f = $1
	sub(/\+0x.*/, "", f)
	frame(f)
	next
}
END {
	flush_cpu()
	printf "\n%d backtraces, %d with cpu %s. cpu %s by RIP < 3 callers:\n", n_dumps, n_dumps_cpu, cpu, cpu
	for (k in count)
		printf "%5d  %s\n", count[k], k | "sort -rn"
}' "${files[@]}"
rm -f "$DIR/trace/.maxrtt"
