#!/usr/bin/env bash
# Creates the GitOps repo on GitHub (public, under $GH_OWNER) and the Secrets the CRs in it need.
#
#   ./gitops.sh            create the repo if missing; push the rendered template only when the
#                          repo has no portal/ folder yet, so your commits are never overwritten
#   ./gitops.sh --render   render the template over the clone, commit and push (overwrites portal/
#                          and scenarios/)
set -euo pipefail
set +x
source "$(dirname "$0")/lib.sh"

[[ -f "$STATE/seed.env" ]] || die "no seed IDs; run ./up.sh seed"
source "$STATE/seed.env"
dash_creds

log "Secrets in $NS_CR (kept out of git)"
k create namespace "$NS_CR" --dry-run=client -o yaml | k apply -f - >/dev/null
{
  printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: portal-conn\n  namespace: %s\ntype: Opaque\nstringData:\n' "$NS_CR"
  printf '  TYK_AUTH: %s\n  TYK_ORG: %s\n' "$(printf '%s' "$DASH_KEY" | jq_str)" "$(printf '%s' "$DASH_ORG" | jq_str)"
  printf '  TYK_PORTAL_AUTH: %s\n' "$(state_get portal-token | jq_str)"
  printf -- '---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: dashboard-key\n  namespace: %s\ntype: Opaque\nstringData:\n' "$NS_CR"
  printf '  key: %s\n' "$(printf '%s' "$DASH_KEY" | jq_str)"
} | k apply -f - >/dev/null

repo="$GH_OWNER/$GITOPS_REPO"
log "GitHub repo $repo"
if ! gh repo view "$repo" >/dev/null 2>&1; then
  gh repo create "$repo" --public --description "Dummy GitOps repo for Tyk Operator Portal CRD tests (test data only)" >/dev/null
  echo "created https://github.com/$repo"
fi

clone="$WORK/gitops"
gitc() { git -C "$clone" -c credential.helper= -c 'credential.helper=!gh auth git-credential' "$@"; }
if [[ ! -d "$clone/.git" ]]; then
  mkdir -p "$clone"
  git -C "$clone" init -q -b "$GITOPS_BRANCH"
  git -C "$clone" remote add origin "https://github.com/$repo.git"
  # plain `git push` in the clone uses gh's active account, not the global git credential
  git -C "$clone" config credential.helper ''
  git -C "$clone" config --add credential.helper '!gh auth git-credential'
  git -C "$clone" config user.name "$GH_OWNER"
  git -C "$clone" config user.email "$GH_OWNER@users.noreply.github.com"
  gitc fetch -q origin 2>/dev/null || true
  if git -C "$clone" rev-parse -q --verify "origin/$GITOPS_BRANCH" >/dev/null; then
    git -C "$clone" checkout -q -B "$GITOPS_BRANCH" "origin/$GITOPS_BRANCH"
  fi
fi
gitc pull -q --ff-only origin "$GITOPS_BRANCH" 2>/dev/null || true

if [[ "${1:-}" == "--render" || ! -d "$clone/portal" ]]; then
  rm -rf "$clone/portal" "$clone/scenarios"
  cp -R "$QA_DIR/gitops-template/." "$clone/"
  find "$clone" -name '*.yaml' -o -name '*.md' | grep -v '/.git/' | while read -r f; do
    sed -i '' \
      -e "s|__NS__|$NS_CR|g" -e "s|__DASH_URL__|$DASH_INCLUSTER|g" -e "s|__PORTAL_URL__|$PORTAL_INCLUSTER|g" \
      -e "s|__DASH_ORG__|$DASH_ORG|g" -e "s|__HANDMADE_ORG_CID__|$HANDMADE_ORG_CID|g" \
      -e "s|__HANDMADE_PROVIDER_ID__|$HANDMADE_PROVIDER_ID|g" -e "s|__HANDMADE_API_ID__|$HANDMADE_API_ID|g" "$f"
  done
  git -C "$clone" add -A
  if ! git -C "$clone" diff --cached --quiet; then
    git -C "$clone" -c user.name=bsten-tyk -c user.email=bsten-tyk@users.noreply.github.com commit -q -m "Render Portal CRs for the test bed"
    gitc push -q -u origin "$GITOPS_BRANCH"
    echo "pushed to https://github.com/$repo"
  fi
else
  echo "repo already has portal/; left as is (./gitops.sh --render to overwrite)"
fi
echo "clone: $clone"
