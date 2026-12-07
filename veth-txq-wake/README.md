# veth: earlier txq wake and stop under backpressure

`patches/` holds the series
"[PATCH net-next 0/3] veth: earlier txq wake and stop under backpressure",
on net-next 612848d37e68, posted upstream at
<https://lore.kernel.org/netdev/20261125152311.805325-1-simon.schippers@tu-dortmund.de/T/#u>
and applied to net-next as 48f93560e2f3, 5c959d1a51fd and 241e0324d7c1.

## Results

The numbers in the commit messages were measured on a host with a
realtime kernel that held up the vCPUs at random (see [Host](#host)), so
they are not valid. The series was measured again on a generic host
kernel, and the results were posted at
<https://lore.kernel.org/netdev/1a478eba-51d3-4228-8e71-f62298ef57b4@tu-dortmund.de/>.
FULL against BASE, with 95% confidence intervals for the generic host:

                            realtime host        generic host
                               net-next  series     net-next       series
      one sender, threaded NAPI
      pktgen, 64 byte UDP     1.08 Mpps  +24.8%    3.02 Mpps +36.4 +-0.4%
      iperf3 TCP            32.7 Gbit/s   +1.4%  31.7 Gbit/s +71.5 +-7.8%
      iperf3 UDP, 64 byte    362 Mbit/s   +1.4%   847 Mbit/s  +1.5 +-0.4%

      one sender, softirq NAPI
      pktgen, 64 byte UDP     0.53 Mpps   -1.8%    3.32 Mpps +21.0 +-0.7%
      iperf3 TCP            21.4 Gbit/s   -0.4%  26.9 Gbit/s  -4.4 +-2.0%

      two iperf3 senders, one queue
      TCP, softirq NAPI     25.8 Gbit/s  +51.9%  34.4 Gbit/s +12.4 +-4.9%
      TCP, threaded NAPI    22.5 Gbit/s  +15.0%  27.8 Gbit/s +36.7 +-2.7%
      UDP, threaded NAPI     701 Mbit/s  +15.2%  1069 Mbit/s  +3.1 +-0.3%

All runs use fq_codel. In the iperf3 runs on the generic host, UDP had
8 MiB socket buffers, while TCP kept its autotuned buffers. On the
realtime host all buffers were the defaults.

## Runs

The generic host numbers come from these runs, started with `queue.sh`
inside the isolated CPUs (see the main README):

    ./vng.sh --boots 50 --host-cpus 8-15 BASE WAKE FULL -- --duration 10
    ./vng.sh --boots 50 --host-cpus 8-15 BASE WAKE FULL -- --iperf \
        --sockbuf 8388608 --duration 10
    ./vng.sh --boots 40 --cpus 6 --host-cpus 8-15 BASE WAKE FULL -- \
        --iperf --streams 2 --sockbuf 8388608 --duration 10

The realtime host ran the same commands without `--sockbuf`.

BASE is a build of net-next c2621b518b38, WAKE adds patches 1-2 and FULL
patches 1-3, all from the same config. DEBUG is a KASAN and lockdep build
of BASE or FULL.

The series was rebased onto 612848d37e68 after the runs, without
conflicts and with no changes to veth.c or ptr_ring.h in between. In the
runs, patch 3 checked the ring with `__ptr_ring_full()`, and the sent
patch uses `__ptr_ring_check_produce()`, which tests the same slot.

`summary.txt` compares every kernel to the first one. For one patch
against the previous one, filter `results.csv` to two kernels, e.g.
patch 3:

    awk -F, 'NR == 1 || $1 == "wake" || $1 == "full"' \
        results/<run>/results.csv > p3.csv
    ./veth_bench.sh --summary p3.csv

## Host

AMD Ryzen 9 9950X, with CPUs 8-15 (one CCX) isolated by `bench-mode.sh`.
SMT and boost were off and the frequency fixed at about 4.3 GHz. The
vCPUs were pinned 1:1.

The generic host ran Ubuntu's 7.0.0-44-generic. The realtime host ran
Ubuntu's 6.8.1-1015-realtime, whose `xfer_to_guest_mode_handle_work()`
tests the bit number of `TIF_NEED_RESCHED_LAZY` instead of its mask.
When a host task woke up on a vCPU's CPU and set only the lazy flag, the
vCPU thread spun for up to tens of milliseconds, without scheduling and
without entering the guest.

## Debug stress

On the realtime host, the DEBUG builds of BASE and FULL each passed two
of three runs of

    ./vng.sh --memory 4G --host-cpus 8-15 DEBUG -- --stress --duration 120

The third run of both ran out of memory in the 4G VM at the same step,
with no KASAN or lockdep reports.
