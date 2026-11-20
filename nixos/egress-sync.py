"""Keep the EGRESS chain in step with the running containers.

Usage: egress-sync <policy.json>

policy.json (built by nixos/modules/egress.nix):
  {"enforce": bool, "default": "deny",
   "stacks": {"<compose project>": {"mode": "deny|audit|open",
                                     "allow": [{"to": "CIDR", "proto": "tcp", "port": 443}]}}}

Every running container's IPs map to its compose project's chain, EGRESS-<project>.
New connections from a docker bridge to anything that is not a docker network
(the internet, the LAN, the tailnet) walk that chain:
  deny   allow-list entries RETURN; everything else is logged and rejected
         (while enforce is false: logged and let through, as audit)
  audit  logged, let through
  open   let through
A container with no project label, or one this pass has not seen yet, gets the
default policy. Rules are rebuilt on every docker container/network event, at
start, and every five minutes, with one atomic iptables-restore.
"""

import hashlib
import json
import queue
import subprocess
import sys
import threading
import time

CHAIN = "EGRESS"
UNKNOWN = "EGRESS-UNKNOWN"
JUMP = ["-m", "conntrack", "--ctstate", "NEW", "-j", CHAIN]
BRIDGES = ["br-+", "docker0"]
RESYNC_SECONDS = 300
DEBOUNCE_SECONDS = 0.5


def run(args, stdin=None):
    return subprocess.run(args, input=stdin, capture_output=True, text=True, check=True).stdout


def docker_json(args):
    out = run(["docker"] + args)
    return json.loads(out) if out.strip() else []


def chain_name(project):
    # iptables allows 28 characters; a hash keeps long names unique.
    name = "EGRESS-" + project
    if len(name) > 28:
        name = "EGRESS-" + project[:12] + "-" + hashlib.sha1(project.encode()).hexdigest()[:7]
    return name


def log_rule(chain, kind, label):
    # One line per distinct (source, destination, port) per hour: enough to see
    # every flow a stack attempts without flooding the journal.
    tag = "eg" + hashlib.sha1(chain.encode()).hexdigest()[:10]
    prefix = f"egress-{kind} {label}: "[:29]
    return (f"-A {chain} -m hashlimit --hashlimit-name {tag} "
            "--hashlimit-mode srcip,dstip,dstport --hashlimit-upto 1/hour "
            "--hashlimit-burst 1 --hashlimit-htable-expire 3600000 "
            f'-j LOG --log-prefix "{prefix}" --log-level 4')


def policy_rules(chain, label, pol, enforce):
    mode = pol.get("mode", "deny")
    rules = []
    if mode == "open":
        return [f"-A {chain} -j RETURN"]
    for a in pol.get("allow", []):
        proto = a.get("proto", "tcp")
        rule = f"-A {chain} -d {a['to']}"
        if proto != "all":
            rule += f" -p {proto}"
            if a.get("port"):
                rule += f" --dport {a['port']}"
        rules.append(rule + " -j RETURN")
    if mode == "deny" and enforce:
        rules.append(log_rule(chain, "deny", label))
        rules.append(f"-A {chain} -j REJECT --reject-with icmp-admin-prohibited")
    else:
        rules.append(log_rule(chain, "audit", label))
        rules.append(f"-A {chain} -j RETURN")
    return rules


def snapshot():
    """(docker subnets, {ip: project or None})."""
    nets = docker_json(["network", "inspect"] + run(["docker", "network", "ls", "-q"]).split())
    subnets, owner, ids = set(), {}, set()
    for n in nets:
        for cfg in (n.get("IPAM") or {}).get("Config") or []:
            if cfg.get("Subnet") and ":" not in cfg["Subnet"]:
                subnets.add(cfg["Subnet"])
        for cid, c in (n.get("Containers") or {}).items():
            ip = (c.get("IPv4Address") or "").split("/")[0]
            if ip:
                owner[ip] = cid
                ids.add(cid)
    labels = {}
    if ids:
        for c in docker_json(["inspect"] + sorted(ids)):
            labels[c["Id"]] = ((c.get("Config") or {}).get("Labels") or {}).get("com.docker.compose.project")
    return sorted(subnets), {ip: labels.get(cid) for ip, cid in owner.items()}


