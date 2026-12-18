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
    for host, gateway in gateways.items():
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
            for net in map(ip.ip_network, peer["allowed_ips"]):
                if net in seen:
                    found.append(f"{host}: {net} is listed for both {seen[net]} and {name}; the last one wins")
                seen[net] = name
    if found:
        return found

    for node, facts in nodes.items():
        routes = [ip.ip_network(net) for net in facts["routes"]]
        owner = [g for g in gateways if nodes[g]["ip"] == facts["via"]]
        if node in gateways:
            mine = node
            # A second gateway's wider tunnel prefix would take the addresses of
            # its own site's gateway, which is not one of its peers.
            site = [g for g in gateways if nodes[g]["site"] == facts["site"]]
            if len(site) > 1 and owner != [node] and not gateways[node]["wg_tunnel_ip"].endswith("/32"):
                found.append(f"{node}: wg_tunnel_ip must be a /32 on a site's second gateway")
        elif not owner:
            found.append(f"{node}: no gateway has its wg_local_gateway {facts['via']}")
            continue
        else:
            mine = owner[0]
            for far in gateways:
                if nodes[far]["site"] != facts["site"] and not any(
                        ip.ip_address(nodes[far]["ip"]) in net for net in routes):
                    found.append(f"{node}: no wg_remote_subnets route to {far} ({nodes[far]['ip']})")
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
    return found


def self_test(inv):
    """Each kind of mistake must be found, or a pass means nothing."""
    def broken(change):
        bad = copy.deepcopy(inv)
        change(bad["gateways"])
        return problems(bad)

    def broken_node(**facts):
        bad = copy.deepcopy(inv)
        bad["nodes"]["dpi1"].update(facts)
        return problems(bad)

    def peer(gateways, host, name):
        return next(p for p in gateways[host]["wg_peers"] if p["name"] == name)

    def stolen(g):  # dpi3's address left to dpi2's /24, as a one-sided edit would
        peer(g, "oracle1", "dpi3")["allowed_ips"].remove("192.168.2.250/32")

    cases = {
        "a stale public key": lambda g: peer(g, "tpi1", "dpi2").update(public_key="old"),
        "a one-sided peer": lambda g: g["tpi1"]["wg_peers"].remove(peer(g, "tpi1", "dpi3")),
        "no endpoint on either side": lambda g: peer(g, "tpi1", "oracle1").pop("endpoint"),
        "a subnet given to two peers": lambda g: peer(g, "tpi1", "dpi3")["allowed_ips"].append("192.168.2.0/24"),
        "an answer through the other gateway": stolen,
        "a shared tunnel address": lambda g: g["dpi3"].update(wg_tunnel_ip="10.100.0.1/24"),
        "a prefix listed twice, spelled differently":
            lambda g: peer(g, "dpi3", "oracle1")["allowed_ips"].append("10.100.0.2"),
        "a wide tunnel prefix on the second gateway": lambda g: g["dpi3"].update(wg_tunnel_ip="10.100.0.4/24"),
    }
    results = {name: broken(change) for name, change in cases.items()}

    def share_key(g):  # every reference agrees, and WireGuard still sees one peer
        key = g["dpi2"]["wg_public_key"]
        g["dpi3"]["wg_public_key"] = key
        for host in ("oracle1", "tpi1"):
            peer(g, host, "dpi3")["public_key"] = key

    results["a key shared by two gateways"] = broken(share_key)
    results["a next hop no gateway has"] = broken_node(via="192.168.2.99")
    results["a missing client route"] = broken_node(routes=["192.168.1.0/24"])
    return [f"self-test: {name} was not found" for name, got in results.items() if not got]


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
