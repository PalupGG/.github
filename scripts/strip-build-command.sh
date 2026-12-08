#!/bin/sh
# Stop the config's build.command re-running — build_command is the only build (#123).
#
# wrangler 4.162.0 runs the config's `build.command` on every deploy path (`deploy --dry-run`,
# `versions upload`) in an environment that does not carry the caller's stamps, so a build-time
# value stamped into build_command (the version fact's CHAT_COMMIT/CHAT_BUILD_RUN, chat#107)
# is rebuilt OUT of the bundle before it is packed or uploaded. build_command has already
# produced the bundle in bundle_dir; every wrangler invocation after that must read the
# artifact, never rebuild it. This deletes the build command lines from the ephemeral config,
# in place. Bundling stays on: `--no-bundle` was measured NOT to skip the custom build in
# 4.162.0, so it is no fix.
#
# CONFIG: the wrangler config to patch. A config without a build command (a static-assets
# bundle) passes untouched. A command shape this script cannot recognise fails closed — a
# rebuild left behind is the defect, never a silent skip.
#
# ponytail: a bare `command` key on its own line is deleted wherever it appears; fleet
# configs prefix their vars (CHAT_*), so a var literally named "command" is not a shape we
# carry — if one ever appears, this is the line to make context-aware.
set -eu

[ -n "${CONFIG:-}" ] || { echo "::error::strip: CONFIG is not set"; exit 2; }
[ -f "$CONFIG" ] || { echo "::error::strip: config not found: $CONFIG"; exit 2; }
sed -i -E -e '/^[[:space:]]*"command"[[:space:]]*:/d' -e '/^[[:space:]]*"command"[[:space:]]*=/d' -e '/^[[:space:]]*command[[:space:]]*=/d' "$CONFIG"
if grep -Eq '("command"[[:space:]]*[:=])|^[[:space:]]*command[[:space:]]*=' "$CONFIG"; then
  echo "::error::build.command survived the strip in $CONFIG — same-line or quoted shape? Remove it from the config; build_command is the only build (issue #123)."
  exit 1
fi
