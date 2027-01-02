#!/usr/bin/env python3
"""Check offline that the gateways' wg_peers describe one working mesh.

WireGuard drops a packet whose source is not in the sending peer's AllowedIPs,
and says nothing. So for every pair of gateways at different sites, and every
node behind one, traffic must leave and come back through the same tunnel.

Reads inventory/hosts.yml, host_vars/*/{wireguard,k3s}.yml and
group_vars/site_*.yml. Needs PyYAML; no Ansible, no vault password.
Run from anywhere: python3 ansible/roles/wireguard_tunnel/tests/test_mesh.py
Exits 1 and names each problem.
"""
import copy
import ipaddress as ip
import pathlib
import re
import sys

import yaml

INVENTORY = pathlib.Path(__file__).resolve().parents[3] / "inventory"


class Loader(yaml.SafeLoader):
    """Inline !vault values are opaque here."""


Loader.add_constructor("!vault", lambda loader, node: None)


def load(path):
    return yaml.load(path.read_text(), Loader) or {} if path.exists() else {}


def inventory():
    """{"gateways": {host: wireguard vars}, "nodes": {host: node}} as the repo has it."""
    groups = load(INVENTORY / "hosts.yml")["all"]["children"]
    nodes = {}
    for site in (g for g in groups if g.startswith("site_")):
        site_vars = load(INVENTORY / f"group_vars/{site}.yml")
        for host in groups[site]["hosts"]:
            k3s = load(INVENTORY / f"host_vars/{host}/k3s.yml")
            if "k3s_node_ip" in k3s:  # a host without one is not a cluster node
                nodes[host] = {"site": site, "ip": k3s["k3s_node_ip"],
                               "via": site_vars["wg_local_gateway"],
                               "routes": site_vars["wg_remote_subnets"]}
    listed = set(groups["wg_gateways"]["hosts"])
    files = {p.parent.name for p in INVENTORY.glob("host_vars/*/wireguard.yml")}
    assert listed == files, f"wg_gateways {sorted(listed)} != hosts with a wireguard.yml {sorted(files)}"
    return {"gateways": {h: load(INVENTORY / f"host_vars/{h}/wireguard.yml") for h in sorted(listed)},
            "nodes": nodes}


def peer_for(gateway, address):
    """The peer WireGuard picks for address: the longest matching AllowedIPs.

    No two are equally long: problems() refuses a prefix listed twice first."""
    address = ip.ip_address(address)
    hits = [(ip.ip_network(net).prefixlen, p["name"]) for p in gateway["wg_peers"]
            for net in p["allowed_ips"] if address in ip.ip_network(net)]
    return max(hits)[1] if hits else None


