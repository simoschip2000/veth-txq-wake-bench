# veth: Byte Queue Limits (BQL)

The series adds BQL to veth, with completion coalescing for software
interfaces:

1. net: dql: add completion coalescing for software interfaces
2. net: bql: provide support for dql coalescing for software interfaces
3. net: add dev->bql flag to allow BQL sysfs for IFF_NO_QUEUE/lltx devices
4. veth: implement Byte Queue Limits (BQL) for latency reduction

Version 11 is on net-next 24f23927ee6d, which has the txq wake series
from [../veth-txq-wake/](../veth-txq-wake/). Its patches go into
`patches/` when it is posted.

veth counts BQL in packets, one per skb that goes through the ptr_ring
with a qdisc. `coal_usecs` (100 by default) sets how long the NAPI
consumer collects completions before it passes them to DQL. The limit
grows roughly with the consumer's rate times that window.

## Earlier versions

Earlier versions were measured with the scripts in
[veth-backpressure-performance-testing](https://github.com/simoschip2000/veth-backpressure-performance-testing),
lately with its `veth_bql.sh`. `veth_bench.sh` took over its options, so
its runs map to:

    veth_bql.sh --nrules "0 1000" --coal-usecs "50 100"
    veth_bench.sh --napi threaded --nrules "0 1000" --coal-usecs "50 100"

    veth_bql.sh --iperf
    veth_bench.sh --iperf

`veth_bql.sh` always used threaded NAPI for pktgen and defaulted to 1000
rules. `veth_bench.sh` defaults to both NAPI modes and 0 rules, and also
pins each vCPU to its own host CPU in `vng.sh`.

## Runs

First run after the rebase onto 24f23927ee6d, still with `veth_bql.sh`
and its `vng.sh`, which ran the vCPUs and qemu's threads together on
CPUs 8-15. 18 alternating boots per kernel, `coal_usecs` 100:

    ./vng.sh --boots 18 --host-cpus 8-15 BASE V11 -- --nrules "0 1000" --runs 2

    fq_codel, threaded NAPI   BASE                  V11
    0 rules      pps          1224889               -3.2 ±0.7%
                 RTT avg      0.213 ms              0.477 ms
                 RTT p99      0.655 ms              9.071 ms
    1000 rules   pps          44820                 -1.7 ±0.9%
                 RTT avg      4.920 ms              0.793 ms
                 RTT p99      8.259 ms              13.160 ms

With the txq wake series, BASE drains its 256-entry ring in about 0.2 ms
at 0 rules, while BQL settles at a limit of about 317 packets there. So
BQL cannot shorten the queue at that rate with a window of 100 µs, and
the tail latency it adds is not understood yet.

BASE is a build of net-next 24f23927ee6d and V11 adds the series, both
from the same config with iptables.

## Host

AMD Ryzen 9 9950X, with CPUs 8-15 (one CCX) isolated by `bench-mode.sh`.
SMT was off and the frequency fixed at 4.3 GHz.
