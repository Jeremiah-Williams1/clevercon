#!/usr/bin/env bash
# Rehearse release-plan.mjs and release-publish.sh against a throwaway local registry, in both modes
# (registry-up.sh must have run, on its own port). Nothing real is touched. It makes local commits and
# local git tags in this checkout and removes them on exit. Needs: Node, npm, jq, a finished `npm ci`.
#
# What it shows, in order:
#   1. first release: staging publishes the pre-releases, prod publishes the stable versions and tags them
#   2. a release that is already out is skipped
#   3. a change to files that are not published is ignored; a change to a published file without a bump is blocked
#   4. a bump publishes (staging), and the MCP warns when the SDK source it bundles changed
#   5. blocked: prod without a pre-release, a lower version, a pre-release version in package.json
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"

REGISTRY="${REGISTRY:-http://127.0.0.1:4874/}"
export REGISTRY
SDK="@clevercon/agent-sdk"
MCP="@clevercon/mcp"
SDK_JSON=packages/agent-sdk/package.json

case "$REGISTRY" in
  http://127.0.0.1:* | http://localhost:*) ;;
  *) echo "refusing to run: REGISTRY must be a local address, got $REGISTRY" >&2; exit 1 ;;
esac
if [ -n "$(git status --porcelain -- packages)" ]; then
  echo "packages/ has uncommitted changes; this script commits and resets there" >&2
  exit 1
fi
if [ -n "$(git tag --list 'agent-sdk-v*' 'mcp-v*')" ]; then
  echo "release tags exist in this checkout; the rehearsal creates and deletes its own local tags" >&2
  exit 1
fi

orig="$(git rev-parse HEAD)"
WORK="$(mktemp -d)"
cleanup() {
  git reset -q --hard "$orig"
  git clean -fdq -- packages
  git tag --list 'agent-sdk-v*' 'mcp-v*' | xargs -r git tag -d > /dev/null
  rm -rf "$WORK"
}
trap cleanup EXIT

host="${REGISTRY#http://}"
host="${host%/}"
printf 'registry=%s\n//%s/:_authToken=rehearsal-not-a-secret\n' "$REGISTRY" "$host" > "$WORK/npmrc"
NPM_CONFIG_USERCONFIG="$WORK/npmrc"
export NPM_CONFIG_USERCONFIG