def problems(inv):
    gateways, nodes = inv["gateways"], inv["nodes"]
    tunnel = {h: g["wg_tunnel_ip"].split("/")[0] for h, g in gateways.items()}
    found = []
    if len(set(tunnel.values())) != len(tunnel):
        found.append(f"two gateways share a wg_tunnel_ip: {tunnel}")
    if len({g["wg_public_key"] for g in gateways.values()}) != len(gateways):
        found.append("two gateways share a wg_public_key")
    # One address and port per gateway, whoever dials it: two gateways behind
    # one router differ only in the forwarded port.
    endpoints = {}
    for host, gateway in gateways.items():
        for peer in gateway["wg_peers"]:
            if peer.get("endpoint"):
                endpoints.setdefault(peer["name"], set()).add(peer["endpoint"])
                # One spelling per address, so the comparisons below hold.
                if not re.fullmatch(r"(\d+\.){3}\d+:[1-9]\d*", peer["endpoint"]):
                    found.append(f"{host}: {peer['name']} needs an IPv4:port endpoint")
                # A router that forwards one port to another rewrites the answers'
                # port when two gateways share it, and the far end follows.
                far = gateways.get(peer["name"], {}).get("wg_listen_port")
                if far and peer["endpoint"].rsplit(":", 1)[1] != str(far):
                    found.append(f"{host}: {peer['name']} listens on {far}, not on the port of {peer['endpoint']}")
    for name, used in endpoints.items():
        if len(used) > 1:
            found.append(f"{name} is dialled at different endpoints: {sorted(used)}")
        for other, others in endpoints.items():
            if name < other and used & others:
                found.append(f"{name} and {other} have the same endpoint: {sorted(used & others)}")
    short = []  # reported at the end, with the paths that the same mistake breaks
    for host, gateway in gateways.items():
        names = [peer["name"] for peer in gateway["wg_peers"]]
        if len(set(names)) != len(names):  # WireGuard keeps only the last block's AllowedIPs
            found.append(f"{host}: a peer is listed twice: {names}")
        for node, facts in nodes.items():
            if facts["site"] == nodes[host]["site"] and peer_for(gateway, facts["ip"]):
                found.append(f"{host}: {peer_for(gateway, facts['ip'])} takes the address of {node}, on its own LAN")
        seen = {}
        for peer in gateway["wg_peers"]:
            name = peer["name"]
            if name not in gateways:
                found.append(f"{host}: peer {name} is not in wg_gateways")
                continue
            if peer["public_key"] != gateways[name]["wg_public_key"]:
                found.append(f"{host}: wrong public key for {name}")
            back = [p for p in gateways[name]["wg_peers"] if p["name"] == host]
            if not back:
                found.append(f"{host} lists {name}, but {name} does not list {host}")
            elif not peer.get("endpoint") and not back[0].get("endpoint"):
                found.append(f"{host} and {name}: neither has an endpoint for the other")
            elif not back[0].get("endpoint") and not int(peer.get("persistent_keepalive", 25)):
                found.append(f"{host}: no persistent_keepalive to {name}, which cannot dial back")
            # wg-tunnel-check goes round through this one, and only if both ends do.
            relay = peer.get("relay")
            if relay:
                through = next((p for p in gateways.get(relay, {}).get("wg_peers", []) if p["name"] == name), None)
                if relay == name or relay not in names or through is None:
                    found.append(f"{host}: {relay} cannot carry {name}: it is not a peer of both")
                elif not set(peer["allowed_ips"]) <= set(through["allowed_ips"]):
                    short.append(f"{host}: {relay} does not send {name} all of its prefixes")
                if not int(peer.get("persistent_keepalive", 25)):
                    found.append(f"{host}: {name} goes through {relay} at need, so it needs a persistent_keepalive")
                if back and back[0].get("relay") != relay:
                    found.append(f"{host} reaches {name} through {relay}, but {name} does not do the same")
            if (relay or name in {p.get("relay") for p in gateway["wg_peers"]}) and peer["allowed_ips"][0] != f"{tunnel[name]}/32":
                short.append(f"{host}: {name}'s tunnel address must come first, wg-tunnel-check pings it")
            for net in map(ip.ip_network, peer["allowed_ips"]):
                if net in seen:
                    found.append(f"{host}: {net} is listed for both {seen[net]} and {name}; the last one wins")
                seen[net] = name
    if found:
        return found

    # Each site's LAN, by the address of its gateway there. oracle1 joins the
    # cluster with its tunnel address, so it is known as its site's only gateway.
    lan = {}
    for site in {n["site"] for n in nodes.values()}:
        here = [g for g in gateways if nodes[g]["site"] == site]
        via = next(n["via"] for n in nodes.values() if n["site"] == site)
        owner = [g for g in here if nodes[g]["ip"] == via]
        if not owner and len(here) == 1 and nodes[here[0]]["ip"] == tunnel[here[0]]:
            owner = here
        if not owner:
            found.append(f"{site}: no gateway has its wg_local_gateway {via}")
        else:
            lan[site] = (via, owner[0])
    if found:
        return found

    for node, facts in nodes.items():
        routes = [ip.ip_network(net) for net in facts["routes"]]
        owner = lan[facts["site"]][1]
        if node in gateways:
            mine = node
            # A second gateway's wider tunnel prefix would take the addresses of
            # its own site's gateway, which is not one of its peers.
            site = [g for g in gateways if nodes[g]["site"] == facts["site"]]
            if len(site) > 1 and owner != node and not gateways[node]["wg_tunnel_ip"].endswith("/32"):
                found.append(f"{node}: wg_tunnel_ip must be a /32 on a site's second gateway")
        else:
            mine = owner
            for far in gateways:
                if nodes[far]["site"] != facts["site"] and not any(
                        ip.ip_address(nodes[far]["ip"]) in net for net in routes):
                    found.append(f"{node}: no wg_remote_subnets route to {far} ({nodes[far]['ip']})")
        for site, (address, far) in lan.items():
            if site == facts["site"]:
                continue
            if not any(ip.ip_address(address) in net for net in routes):
                found.append(f"{node}: no wg_remote_subnets route to {site}'s LAN ({address})")
            if peer_for(gateways[mine], address) != far:
                found.append(f"{node} to {site}'s LAN ({address}): {mine} does not send it to {far}")
        for far, far_gateway in gateways.items():
            if nodes[far]["site"] == facts["site"]:
                continue
            addresses = [facts["ip"]] + ([tunnel[node]] if node in gateways else [])
            for address in addresses:
                out = peer_for(gateways[mine], nodes[far]["ip"])
                back = peer_for(far_gateway, address)
                if out != far or back != mine:
                    found.append(f"{node} ({address}) to {far}: leaves {mine} for {out}, "
                                 f"and {far} answers through {back}; both must be the direct tunnel")
    return found + short


