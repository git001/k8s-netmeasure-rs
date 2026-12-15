#!/usr/bin/env python3
"""Per-connect SYN -> SYN-ACK times and the slowest connects from a capture.sh directory.

    python3 -I pcap_slowest.py <capture-dir> [--top 20] [--path all|underlay|overlay]
                               [--port 17700] [--csv slow.csv]

Per node directory (<capture-dir>/<node>/) it reads the info file (node IP, nic, uplink)
and the pcaps <host>-_<iface>_<stamp>.pcap. Per connection (client ip:port -> server
ip:port + client ISN, the same on both nodes) and per file: first SYN -> first SYN-ACK.

  --at auto (default): A/B on the NIC (VF) pcaps, on br-ex if a node has none.
  A    = SYN -> SYN-ACK at the source NIC      (round trip incl. the destination node)
  B    = SYN -> SYN-ACK at the destination NIC (destination node only)
  A-B  = below the NIC capture points of both nodes: guest driver queues and interrupt
         delivery, hypervisors, NIC hardware, fabric (no clock sync needed)
  src_vm = source br-ex delta - A,  dst_vm = B - destination br-ex delta  (if captured)
  slow   = seen on the uplink but not on the VF of that node: slow path. A synthetic
           (paravirtual) uplink with the VF enslaved also sees all VF packets, so only
           packets missing on the VF count.

Overlay connects are matched on the inner TCP tuple; the outer Geneve tuple (what the
network below the node sees) is printed as well. The `any` pcaps (pod side) are not
used yet. SYN times are the source node's clock, UTC.
"""

import argparse
import csv
import datetime
import ipaddress
import re
import struct
import sys
from pathlib import Path

GENEVE_PORT = 6081
NAME = re.compile(r"^(?P<host>.+)-_(?P<iface>[^_]+)_(?P<stamp>.+)\.pcap$")


def ip_str(b):
    return str(ipaddress.ip_address(b))


def packets(path):
    """(ts_ns, linktype, bytes) per record of a classic pcap file."""
    data = path.read_bytes()
    if len(data) < 24:
        return
    magic = data[:4]
    table = {
        b"\xd4\xc3\xb2\xa1": ("<", 1000), b"\xa1\xb2\xc3\xd4": (">", 1000),
        b"\x4d\x3c\xb2\xa1": ("<", 1), b"\xa1\xb2\x3c\x4d": (">", 1),
    }
    if magic not in table:
        sys.exit(f"{path}: not a classic pcap (pcapng is not supported)")
    end, mult = table[magic]
    linktype = struct.unpack(end + "I", data[20:24])[0] & 0x0FFFFFFF
    off = 24
    while off + 16 <= len(data):
        sec, frac, incl, _ = struct.unpack(end + "IIII", data[off:off + 16])
        off += 16
        yield sec * 1_000_000_000 + frac * mult, linktype, data[off:off + incl]
        off += incl


def l3_from_link(linktype, pkt):
    """(ethertype, offset of the network header) or None."""
    if linktype == 1:  # Ethernet
        return ether(pkt, 0)
    if linktype == 113 and len(pkt) >= 16:  # LINUX_SLL
        return struct.unpack(">H", pkt[14:16])[0], 16
    if linktype == 276 and len(pkt) >= 20:  # LINUX_SLL2
        return struct.unpack(">H", pkt[0:2])[0], 20
    return None


def ether(pkt, off):
    if len(pkt) < off + 14:
        return None
    et = struct.unpack(">H", pkt[off + 12:off + 14])[0]
    off += 14
    while et in (0x8100, 0x88A8) and len(pkt) >= off + 4:
        et = struct.unpack(">H", pkt[off + 2:off + 4])[0]
        off += 4
    return et, off


def ip_layer(pkt, et, off):
    """(src, dst, proto, offset of L4) for IPv4 / IPv6 without extension headers."""
    if et == 0x0800 and len(pkt) >= off + 20:
        ihl = (pkt[off] & 0x0F) * 4
        if struct.unpack(">H", pkt[off + 6:off + 8])[0] & 0x1FFF:
            return None  # non-first fragment
        return ip_str(pkt[off + 12:off + 16]), ip_str(pkt[off + 16:off + 20]), pkt[off + 9], off + ihl
    if et == 0x86DD and len(pkt) >= off + 40:
        return ip_str(pkt[off + 8:off + 24]), ip_str(pkt[off + 24:off + 40]), pkt[off + 6], off + 40
    return None