PASSED=()
pass() { PASSED+=("$1"); echo "PASS: $1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

commit_all() {
  git add -A packages
  git -c user.name=rehearsal -c user.email=rehearsal@example.invalid commit -q -m "$1"
}
set_sdk_version() {
  node -e '
    const fs = require("fs");
    const j = JSON.parse(fs.readFileSync(process.argv[1], "utf8"));
    j.version = process.argv[2];
    fs.writeFileSync(process.argv[1], JSON.stringify(j, null, 2) + "\n");
  ' "$SDK_JSON" "$1"
}

# run_plan MODE [RUN_NUMBER]: the plan JSON lands in $WORK/gh_output, the text in $WORK/plan.log
run_plan() {
  : > "$WORK/gh_output"
  MODE="$1" RUN_NUMBER="${2:-}" GITHUB_OUTPUT="$WORK/gh_output" GITHUB_STEP_SUMMARY=/dev/null \
    node ops/ci/release-plan.mjs > "$WORK/plan.log" 2>&1
}
load_plan() { PLAN="$(sed -n 's/^plan=//p' "$WORK/gh_output" | tail -n 1)"; }
field_of() { jq -r --arg n "$1" --arg f "$2" '.[] | select(.name == $n) | .[$f]' <<< "$PLAN"; }
plan_ok() {
  if ! run_plan "$@"; then cat "$WORK/plan.log"; fail "the plan failed ($*)"; fi
  load_plan
}
# plan_blocked DESCRIPTION PATTERN MODE [RUN_NUMBER]
plan_blocked() {
  local what="$1" pattern="$2"
  shift 2
  if run_plan "$@"; then cat "$WORK/plan.log"; fail "$what was NOT blocked"; fi
  grep -q -- "$pattern" "$WORK/plan.log" || { cat "$WORK/plan.log"; fail "$what was blocked for another reason"; }
  sed 's/^::error::/   (expected) /' "$WORK/plan.log" | grep '(expected)' || true
  pass "$what is blocked"
}
publish_plan() { PLAN="$PLAN" PROVENANCE=no PUSH_TAGS=no bash ops/ci/release-publish.sh; }
dist_tag() { npm view "$1" "dist-tags.$2" --registry "$REGISTRY"; }

base_sdk="$(node -p "JSON.parse(require('fs').readFileSync('packages/agent-sdk/package.json','utf8')).version")"
base_mcp="$(node -p "JSON.parse(require('fs').readFileSync('packages/mcp/package.json','utf8')).version")"
echo "tree: ${SDK}@${base_sdk}, ${MCP}@${base_mcp}"

echo "== 1. first release: staging, then prod"
plan_ok staging 1
[ "$(field_of "$SDK" action)" = publish ] || fail "SDK should publish"
[ "$(field_of "$SDK" version)" = "${base_sdk}-next.1" ] || fail "SDK pre-release version is wrong"
[ "$(field_of "$MCP" version)" = "${base_mcp}-next.1" ] || fail "MCP pre-release version is wrong"
publish_plan
[ "$(dist_tag "$SDK" next)" = "${base_sdk}-next.1" ] || fail "SDK dist-tag next is wrong"
[ "$(dist_tag "$MCP" next)" = "${base_mcp}-next.1" ] || fail "MCP dist-tag next is wrong"
pass "staging published both pre-releases under next"

plan_ok prod
[ "$(field_of "$SDK" version)" = "$base_sdk" ] || fail "SDK stable version is wrong"
[ "$(field_of "$MCP" gitTag)" = "mcp-v${base_mcp}" ] || fail "MCP git tag is wrong"
publish_plan
[ "$(dist_tag "$SDK" latest)" = "$base_sdk" ] || fail "SDK dist-tag latest is wrong"
[ "$(dist_tag "$MCP" latest)" = "$base_mcp" ] || fail "MCP dist-tag latest is wrong"
git rev-parse -q --verify "refs/tags/agent-sdk-v${base_sdk}" > /dev/null || fail "SDK git tag missing"
git rev-parse -q --verify "refs/tags/mcp-v${base_mcp}" > /dev/null || fail "MCP git tag missing"
pass "prod published both stable versions under latest and tagged them"

echo "== 2. nothing new: everything is skipped"
plan_ok staging 2
[ "$(field_of "$SDK" action)" = skip ] && [ "$(field_of "$MCP" action)" = skip ] || fail "an unchanged release should be skipped"
pass "an unchanged release is skipped"

echo "== 3. changes without a bump"
mkdir -p packages/agent-sdk/examples
echo "not published" > packages/agent-sdk/examples/rehearsal-note.txt
printf 'export {};\n' > packages/agent-sdk/src/rehearsal.test.ts
commit_all "rehearsal: files that are not published"
plan_ok staging 2
[ "$(field_of "$SDK" action)" = skip ] || fail "a change to examples and tests should not count"
pass "a change to examples and tests is ignored"

printf '\nrehearsal change\n' >> packages/agent-sdk/README.md
commit_all "rehearsal: README changed, version not bumped"
plan_blocked "a README change without a bump" "not bumped" staging 2

echo "== 4. bump: publish, and the MCP warns about the bundled SDK source"
set_sdk_version "0.5.1"
printf '\n// rehearsal change\n' >> packages/agent-sdk/src/index.ts
commit_all "rehearsal: bump the SDK to 0.5.1"
plan_ok staging 3
[ "$(field_of "$SDK" version)" = "0.5.1-next.3" ] || fail "SDK pre-release version after the bump is wrong"
[ "$(field_of "$MCP" action)" = skip ] || fail "the MCP should be skipped"
grep -q "bundled into this package" "$WORK/plan.log" || fail "no warning that the MCP bundles changed SDK source"
pass "the bump is planned as a pre-release and the MCP warns about the bundled SDK source"
publish_plan
[ "$(dist_tag "$SDK" next)" = "0.5.1-next.3" ] || fail "SDK dist-tag next did not move"
[ "$(dist_tag "$SDK" latest)" = "$base_sdk" ] || fail "latest must not move on a pre-release"
pass "the pre-release moved next and left latest alone"

plan_ok prod
[ "$(field_of "$SDK" version)" = "0.5.1" ] || fail "SDK stable version after the bump is wrong"
publish_plan
[ "$(dist_tag "$SDK" latest)" = "0.5.1" ] || fail "SDK dist-tag latest did not move"
git rev-parse -q --verify "refs/tags/agent-sdk-v0.5.1" > /dev/null || fail "SDK git tag for 0.5.1 missing"
pass "prod released the bump under latest and tagged it"

echo "== 5. drills that must be blocked"
set_sdk_version "0.5.2"
commit_all "rehearsal: 0.5.2 never pre-released"
plan_blocked "a stable release that was never pre-released" "no 0.5.2-next" prod

set_sdk_version "0.4.9"
commit_all "rehearsal: lower version"
plan_blocked "a lower version" "lower than" staging 4

set_sdk_version "0.5.3-rc.1"
commit_all "rehearsal: pre-release in package.json"
plan_blocked "a pre-release version in package.json" "stable target" staging 4

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### Release plan and publish rehearsal (local registry only)"
    for p in "${PASSED[@]}"; do echo "- $p"; done
    echo
    echo "Not covered here: npm provenance and trusted publishing (they need the real npm and Sigstore)."
  } >> "$GITHUB_STEP_SUMMARY"
fi
echo "all ${#PASSED[@]} checks passed"
