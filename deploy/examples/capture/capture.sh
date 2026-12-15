#!/usr/bin/env bash
# k8s-netmeasure capture: packet captures and node data on the mesh nodes while a
# `mesh.sh series` runs on the same nodes. See README.md next to this script and
# docs/user/05-kubernetes-openshift.md. Assumes OVN-Kubernetes (br-ex, br-int, Geneve,
# k8s.ovn.org/node-subnets, ovnkube-trace).
#
#   NODES=node-a,node-b [TOLERATIONS='[…]'] ./capture.sh run [seconds]   (default 180)
#   OUT=<dir> ./capture.sh fetch             # files an aborted run left on the nodes
#   ./capture.sh cleanup                     # deletes leftover capture pods
#
# One mesh round (overlay + underlay) is enough. Capture first and start the round
# once this script logs "capturing", with the same NODES and TOLERATIONS:
#   terminal 1:  deploy/examples/capture/capture.sh run 300
#   terminal 2:  deploy/examples/mesh/mesh.sh deploy
#                deploy/examples/mesh/mesh.sh series pcap 1
# Afterwards:    python3 -I deploy/examples/capture/pcap_slowest.py <OUT> --csv slow.csv
#
# The capture pods are privileged and mount the node's root filesystem; they exist only
# while the script runs (cleanup deletes leftovers). The pcaps contain node and pod
# addresses: treat them as internal data.
#
# Per node, in $OUT/<node>/ (stamp = node time at capture start, date +%Y-%m-%d-%H-%M-%S-%Z):
#   <host>-_<iface>_<stamp>.pcap         tcpdump -vv, one per interface (IFACES)
#   <host>-_<iface>_<stamp>.tcpdump.log  tcpdump stderr: packets captured / dropped by kernel
#   <host>-_info_<stamp>.txt             uname -a, ethtool -i/-g/-l/-c per NIC, ip link/addr,
#                                        ovs-vsctl show, ovs-appctl ofproto/trace br-ex
#                                        (underlay to every other node)
#   <host>-_ethtool-S-{before,after}_<stamp>.txt   NIC counters of nic and uplink
# In $OUT/trace/: ovnkube-trace_<src>_to_<dst>.txt for every ordered node pair, from a
# trace pod nm-trace-NN (labels of a run-overlay pod, so the listen NetworkPolicy admits
# it) to the listen-overlay pod of mesh.sh (namespace netmeasure); runs in the
# background; a listen pod as source would be dropped by that policy.
#
# Environment:
#   NODES        required: node names, comma-separated (like mesh.sh)
#   TOLERATIONS  JSON array of tolerations for tainted nodes (default: [])
#   IFACES       interfaces to capture, comma-separated (default: nic,uplink,br-ex,any)
#                  nic     the VF under the br-ex uplink if there is one, else the uplink
#                  uplink  the physical (non-patch) port of br-ex
#                  any     -i any (LINUX_SLL2), filter on the pod subnets: veth, genev_sys
#                  other   taken as an interface name
#   PORT         measured port (default: 17700)
#   SNAPLEN      bytes per packet (default: 256; 0 = whole packet)
#   TRACE        1 = ovnkube-trace for every node pair (default: 1)
#   TRACE_TIMEOUT  seconds per ovnkube-trace run before it is killed (default: 180)
#   OVNKUBE_TRACE  path to an ovnkube-trace binary (default: .ovnkube-trace next to this
#                script, copied once from the cluster; delete it after a cluster upgrade)
#   CAPTURE_NS   namespace of the capture pods (default: netmeasure, from mesh.sh deploy).
#                OpenShift: it needs openshift.io/node-selector: "" (oc adm new-project
#                <ns> --node-selector=""), else the cluster's default node selector
#                refuses pods on other nodes ("pod node name conflicts with project
#                node label selector"), and Pod Security enforce: privileged
#   CAPTURE_IMAGE  image of the capture pods; needs bash and tcpdump (RHCOS itself has
#                no tcpdump). Default registry.redhat.io/rhel9/support-tools:latest, the
#                image of RHCOS `toolbox` (pulled through the cluster's mirror
#                configuration, if there is one); registry.redhat.io/openshift4/
#                network-tools-rhel9 works as well
#   OUT          local directory (default: ./capture-<UTC>)
#   OC           client binary (default: oc)
# Needs cluster-admin (privileged pods with the host filesystem) and jq.
set -euo pipefail

