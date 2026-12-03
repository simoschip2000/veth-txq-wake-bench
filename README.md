# veth-bench

The code in this repository was written with Claude Code (Claude Opus 5.5)
and checked by the author.

Benchmark and stress check for veth with a qdisc, written for two veth
series:

- the series that changes how the NAPI consumer wakes the sender's txq
  and how the sender stops it, in [veth-txq-wake/](veth-txq-wake/) with
  its patches and the runs for its numbers. It is posted upstream at
  <https://lore.kernel.org/netdev/20261125152311.805325-1-simon.schippers@tu-dortmund.de/T/#u>
  and merged in net-next.
- the series that adds Byte Queue Limits (BQL) to veth, in
  [veth-bql/](veth-bql/). Its earlier versions were measured with
  `veth_bql.sh` from
  [veth-backpressure-performance-testing](https://github.com/simoschip2000/veth-backpressure-performance-testing),
  which this repository replaces.

| File            | Description                                                     |
|-----------------|-----------------------------------------------------------------|
| `veth_bench.sh` | The test. Runs as root on the kernel under test                 |
| `vng.sh`        | Boots one or more kernel trees under virtme-ng and runs it      |
| `bench-mode.sh` | Fixed frequency, no idle states and isolated CPUs for the host  |
| `queue.sh`      | Runs queued jobs inside the isolated CPUs                       |

`veth_bench.sh` creates a veth pair with GRO on and TSO off, so every
packet takes the NAPI ptr_ring path. When the ring is full, veth stops
the sender's txq and its NAPI wakes it again. pktgen floods the qdisc,
and ping measures the latency through the same qdisc, 100 times per
second. On kernels with BQL on veth, its `limit` and `inflight` are
sampled from sysfs 10 times per second.

It has three modes:

- benchmark (default): pktgen flood with threaded and softirq NAPI,
  goodput, ping RTT, qdisc drops and requeues
- `--iperf`: iperf3 TCP and 64 byte UDP throughput with noqueue in
  softirq NAPI and with the qdisc in softirq and threaded NAPI. Also the
  sender rate, UDP loss, TCP retransmits and ping RTT
- `--stress`: qdisc, channel, NAPI and BQL `coal_usecs` changes under
  traffic, then link deletion with packets in flight

`--napi` limits the benchmark and iperf modes to threaded or softirq NAPI.
`--proto` limits `--iperf` to TCP or UDP.

`--nrules "N ..."` puts N iptables rules into the peer netns, each of
which every packet to the peer has to pass. That slows down the consumer,
so the ring fills and the qdisc holds a backlog. The default is 0.

`--coal-usecs "C ..."` sets the BQL `coal_usecs` of every txq of both
ends: a number of microseconds, `-` for the kernel default, or `off`.
`off` keeps the default `coal_usecs` but raises `limit_min` to 100000
packets. BQL then still counts every packet, but never stops the txq,
which shows the cost of the counting alone. With a limit that high the
coalescing reads the clock only every 8192 completions, so it passes
them to DQL far less often. All values run in the same boot, in a new
order for every run. Kernels without BQL coalescing on veth run once
with `-`.

A local sender's skbs count against its socket until the peer frees or
orphans them, also while they wait in the qdisc and the ptr_ring. iperf3
sets no socket buffer by default, so a UDP socket gets
`net.core.wmem_default`, 212992 bytes, which is room for only about 256
small skbs, the size of the ring alone. A single UDP stream then rarely
fills the ring and measures the socket limit instead. `--sockbuf BYTES`
raises `net.core.wmem_max` and `rmem_max` to BYTES and passes `-w BYTES`
to iperf3, which sets the send and receive buffers of both ends; the
kernel doubles the value. With TCP, `-w` also turns off the buffer
autotuning. pktgen skbs have no socket and are not affected.

At the end of every benchmark and iperf run the peer's NAPI is deleted and
re-added under a pktgen flood (GRO off and on, peer down and up), and ping
must still get through after each step, so a txq that stays stopped
fails the run. The log then shows the peer's receive rate, the qdisc
backlog, the neighbor entries and whether ping gets through within
another 20 s. All modes fail on a stall or a kernel BUG/WARNING.

Producers, iperf3 servers, NAPI threads and ping are pinned to their own
CPUs: ping on CPU 0, then the producers, the iperf3 servers and the NAPI
threads of the peer. With N queues and S iperf3 streams that needs 2S+N+1
CPUs for `--iperf` and 3N+1 for pktgen, 4 for the defaults. `--no-pin`
turns that off. With softirq NAPI and a single sender the consumer runs on
the sender's CPU, so the ring rarely fills there. Those cases check for
regressions.

`--queues N` gives the pair N queues with an mq root and `--qdisc` per
queue, and uses N pktgen threads. XPS sends pktgen thread i through
queue i and ping through queue 0, and every run logs the packets per rx
queue of the peer. Without XPS, `dev_queue_xmit()` hashes each flow to
a queue with a seed that changes every boot, so in some boots all
threads shared one queue. `--streams S` runs S iperf3 clients
and servers, one per CPU, by default one per queue. With several queues
XPS sends stream i through queue i modulo N. With one queue all streams
share its qdisc, ring and NAPI, so the ring fills with softirq NAPI too:

```bash
./vng.sh --cpus 6 --host-cpus 8-15 ~/base ~/wake -- --iperf --streams 2
```

`--trace` looks for latency stalls. It keeps the `ping -D` log of every
run in `trace/` next to the `--csv` file, with a list of the runs and
their longest RTT. A kprobe on the sysfs `tx_timeout` of txq 0, read
about every ms at both ends, records the txq and qdisc state, the BQL
counters and the peer's ring, NAPI and NAPI thread. With NAPI polls, NAPI
thread and ksoftirqd scheduling, txq wakes and qdisc schedules, these go
into an ftrace buffer. At the first ping reply of `--stall-ms` (default
20) or more, the buffer stops, and the events from 50 ms before that ping
went out until its reply go to `trace/` as well. `stall_report.sh DIR`
counts the stalled runs per kernel and case and shows the state during
each stall:

```bash
./vng.sh --cpus 7 --host-cpus 8-15 ~/base ~/bql -- --iperf --streams 2 --napi threaded --trace
./stall_report.sh results/<timestamp>
```

The kprobe offsets come from the DWARF of the kernel's vmlinux, read with
gdb (`--vmlinux`, by default `./vmlinux`, which is the tree under vng.sh).
The samplers need a CPU of their own, so `--trace` needs one more CPU than
the pinning alone.

It needs only bash, iproute2, ethtool, ping, procps, util-linux,
coreutils and a kernel with `CONFIG_VETH`, `CONFIG_NET_PKTGEN` and the
qdisc under test. `--iperf` also needs iperf3, and `--nrules` iptables
and a kernel with `CONFIG_IP_NF_IPTABLES` and `CONFIG_IP_NF_FILTER`.
`--trace` needs gdb and a kernel with `CONFIG_DEBUG_INFO`,
`CONFIG_KPROBE_EVENTS` and `CONFIG_FTRACE`.

## In a VM

Copy `veth_bench.sh` into the VM and run it as root:

```bash
./veth_bench.sh                                 # fq_codel, 20 s
./veth_bench.sh --runs 5 --napi threaded --csv out.csv
./veth_bench.sh --napi threaded --nrules "0 1000" --coal-usecs "off 50 100"
./veth_bench.sh --iperf --duration 10 --runs 5 --csv iperf.csv
./veth_bench.sh --stress
./veth_bench.sh --summary out.csv
```

To compare two kernels, boot each in turn with the same `--csv` file and
a `--label`, then print `--summary`.

## Under virtme-ng

`vng.sh` takes one or more built kernel trees. With several trees the boots
alternate, which evens out drift on the host. `--host-cpus` pins the VM to
host CPUs and warns if they do not use the performance governor. The first
`--cpus` of them (4 by default) run one vCPU each, and the rest run qemu's
own threads, which otherwise preempt busy vCPUs for milliseconds. So give
it more host CPUs than `--cpus`, best all on one CCX. `--memory` sets the
memory of the VM, 2G by default:

```bash
./vng.sh ~/net-next -- --stress
./vng.sh --boots 10 --host-cpus 8-15 ~/base ~/wake ~/stop -- --runs 2
./vng.sh --boots 10 --host-cpus 8-15 ~/base ~/wake ~/stop -- --iperf --duration 10
```

Results and the log of every boot go to `results/<timestamp>/`, together
with `kernels` (tree, `git describe` and `.config` hash of each kernel),
`cmdline` (the full command and the `git describe` of this repository)
and `summary.txt`. The logs include kernel warnings and worse from the
console, and a boot fails if one shows a BUG, WARNING, Oops, panic or
the OOM killer.

## Benchmark mode

`bench-mode.sh` prepares the host and undoes it again, without a reboot:

```bash
sudo ./bench-mode.sh on          # CPUs 8-15, FREQ=4300000 kHz by default
sudo ./bench-mode.sh status
sudo ./bench-mode.sh off
```

`on` turns SMT off, fixes the frequency of the benchmark CPUs, disables
their idle states and puts them into a cpuset root partition. All other
tasks, IRQs and unbound workqueues then stay on the other CPUs. Only
processes inside the partition can use its CPUs, so start the benchmark
through it:

```bash
sudo ./bench-mode.sh run ./vng.sh --boots 10 --host-cpus 8-15 ~/base ~/wake -- --iperf
```

`run` drops back to the calling user. To queue jobs without sudo, start
`queue.sh` once inside the partition and put job scripts into `queue/`.
Redirect its input and output, as sudo with `use_pty`, the default on
Ubuntu, ends a queue that is still attached to its terminal. Write a job
under another name first and rename it, so that the queue does not pick
it up half written:

```bash
sudo setsid -f ./bench-mode.sh run ./queue.sh < /dev/null > queue/start.log 2>&1
echo './vng.sh --boots 10 --host-cpus 8-15 ~/base ~/wake' > queue/01-pktgen.tmp
mv queue/01-pktgen.tmp queue/01-pktgen.sh
touch queue/stop                 # ends the queue after the running job
```

The jobs run in name order. Their output goes to `queue/<name>.log`, and
`queue/queue.log` shows when each one started and ended. `off` refuses
while the queue still runs, so wait a few seconds after `touch queue/stop`.

`nohz_full` and `rcu_nocbs` need the kernel command line and are not used.

## Debug kernel

For the stress check, build the same commit a second time with debug
options and run it there. KASAN reports and lockdep splats show up as
`BUG:` or `WARNING:` and fail the run. In 2G of memory, KASAN kernels
with and without the series ran out of memory under the pktgen flood of
`--stress`, so give the VM more with `--memory`:

```bash
cd ~/wake-debug
vng --kconfig
./scripts/config -e VETH -e NET_PKTGEN -e NET_SCH_FQ_CODEL -e NET_SCH_SFQ \
	-e KASAN -e KASAN_INLINE -e PROVE_LOCKING -e DEBUG_ATOMIC_SLEEP \
	-e DEBUG_NET -e DEBUG_LIST -e DEBUG_OBJECTS
make olddefconfig && make -j$(nproc)
cd - && ./vng.sh --memory 4G ~/wake-debug -- --stress --duration 60
```

## Results

One line per run:

| Column       | Meaning                                                      |
|--------------|--------------------------------------------------------------|
| q            | queues of the veth pair                                      |
| s            | iperf3 streams                                               |
| nrules       | iptables rules in the peer netns                             |
| coal         | BQL `coal_usecs`, `off` for no BQL limit, `-` without BQL coalescing or without a qdisc |
| pps          | packets received by the peer per second (goodput)            |
| avg ms, p99 ms | ping RTT through the loaded qdisc                          |
| loss%        | ping loss                                                    |
| drops        | qdisc drops during `--duration`                              |
| requeues     | qdisc requeues during `--duration`, skbs that went back to the qdisc, counted per GSO segment |
| Mbit/s       | iperf3 receiver throughput, summed over all streams          |
| tx Mbit/s    | iperf3 sender throughput, summed over all streams            |
| lost%        | iperf3 UDP datagrams lost                                    |
| retr         | iperf3 TCP retransmits                                       |
| lim50/95, inf50/95 | BQL limit and inflight in packets, percentiles, summed over the queues |

`--summary` gives the mean per kernel and `coal_usecs` and the difference
to the first line of each table with a 95% confidence interval (Welch).
The lines are in the order the kernels first appear in the file, each
with `-`, `off` and then rising `coal_usecs`. Each boot counts as one
sample when both lines have two or more boots, otherwise each run does. Throughput moves by a few percent with nothing but the
code layout of a kernel, as a change in one file can move all code linked
after it. So compare many alternating boots, and distrust differences of
1 to 2%.

## License

GPL-2.0
