#!/usr/bin/env bash
# nightly.sh — entropy + cartography + publish. Cron this at ~23:50 local.
#   50 23 * * * /Users/justin/Sites/justin-space/mcp/nightly.sh >> /tmp/fieldnotes-nightly.log 2>&1
set -euo pipefail
cd "$(dirname "$0")"

# The Mac is usually asleep at 23:50; launchd then fires this at the next wake,
# and that wake is brief — twice (08-17, 08-19) the machine went back to sleep
# mid `claude -p` ("Your computer went to sleep mid-response"), so the chart
# step died and the site showed CHART FAILED. Hold a power assertion for the
# life of the script. -i blocks idle sleep; -s also holds through lid-closed on
# AC and is ignored on battery.
if [ -z "${NIGHTLY_CAFFEINATED:-}" ] && command -v caffeinate >/dev/null; then
  NIGHTLY_CAFFEINATED=1 exec caffeinate -is "$0" "$@"
fi

SITE_REPO="${SITE_REPO:-$(cd .. && pwd)}"
BRAIN_REL="site/brain.json"                       # the map fetches ./brain.json from site/
export BRAIN_JSON="${BRAIN_JSON:-$SITE_REPO/$BRAIN_REL}"

# cron runs with a bare PATH (/usr/bin:/bin): node lives under nvm and claude in
# ~/.local/bin, so neither resolves without this. sort -V is load-bearing — a
# plain sort picks v8.0.0 over v22.x lexically.
NVM_BIN="$(ls -d "$HOME"/.nvm/versions/node/*/bin 2>/dev/null | sort -V | tail -1 || true)"
export PATH="$HOME/.local/bin${NVM_BIN:+:$NVM_BIN}:/opt/homebrew/bin:/usr/local/bin:$PATH"

# `claude` resolves its keychain credentials via $USER; without it the -p call
# below returns "Not logged in" and, being wrapped in `|| true`, the cartographer
# silently never runs. cron does not reliably set USER. Verified by bisection:
# USER alone is sufficient, LOGNAME/SHELL/TMPDIR are not.
export USER="${USER:-$(id -un)}"
# There are two Claude logins on this Mac, each in its own config folder. With
# the folder left unset, `claude` looks for a third, older login that has
# expired ("this login reached its time limit and cannot be renewed"), and both
# -p steps fail: digest and chart read FAILED from at least 2026-12-18 until
# this was added. Name the personal login. Verified in an empty environment:
# `claude -p` fails without this and answers with it.
export CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
command -v node >/dev/null || { echo "nightly: node not on PATH (nvm upgrade? re-point PATH above)" >&2; exit 1; }
[ -f "$BRAIN_JSON" ] || { echo "nightly: no ledger at $BRAIN_JSON" >&2; exit 1; }

echo "--- nightly $(date '+%F %T') ---"

# 1. entropy: cool the unpromoted, expire stale suggestions, refresh ages
DECAY="$(node server.mjs decay)"
echo "$DECAY"

# 2. cartography: hand the accretion clusters + ledger to Claude; it may call
#    brain_chart with at most two suggestions (guardrails enforced server-side).
#
#    NOTE: this step does NOT honour $BRAIN_JSON or $SITE_REPO. It writes through
#    the *registered* brain MCP server, which carries its own BRAIN_JSON from
#    `claude mcp add`. In production both point at the same file so it does not
#    matter — but it means you cannot dry-run the nightly against a copy by
#    setting SITE_REPO. Steps 1 and 3 will use the copy; this step will still
#    write to the live ledger. Re-register the server first, or expect the leak.
# 1b. capture: the digest lane. Material is gathered here rather than by the
# agent so the call needs no Bash permission and the input is reproducible.
# DIGEST_REPOS is scanned one level deep for repos with commits since midnight.
DIGEST_REPOS="${DIGEST_REPOS:-$HOME/Sites/active}"
MATERIAL="$(for g in "$DIGEST_REPOS"/*/.git; do
  r="$(dirname "$g")"
  log="$(git -C "$r" log --since=midnight --pretty='%s' 2>/dev/null)" || true
  [ -n "$log" ] && printf '## %s\n%s\n\n' "$(basename "$r")" "$log"
done || true)"

# claude -p once, retrying once on failure. A wake-up-then-doze still happens
# occasionally even under caffeinate; both steps are safe to re-run (propose
# dedupes, chart replaces un-engaged suggestions), so a second attempt is cheap.
run_claude() {
  claude -p "$@" && return 0
  echo "nightly: claude call failed, retrying once in 30s" >&2
  sleep 30
  claude -p "$@"
}

DIGEST=skipped
if [ -n "$MATERIAL" ] && command -v claude >/dev/null; then
  if run_claude "$(cat digest-prompt.md)

## Today's material
$MATERIAL" --allowedTools "mcp__brain__brain_state,mcp__brain__brain_propose"; then
    DIGEST=ok
  else
    DIGEST=failed
    echo "nightly: digest step failed" >&2
  fi
fi

CHART=skipped
if command -v claude >/dev/null; then
  # was `|| true`, which hid a failing cartographer behind exit 0. Recorded now.
  if run_claude "$(cat chart-prompt.md)" --allowedTools "mcp__brain__brain_state,mcp__brain__brain_chart"; then
    CHART=ok
  else
    CHART=failed
    echo "nightly: chart step failed" >&2
  fi
fi

# 2b. heartbeat: what the site shows to prove the job is still running. Because
# this stamp always changes, step 3 now commits every night even when nothing
# was cooled or charted — that is deliberate, an unchanged ledger is exactly the
# case where you most want proof the job ran rather than silence.
node server.mjs stamp "{\"at\":\"$(date -Iseconds)\",\"decay\":$DECAY,\"digest\":\"$DIGEST\",\"chart\":\"$CHART\"}"

# 3. publish: the map re-renders from whatever this commit says is true
cd "$SITE_REPO"
if ! git diff --quiet -- "$BRAIN_REL"; then
  git add "$BRAIN_REL"
  git commit -m "brain: nightly decay + chart $(date +%F)"
  git push
  echo "nightly: pushed"
else
  echo "nightly: ledger unchanged, nothing to push"
fi

# 4. deploy: the push alone stopped reaching Cloudflare after 2026-10-23 (the
#    Git-connected build went quiet), so the site sat a month stale while this
#    log said "published". Deploy straight from the repo instead. wrangler picks
#    the personal account via the `personal` auth profile bound to this folder
#    (`npx wrangler auth activate personal .`); without it this would deploy to
#    the Southleft default. The map is served at justiny.co/notes/ by the
#    justiny Worker, which finds this one by name — keep it `field-notes`.
npx --yes wrangler deploy
echo "nightly: deployed"
