# PalupGG/.github — the org CI backbone

Reusable workflows, called by every code repository, pinned by full SHA (fleet rule 5,
ADR-PLT-0010 #3). The pipeline's decision record lives in
`PalupGG/platform` → `docs/adr/` (ADR-PLT-0009 as amended by ADR-PLT-0015 and
ADR-PLT-0025).

## What is here

| Path | What |
|---|---|
| `.github/workflows/fleet-ci.yml` | The reusable workflow: the five gates (boundary selftest, boundary gate — service or kernel role, `cargo fmt --check`, `cargo clippy -D warnings`, `cargo test`) on the pinned toolchain, with the `FLEET_TOKEN` kernel fetch wired through the git CLI credential helper — plus an opt-in `postgres:17-alpine` service for database-backed suites, the Worker rail (`worker-tests` + `worker-smoke`), an input-gated `edge-smoke` leg that curls a deployed `/healthz` through the WAN (with `edge-smoke-expect-fail` for the composition selftest's negative fixtures, #100), an input-gated licence leg (`licence: true` runs a pinned `cargo deny check` against the caller's own `deny.toml` — ADR-PLT-0006 #4, issue #80), and the coverage leg: a pinned `cargo-llvm-cov` measures line coverage on every run, writes the summary line to the job summary, and enforces the floor the repo sets in its root `coverage.toml` (`scripts/coverage-gate.sh`; only-rises ratchet against the PR base — issue #44). |
| `.github/workflows/selftest.yml` | Composition selftests for the reusable workflows, every leg on the self-hosted build pool `["self-hosted", "palupgg-build"]` (ADR-PLT-0015 as amended by platform#231: hosted runners are off for the organisation — the hosted detour was #79's fix for #49's private-only pool, undone by #82): fixture callers prove which legs run per rail, edge-smoke fixtures prove the smoke contract (pass, wrong URL, stale version, network blip), `coverage-logic` proves the coverage gate's floor + only-rises logic against synthetic fixtures (#44), `baseline-harness` runs the baseline orchestrator's fixture harness on every push to main (#56), `nightly-logic` proves the nightly test-promotion gate's streak, blocker, source-run, digest and loud-skip decisions against a stub `gh` (#43), `worker-code-logic` proves the Worker ladder's artifact-only build — the strip and validate steps from the workflow's own bytes under a stub `npx`, and the `deploy_var` injection (#123) — and `matrix-proof` asserts the matrix from the run's job list, fails on any job that concluded `cancelled` (the #57 sibling-caller collision), and — statically — checks that every reusable runner default is a non-empty JSON array (the #62 vanish class), that the coverage leg stays in both twins, and that the licence leg is present and version-pinned in both twins (#80); and `proto-trigger-logic` runs the auto-proto shape checker against the tested example and seven broken fixtures (#118). |
| `.github/workflows/fleet-e2e.yml` | The application-level e2e workflow: builds the calling repo's crate, boots the real server (`cargo run`, background), waits for the health path, runs the repo's e2e suite against the live process — with the same `FLEET_TOKEN` wiring and `postgres:17-alpine` opt-in as fleet-ci. |
| `.github/workflows/fleet-worker.yml` | The assets-Worker **build-and-validate** workflow: builds the caller's static assets (`build_command`), validates the bundle with `wrangler deploy --dry-run`, and uploads the export as the `<service>-dist` artifact. It deploys nothing — the `deploy` job went with #70 (skipped on every caller's `pull_request` event, and its smoke keyed on a `*.workers.dev` URL a compliant Worker never prints); deploying is `fleet-worker-code.yml` (ADR-PLT-0028 §2). Wrangler owns the script, assets, and version; DNS, the tunnel, WAF, and the custom domain stay in Terraform Cloud (gitops/edge). |
| `.github/workflows/fleet-worker-code.yml` | The Worker executor — one ladder, four modes (ADR-PLT-0028 §2): `build` (deterministic tar, sha256 digest, `versions upload` + `versions deploy <id>@100%`, 90-day artifact retention), `promote` (re-downloads the artifact from the source run and refuses on digest mismatch — same bytes, a different `worker_name`, never a rebuild), `reconcile` (version-id, same environment) and `rollback` (`wrangler rollback <version_id>`), and outputs the deployed `version_id`; Worker Versions are scoped to one script, so the artifact digest is the identity that travels. A `validate` job first refuses an unknown mode or a mode missing its inputs, so a typo'd dispatch is red instead of a green no-op. A static-assets bundle rides the same executor with `bundle_dir` and `wasm_toolchain: false`: the assets ladder `fleet-worker-promote.yml` was folded into it by #76, whose one-line ADR revision is `PalupGG/platform#219`. Resolves and patches the D1 `database_id` at deploy time (the committed placeholder never becomes a real id in any tree; the database is provisioned once by the founder with `--jurisdiction eu` — DEC-0010 rule 3 — and this workflow reads its id and never creates one), applies D1 migrations before the deploy, asserts `workers_dev`/`preview_urls` are explicitly false in the config before anything publishes (ADR-PLT-0027 §5), and smokes `base_url`'s `/healthz` for HTTP 200 **and** body `ok`. The ephemeral config wrangler is invoked with carries no `build.command` (#123): wrangler re-runs it on every deploy path in an environment without the caller's stamps, which would rebuild the bundle before it is packed or uploaded — `build_command` is the only build, and the Version uploaded is the packed artifact, never a rebuild (this is what makes `promote`'s "never rebuild" true). A `deploy_var` input injects the deploy time as unix seconds into a named Worker var at upload (`--var` merges per key; the version fact's `deployed_at`, e.g. chat's `CHAT_DEPLOYED_AT`). Chat's hand-run `deploy.yml` is a thin caller of this workflow now: `chat` `.github/workflows/deploy.yml` calls it. |
| `.github/workflows/fleet-image.yml` | The container image: builds a static `x86_64-unknown-linux-musl` release binary outside Docker (the kernel fetch rides `FLEET_TOKEN` through the git CLI and never enters a build layer), then packages and pushes `ghcr.io/palupgg/<service>:main-<sha>` with `packages: write` granted to this job alone. |
| `.github/workflows/fleet-release.yml` | The release half (ADR-PLT-0009/0013): on a `vX.Y.Z` tag — any other ref is refused — it re-runs the full gate suite on the tagged commit, builds the release profile, and publishes a GitHub Release with generated notes, leaving an existing release untouched. |
| `.github/workflows/fleet-baseline.yml` | The baseline orchestrator (ADR-PLT-0028; caller `PalupGG/gitops`, record `releases/<environment>.yaml` there): `plan` reads the record and decides per component (deploy desired, or rollback to a ref / `previous`) via `scripts/baseline.py`, ordered by `releases/baseline-order.yaml`, with an actor allowlist gating prod; `apply` dispatches each component's executor sequentially, fail-fast, collecting the child run and its Worker version; `record` writes observed/previous back, commits, and publishes the release on a tag. Rollback is a first-class mode: it prefers the recorded version-id restore and only falls back to a digest-pinned promote. |
| `.github/workflows/fleet-nightly-promote.yml` | The nightly test-promotion gate (issue #43; ADR-PLT-0028's named future trigger, "nightly automation, gated on the smoke suite being green for a week"): a `workflow_call` that runs three gates and dispatches at most once — the smoke streak over the last N days ending today (a day with no run is a miss before today, today's run counts the moment it lands), no open issue carrying the blocking label (`release-blocker` by default; an absent label is a pass), and the newest green build run carrying an unexpired artifact whose tar's sha256 is the `expected_digest` the executor verifies — then `gh workflow run <executor> -f mode=promote`. Every gate failing writes a summary row and an `::notice::` naming the day, the issue or the run: a skip is loud, a skip is green, and an API or dispatch error is red. The `schedule:` trigger lives in the consuming repository's caller, never here (this repository is public, holds no secrets and its token reaches only itself — see "Nightly test promotion"). |
| `runner/README.md` | The runner pools' runbook: both org-level pools (`palupgg-ci` on the cluster, `palupgg-build` in two system containers on a virtualization host) with each one's egress rule as measured, the founder-only apply sequence for the cluster pool (the label proven before any caller flips `runs-on`) and the one-hour registration token. |
| `runner/runner-statefulset.yaml` | The `palupgg-ci` pool itself: a headless Service plus a PVC-backed two-replica StatefulSet on the owned cluster running the restricted container profile (uid 1001, no service-account token, no privilege escalation, `ALL` capabilities dropped, `RuntimeDefault` seccomp), applied by a founder, never by an agent. |
| `runner/network-policy.yaml` | The `palupgg-ci` pool's egress-only NetworkPolicy: ingress default-denied from outside its namespace, egress limited to DNS and public HTTPS; inert on a CNI that does not enforce NetworkPolicy. |
| `runner/palupgg-build/README.md` | The `palupgg-build` pool's record (#69): what it is as run (two containers, Ubuntu 24.04, root `dockerd`, `sudo -n`, registration on disk), a required-vs-measured table — egress unfiltered, the root docker socket and the sudo grant recorded as deviations from ADR-PLT-0015 — the Docker story for job containers (rootless daemon or `dind` sidecar, never the host socket), and the founder-supplied slots still open: the provisioning pointer, the private-range probe target, the resolver. |
| `runner/palupgg-build/egress.nftables` | The required egress rule for that pool in draft (#69): public HTTPS plus the configured resolver, every private, link-local and CGNAT range refused — the resolver's port-53 accepts ahead of the private drop, since the pool's resolver is itself private — and a `forward` chain at priority `-10` covering the `docker0` bridge a `services:` container leaves through, drop-verdicts only so Docker's own publish rules stay intact. The founder applies it and replaces the file with the applied form. |
| `.github/workflows/runner-probe.yml` | The pools' negative egress probes (#69), a `workflow_call` a private repository runs on the pool: it FAILS when a public UDP/53 query, a public TCP/80 request or the founder's private-range target answers, and its one positive control fails when GitHub itself is unreachable so the negatives cannot pass vacuously. |
| `.github/examples/proto-deploy.yml` | The auto-proto deploy caller — the shape a Worker service's `deploy.yml` carries so a merge to `main` reaches proto without a dispatch (ADR-PLT-0025 rev 2 §9; #118). It is the example `scripts/proto-trigger-test.sh` asserts; the "Auto-proto on merge" section below is the rule in prose. |
| `scripts/baseline.py` | The baseline orchestrator behind `fleet-baseline` (ADR-PLT-0028): `plan` turns the desired/observed difference into one ordered list, `apply` dispatches each component's executor fail-fast, `record` writes the result back; exit 2 when a credential is missing. |
| `scripts/baseline-test.sh` | The orchestrator's local fixture harness (ADR-PLT-0028 V6): runs the real script against real YAML records in a throwaway git repo, PASS/FAIL per case. T12–T14 take `gh` out of the loop through the stub below and pin the paths `plan`-only testing never reached: apply follows the child run it dispatched (run id + Worker version from that run's log); record on a failed apply leaves the record byte-identical; a child run concluding `failure` exits 1 and lands in `results.json` (#56). T15–T16 pin what `version_from_log` may read: the id on wrangler's marker line in each of its four shapes, never the trailing UUID that `actions/checkout`'s post-step prints as the job's last act, and `""` when no marker is present (#58). Runs in `selftest`'s `baseline-harness` job. |
| `scripts/requirements.txt` | The baseline orchestrator's Python dependency, pinned by version and SHA-256 (#66): `plan` and `record` in `fleet-baseline.yml` install it with `--require-hashes` out of the `.tools` checkout, so a `pyyaml` release matching neither the cp312 manylinux x86_64 wheel nor the sdist fails the job instead of running. |
| `scripts/test-stub/gh` | A test double, not a tool (#56): answers the four `gh` call shapes `baseline.py` makes — the dispatch list, the POST, one run, one log — from fixtures under `$STUB_DIR`, with no network and no token. The real child-run log shape it must mimic is pinned in issue #56. |
| `scripts/coverage-gate.sh` | The coverage floor gate behind fleet-ci's coverage leg (#44): sums lcov `LH`/`LF` across the suite, reads the repo's root `coverage.toml` floor (`line = <percent>`), fails below it, and ratchets against the PR base's file — a lowered or withdrawn floor is exit 2 no matter the measured coverage. |
| `scripts/nightly-promote.sh` | The nightly gate behind `fleet-nightly-promote` (issue #43): the smoke streak, the blocking label, the newest green build run and the artifact tar's sha256, then at most one `gh workflow run <executor> -f mode=promote`. A gate failing skips the night loudly (a summary row per gate, an `::notice::`, nothing dispatched) and exits 0; an API or dispatch error exits non-zero. The clock is an argument (`--today`), so a fixture pins the streak window. |
| `scripts/nightly-promote-test.sh` | That gate's fixture harness (#43): the shipped script under a stub `gh` and a pinned clock — a green week dispatches run 501 with the tar's own sha256, one day with no run skips naming the day, one failed run skips naming the conclusion, an open blocker skips naming the issue, no green build skips naming why, a failed `proto / build` on the newest run falls through to the next, and a refused dispatch is exit 1 with a FAILED summary. Runs in `selftest`'s `nightly-logic` job. |
| `scripts/coverage-test.sh` | The coverage gate's fixture harness (#44): runs the real script against synthetic lcov and `coverage.toml` fixtures, PASS/FAIL per case; green in this repository (no cargo, no network). |
| `scripts/proto-trigger-check.py` | The auto-proto shape checker (#118, ADR-PLT-0025 rev 2 §9): given a service's `deploy.yml`, PASS/FAIL on the push trigger restricted to `main`, a non-empty deploy-path filter with no wildcard or docs/test path, the kept `workflow_dispatch`, one literal concurrency group with `cancel-in-progress: false`, the executor pinned by full SHA, and every `inputs.environment` reference falling back to proto. Exit 0 when the pattern holds, 1 naming every rule it breaks. |
| `scripts/proto-trigger-test.sh` | That checker's fixture harness (#118): the tested example `.github/examples/proto-deploy.yml` must pass, and one broken fixture per failure mode must be refused with the rule named — no push trigger, a docs-only path filter, a `'**'` filter, a missing proto fallback, a per-trigger concurrency group, the manual dial removed, an unpinned executor. Runs in `selftest`'s `proto-trigger-logic` job. |
| `scripts/strip-build-command.sh` | The artifact-only rule (#123): deletes the build command lines from the ephemeral wrangler config, in place, so wrangler's deploy paths cannot re-run the config's `build.command` without the caller's stamps — `build_command` is the only build. A config without a build command passes untouched; a shape the script cannot recognise (same-line JSON) fails closed with an `::error::`. The same bytes run inline as `fleet-worker-code`'s build-job validate step and release-job strip step; the harness reds on drift. Bundling stays on: `--no-bundle` was measured NOT to skip the custom build in wrangler 4.162.0. |
| `scripts/worker-code-test.sh` | That rule's fixture harness (#123): the shipped validate, strip and upload steps extracted from the workflow under a stub `npx` — the strip copies byte-compared with `scripts/strip-build-command.sh`, the strip proven on multi-line JSONC, TOML and a no-build static config and proven to fail closed on a same-line shape, the validate step proven to strip before the dry-run, and the upload step proven to inject `deploy_var` as `--var NAME:<unix seconds>` (nothing when the input is empty, and a fail-closed rejection of a malformed name). Runs in `selftest`'s `worker-code-logic` job. |
| `scripts/runner-preflight.sh` | The runner preflight (#112): one named `tool:package` list per job, `command -v` for each, and ONE `sudo -n apt-get install` for whatever is missing (the apt lists refreshed only when absent or older than 24 h), then a re-check and an `::error::` naming anything still missing; everything present exits 0 without apt or the network, printing the wall time. `--check` never installs. The same bytes run inline as the first step of `fleet-ci`'s `gates`, `fleet-image`'s `image` and `fleet-worker-code`'s `build`, each copy taking its own list from `PREFLIGHT_TOOLS`. |
| `scripts/runner-preflight-test.sh` | The preflight's fixture harness (#112): the shipped bytes under a fake PATH alone — complete → exit 0 with apt untouched and under 2 s; one tool missing and a fake `apt-get` → installed, exit 0; sudo `-n` refused → exit 1 with the `::error::` naming the tool; `--check` → exit 1, installing nothing — then each inlined copy byte-compared with `scripts/runner-preflight.sh` and its `PREFLIGHT_TOOLS` read. Runs in `selftest`'s `preflight-logic` job. |
| `.github/actionlint.yaml` | actionlint's config: declares the `palupgg-ci` and `palupgg-build` self-hosted labels so the lint does not flag the `runs-on` values it cannot know. |

## How a repository calls it

```yaml
# .github/workflows/ci.yml in any code repository
name: ci
on:
  push: { branches: [main] }
  pull_request:
permissions: { contents: read }
concurrency: { group: ci-${{ github.ref }}, cancel-in-progress: true }
jobs:
  fleet:
    uses: PalupGG/.github/.github/workflows/fleet-ci.yml@<full-commit-sha>
    secrets: inherit
```

The kernel repository adds `with: { kernel-role: true }`.

The caller owns concurrency: `fleet-ci.yml` and `fleet-e2e.yml` declare no concurrency block,
because inside a called workflow `github.workflow` is the caller's name and one group then cancels
the sibling callers' jobs — the `concurrency:` line in the example above (and in the e2e example
below) is what serialises a repository's own runs (issue #57).

A repository with database-backed test suites opts in with
`with: { postgres: true, postgres-env: <CONNECTION_ENV_VAR> }`: the same gates then run beside
a `postgres:17-alpine` service (dummy job-local password, `pg_isready` health gate) with
`<CONNECTION_ENV_VAR>` set to `postgres://postgres:<password>@localhost:5432/<postgres-database>`
(`postgres-database` defaults to `test`).

A Rust Worker repository opts in with `with: { worker-tests: true }`. Its tests boot
`wrangler dev`, whose build command is `worker-build` (workers-rs), and neither that binary nor
the `wasm32-unknown-unknown` target is part of the pinned Rust toolchain — without both, the
suite fails at the build command, not at an assertion. The opt-in adds the target and a
version-pinned `worker-build` (0.9.0) to both gate jobs, and adds a `worker-smoke` job that
proves the environment independently of any service: a throwaway Worker must answer `/healthz`
and echo one WebSocket message. Trade-off: a cold `cargo install worker-build` costs a few
minutes; a pre-baked runner image would be faster but would move the toolchain version out of
this repository and into the cluster.

The SHA is bumped deliberately, in a PR, when the workflow changes — never a branch, never
a floating tag. Callers move together: one wave, one target SHA — the `fleet-ci.yml` commit
at `.github` `main` when the wave opens, recorded on the wave issue — and each caller is
bumped in its own PR that is green on the new pin, because the caller is what proves the
pin. A caller behind the target is a bug, not a preference: it silently misses every later
fleet fix. The fleet block's wording of that rule is edited in `PalupGG/platform` and reaches
every repository by sync wave (ADR-PLT-0010 #3); this section is the caller-facing half.

The selftest in this repository is the one caller that does not pin: it calls its own workflow
files at `./.github/workflows/<name>.yml`, which GitHub resolves to the same commit as the
caller — so it composes the commit a pull request is proposing, where a SHA would freeze the
proof against a past copy of itself. The selftest runs on every pull request against that pull
request's own workflow files, and again on merge (issue #73).

## Auto-proto on merge — every Worker caller's `deploy.yml` (issue #118)

The rule, in one sentence: a Worker service's `deploy.yml` runs on a push to `main` restricted
to the paths that change what is deployed, with `environment: proto` and the same concurrency
group as its manual dispatch — so a merge reaches proto automatically and a merge that touches
only docs or tests deploys nothing (ADR-PLT-0025 rev 2 §9, in
`PalupGG/platform` → `docs/adr/ADR-PLT-0025-ci-cd-topology.md`).

`site.yml` honoured this from the start (web); every other Worker service — identity,
marketplace, chat, rooms, mail — shipped a `deploy.yml` that was `workflow_dispatch` alone, so
a merge sat on `main` until a person remembered to dispatch (measured 2026-12-06: rooms' and
chat's `main` had been undeployed for days). The fix is one shape, copied by each caller:
`.github/examples/proto-deploy.yml` is the tested example, and

    python scripts/proto-trigger-check.py <service>/.github/workflows/deploy.yml

answers PASS/FAIL on it. The pattern, in the caller's own file:

```yaml
on:
  push:                                  # PATTERN: merge to main deploys proto …
    branches: [main]
    paths:                               # … and only for paths that change the deploy
      - 'src/**'
      - 'migrations/**'
      - 'wrangler.*'
      - 'Cargo.lock'
      - '.github/workflows/deploy.yml'
  workflow_dispatch:                     # the manual dial stays (test, prod promotion)

concurrency:
  group: deploy-<service>                # PATTERN: one literal group for both triggers
  cancel-in-progress: false
```

and in the job that calls `fleet-worker-code.yml`, every `inputs.environment` reference carries
the fallback — a push carries no inputs, so a bare reference renders empty (an empty Worker
name, an empty GitHub environment):

```yaml
      worker_name: ${{ inputs.environment || 'proto' }}-palupgg-<service>
      environment: ${{ inputs.environment || 'proto' }}   # PATTERN: a push can only reach proto
```

What does not change: the executor call (`mode: build`, the same `with:` block, the same
`secrets:`), its pinned full-SHA ref, and its `validate` job — the guard is fail-closed today
and this pattern does not touch it. What a caller must not do: a `'**'` path filter (a filter
in disguise), `paths-ignore` instead of `paths` (fail-open), a concurrency group that varies
per trigger (a merge and a dispatch then race), or a bare `inputs.environment` (a push would
deploy under an empty name). `scripts/proto-trigger-test.sh` proves the checker refuses each of
those, and `selftest`'s `proto-trigger-logic` leg runs it.

The six callers adopt in their own repositories after this merges, one issue and PR each:
`identity`, `marketplace`, `chat`, `rooms`, `mail` (a code Worker: the full pattern above) and
`ledger` (Postgres, no Worker — the pattern does not apply until its settlement Worker exists;
the issue there records that, so the ladder's rule is not silently dropped).

## The rail matrix (issue #36)

One workflow, rails chosen by inputs — the Postgres split is the `gates` / `gates-postgres`
twin (GitHub Actions has no conditional `services:`, so the twin is skipped by the matrix,
never a weakened or copy-pasted workflow), and the Worker rail is `worker-tests` plus the
`worker-smoke` environment proof:

| Repository | fleet-ci inputs (the rail) | Legs that run |
|---|---|---|
| `kernel` | `kernel-role: true` | `gates` (boundary gate in kernel role) |
| `identity` | none | `gates` |
| `marketplace` | `runs-on` | `gates` |
| `ledger` | `postgres: true`, `runs-on`, `postgres-runs-on`, `postgres-env: LEDGER_DATABASE_URL` | `gates-postgres` |
| `chat` | `worker-tests: true` | `gates` + `worker-smoke` — no Postgres service (ADR-PLT-0030) |
| `rooms` | `worker-tests: true`, `runs-on` | `gates` + `worker-smoke` |
| `mail` | `worker-tests: true`, `runs-on` | `gates` + `worker-smoke` |
| `web` | `runs-on` | `gates` (static-assets Worker; no database) |

Measured 2026-11-25 from each caller's `ci.yml` at `origin/main`; a reviewer re-reads the
row it cares about against the caller on the day of the merge.

Why the ledger is the exception: D1 has no roles or grants, no row locks and a 10 GB ceiling
(ADR-PLT-0029 §3), and buyer money may not move to a weaker guarantee. The ledger stays on
Postgres until ADR-PLT-0029 §4's five money proofs pass — append-only trigger, batch
atomicity, restore from an export, idempotent replay, reconciliation reporting zero diffs on
a clean run while catching a seeded diff — plus DEC-0011 (nightly export to R2, a performed
and recorded restore, reconciliation read by a human, human approval on every movement).
Until that record changes, no matrix leg runs the ledger's gates without Postgres.

The selftest is meant to prove the matrix on every push to main. #82 moved its legs back
onto the pool (ADR-PLT-0015 as amended by platform#231: hosted runners are off for the
organisation; the hosted detour was #79's fix for #49's private-only pool). The fixtures
are in place: the `postgres-fixture` caller must run
`gates-postgres` and skip `gates`, the `worker-fixture` must run `gates` + `worker-smoke` and
skip `gates-postgres`, and `matrix-proof` reads the run's job list and fails on any deviation.

Issue #100 — a workflow-only pull request has to be green, and a composed job's check-run
cannot be neutralised from the caller (`continue-on-error` is invalid on a `uses:` job and
leaves a plain job's rollup entry `FAILURE`; both measured 2026-12-04, runs 47326347242 and
47326495921). So the caller declares the checkout it has:

| Input | Default | What it does |
|---|---|---|
| `service-checkout` | `true` (`fleet-ci`, `fleet-image`) | `false` only in this repository: the legs that need a `Cargo.toml`/`scripts/` — `gates`, `gates-postgres`, `image` — are then **skipped**, never weakened. `selftest.yml` passes `false` on a `pull_request` and leaves it `true` on every other event, so those legs still run and fail at a real step on main. `matrix-proof` asserts the conclusion the event declares, and a job missing from the run's list still reds — the #62 vanish class is caught either way. |
| `edge-smoke-expect-fail` | `false` (`fleet-ci`) | Inverts the smoke's verdict: the leg passes only when the URL or the marker is **rejected**, and reds when the smoke passes. This is how the two negative fixtures below stay in a green rollup without losing their assertion — the same classification a real caller fails on runs, and `matrix-proof` asserts those legs `success`. |

### Edge smoke — `edge-smoke-url` / `edge-smoke-version`

A deploy is smoked through the WAN, not only loopback. A caller passes the deployed
environment's public `/healthz` URL and the version marker its body must contain; the leg
curls it once, hard-bounded. The contract, each line proven by a selftest fixture:

| Case | Behavior |
|---|---|
| answered 200, body contains `edge-smoke-version` | pass (`edge-smoke-pass`) |
| answered 404 or any other non-200 — wrong URL, broken deployment | fail (`edge-smoke-wrong-url`; with `edge-smoke-expect-fail: true` the rejection is asserted and the leg passes) |
| answered 200, marker missing or stale | fail (`edge-smoke-stale-version`; same expect-fail inversion) |
| no answer within `--connect-timeout 10` / `--max-time 20` — network blip | `::warning`, continue (`edge-smoke-no-answer`); a blip never blocks CI |
| 403 — runner egress not in the Cloudflare WAF allowlist | `::warning`, continue (same convention as the Worker ladder's smoke) |

Empty `edge-smoke-url` (the default) skips the leg, so existing callers are unaffected.
`edge-smoke-expect-fail` defaults to `false`: a caller that sets nothing keeps a rejection a
red job. Today
the fleet contract is `/healthz` → `ok`; a deploy version id fits `edge-smoke-version` once
services expose one. Capturing the URL at deploy time landed in #21 (closed 2026-11-17).

### Coverage floors — `coverage.toml` (issue #44)

`fleet-ci` measures line coverage with a pinned `cargo-llvm-cov` (installed by
`taiki-e/install-action`, pinned by full SHA) on every run, sums the lcov `LH`/`LF` across the
whole suite, writes the summary line to the job summary, and enforces the floor the repository
sets in its own root `coverage.toml` — via `scripts/coverage-gate.sh`, in both twins:

```toml
# Line-coverage floor (fleet AGENTS §3: a coverage threshold only goes up).
# line = minimum line-coverage percent; omit the key (or the whole file) for
# informational-only. A threshold change is its own PR with the reason and a
# recovery plan.
line = 88.5
```

- No `coverage.toml`, or no `line` key: informational — the percent is measured, reported in
  the job summary, and nothing fails. This is the default for every repository; floors land
  in the repos, money/auth (ledger, marketplace, identity) first.
- Floor set: measured below it fails the gates job (exit 1); measured exactly at the floor
  passes (fail-below, not fail-not-equal).
- Only-rises: on PRs the gate reads the base branch's `coverage.toml` through the API (a
  `git fetch` would ride the kernel-scoped `FLEET_TOKEN` credential helper and be refused)
  and rejects a lowered or withdrawn floor with exit 2, regardless of the measured coverage.
- A malformed floor value (`line = eighty`, or outside 0..100) is a hard error, never
  silently informational.
- The decision logic is proven by `scripts/coverage-test.sh` — the selftest's
  `coverage-logic` leg — and the `cargo llvm-cov` step itself is runtime-proven by the
  callers, like every gate default path.

Until a repository lands its floor, the floor half of `platform/docs/testing.md`'s coverage
paragraph is ahead of the code for that repository: one `coverage.toml` PR per repository,
with the floor set just below its measured baseline (the job summary measures it first).

### Licence gate — `licence` (issue #80)

`fleet-ci` runs `cargo deny check` as a sixth gate, in both twins, when the caller passes
`licence: true`. The allowlist is the **calling repository's** root `deny.toml` (ADR-PLT-0006
#4): each repository keeps its own, with the AGPL family denied (DEC-0006) — kernel's eight
permissive licences are the reference copy. `cargo-deny` is installed by `taiki-e/install-action`
(the pin above), version **0.22.2**, the same version kernel#36 pinned.

Two rules belong to the caller:

- **`[licenses.private] ignore = true`** in its `deny.toml`. Every fleet crate is
  `publish = false`; without that table cargo-deny reports the workspace member itself as
  `unlicensed`, and the only way to silence it is a `license = "…"` line in `Cargo.toml` — a
  grant of rights on first-party code, which is a `headquarters` DEC, not a CI setting.
- **The file has to exist.** The step fails closed when it does not: cargo-deny 0.22.2 only
  warns `unable to find a config path, falling back to default config` and then judges every
  crate against an **empty** allowlist, so a missing `deny.toml` reads as a wall of licence
  errors instead of the one fact that matters (measured, issue #80). The guard names the missing
  file and exits 1.

Off by default: a caller that passes nothing keeps the five gates unchanged. The leg is pinned
statically by `matrix-proof` — present and version-pinned in both twins, `licence` defaulting
to `false`.

## Nightly test promotion — `fleet-nightly-promote.yml` (issue #43)

ADR-PLT-0028 names the trigger: *"Nightly automation is a named future trigger, gated on the
smoke suite being green for a week."* This workflow is that gate, and it is the only thing
that decides it — no human's memory, no second opinion at 03:00.

Three gates, then at most one dispatch:

| Gate | Passes when | A failure means |
|---|---|---|
| the smoke streak | every day of the last `streak-days` (7) **ending today, UTC** has at least one run of `smoke-workflow`, and none of that day's runs concluded anything but `success` | the summary names the day and what it did (`no run`, or `failure`) — the night is skipped |
| the release blockers | no **open** issue carries `blocking-label` (`release-blocker` by default) | the summary names the issue numbers — an absent label is a pass (neither this repository nor web has that label today, measured 2026-12-06) |
| the source run | a successful `build-workflow` run whose `build-job` concluded success carries an unexpired `artifact` | the summary says no green build run carries one — nothing to promote |

Passing all three, the job downloads that artifact, takes the **sha256 of the tar inside it**
(the bytes that travel, not the directory they were packed from — ADR-PLT-0025 §8) and
dispatches `executor` with `mode=promote`, `environment`, `source_run_id` and that
`expected_digest`. The executor re-hashes the artifact and refuses a mismatch, so the digest
the nightly computed is checked by the thing that deploys it.

A skip is **green and loud**: one summary row per gate, an `::notice::` line in the job log,
and nothing dispatched. A skip is never a silent pass — a summary row that says `not reached`
is how you know a gate above it stopped the night. An API error or a refused dispatch is a
**red** job (exit 2 / exit 1): a broken gate can never read as a quiet skip.

### Why the `schedule:` is in the caller, never here

The three gates read and write the *caller's* repository: its smoke runs, its open issues,
its build artifact, its executor dispatch. This repository's own token reaches only itself —
and this repository is public and carries no secrets (ADR-PLT-0015 #1) — so a scheduled
workflow here could do none of those three things, and a personal access token would be a new
secret, which the issue forbids and ADR-PLT-0015 #1 refuses. The nightly therefore follows
the same rule as every other workflow here: the content is a reusable callee, the schedule is
a caller in the repository whose data it is.

```yaml
# .github/workflows/nightly.yml — in web (or any component repository), never here
name: nightly
on:
  schedule:
    - cron: "17 3 * * *"   # 03:17 UTC: after that day's smoke, before the working day
  workflow_dispatch: {}
permissions:
  contents: read
  actions: write           # the promote dispatch — reusable workflows cannot elevate
  issues: read             # the blocking label
jobs:
  promote:
    uses: PalupGG/.github/.github/workflows/fleet-nightly-promote.yml@<full-commit-sha>
    with:
      tools-ref: <the same full commit sha>   # .tools, where scripts/nightly-promote.sh lives
      executor: site-release.yml              # the record's executor for web today
      environment: test                       # promote into test; prod stays tag-gated
```

**Kill-switch (founder).** Comment out the `schedule:` block in that caller, or disable the
workflow in the repository's Actions tab: the nightly then exists only as a manual
`workflow_dispatch`, and nothing promotes on its own. Nothing else needs touching — the
callee holds no state and no timer. Before switching the schedule on, dispatch the caller
once with `dry-run: true`: every gate is decided, the would-be `gh workflow run …` is printed
with its source run and digest, and nothing is dispatched.

Two things the caller does not control and this gate reports rather than assumes: web's
`smoke.yml` has **no `schedule:`** today (one run ever, a `workflow_dispatch` on
2026-12-05), so the streak is 0 of 7 and every night will skip naming the empty days until
that smoke runs daily; and the streak is only as good as that suite.

## Application-level e2e — `fleet-e2e.yml`

`fleet-ci.yml` gates the code; `fleet-e2e.yml` proves the **built application**: build the
crate, boot the real server, wait for the health path, then run the e2e suite against the
live process. This is the foundation the roadmap's R6 browser e2e builds on — one layer
down, no browser yet.

Caller contract — the calling repo must provide:

- a server that binds from env (`BIND` and `PORT`; the job sets `BIND=127.0.0.1` and
  `PORT` from `app-port`);
- a liveness endpoint at `health-path` (default `/healthz`) answering 2xx once the app
  serves traffic;
- an e2e target the `e2e-command` runs (default `cargo test --test e2e`). The suite finds
  the app through the same `BIND`/`PORT` env vars, and reads the database URL from
  `postgres-env` when `postgres` is true.

Inputs (mirroring fleet-ci's conventions):

| Input | Default | What |
|---|---|---|
| `runs-on` | `'["self-hosted", "palupgg-build"]'` | JSON array string of runner labels, same as fleet-ci; a bare label makes `fromJSON()` throw at job setup. |
| `postgres` | `false` | Boot a `postgres:17-alpine` service beside the app (same shape as fleet-ci's opt-in). |
| `postgres-env` | `DATABASE_URL` | Env var the app and e2e suite read the connection URL from; set to the service URL when `postgres` is true. |
| `postgres-database` | `test` | Database the service creates and the URL points at. |
| `app-port` | `8080` | Port the app binds (`PORT`); the e2e suite sees the same value. |
| `health-path` | `/healthz` | Path polled for up to 60 s before the suite runs (leading slash required). |
| `e2e-command` | `cargo test --test e2e` | Command that runs the e2e suite against the live app. |

`FLEET_TOKEN` is the same optional secret as fleet-ci (kernel fetch through the git
credential helper). If the app never answers the health path within 60 s the job fails
with the app's last 100 log lines; on any failure the full app log is uploaded as the
`app-log` artifact (7-day retention) under the run's Artifacts section.

```yaml
# .github/workflows/e2e.yml in any code repository
name: e2e
on:
  push: { branches: [main] }
  pull_request:
permissions: { contents: read }
concurrency: { group: e2e-${{ github.ref }}, cancel-in-progress: true }
jobs:
  fleet-e2e:
    uses: PalupGG/.github/.github/workflows/fleet-e2e.yml@<full-commit-sha>
    secrets: inherit
    with:
      postgres: true            # omit when the app needs no database
      postgres-env: DATABASE_URL
      app-port: 8080
      health-path: /healthz
      e2e-command: cargo test --test e2e
```

## Runner pools

Two self-hosted pools, both registered at the org level, so a caller names a pool and gets a
machine — there is no hosted fallback: GitHub-hosted runners are off for the organisation
(ADR-PLT-0015 as amended by platform#231, the founder's decision of 2026-12-06). The pools ship the pinned toolchain, so no ladder carries a `curl | sh` step (#70):

- `palupgg-ci` — the cluster pool (`runner/`: a headless Service and a two-replica StatefulSet
  with no Docker): the version and rollback jobs of the Worker executor
  (`fleet-worker-code.yml`).
- `palupgg-build` — two runners, one per system container on a virtualization host, with
  Docker and the musl toolchain, and the default `runs-on` of every gate input in `fleet-ci`,
  `fleet-e2e`, `fleet-image`, `fleet-release` and the Worker executor since 2026-11-22. The
  image job needs it for musl, the Postgres twin for Docker. Its record — what it is as run,
  what it may reach (measured 2026-12-06: an empty firewall, a root docker socket, `sudo -n`),
  its Docker story for job containers, the founder-supplied slots still open — is
  `runner/palupgg-build/` (issue #69).

Every job with host needs starts with `Runner preflight` (#112): the bytes of
`scripts/runner-preflight.sh`, inlined, checking its own named `tool:package` list — `git`
and `gh` for the `gates` job, `git`, `tar` and `musl-gcc` for the image job, `git` and `tar`
for the Worker build, `gh` and `jq` for the nightly gate. A complete runner pays one
`command -v` per tool and nothing else; a
fresh container makes one `sudo -n apt-get install` for what it lacks (`gh`, `musl-tools`)
and re-checks. A tool that still cannot be installed fails at step one with its name, which
is the point: the job says what it needs instead of dying three steps later. `--check` never
installs, and the four copies are byte-compared with the source of truth by
`scripts/runner-preflight-test.sh` in the `preflight-logic` selftest leg.

Every workflow that triggers here (selftest) runs its legs on the pool labels
`["self-hosted", "palupgg-build"]` — ADR-PLT-0015 as amended by platform#231 turns
GitHub-hosted runners off for the organisation; until 2026-12-10 the pool was private-only
(issue #49) and the legs pinned GitHub-hosted `ubuntu-latest` instead (#79, undone by #82).
The reusable workflows' runner defaults stay `["self-hosted", "palupgg-build"]`, so a
caller that omits `runs-on` now exercises the default path for real here too; the selftest
still asserts statically that every reusable runner default is a non-empty JSON array (the
issue #62 vanish class).

`runs-on` is a JSON array *string*, not a bare label: a job reads it with `fromJSON()`, so a
caller overrides a default with
`with: { runs-on: '["self-hosted", "palupgg-build"]' }`.

## Dependencies this repository runs

This list stands in for a `THIRD-PARTY.md`: this repository has none, so fleet block §1 rule 7
("every dependency enters `THIRD-PARTY.md` in the PR that adds it") is served here instead.

- `pyyaml` **6.0.4**, MIT — the only Python package any workflow installs. `fleet-baseline.yml`'s
  `plan` and `record` jobs install `scripts/requirements.txt` with `--require-hashes`, so the
  version and the SHA-256 of the cp312 manylinux x86_64 wheel and of the sdist are pinned in that
  file (issue #66).
- GitHub-hosted actions, each pinned by full commit SHA (ADR-PLT-0015 #1): `actions/checkout`
  `3d3c42e5aac5ba805825da76410c181273ba90b1` (v7.0.1), `actions/setup-node`
  `49933ea5288caeca8642d1e84afbd3f7d6820020` (v4.4.0), `actions/setup-python`
  `a26af69be951a213d495a4c3e4e4022e16d87065` (v5.6.0), `actions/download-artifact`
  `d3f86a106a0bac45b974a628896c90dbdf5c8093` (v4.3.0), `actions/upload-artifact`
  `ea165f8d65b6e75b540449e92b4886f43607fa02` (v4.6.2) and
  `cf430e030ddbb5b0abf93d22962f4752f3646cd9` (v7.0.2), `Swatinem/rust-cache`
  `d1527c8f67ef9af357290475d4af4b0fab8f12e0` (v2.9.3), `taiki-e/install-action`
  `43dc658ea8a4fa76c68a84c0acd17c34169b6e2a` (v2.90.12) — seven actions, eight pins.
- `wrangler` **4.162.0** and **4.163.0**, MIT OR Apache-2.0 — run as `npx --yes wrangler@<version>`:
  4.162.0 in the three Worker ladders, 4.163.0 in `fleet-ci`'s `worker-smoke` leg.
- `worker-build` **0.9.0**, Apache-2.0 — `cargo install worker-build --version 0.9.0 --locked` in
  the Worker rails of `fleet-ci` and `fleet-worker-code`.
- `cargo-deny` **0.22.2**, MIT OR Apache-2.0 — installed by `taiki-e/install-action` (the pin
  above) for the opt-in licence leg (`licence: true`), never run by a caller that leaves it off
  (issue #80).

## Rules that apply to this repository

- The reusable workflows, the baseline orchestrator (`scripts/`) and the runner setup belong
  here; no product code ever lands in this repository. This repository is public and carries
  no secrets (ADR-PLT-0015 #1).
- Third-party actions are pinned by full SHA; `permissions: contents: read` unless a job needs
  more.
- The FLEET_TOKEN secret never appears in a URL, a log, or this repository. A failed kernel
  fetch is an access problem to report, not to work around.
- A `run:` script reads workflow values through `env:`; it interpolates none.