NODES=${NODES:-}
TOLERATIONS=${TOLERATIONS:-[]}
IFACES=${IFACES:-nic,uplink,br-ex,any}
PORT=${PORT:-17700}
SNAPLEN=${SNAPLEN:-256}
TRACE=${TRACE:-1}
TRACE_TIMEOUT=${TRACE_TIMEOUT:-180}
NS=${CAPTURE_NS:-netmeasure}
OC=${OC:-oc}
LABEL=app.kubernetes.io/part-of=k8s-netmeasure-capture
NODE_DIR=/var/tmp/netmeasure-capture

log() { echo "capture: $*" >&2; }
die() { log "$*"; exit 1; }

# Runs in the capture container (host network; the node's / is /host). RHCOS has no
# tcpdump, so tcpdump comes from the image; OVS commands run on the host (chroot), ethtool
# and ip from the image if it has them, else from the host.
# Args: seconds snaplen port ifaces self others podnets dir (dir as seen on the node)
# shellcheck disable=SC2016 # expanded on the node, not here
REMOTE='set -u
dur=$1 snap=$2 port=$3 ifaces=$4 self=$5 others=$6 podnets=$7 dir=/host$8
onhost() { chroot /host "$@"; }
tool() { if command -v "$1" >/dev/null 2>&1; then "$@"; else chroot /host "$@"; fi; }
host=$(cat /proc/sys/kernel/hostname 2>/dev/null || echo "${HOSTNAME:-node}")
stamp=$(date +"%Y-%m-%d-%H-%M-%S-%Z")
command -v tcpdump >/dev/null || { echo "$host: no tcpdump in the capture image, set CAPTURE_IMAGE" >&2; exit 1; }
rm -rf "$dir"; mkdir -p "$dir"
pre="$dir/$host-"
join() { local w=$1 out="" x; shift; for x in "$@"; do out="$out${out:+ or }$w $x"; done; echo "$out"; }
IFS=, read -ra o <<<"$others"; IFS=, read -ra p <<<"$podnets"
under="host $self and ($(join host "${o[@]}")) and (tcp port $port or (geneve and tcp port $port))"
pod="($(join net "${p[@]}")) and tcp port $port"
if ! tcpdump -d "$under" >/dev/null || ! tcpdump -d "$pod" >/dev/null; then echo "$host: bad filter" >&2; exit 1; fi
uplink=""
for i in $(onhost ovs-vsctl list-ports br-ex); do
  case $(onhost ovs-vsctl get interface "$i" type) in "\"\""|system) uplink=$i; break ;; esac