def build(policy, subnets, ip_project):
    enforce, stacks = policy["enforce"], policy["stacks"]
    default = {"mode": policy.get("default", "deny")}
    chains = {UNKNOWN: ("unknown", default)}
    for project in set(p for p in ip_project.values() if p) | set(stacks):
        chains[chain_name(project)] = (project, stacks.get(project, default))
    lines = ["*filter", f":{CHAIN} - [0:0]"] + [f":{c} - [0:0]" for c in sorted(chains)]
    lines += [f"-F {CHAIN}"] + [f"-F {c}" for c in sorted(chains)]
    for s in subnets:
        lines.append(f"-A {CHAIN} -d {s} -j RETURN")
    for ip, project in sorted(ip_project.items()):
        lines.append(f"-A {CHAIN} -s {ip}/32 -j {chain_name(project) if project else UNKNOWN}")
    lines.append(f"-A {CHAIN} -j {UNKNOWN}")
    for c, (label, pol) in sorted(chains.items()):
        lines += policy_rules(c, label, pol, enforce)
    return "\n".join(lines + ["COMMIT", ""]), set(chains)


def ensure_jumps():
    for br in BRIDGES:
        rule = ["-i", br] + JUMP
        if subprocess.run(["iptables", "-w", "-C", "DOCKER-USER"] + rule, capture_output=True).returncode:
            run(["iptables", "-w", "-I", "DOCKER-USER", "1"] + rule)


def drop_stale(live):
    for line in run(["iptables", "-w", "-S"]).splitlines():
        if line.startswith("-N EGRESS-"):
            name = line.split()[1]
            if name not in live:
                run(["iptables", "-w", "-F", name])
                run(["iptables", "-w", "-X", name])


def sync(policy):
    subnets, ip_project = snapshot()
    rules, live = build(policy, subnets, ip_project)
    if subprocess.run(["iptables", "-w", "-L", "DOCKER-USER", "-n"], capture_output=True).returncode:
        run(["iptables", "-w", "-N", "DOCKER-USER"])
    run(["iptables-restore", "-w", "--noflush"], stdin=rules)
    ensure_jumps()
    drop_stale(live | {CHAIN})
    unknown = sorted(ip for ip, p in ip_project.items() if not p)
    print(f"egress: {len(ip_project)} container IPs, {len(live) - 1} stack chains, "
          f"enforce={policy['enforce']}" + (f", unlabelled: {' '.join(unknown)}" if unknown else ""),
          flush=True)


def watch(events):
    cmd = ["docker", "events", "--format", "{{.Type}} {{.Action}}",
           "--filter", "type=container", "--filter", "type=network",
           "--filter", "event=start", "--filter", "event=die",
           "--filter", "event=connect", "--filter", "event=disconnect",
           "--filter", "event=create", "--filter", "event=destroy"]
    with subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True) as p:
        for line in p.stdout:
            events.put(line.strip())
    events.put(None)  # docker events ended: the service restarts and resyncs


def main():
    policy = json.load(open(sys.argv[1]))
    sync(policy)
    if len(sys.argv) > 2 and sys.argv[2] == "--once":
        return
    events = queue.Queue()
    threading.Thread(target=watch, args=(events,), daemon=True).start()
    while True:
        try:
            ev = events.get(timeout=RESYNC_SECONDS)
            if ev is None:
                sys.exit("docker events stream ended")
            deadline = time.monotonic() + DEBOUNCE_SECONDS
            while True:  # coalesce a burst (a stack redeploy is dozens of events)
                left = deadline - time.monotonic()
                if left <= 0:
                    break
                try:
                    if events.get(timeout=left) is None:
                        sys.exit("docker events stream ended")
                except queue.Empty:
                    break
        except queue.Empty:
            pass
        sync(policy)


if __name__ == "__main__":
    main()
