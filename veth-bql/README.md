# veth: Byte Queue Limits (BQL)

The series adds BQL to veth, with completion coalescing for software
interfaces:

1. net: dql: add completion coalescing for software interfaces
2. net: add dev->bql flag to allow BQL sysfs for IFF_NO_QUEUE/lltx devices
3. net: bql: provide support for dql coalescing for software interfaces
4. veth: implement Byte Queue Limits (BQL) for latency reduction

`patches/` holds version 8, on net-next 32f501970f1d. Version 7, the
previous one on the list, is at
<https://lore.kernel.org/netdev/20260612083530.1650245-1-hawk@kernel.org/>.

veth counts BQL in packets, one per skb that goes through the ptr_ring
with a qdisc. The NAPI consumer collects completions for
`byte_queue_limits/coal_usecs` (100 by default, per queue) before it
passes them to DQL. The limit grows roughly with the consumer's rate
times that window.

## Results

The ping RTT through the loaded qdisc, with fq_codel and threaded NAPI,
over 20 alternating boots per kernel. iptables rules in the peer's netns
slow down the consumer:

                                   BASE                V8
                                   RTT avg  RTT p99    RTT avg  RTT p99
      one 64 byte UDP stream,
      3500 rules                   13.1 ms  13.5 ms    0.79 ms  1.02 ms
      pktgen, 1000 rules           3.26 ms  3.72 ms    0.24 ms  0.29 ms
      pktgen, 100 rules            0.38 ms  0.44 ms    0.19 ms  0.25 ms
      two UDP streams, 100 rules   0.61 ms  0.69 ms    0.30 ms  0.68 ms

pktgen and the two streams lose at most 1.7% throughput with rules. With
softirq NAPI the consumer runs on the producer's CPU, and BQL lowers the
RTT avg at 1000 rules from 6.0 to 3.7 ms.

Without rules, pktgen loses 2.1 +-0.4% packets/s with threaded and
1.6 +-0.3% with softirq NAPI (95% confidence intervals), about as much as
with a `limit_min` so high that BQL only counts. iperf3 throughput with
one or two streams drops by at most 2.7%, and noqueue, which does not
use BQL, changes by up to 1.6%.

These are the numbers in patch 4. They come from a build of an earlier
revision of version 8. A later run of the version 8 code with the same
commands gave the same RTTs within 0.01 ms.

## Runs

    ./vng.sh --boots 20 --host-cpus 8-15 BASE V8 -- \
        --nrules "0 100 1000" --coal-usecs "off 50 100 200" --duration 10
    ./vng.sh --boots 20 --host-cpus 8-15 BASE V8 -- --iperf --proto udp \
        --sockbuf 8388608 --nrules 3500 --coal-usecs "off 100" --duration 10
    ./vng.sh --boots 20 --host-cpus 8-15 BASE V8 -- --iperf \
        --sockbuf 8388608 --coal-usecs 100 --duration 10
    ./vng.sh --boots 20 --cpus 6 --host-cpus 8-15 BASE V8 -- --iperf \
        --streams 2 --sockbuf 8388608 --nrules "0 100" --coal-usecs 100 \
        --duration 10
    ./vng.sh --host-cpus 8-15 V8 -- --stress --duration 120 --nrules 0
    ./vng.sh --host-cpus 8-15 V8 -- --stress --duration 120 --nrules 1000

`--coal-usecs off` sets a `limit_min` so high that BQL never stops the
txq, so it shows the cost of the accounting alone. Both `--stress` runs
passed.

BASE is a build of net-next d5cf954cebe4 and V8 adds the series, both
from the same config with iptables.

The series was rebased onto 32f501970f1d after the runs, without
conflicts and with no changes to the files it touches in between. A
build of the rebased series passed a smoke run of the UDP flood at 3500
rules.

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

Earlier runs on a realtime host kernel showed ping stalls of up to a few
hundred milliseconds with BQL. They came from a bug in that kernel, see
[../veth-txq-wake/README.md](../veth-txq-wake/README.md#host), and are
gone on the generic host.

## Host

AMD Ryzen 9 9950X, with CPUs 8-15 (one CCX) isolated by `bench-mode.sh`,
running Ubuntu's 7.0.0-44-generic. SMT and boost were off and the
frequency fixed at about 4.3 GHz. The vCPUs were pinned 1:1.