done
vf=""
read -r _ vf _ < <(tool ip -o link show master "${uplink:-none}" 2>/dev/null) || true
vf=${vf%:}; vf=${vf%%@*}
nic=${vf:-$uplink}
{
  echo "## uname -a"; uname -a
  echo "## date"; date -u +%FT%T.%NZ
  echo "## self $self, others $others, pod subnets $podnets"
  echo "## br-ex uplink: ${uplink:-none}, VF: ${vf:-none}, nic: ${nic:-none}"
  echo "## ip -o link"; tool ip -o link
  echo "## ip -o addr"; tool ip -o addr
  for d in /sys/class/net/*/device; do
    i=${d#/sys/class/net/}; i=${i%%/*}
    for f in -i -g -l -c; do echo "## ethtool $f $i"; tool ethtool $f "$i"; done
  done
  echo "## ovs-vsctl show"; onhost ovs-vsctl show
  for x in "${o[@]}"; do
    echo "## ovs-appctl ofproto/trace br-ex underlay $self -> $x:$port"
    onhost ovs-appctl ofproto/trace br-ex "in_port=LOCAL,tcp,nw_src=$self,nw_dst=$x,tp_dst=$port"
  done
} >"${pre}_info_$stamp.txt" 2>&1
counters() { for i in $(printf "%s\n" "$nic" "$uplink" | sort -u); do echo "## ethtool -S $i"; tool ethtool -S "$i"; done >"${pre}_ethtool-S-$1_$stamp.txt" 2>&1; }
counters before
seen=" "
for t in ${ifaces//,/ }; do
  case $t in nic) i=$nic ;; uplink) i=$uplink ;; *) i=$t ;; esac
  [ -n "$i" ] || { echo "$host: no interface for $t, skipped" >&2; continue; }
  case $seen in *" $i "*) continue ;; esac
  seen="$seen$i "
  if [ "$i" = any ]; then f=$pod y="-y LINUX_SLL2"; else f=$under y=""; fi
  # shellcheck disable=SC2086
  timeout "$dur" tcpdump -i "$i" $y -vv -nn -s "$snap" --time-stamp-precision=nano \
    -w "${pre}_${i}_$stamp.pcap" "$f" 2>"${pre}_${i}_$stamp.tcpdump.log" &
done
wait
counters after
echo "$host: done (nic ${nic:-none}, uplink ${uplink:-none})" >&2'

pod_manifest() { # name node image seconds
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: $NS
  labels: {app.kubernetes.io/part-of: k8s-netmeasure-capture}
spec:
  nodeName: $2
  hostNetwork: true
  hostPID: true
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  tolerations: $TOLERATIONS
  containers:
    - name: capture
      image: $3
      command: ["sleep", "$(($4 + 1800))"]
      securityContext: {privileged: true, runAsUser: 0}
      volumeMounts: [{name: host, mountPath: /host}]
  volumes: [{name: host, hostPath: {path: /, type: Directory}}]
EOF
}

node_ip() {
  $OC get node "$1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}' |
    tr ' ' '\n' | grep -m1 -v :
}
node_subnet() {
  $OC get node "$1" -o json | jq -r '.metadata.annotations["k8s.ovn.org/node-subnets"]
    | fromjson | .default | if type == "array" then .[0] else . end'
}
others_of() { # index array… → the other entries, comma-separated
  local self=$1 out='' k
  shift
  local -a a=("$@")
  for k in "${!a[@]}"; do ((k == self)) || out+="${out:+,}${a[$k]}"; done
  printf '%s' "$out"
}

trace_bin() {
  if [[ -n ${OVNKUBE_TRACE:-} ]]; then printf '%s' "$OVNKUBE_TRACE"; return; fi
  local cp bin
  bin=$(cd "$(dirname "$0")" && pwd)/.ovnkube-trace
  if [[ -x $bin ]]; then printf '%s' "$bin"; return; fi # copied by an earlier run
  cp=$($OC -n openshift-ovn-kubernetes get pods -l app=ovnkube-control-plane -o name | head -n1)
  [[ -n $cp ]] || return 1
  $OC -n openshift-ovn-kubernetes cp "${cp#pod/}:/usr/bin/ovnkube-trace" -c ovnkube-cluster-manager "$bin.tmp" >/dev/null &&
    chmod +x "$bin.tmp" && mv -f "$bin.tmp" "$bin" && printf '%s' "$bin"
}

# Trace source: a plain pod with the run-overlay labels, so that the listen-overlay
# NetworkPolicy of mesh.sh admits it exactly like a run pod (a listen pod as source
# is dropped by that policy).
trace_pod_manifest() { # name node image
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: $1
  namespace: netmeasure
  labels:
    app.kubernetes.io/name: k8s-netmeasure
    app.kubernetes.io/component: run-overlay
    app.kubernetes.io/part-of: k8s-netmeasure-capture
spec:
  nodeName: $2
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  automountServiceAccountToken: false
  tolerations: $TOLERATIONS
  securityContext: {runAsNonRoot: true, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: trace-source
      image: $3
      command: ["sleep", "infinity"]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: ["ALL"]}}
EOF
}

run_traces() { # nodes… (trace pods nm-trace-NN exist and are ready)
  local bin i j
  local -a nodes=("$@") listen=()
  mkdir -p "$OUT/trace"
  : >"$OUT/trace/progress.log"
  bin=$(trace_bin) || { log "trace: could not get ovnkube-trace (set OVNKUBE_TRACE)"; return 0; }
  for i in "${!nodes[@]}"; do
    listen+=("$($OC -n netmeasure get pods -l app.kubernetes.io/component=listen-overlay \
      --field-selector "spec.nodeName=${nodes[$i]}" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)")
  done
  for i in "${!nodes[@]}"; do
    ( # one source node: its traces one after the other, the nodes in parallel
      for j in "${!nodes[@]}"; do
        ((i == j)) && continue
        local f=$OUT/trace/ovnkube-trace_${nodes[$i]}_to_${nodes[$j]}.txt t0=$SECONDS res rc
        if [[ -z ${listen[$j]} ]]; then
          res="skipped (no listen-overlay pod on ${nodes[$j]}; mesh.sh deploy?)"
        else
          rc=0
          timeout "$TRACE_TIMEOUT" "$bin" ${KUBECONFIG:+-kubeconfig "$KUBECONFIG"} \
            -src-namespace netmeasure -src "$(printf 'nm-trace-%02d' "$i")" \
            -dst-namespace netmeasure -dst "${listen[$j]}" -tcp -dst-port "$PORT" -loglevel 2 >"$f" 2>&1 || rc=$?
          case $rc in
            0) res="ok" ;;
            124) res="TIMEOUT after ${TRACE_TIMEOUT}s, see $(basename "$f")" ;;
            *) res="FAILURE, see $(basename "$f")" ;;
          esac
        fi
        echo "${nodes[$i]} -> ${nodes[$j]}: $res ($((SECONDS - t0))s)" >>"$OUT/trace/progress.log"
        log "trace ${nodes[$i]} -> ${nodes[$j]}: $res"
      done
    ) &
  done
  wait
}

cleanup_pods() {
  local ns
  for ns in $(printf '%s\n' "$NS" netmeasure | sort -u); do
    $OC -n "$ns" delete pods -l "$LABEL" --wait=false --ignore-not-found >/dev/null 2>&1 || true
  done
}
WITH_TRACE=0

# Started detached in the pod, so that neither Ctrl-C nor a dropped oc exec stops it:
# the capture writes its exit code to /tmp/nm.rc when it is done.
# shellcheck disable=SC2016 # expanded in the pod
LAUNCH='rm -f /tmp/nm.rc /tmp/nm.log
nohup bash -c "bash /tmp/nm-remote.sh \"\$@\" >/tmp/nm.log 2>&1; echo \$? >/tmp/nm.rc" nm "$@" </dev/null >/dev/null 2>&1 &'
# SIGINT to our tcpdumps (hostPID: only those writing to netmeasure-capture): they
# flush and exit, the capture then finishes.
# shellcheck disable=SC2016
STOP='for p in /proc/[0-9]*; do
  [ "$(cat "$p/comm" 2>/dev/null)" = tcpdump ] || continue
  case $(tr "\0" " " <"$p/cmdline" 2>/dev/null) in *netmeasure-capture*) kill -INT "${p#/proc/}" ;; esac
done; true'

# Globals for run and fetch: nodes ips subs pods image
prepare() {
  [[ -n $NODES ]] || die "set NODES (comma-separated node names)"
  command -v jq >/dev/null || die "jq is needed"
  jq -e 'type == "array"' <<<"$TOLERATIONS" >/dev/null 2>&1 || die "TOLERATIONS must be a JSON array"
  local nsjson n i
  nsjson=$($OC get namespace "$NS" -o json 2>/dev/null) ||
    die "no namespace '$NS' (mesh.sh deploy, or set CAPTURE_NS)"
  jq -e '.metadata.annotations // {} | has("openshift.io/node-selector")' <<<"$nsjson" >/dev/null ||
    log "WARNING: namespace $NS has no openshift.io/node-selector annotation; on OpenShift the cluster default node selector may refuse nodes: oc annotate namespace $NS openshift.io/node-selector=''"
  image=${CAPTURE_IMAGE:-registry.redhat.io/rhel9/support-tools:latest}
  nodes=() ips=() subs=() pods=()
  IFS=',' read -ra nodes <<<"$NODES"
  ((${#nodes[@]} >= 2)) || die "NODES: at least two nodes (the filters use the other nodes' IPs)"
  for n in "${nodes[@]}"; do
    ips+=("$(node_ip "$n")") || die "no node '$n'"
    subs+=("$(node_subnet "$n")")
    [[ -n ${ips[-1]} && -n ${subs[-1]} && ${subs[-1]} != null ]] || die "$n: no InternalIP or node-subnets"
  done
  OUT=${OUT:-./capture-$(date -u +%Y%m%dT%H%M%SZ)}
  mkdir -p "$OUT"
}

start_pods() { # seconds
  local i
  trap cleanup_pods EXIT
  for i in "${!nodes[@]}"; do
    pods+=("$(printf 'nm-capture-%02d' "$i")")
    mkdir -p "$OUT/${nodes[$i]}"
    pod_manifest "${pods[$i]}" "${nodes[$i]}" "$image" "$1" | $OC apply -f - >/dev/null ||
      die "${nodes[$i]}: capture pod refused (see above; CAPTURE_NS=$NS)"
  done
  local -a tpods=()
  if ((WITH_TRACE)); then
    for i in "${!nodes[@]}"; do
      tpods+=("pod/$(printf 'nm-trace-%02d' "$i")")
      trace_pod_manifest "${tpods[-1]#pod/}" "${nodes[$i]}" "$image" | $OC apply -f - >/dev/null ||
        die "${nodes[$i]}: trace pod refused (namespace netmeasure from mesh.sh deploy?)"
    done
  fi
  log "waiting for ${#pods[@]} capture pods${tpods:+ and ${#tpods[@]} trace pods}"
  if ((WITH_TRACE)); then
    $OC -n netmeasure wait --for=condition=Ready "${tpods[@]}" --timeout=300s >/dev/null ||
      die "trace pods not ready ($OC -n netmeasure describe ${tpods[0]}), or run with TRACE=0"
  fi
  $OC -n "$NS" wait --for=condition=Ready "${pods[@]/#/pod/}" --timeout=300s >/dev/null ||
    die "capture pods not ready (image pull? taint without toleration? $OC -n $NS describe pod ${pods[0]})"
}

fetch_all() { # → 0 if every node delivered pcaps
  local i n f rc=0
  for i in "${!nodes[@]}"; do
    n=${nodes[$i]}
    if $OC -n "$NS" exec "${pods[$i]}" -- chroot /host tar -C "$NODE_DIR" -cf - . | tar -xf - -C "$OUT/$n" &&
      compgen -G "$OUT/$n/*.pcap" >/dev/null; then
      $OC -n "$NS" exec "${pods[$i]}" -- chroot /host rm -rf "$NODE_DIR" || true
      log "$n: fetched $(find "$OUT/$n" -name '*.pcap' | wc -l) pcaps ($(du -sh "$OUT/$n" | cut -f1))"
      for f in "$OUT/$n"/*.pcap; do
        (($(stat -c %s "$f") > 24)) || log "$n: no packets in $(basename "$f")"
      done
    else
      rc=1
      log "$n: fetch failed, files stay on the node in $NODE_DIR (capture.sh fetch)"
    fi
  done
  return "$rc"
}

STOPPING=0
on_int() {
  if ((STOPPING)); then
    log "second Ctrl-C: abort; files stay on the nodes, get them with: OUT=$OUT capture.sh fetch"
    exit 130
  fi
  STOPPING=1
  log "Ctrl-C: stopping the captures early, then fetching (Ctrl-C again aborts)"
}

cmd_run() {
  local dur=${1:-180} i rc=0 tpid='' subs_csv end
  [[ $dur =~ ^[0-9]+$ ]] || die "seconds must be a number"
  local -a nodes ips subs pods
  local image
  [[ $TRACE == 1 ]] && WITH_TRACE=1
  prepare
  {
    echo "output: $OUT"
    for i in "${!nodes[@]}"; do echo "node: ${nodes[$i]} ${ips[$i]} pods ${subs[$i]}"; done
    echo "seconds: $dur  ifaces: $IFACES  port: $PORT  snaplen: $SNAPLEN  start: $(date -u +%FT%TZ)"
    echo "image: $image"
  } | tee "$OUT/meta.txt"
  start_pods "$dur"

  subs_csv=$(IFS=,; printf '%s' "${subs[*]}")
  for i in "${!nodes[@]}"; do
    if ! $OC -n "$NS" exec -i "${pods[$i]}" -- bash -c 'cat >/tmp/nm-remote.sh' <<<"$REMOTE" ||
      ! $OC -n "$NS" exec "${pods[$i]}" -- bash -c "$LAUNCH" _ "$dur" "$SNAPLEN" "$PORT" \
        "$IFACES" "${ips[$i]}" "$(others_of "$i" "${ips[@]}")" "$subs_csv" "$NODE_DIR"; then
      die "${nodes[$i]}: could not start the capture"
    fi
  done
  end=$(date -u -d "+$dur seconds" +%T)
  trap on_int INT
  log "capturing ${dur}s on ${#nodes[@]} nodes, until ~$end UTC; Ctrl-C stops early and still fetches"
  if [[ $TRACE == 1 ]]; then
    run_traces "${nodes[@]}" </dev/null &
    tpid=$!
    log "traces: $((${#nodes[@]} * (${#nodes[@]} - 1))) ovnkube-trace runs in the background (~40 s each, in parallel per source node)"
  fi

  local -A done_rc=()
  local sent=0 next_log=$((SECONDS + 60)) deadline=$((SECONDS + dur + 120))
  while ((${#done_rc[@]} < ${#nodes[@]})); do
    if ((STOPPING && !sent)); then
      for i in "${!pods[@]}"; do $OC -n "$NS" exec "${pods[$i]}" -- bash -c "$STOP" </dev/null >/dev/null 2>&1 || true; done
      sent=1
    fi
    for i in "${!nodes[@]}"; do
      [[ -n ${done_rc[$i]:-} ]] && continue
      local r
      r=$($OC -n "$NS" exec "${pods[$i]}" -- cat /tmp/nm.rc </dev/null 2>/dev/null) || continue
      done_rc[$i]=$r
      $OC -n "$NS" exec "${pods[$i]}" -- cat /tmp/nm.log </dev/null >"$OUT/${nodes[$i]}/exec.log" 2>&1 || true
      [[ $r == 0 ]] || { rc=1; log "${nodes[$i]}: capture failed (exit $r), see $OUT/${nodes[$i]}/exec.log"; }
    done
    ((${#done_rc[@]} == ${#nodes[@]})) && break
    if ((SECONDS > deadline)); then log "captures did not finish in time"; rc=1; break; fi
    if ((SECONDS >= next_log)); then
      log "running: ${#done_rc[@]} of ${#nodes[@]} nodes done, ends ~$end UTC"
      next_log=$((SECONDS + 60))
    fi
    sleep 5 || true
  done
  trap - INT

  log "captures done, fetching into $OUT"
  fetch_all || rc=1
  if [[ -n $tpid ]]; then
    local total=$((${#nodes[@]} * (${#nodes[@]} - 1))) n
    while kill -0 "$tpid" 2>/dev/null; do
      n=$(wc -l <"$OUT/trace/progress.log" 2>/dev/null || echo 0)
      log "waiting for the traces: $n of $total done"
      sleep 15 || true
    done
    wait "$tpid" || true
  fi
  summary
  return "$rc"
}

summary() {
  local d n
  echo
  log "output directory: $OUT"
  for d in "$OUT"/*/; do
    n=$(basename "$d")
    [[ $n == trace ]] && continue
    printf '  %-50s %2s pcaps  %s\n' "$n" "$(find "$d" -name '*.pcap' | wc -l)" "$(du -sh "$d" | cut -f1)"
  done
  if [[ -s $OUT/trace/progress.log ]]; then
    log "traces: $(grep -c ': ok' "$OUT/trace/progress.log") ok, $(grep -vc ': ok' "$OUT/trace/progress.log") not ok (see $OUT/trace/progress.log)"
  fi
  log "details: ls -lR $OUT; analysis: python3 -I pcap_slowest.py $OUT --csv $OUT/slowest.csv"
}

# Files a run left on the nodes (aborted run, failed fetch): into OUT, or a new directory.
cmd_fetch() {
  local -a nodes ips subs pods
  local image
  prepare
  log "output directory: $OUT"
  start_pods 0
  fetch_all || { summary; return 1; }
  summary
}

case ${1:-} in
  run) shift; cmd_run "$@" ;;
  fetch) cmd_fetch ;;
  cleanup) cleanup_pods ;;
  *) sed -n '2,60p' "$0"; exit 2 ;;
esac
