# Capture: where the connect time goes

k8s-netmeasure-rs measures how long a TCP connect takes. `capture.sh` and
`pcap_slowest.py` add where the time goes, using packet captures on both ends of the
same connects:
- inside the source node;
- inside the destination node;
- below the NIC capture points of both nodes: for VMs, the guest drivers' queues and
  interrupt delivery, the hypervisors, the NIC hardware and the fabric.

`capture.sh` captures on the nodes while a [mesh](../mesh/README.md) round runs on the
same nodes. `pcap_slowest.py` turns the pcaps into per-connect times and lists the
slowest connects with their tuple and timestamp, ready for a support case with the
platform provider. A worked example with real results is in the blog post
[mlx5 vs MANA on Azure: Where the TCP Connect Time Goes](https://blog.none.at/blog/2026/2026-12-15-mlx5-vs-mana-connect-latency/#where-the-time-goes-packet-captures).

![Capture points](../../docs/user/diagrams/capture-points.svg)

> [!IMPORTANT]
> `capture.sh` assumes **OVN-Kubernetes** as the cluster network (the default on
> OpenShift 4). It relies on:
> - the OVS bridges `br-ex` (with the physical uplink) and `br-int`;
> - Geneve on UDP 6081 between the nodes;
> - the node annotation `k8s.ovn.org/node-subnets` for the pod subnets;
> - `ovnkube-trace` from the `openshift-ovn-kubernetes` namespace.
>
> With another CNI (OpenShift SDN, Calico, Cilium, …) it finds no uplink and the
> filters do not match. `pcap_slowest.py` itself only needs pcaps of plain TCP or
> TCP inside Geneve.

> [!WARNING]
> The capture pods are **privileged**, use the host network and PID namespace, and
> mount the node's root filesystem. They exist only while the script runs; `cleanup`
> deletes leftovers. The pcaps contain node and pod addresses: treat them as internal
> data.

Requirements:
- OVN-Kubernetes as the cluster network (see above);
- `oc` (or `kubectl` via `OC=kubectl`) logged in as cluster-admin;
- `bash` and `jq`;
- the mesh listeners on the same nodes (`mesh.sh deploy`);
- Python 3.9 or newer for the analysis, standard library only.

## Usage

```sh
export NODES=node-a,node-b,node-c,node-d          # the same in both terminals
export TOLERATIONS='[…]'                           # only for tainted nodes
export IMAGE=ghcr.io/git001/k8s-netmeasure-rs@sha256:<digest>

# terminal 2, first: listeners on exactly these nodes
deploy/examples/mesh/mesh.sh deploy

# terminal 1: capture for 300 s
deploy/examples/capture/capture.sh run 300
# terminal 2, once terminal 1 logs "capturing": one round, overlay and underlay
deploy/examples/mesh/mesh.sh series pcap 1

# afterwards, with the directory that terminal 1 printed as "output:"
python3 -I deploy/examples/capture/pcap_slowest.py ./capture-<UTC> --csv slow.csv
```

Deploy the listeners with the same `NODES`: a round measures against every ready
listener, so the round would otherwise also cover nodes that are not captured. One
round is enough for the pcaps: about 1 000 connects per direction and path. With four
nodes, a round takes about 3–5 minutes for overlay and underlay together.

`run` prints the end time and a progress line every minute. **Ctrl-C** stops the
captures early and still fetches the files; a second Ctrl-C aborts. In that case, and
whenever a fetch fails, the files stay on the nodes:

```sh
OUT=./capture-<UTC> deploy/examples/capture/capture.sh fetch
```

`run` deletes the files on the nodes at its start, so run `fetch` before the next
`run`.

## What `capture.sh` does

1. **Pods.** It starts one privileged capture pod per node with `nodeName` and
   `TOLERATIONS`, in the namespace `netmeasure`. For the traces it also starts one
   unprivileged pod per node (see step 4). It starts capturing once every pod is
   ready.
2. **Interfaces.** It finds the interfaces on each node: the uplink is the physical
   port of `br-ex`, and the NIC is the VF enslaved to the uplink if there is one,
   otherwise the uplink itself.
3. **Captures, on every node at the same time.** One tcpdump per interface (`IFACES`),
   nanosecond timestamps, snap length 256 bytes, filtered to the measured traffic:
   - NIC, uplink and `br-ex`: port 17700 between this node and the other nodes, plain
     TCP or inside Geneve;
   - `any`: the pod side, port 17700 between the nodes' pod subnets.
4. **Node data.** Before the capture it records:
   - `uname -a`;
   - for every NIC, `ethtool -i/-g/-l/-c` (driver, rings, channels, coalescing);
   - `ip link` and `ip addr`;
   - `ovs-vsctl show`;
   - `ovs-appctl ofproto/trace br-ex` for the underlay to every other node.

   The NIC counters (`ethtool -S`) are taken before and after.

   In the background, `ovnkube-trace` runs for every ordered node pair. The source is
   the unprivileged pod from step 1, which carries the labels of an overlay run pod, so
   the listen NetworkPolicy admits it like a run pod. The destination is the overlay
   listen pod. The `ovnkube-trace` binary is copied once from the cluster to
   `.ovnkube-trace` next to the script; delete that file after a cluster upgrade.
5. **Fetch.** When the time is up it fetches every file, deletes them on the nodes and
   prints a summary.

Files, in `$OUT/<node>/` (`<stamp>` = node time at the start,
`date +%Y-%m-%d-%H-%M-%S-%Z`):

| File | Content |
|---|---|
| `<host>-_<iface>_<stamp>.pcap` | capture of one interface |
| `<host>-_<iface>_<stamp>.tcpdump.log` | packets captured, dropped by the kernel and by the interface |
| `<host>-_info_<stamp>.txt` | node data from step 4 |
| `<host>-_ethtool-S-{before,after}_<stamp>.txt` | NIC counters of the NIC and the uplink |
| `exec.log` | output of the capture on the node |

`$OUT/trace/ovnkube-trace_<src>_to_<dst>.txt` holds one trace per ordered pair;
`progress.log` lists their results. `$OUT/meta.txt` lists the nodes, IPs, pod subnets
and settings.

| Variable | Default | Meaning |
|---|---|---|
| `NODES` | — | node names, comma-separated, at least two (required) |
| `TOLERATIONS` | `[]` | JSON array of tolerations for tainted nodes |
| `IFACES` | `nic,uplink,br-ex,any` | interfaces: `nic`, `uplink`, `any`, or interface names |
| `PORT` | `17700` | measured port |
| `SNAPLEN` | `256` | bytes per packet, `0` = whole packet |
| `TRACE` | `1` | `0` skips the `ovnkube-trace` runs |
| `TRACE_TIMEOUT` | `180` | seconds per `ovnkube-trace` run |
| `OVNKUBE_TRACE` | `.ovnkube-trace` next to the script | path to an `ovnkube-trace` binary |
| `CAPTURE_NS` | `netmeasure` | namespace of the capture pods |
| `CAPTURE_IMAGE` | `registry.redhat.io/rhel9/support-tools:latest` | image with `bash` and `tcpdump` (RHCOS has no tcpdump) |
| `OUT` | `./capture-<UTC>` | local directory |
| `OC` | `oc` | client binary |

The capture pods need nodes that `NODES` and `TOLERATIONS` admit, and on OpenShift a
namespace without a default node selector. `mesh.sh deploy` creates `netmeasure` that
way (see [Nodes other than workers](../mesh/README.md#nodes-other-than-workers-eg-infra)).

## What `pcap_slowest.py` computes

For every connect it finds the first SYN and the first SYN-ACK in each pcap, matched
by the TCP 4-tuple and the client's initial sequence number. These are the same on
both nodes; for the overlay, the inner tuple counts. Each time below comes from a
single file, so the nodes' clocks need not be synchronised.

| Value | Captured at | Covers |
|---|---|---|
| **A** | source NIC | the whole round trip, including the destination node |
| **B** | destination NIC | the destination node only |
| **A − B** | — | everything below the NIC capture points of both nodes: for VMs, the guest drivers' queues and interrupt delivery, the hypervisors, the NIC hardware and the fabric |
| `src_vm`, `dst_vm` | `br-ex` and NIC | the time between `br-ex` and the NIC on each side |

`tcpdump` on the NIC sees an outgoing packet before the driver puts it on the transmit
ring, and an incoming one only after the interrupt and the driver's receive processing,
with software timestamps. A capture inside a VM therefore cannot separate the guest
driver and interrupt delivery from the host.

Output:
- per direction and path, p50 / p90 / p99 / max of each value;
- the number of SYN retransmissions;
- the slowest connects: SYN time (source clock, UTC), tuple, the outer Geneve tuple for
  the overlay, and the values above.

`--csv` writes every connect.

If a node has no NIC pcap, A and B are measured at `br-ex` (`--at auto`, the default),
and A − B then also contains the time between `br-ex` and the NIC.

*Slow path:* a connect counts as slow path when its packets show up on the uplink but
not on the VF. A paravirtual uplink with the VF enslaved also sees every VF packet, so
seeing a packet on the uplink alone means nothing.

```text
python3 -I pcap_slowest.py <dir> [--top 20] [--path all|underlay|overlay]
                                 [--port 17700] [--at auto|nic|brex] [--csv file]
```

The `any` pcaps (pod side) are captured but not evaluated yet.