def self_test(inv):
    """Each kind of mistake must be found, and named, or a pass means nothing."""
    def peer(g, host, name):
        return next(p for p in g[host]["wg_peers"] if p["name"] == name)

    def share_key(g, n):  # every reference agrees, and WireGuard still sees one peer
        key = g["dpi2"]["wg_public_key"]
        g["dpi3"]["wg_public_key"] = key
        for host in ("oracle1", "tpi1"):
            peer(g, host, "dpi3")["public_key"] = key

    def unlisted(g, n):
        del g["dpi3"]

    cases = [
        ("wrong public key", lambda g, n: peer(g, "tpi1", "dpi2").update(public_key="old")),
        ("does not list", lambda g, n: g["tpi1"]["wg_peers"].remove(peer(g, "tpi1", "dpi3"))),
        ("is not in wg_gateways", unlisted),
        ("neither has an endpoint", lambda g, n: peer(g, "tpi1", "oracle1").pop("endpoint")),
        ("cannot dial back", lambda g, n: peer(g, "tpi1", "dpi3").update(persistent_keepalive=0)),
        # dpi3 dialled on the port forwarded to dpi2: by one side, then by both
        ("at different endpoints", lambda g, n: peer(g, "tpi1", "dpi3").update(
            endpoint=peer(g, "tpi1", "dpi2")["endpoint"])),
        ("have the same endpoint", lambda g, n: [peer(g, h, "dpi3").update(
            endpoint=peer(g, h, "dpi2")["endpoint"]) for h in ("oracle1", "tpi1")]),
        ("listens on 51821, not on", lambda g, n: g["dpi3"].update(wg_listen_port=51821)),
        ("needs an IPv4:port", lambda g, n: [peer(g, h, "dpi3").update(
            endpoint="73.95.229.48:051821") for h in ("oracle1", "tpi1")]),
        ("is listed for both", lambda g, n: peer(g, "tpi1", "dpi3")["allowed_ips"].append("192.168.2.0/24")),
        ("is listed for both", lambda g, n: peer(g, "dpi3", "oracle1")["allowed_ips"].append("10.100.0.2")),
        ("is listed twice", lambda g, n: g["oracle1"]["wg_peers"].append(
            dict(peer(g, "oracle1", "tpi1"), allowed_ips=["192.168.9.0/24"]))),
        ("on its own LAN", lambda g, n: peer(g, "dpi3", "oracle1")["allowed_ips"].append("192.168.2.24/32")),
        ("share a wg_tunnel_ip", lambda g, n: g["dpi3"].update(wg_tunnel_ip="10.100.0.1/32")),
        ("share a wg_public_key", share_key),
        ("is not a peer of both", lambda g, n: peer(g, "tpi1", "dpi2").update(relay="dpi1")),
        ("is not a peer of both", lambda g, n: peer(g, "tpi1", "dpi2").update(relay="dpi3")),
        ("does not do the same", lambda g, n: peer(g, "dpi2", "tpi1").pop("relay")),
        ("all of its prefixes", lambda g, n: peer(g, "dpi2", "tpi1")["allowed_ips"].append("192.168.7.0/24")),
        ("must come first", lambda g, n: peer(g, "dpi2", "tpi1")["allowed_ips"].reverse()),
        ("oracle1's tunnel address must come first", lambda g, n: peer(g, "dpi2", "oracle1")["allowed_ips"].reverse()),
        ("needs a persistent_keepalive", lambda g, n: peer(g, "dpi2", "tpi1").update(persistent_keepalive=0)),
        ("must be a /32", lambda g, n: g["dpi3"].update(wg_tunnel_ip="10.100.0.4/24")),
        # the way out, then only the way back
        ("leaves dpi3 for None", lambda g, n: peer(g, "dpi3", "oracle1")["allowed_ips"].remove("10.100.0.3/32")),
        ("answers through dpi2", lambda g, n: peer(g, "oracle1", "dpi3")["allowed_ips"].remove("192.168.2.250/32")),
        ("does not send it to", lambda g, n: peer(g, "tpi1", "oracle1")["allowed_ips"].remove("10.0.0.0/24")),
        ("has its wg_local_gateway", lambda g, n: [n[h].update(via="192.168.2.99") for h in ("dpi1", "dpi2", "dpi3", "fw1")]),
        ("route to tpi1", lambda g, n: n["dpi1"].update(routes=["10.100.0.0/24", "10.0.0.0/24"])),
        ("'s LAN (", lambda g, n: n["dpi1"].update(routes=["10.100.0.0/24", "192.168.1.0/24"])),
    ]
    missed = []
    for expected, change in cases:
        bad = copy.deepcopy(inv)
        change(bad["gateways"], bad["nodes"])
        if not any(expected in problem for problem in problems(bad)):
            missed.append(f"self-test: nothing reported '{expected}'")
    return missed


def main():
    inv = inventory()
    found = problems(inv) or self_test(inv)
    for problem in found:
        print(f"FAIL {problem}")
    if not found:
        print(f"ok   {len(inv['gateways'])} gateways, {len(inv['nodes'])} nodes: "
              "every cross-site path uses the direct tunnel both ways")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