def tcp_event(pkt, linktype):
    """(kind, key, outer) for a SYN or SYN-ACK, else None. key = client/server tuple + ISN."""
    link = l3_from_link(linktype, pkt)
    if not link:
        return None
    l3 = ip_layer(pkt, *link)
    if not l3:
        return None
    src, dst, proto, off = l3
    outer = None
    if proto == 17 and len(pkt) >= off + 16:
        sport, dport = struct.unpack(">HH", pkt[off:off + 4])
        if dport != GENEVE_PORT:
            return None
        g = off + 8
        optlen = (pkt[g] & 0x3F) * 4
        if struct.unpack(">H", pkt[g + 2:g + 4])[0] != 0x6558:
            return None
        inner = ether(pkt, g + 8 + optlen)
        if not inner:
            return None
        l3 = ip_layer(pkt, *inner)
        if not l3:
            return None
        outer = (src, sport, dst, dport)
        src, dst, proto, off = l3
    if proto != 6 or len(pkt) < off + 14:
        return None
    sport, dport, seq, ack = struct.unpack(">HHII", pkt[off:off + 12])
    flags = pkt[off + 13]
    if flags & 0x02 and not flags & 0x10:
        return "syn", (src, sport, dst, dport, seq), outer
    if flags & 0x02 and flags & 0x10:
        return "synack", (dst, dport, src, sport, (ack - 1) & 0xFFFFFFFF), outer
    return None


def connects(path, port):
    """key -> {syn, synack, nsyn, outer} for one pcap."""
    table = {}
    for ts, linktype, pkt in packets(path):
        ev = tcp_event(pkt, linktype)
        if not ev:
            continue
        kind, key, outer = ev
        if port and key[3] != port:
            continue
        c = table.setdefault(key, {"syn": None, "synack": None, "nsyn": 0, "outer": None})
        if kind == "syn":
            c["nsyn"] += 1
            if c["syn"] is None:
                c["syn"], c["outer"] = ts, outer
        elif c["synack"] is None:
            c["synack"] = ts
    return table


def delta(c):
    if c and c["syn"] is not None and c["synack"] is not None and c["synack"] >= c["syn"]:
        return c["synack"] - c["syn"]
    return None


def point(node, at):
    """File role used for A / B on this node, or None."""
    if at == "auto":
        return "nic" if "nic" in node["files"] else ("brex" if "brex" in node["files"] else None)
    return at if at in node["files"] else None


def read_node(d, port):
    info = next(d.glob("*-_info_*.txt"), None)
    if not info:
        return None
    text = info.read_text(errors="replace")
    m_self = re.search(r"^## self (\S+),", text, re.M)
    m_if = re.search(r"^## br-ex uplink: (\S+), VF: (\S+), nic: (\S+)$", text, re.M)
    if not m_self or not m_if:
        sys.exit(f"{info}: no '## self' / '## br-ex uplink' line")
    uplink, _, nic = m_if.groups()
    node = {"name": d.name, "ip": m_self.group(1), "nic": nic, "uplink": uplink, "files": {}}
    for f in sorted(d.glob("*.pcap")):
        m = NAME.match(f.name)
        if not m:
            continue
        iface = m.group("iface")
        role = {"br-ex": "brex", "any": "any"}.get(iface)
        if iface == nic and nic != "none":
            role = "nic"
        if iface == uplink and uplink not in (nic, "none"):
            role = "uplink"
        if role in ("nic", "brex", "uplink"):
            node["files"][role] = (f.name, connects(f, port))
    return node


def pct(values, p):
    if not values:
        return None
    s = sorted(values)
    return s[min(len(s) - 1, max(0, round(p / 100 * len(s) + 0.5) - 1))]


def ms(ns):
    return "-" if ns is None else f"{ns / 1e6:.3f}"


