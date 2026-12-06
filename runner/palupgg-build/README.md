# `palupgg-build` — the pool the gates run on (issue #69, ADR-PLT-0015 #3)

Two runners registered at the ORG level with the `palupgg-build` label, each inside its own
system container on a virtualization host (Ubuntu 24.04 LTS, one container per runner, the
runner as a systemd service). It is the default `runs-on` of every gate input since
2026-11-22 (`fleet-ci.yml:13,17`, `fleet-e2e.yml`, `fleet-image.yml`, `fleet-release.yml`,
the two Worker ladders, `fleet-baseline.yml` and `fleet-nightly-promote.yml`). It carries
Docker + Compose — the Postgres twin's `services:` needs them — and the musl toolchain the
image job builds with.

Measured read-only on 2026-12-06; the container count, the daemon and the firewall are
re-read by the commands at the end of this file. A further two containers boot from the same
build with no runner service — spare capacity, nothing queued on them. Addresses, hostnames
and tokens stay out of this tree (fleet block §1 rule 8); the pool is described by its label
and its properties.

## What it is, as run

| property | as measured |
|---|---|
| host | one system container per runner, Ubuntu 24.04 LTS, x86-64, public egress of its own |
| runner | `actions.runner.PalupGG.<name>.service`, `User=runner` (uid 1000), root `/opt/actions-runner`, registration in `/opt/actions-runner/.runner` on the container's disk |
| Docker | 29.1.3 from the distribution archive, `dockerd` as root on `/var/run/docker.sock` (`root:docker`, 0660), the runner user in group `docker` |
| privilege | `sudo -l -U runner` → `(ALL) NOPASSWD: ALL` — the founder's explicit choice (q30, 2026-12-06); the runner also needs it for `scripts/runner-preflight.sh`'s single `apt-get install` |
| network | one bridge interface per container, gateway the virtualization host, resolver a single nameserver inside the private range, Docker's `docker0` (`172.17.0.0/16`) masqueraded on egress |
| firewall | none of the pool's own: `table inet filter` has all three chains at `policy accept` and Docker's `DOCKER-USER` chain is empty |

## Required vs measured

| ADR-PLT-0015 says | measured 2026-12-06 | where it stands |
|---|---|---|
| public HTTPS (443) and DNS only, no private network (the same shape as `network-policy.yaml`) | egress is unfiltered: a public TCP/80 request answers, a private-range target answers | `egress.nftables` is the rule in draft; the founder applies the equivalent in the host's own tooling |
| the runner runs unprivileged, no host docker socket | the job user reaches the root daemon: `docker info` answers as `runner`, and `sudo -n` is `(ALL)` | recorded deviation, founder-owned: the fix is a rootless `dockerd` for `runner` or a `dind` sidecar (below); the sudo grant is the founder's decision |
| private repositories only | the runner group is `allows_public_repositories=false`; this repository is refused by it (#49) | holds by configuration of the group, not by scope — scoping the group to the private repositories is org Settings (founder, issue #69 deliverable 4) |

That matters more here than on the cluster pods, because the job on this pool executes a pull
request's own code: `cargo test` runs every dependency's build scripts and proc-macros from
the PR's `Cargo.lock` with `FLEET_TOKEN` in the environment, and the Postgres twin publishes
5432 on the same machine. Without the rule, a PR's postinstall script owns a process that is
root by two routes (group `docker`, and `sudo -n`).

## Docker for job containers

The Postgres twin publishes 5432 and runs `docker compose` in the workspace, so the runner
needs a Docker daemon — but the root daemon socket hands a pull request's postinstall script
the host. Two accepted shapes, in order of preference:

1. a **rootless `dockerd`** owned by `runner`, with the job's `DOCKER_HOST` at
   `unix:///run/user/1000/docker.sock` — keeps `services:` working, drops the root socket;
2. a **`docker:dind` sidecar** whose socket is mounted into the runner's own container.

Never the host's `/var/run/docker.sock`, which is what is in place today. Founder-applied
(fleet rule 10): the daemon and the sudoers entry are the host's, this file records the
requirement.

## Egress rule

`egress.nftables` is the required rule, in draft. Two things it encodes that the previous
draft could not, because the topology was unmeasured:

- the resolver is itself inside a private range, so its `53` accepts precede the private-range
  drop — in the old order the applied rule would have cut DNS and taken the runner offline;
- a `services:` container reaches out through the `docker0` bridge, which is forwarded, not
  output: a `forward` chain at priority `-10` (ahead of Docker's own chains, which sit at
  priority `0`; chains sharing a priority have no defined order) applies the same allow-list
  to traffic leaving the container network — public TCP/443 and DNS to the configured
  resolver, IPv4 only. Confining forwarded DNS to `resolver_v4` is what stops a PR-supplied
  compose `dns:` entry or an image's `resolv.conf` from handing a `services:` container an
  arbitrary public resolver. Ceilings: a compose custom network (`br-*`) is not matched by
  `iifname "docker0"`; give the job network `internal: true` or add its interface here if a
  workflow ever asks for one, and only TCP and UDP ports are examined, so forwarded ICMP is
  not refused by this chain.

Syntax: `nft -c -f runner/palupgg-build/egress.nftables`. The applied form replaces this file:
the `resolver_v4` element is a TEST-NET placeholder and the real one is founder-supplied.

`.github/workflows/runner-probe.yml` proves the result with negative probes — a reachable
public UDP/53 query, public TCP/80 request or the founder's private-range target fails the
job, with one positive control (GitHub over 443) so the negatives cannot pass vacuously. It
is a `workflow_call`: this repository is public and the runner group refuses it, so a private
repository schedules it on the pool.

## Founder-supplied slots (open on #69)

1. **Provisioning pointer** — where the container build and its bootstrap live. Draft:
   *FOUNDER-SUPPLIED*, one path or repository name. Contents that carry an address do not
   come into this tree (rule 8); the properties above are what this record commits to.
2. **Private-range probe target** — one `host:port` (default port 443) inside a private range
   this pool must never reach, passed to `runner-probe` as `private-target`. Never committed:
   it travels as the caller's input.
3. **Resolver** — the element in `egress.nftables`'s `resolver_v4` set is a TEST-NET
   placeholder; the host's real resolver goes in when the rule is applied.
4. **Applied form** — the host's firewall is the founder's (fleet rule 10: no agent touches
   the host); this directory records the requirement until their applied form replaces it.
5. **Docker for job containers** — rootless daemon or `dind` sidecar in place of the root
   socket.

## Re-read (the gate for this record)

On the host, read-only, one line per claim above:

```sh
systemctl list-units --all | grep -c actions.runner   # 1 per registered runner
sudo -l -U runner                                     # the sudoers line
nft list ruleset | head -20                           # the filter chains' policies
docker info --format '{{.ServerVersion}}'             # as `runner`, not as root
```

A pool whose `inet filter` chains still read `policy accept`, or whose `sudo -l -U runner`
still reads `(ALL) NOPASSWD: ALL` with the root socket in group `docker`, is the state this
file describes — not the state it requires.
