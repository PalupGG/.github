# `palupgg-build` — the host pool the gates run on (issue #69, ADR-PLT-0015 #3)

One Linux x64 host outside the cluster, registered at the ORG level with the
`palupgg-build` label. It is the default `runs-on` of every gate input since 2026-11-22
(`fleet-ci.yml:13,17`, `fleet-e2e.yml`, `fleet-image.yml`, `fleet-release.yml` and the two
Worker ladders). It carries Docker + Compose — the Postgres twin's `services:` needs it —
and the musl toolchain the image job builds with.

This file is the record the cluster pool already has and this pool did not: what the host
may reach, how its Docker reaches job containers, and the two slots only the founder can
fill. Addresses, hostnames and tokens stay out of this tree (fleet block §1 rule 8; the
host is described by its label and its properties).

## What it may reach

Public HTTPS (TCP 443) and DNS to the host's configured resolver — the same shape as
`network-policy.yaml` gives the cluster pods. Everything else is refused: every private,
link-local and CGNAT range, plain HTTP (80), and mail or database ports.

That matters more here than on the cluster pods, because the job that runs on this host
executes a pull request's own code: `cargo test` runs every dependency's build scripts and
proc-macros from the PR's `Cargo.lock`, with `FLEET_TOKEN` in the environment, and the
Postgres twin publishes 5432 on the host. Without the rule the isolation `runner/README.md`
promises covers two idle cluster pods and nothing that touches PR code.

`egress.nftables` is the required rule, in draft: `nft -c -f` validates its syntax, the
founder applies the equivalent in the host's own firewall tooling and replaces the file
with the applied form. `.github/workflows/runner-probe.yml` proves the result with negative
probes — it fails when a public DNS/53 query, a public TCP/80 request or the founder's
private-range target answers.

## Docker for job containers

The Postgres twin publishes 5432 and runs `docker compose` in the workspace, so the runner
needs a Docker daemon — but not the host's root daemon socket, which would hand a pull
request's postinstall script the host. Accepted, in order of preference:

1. a **rootless dockerd** owned by the runner user, with the job's `DOCKER_HOST` pointed at
   `unix:///run/user/<uid>/docker.sock`;
2. a **`docker:dind` sidecar** whose socket is mounted into the runner's own container.

Never the host's `/var/run/docker.sock`. FOUNDER-SUPPLIED which of the two is in place.

## Founder-supplied slots (open on #69)

1. **Provisioning pointer** — where the host's compose or unit file and its bootstrap
   live. Draft: *FOUNDER-SUPPLIED*, one path or repository name, added here by the founder
   or on their word. The file's contents do not come into this tree when they carry an
   address (rule 8).
2. **Private-range probe target** — one `host:port` (default port 443) inside a private
   range this pool must never reach, passed to `runner-probe` as `private-target`. Never
   committed: it travels as the caller's input.
3. **Resolver** — the address in `egress.nftables`'s `resolver_v4` set is a TEST-NET
   placeholder; the host's real resolver goes in when the rule is applied.
4. **Applied form** — the host's firewall is the founder's (fleet rule 10: no agent touches
   the host); this directory records the requirement until their applied form replaces it.

## Open half of #69

The `output` chain does not see a `services:` container's traffic: a container reaches out
through the docker bridge, which is forwarded, not output. Give the job's compose network
`internal: true`, or add a forward chain with the founder's bridge interface names. Both
need the host's real topology, so the rule stays draft until the founder's pointer lands.