def utc(ns):
    t = datetime.datetime.fromtimestamp(ns // 1_000_000_000, datetime.timezone.utc)
    return t.strftime("%Y-%m-%dT%H:%M:%S") + f".{ns % 1_000_000_000:09d}Z"


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("dir", type=Path)
    ap.add_argument("--top", type=int, default=20)
    ap.add_argument("--path", choices=["all", "underlay", "overlay"], default="all")
    ap.add_argument("--port", type=int, default=17700, help="server port, 0 = any")
    ap.add_argument("--csv", type=Path)
    ap.add_argument("--at", choices=["auto", "nic", "brex"], default="auto",
                    help="point for A and B: the VF (nic), br-ex, or auto = nic if captured, else br-ex")
    a = ap.parse_args()

    nodes = [n for d in sorted(p for p in a.dir.iterdir() if p.is_dir()) if (n := read_node(d, a.port))]
    if len(nodes) < 2:
        sys.exit(f"{a.dir}: need at least two node directories with info file and pcaps")
    by_ip = {n["ip"]: n for n in nodes}
    for n in nodes:
        print(f"{n['name']}: ip {n['ip']}, nic {n['nic']}, uplink {n['uplink']}, files "
              + ", ".join(f"{r}={f[0]} ({len(f[1])} connects)" for r, f in n["files"].items()))

    rows, unmatched = [], 0
    for s in nodes:
        sp = point(s, a.at)
        if not sp:
            continue
        for key, c in s["files"][sp][1].items():
            outer = c["outer"]
            client_ip, server_ip = (outer[0], outer[2]) if outer else (key[0], key[2])
            path = "overlay" if outer else "underlay"
            d = by_ip.get(server_ip)
            if client_ip != s["ip"] or not d or d is s or (a.path != "all" and a.path != path):
                continue
            A = delta(c)
            dp = point(d, a.at)
            dc = d["files"].get(dp, ("", {}))[1].get(key) if dp else None
            B = delta(dc)
            if A is None or B is None:
                unmatched += 1
                continue
            sb = delta(s["files"].get("brex", ("", {}))[1].get(key)) if sp == "nic" else None
            db = delta(d["files"].get("brex", ("", {}))[1].get(key)) if dp == "nic" else None
            # a synthetic uplink with the VF enslaved sees the VF packets too, so
            # "slow path" = seen on the uplink but not on the VF of that node
            slow = any(key in n["files"].get("uplink", ("", {}))[1]
                       and "nic" in n["files"] and key not in n["files"]["nic"][1] for n in (s, d))
            rows.append({
                "src": s["name"], "dst": d["name"], "path": path, "at": f"{sp}/{dp}",
                "tuple": f"{key[0]}:{key[1]} -> {key[2]}:{key[3]}",
                "outer": f"udp {outer[0]}:{outer[1]} -> {outer[2]}:{outer[3]}" if outer else "",
                "syn_utc_src": utc(c["syn"]), "A": A, "B": B, "AB": A - B,
                "src_vm": None if sb is None else sb - A, "dst_vm": None if db is None else B - db,
                "syn_retrans": c["nsyn"] - 1, "slow_path": slow,
            })

    ats = sorted({r["at"] for r in rows})
    print(f"\n{len(rows)} connects matched on both sides (A/B at {', '.join(ats) or '-'}), "
          f"{unmatched} without SYN-ACK on one side")
    if any("brex" in x for x in ats):
        print("NOTE: A/B taken at br-ex (no VF pcap): A-B then also contains both VMs' br-ex <-> VF part")
    print("\nper direction and path (ms):            n     p50     p90     p99     max")
    groups = {}
    for r in rows:
        groups.setdefault((r["src"], r["dst"], r["path"]), []).append(r)
    for (src, dst, path), rs in sorted(groups.items()):
        print(f"{src} -> {dst} {path}  ({sum(r['syn_retrans'] for r in rs)} SYN retrans, "
              f"{sum(r['slow_path'] for r in rs)} on uplink)")
        for col, label in (("A", "A   src"), ("B", "B   dst"), ("AB", "A-B outside"),
                           ("src_vm", "src VM"), ("dst_vm", "dst VM")):
            v = [r[col] for r in rs if r[col] is not None]
            if v:
                print(f"  {label:<12} {len(v):>22} " + " ".join(f"{ms(pct(v, p)):>7}" for p in (50, 90, 99, 100)))

    top = sorted(rows, key=lambda r: r["A"], reverse=True)[:a.top]
    print(f"\n{len(top)} slowest by A (ms; SYN time = source node clock, UTC):")
    for r in top:
        print(f"  {r['syn_utc_src']}  {r['path']:<8} {r['tuple']}"
              f"  A {ms(r['A'])}  B {ms(r['B'])}  A-B {ms(r['AB'])}"
              f"  srcVM {ms(r['src_vm'])}  dstVM {ms(r['dst_vm'])}"
              f"{'  SYN-retrans ' + str(r['syn_retrans']) if r['syn_retrans'] else ''}"
              f"{'  SLOW-PATH' if r['slow_path'] else ''}"
              f"{'  outer ' + r['outer'] if r['outer'] else ''}")

    if a.csv:
        with a.csv.open("w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=list(rows[0]) if rows else ["src"])
            w.writeheader()
            for r in sorted(rows, key=lambda r: r["A"], reverse=True):
                w.writerow({k: (ms(v) if k in ("A", "B", "AB", "src_vm", "dst_vm") else v)
                            for k, v in r.items()})
        print(f"\nall {len(rows)} connects in {a.csv}")


if __name__ == "__main__":
    main()
