#!/usr/bin/env bash
# Publish what release-plan.mjs decided, in order (the SDK first), and tag each stable release right after
# its package is published, so a re-run after a half-finished release sees the first package as done.
# The plan (JSON) comes in through $PLAN. Edits the two package.json files on the runner only (restored on exit).
#
# Real use (release-packages.yml): defaults. OIDC trusted publishing and provenance need no token.
# Rehearsal: REGISTRY=<local url> PROVENANCE=no PUSH_TAGS=no.
set -euo pipefail
cd "$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"

: "${PLAN:?pass the output of release-plan.mjs in PLAN}"
REGISTRY="${REGISTRY:-https://registry.npmjs.org/}"
PROVENANCE="${PROVENANCE:-yes}"
PUSH_TAGS="${PUSH_TAGS:-yes}"

trap 'git checkout -- packages/agent-sdk/package.json packages/mcp/package.json' EXIT

mapfile -t entries < <(jq -c '.[]' <<< "$PLAN")
published=0
for entry in "${entries[@]}"; do
  name="$(jq -r .name <<< "$entry")"
  action="$(jq -r .action <<< "$entry")"
  if [ "$action" != publish ]; then
    echo "skip ${name}: $(jq -r .reason <<< "$entry")"
    continue
  fi
  dir="$(jq -r .dir <<< "$entry")"
  version="$(jq -r .version <<< "$entry")"
  npm_tag="$(jq -r .npmTag <<< "$entry")"
  git_tag="$(jq -r .gitTag <<< "$entry")"

  echo "== ${name}@${version} (dist-tag ${npm_tag})"
  node -e '
    const fs = require("fs");
    const [file, version] = process.argv.slice(1);
    const j = JSON.parse(fs.readFileSync(file, "utf8"));
    j.version = version;
    fs.writeFileSync(file, JSON.stringify(j, null, 2) + "\n");
  ' "${dir}/package.json" "$version"

  flags=(--tag "$npm_tag" --registry "$REGISTRY")
  if [ "$PROVENANCE" = yes ]; then flags+=(--provenance); fi
  npm publish -w "$name" "${flags[@]}"
  published=$((published + 1))

  if [ -n "$git_tag" ]; then
    git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
      tag -a "$git_tag" -m "${name} ${version}"
    if [ "$PUSH_TAGS" = yes ]; then git push origin "refs/tags/${git_tag}"; fi
  fi
done

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  echo "Published ${published} package(s). Details are in the release plan above." >> "$GITHUB_STEP_SUMMARY"
fi
echo "published ${published} package(s)"
