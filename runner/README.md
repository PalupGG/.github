# Self-hosted runner pools (ADR-PLT-0015 #3)

Two pools, both registered at the ORG level so every private repository can use them; a
caller names a pool and gets a machine (`runs-on` is a JSON array string the workflow
`fromJSON()`s).

| label | what it is | what it may reach |
|---|---|---|
| `palupgg-ci` | two replicas in the `ci-runners` namespace (`runner-statefulset.yaml`: headless Service + StatefulSet, PVC-backed registration), no Docker on the pod | `network-policy.yaml`: ingress denied from outside the namespace; egress DNS to the cluster nameservers (UDP/TCP 53) and public TCP 443 only, with every private, link-local and CGNAT range excepted |
| `palupgg-build` | two runners registered at the ORG level, each in its own system container on a virtualization host (Ubuntu 24.04, `actions.runner.*` systemd service as `runner`, Docker 29.1.3 + Compose for the Postgres twin's `services:`, the musl toolchain); the default `runs-on` of every gate input since 2026-11-22 | measured 2026-12-06: unfiltered — all three `inet filter` chains at `policy accept`, `DOCKER-USER` empty, a public TCP/80 request answers. `runner/palupgg-build/egress.nftables` is the required rule in draft (public HTTPS + the configured resolver, every private range refused, the `docker0` bridge covered); the founder applies it |

Both pools serve every repository now: ADR-PLT-0015 as amended by platform#231 turns
GitHub-hosted runners off for the organisation, and until 2026-12-10 the runner group was
`allows_public_repositories: false`, so `.github`'s pool-labelled jobs queued 24h+ and were
cancelled (issue #49) and the selftest pinned hosted `ubuntu-latest` instead (#79, undone by
#82). `runner-probe.yml` stays a `workflow_call` that a caller runs on the pool it wants probed.

Cluster applies are founder actions: no kubeconfig exists on agent hosts, and a
registration token is founder-only to mint (fleet rule 10) — it expires in 1 hour.

## Founder apply runbook — `palupgg-ci` (two commands on a darkcloud host)

Sequence matters (ADR-PLT-0015): the pool exists and the label is proven BEFORE any
caller flips `runs-on` — flipping first queues every fleet PR on a label with no
runner. The `ci-runners` namespace is the only cluster-side assumption; if it is not
there yet, `kubectl create namespace ci-runners` once.

1. Mint a registration token (1-hour TTL — mint it right before applying). GitHub UI:
   org Settings → Actions → Runners → New self-hosted runner (the token is in the
   dialog), or the same mint from the founder's own shell:

       gh api --method POST orgs/PalupGG/actions/runners/registration-token --jq .token

   (needs an org-owner gh login with `admin:org`, or the fine-grained "runners"
   permission: `gh auth refresh -h github.com -s admin:org`)

2. On a darkcloud host, from this repository's root: put the token in the `runner-reg`
   secret, then apply the pool:

       kubectl -n ci-runners create secret generic runner-reg \
         --from-literal=token=<TOKEN> --dry-run=client -o yaml | kubectl apply -f -
       kubectl -n ci-runners apply -f runner/

   (`--dry-run=client -o yaml | kubectl apply` so a later re-apply with a fresh token
   updates the secret in place instead of failing on AlreadyExists.)

3. Verify: the pods come up, and the org runner list shows both registered with the
   `palupgg-ci` label:

       kubectl -n ci-runners get pods -w
       gh api orgs/PalupGG/actions/runners --jq '.runners[] | "\(.name) \(.status) \(.labels)"'

4. Tell the agent — the label selftest workflow and the `runs-on` flip wave follow in
   their own PRs (not in this repository's scope beyond the manifest).

## How it stays alive

- The cluster runner registers into its PVC (`/data`). Pod restarts reuse the
  registration; the one-hour token expiry only matters at first registration. The
  `palupgg-build` host keeps its registration on disk the same way, once and for all.
- Scale the cluster pool with
  `kubectl -n ci-runners scale statefulset/actions-runner --replicas=N` — every replica
  registers as its own runner.
- The runner auto-updates itself; the image tag tracks the runner version — bump it
  deliberately.

## Security rules (why these files are shaped this way)

- **Private repositories only.** Never allow either pool for public repos or fork
  PRs (`use_public_self_hosted_runner` must stay off) — a fork PR must never land on a
  pool that runs `cargo test` with `FLEET_TOKEN` in the environment. The runner group's
  repository access is scoped to the private repositories (org Settings → Actions →
  Runner groups), so the rule is configuration rather than an accident (issue #69).
- **The cluster pod runs restricted:** `automountServiceAccountToken: false`,
  `runAsNonRoot` as uid/gid 1001 with `fsGroup`, and on the container
  `allowPrivilegeEscalation: false`, `capabilities: { drop: ["ALL"] }` and
  `seccompProfile: RuntimeDefault`. No host docker socket; CI jobs are rustup + cargo +
  sh. Image builds go through the separate `packages: write` job — a different host for
  `palupgg-ci`, the musl toolchain on `palupgg-build` itself.
- **The build pool is the opposite case, measured 2026-12-06:** its containers run a root
  `dockerd` with the runner user in group `docker`, and the runner's `sudo -n` is
  `(ALL) NOPASSWD: ALL` (the founder's decision, q30, because the preflight installs tools
  with it). Both routes make a pull request's postinstall script root on the machine that
  holds `FLEET_TOKEN`; the two accepted fixes (rootless `dockerd`, or a `dind` sidecar) and
  the egress gap are recorded in `runner/palupgg-build/README.md`. Founder-applied.
- The `FLEET_TOKEN` reaches jobs as a repository secret over the Actions channel;
  nothing is baked into the manifest. The registration token lives only in the
  founder-created `runner-reg` secret.
- **NetworkPolicy (`network-policy.yaml`)**: ingress is denied from outside
  `ci-runners` — the runners poll GitHub, nothing needs to reach them. Egress is DNS
  (port 53, cluster nameservers) and public HTTPS (443) only, with every private,
  link-local and CGNAT range excepted: GitHub endpoints and GHCR are reachable, and so
  are the crates index and the rust toolchain CDN the gates fetch, while the runner can
  never reach cluster services, node-local metadata or private networks. The same rule is
  required of `palupgg-build` (`runner/palupgg-build/`: the output chain plus a forward chain
  for its `docker0` bridge), and `runner-probe.yml` proves both by negative probe — a
  reachable port fails the job. On `palupgg-build` that proof is a required-state claim until
  the founder applies the rule: measured 2026-12-06 the pool's own firewall is empty.
- **Job `services:`** (the Postgres opt-in in `fleet-ci.yml` / `fleet-e2e.yml`) need
  Docker on the runner host: the `palupgg-ci` pods have no docker socket, so DB-backed
  suites run on `palupgg-build` (hosted runners are off for the organisation — ADR-PLT-0015
  as amended by platform#231 — so there is no hosted override any more). The
  `palupgg-build` host's Docker story — rootless daemon or `dind` sidecar, never the
  host socket — is recorded in `runner/palupgg-build/README.md`.
