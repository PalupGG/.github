#!/usr/bin/env python3
"""Shape check for the auto-proto deploy caller (PalupGG/.github#118, ADR-PLT-0025 rev 2 §9).

    python scripts/proto-trigger-check.py <service>/.github/workflows/deploy.yml

Exit 0 when the file carries the pattern documented in this repository's README
("Auto-proto on merge") and in `.github/examples/proto-deploy.yml`; exit 1 naming every
rule it breaks. It asserts the shape only — trigger, path filter, the proto fallback,
the shared concurrency group, the manual dial, the pinned executor — never a service's
own values. `scripts/proto-trigger-test.sh` proves the checker itself against one
fixture per way the pattern can be got wrong.
"""

import re
import sys

import yaml

EXECUTOR = re.compile(
    r"^PalupGG/\.github/\.github/workflows/fleet-worker-code\.yml@[0-9a-f]{40}$")
FALLBACK = re.compile(r"inputs\.environment\s*\|\|\s*'proto'")
DOC_GLOBS = ("docs/", "tests/", ".md")

failures = []


def check(name, ok, why=""):
    print("PASS: " + name if ok else "FAIL: " + name + (" — " + why if why else ""))
    if not ok:
        failures.append(name)


def trigger(doc):
    # PyYAML reads a bare `on:` as the boolean True (YAML 1.1); a quoted "on" stays a string.
    on = doc.get("on", doc.get(True))
    return on if isinstance(on, dict) else {}


def main(path):
    try:
        doc = yaml.safe_load(open(path, encoding="utf-8"))
    except (OSError, yaml.YAMLError) as exc:
        print("FAIL: the file parses as a workflow — %s" % exc)
        return 1
    if not isinstance(doc, dict):
        print("FAIL: the file parses as a workflow — not a YAML mapping")
        return 1
    on = trigger(doc)

    # 1. The push trigger, on main, and nothing but main.
    push = on.get("push")
    if not isinstance(push, dict):
        check("push trigger present", False,
              "no `on.push`: a merge to main never deploys proto (ADR-PLT-0025 rev 2 §9)")
    else:
        branches = push.get("branches")
        check("push trigger present on main", branches == ["main"],
              "`on.push.branches` is %r, expected exactly ['main']" % (branches,))

    # 2. The path filter: the paths that change what is deployed, and nothing else.
    paths = push.get("paths") if isinstance(push, dict) else None
    if not isinstance(paths, list) or not paths:
        check("path filter non-empty", False,
              "`on.push` carries no `paths` — every merge would deploy")
    elif any("**" == p or p.startswith("**/") or p == "*" for p in paths):
        check("path filter non-empty", False,
              "`paths` contains %r — a wildcard deploys on a docs-only merge" % (paths,))
    elif any(g in p for p in paths for g in DOC_GLOBS):
        check("path filter non-empty", False,
              "`paths` contains a docs or test path: %r" % (paths,))
    else:
        check("path filter non-empty", True)
    check("no paths-ignore beside paths",
          not (isinstance(push, dict) and push.get("paths-ignore")),
          "a push trigger may carry `paths` or `paths-ignore`, not both")

    # 3. The manual dial stays: the ladder's test and prod promotion is not automatic.
    check("workflow_dispatch kept", isinstance(on.get("workflow_dispatch"), dict),
          "`on.workflow_dispatch` is gone — test and prod promotion lose their entry point")

    # 4. One literal concurrency group, so a merge and a dispatch never deploy at once.
    conc = doc.get("concurrency")
    if not isinstance(conc, dict):
        check("concurrency group shared by both triggers", False,
              "no top-level `concurrency` block: a merge and a dispatch can race")
    else:
        group = conc.get("group")
        check("concurrency group shared by both triggers",
              isinstance(group, str) and group != "" and "${{" not in group,
              "`concurrency.group` is %r — a group that varies per trigger lets a merge "
              "and a dispatch race; use one literal group" % (group,))
        check("concurrency never cancels a deploy in flight",
              conc.get("cancel-in-progress") is False,
              "`concurrency.cancel-in-progress` must be false, explicitly")

    # 5. The executor, pinned: a push must not deploy whatever main of the ladder holds.
    uses = [j.get("uses") for j in (doc.get("jobs") or {}).values() if isinstance(j, dict)]
    executor = [u for u in uses if isinstance(u, str) and "fleet-worker-code.yml" in u]
    check("executor pinned by full sha",
          len(executor) == 1 and bool(EXECUTOR.match(executor[0])),
          "the fleet-worker-code.yml call is %r — pin the full 40-character commit"
          % (executor or None,))

    # 6. Every environment reference falls back to proto: a push carries no inputs, so a
    #    bare `inputs.environment` renders empty — an empty Worker name and an empty
    #    GitHub environment. The fallback is what keeps a merge unable to reach prod.
    job = next((j for j in (doc.get("jobs") or {}).values()
                if isinstance(j, dict) and isinstance(j.get("uses"), str)
                and "fleet-worker-code.yml" in j["uses"]), {})
    values = [v for v in (job.get("with") or {}).values() if isinstance(v, str)]
    refs = sum(v.count("inputs.environment") for v in values)
    bad = sum(len(re.findall(r"inputs\.environment(?!\s*\|\|\s*'proto')", v))
              for v in values)
    check("every environment reference falls back to proto",
          refs > 0 and bad == 0,
          "%d reference(s) to `inputs.environment` without the `|| 'proto'` fallback"
          % bad if refs else "no `inputs.environment` reference found in the executor inputs")

    return 1 if failures else 0


if __name__ == "__main__":
    if len(sys.argv) != 2:
        print("usage: proto-trigger-check.py <deploy.yml>")
        sys.exit(2)
    sys.exit(main(sys.argv[1]))
