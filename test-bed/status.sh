#!/usr/bin/env bash
# One-screen view: endpoints, Argo app, CR conditions, and Portal objects.
set -euo pipefail
set +x
source "$(dirname "$0")/lib.sh"

cat <<INFO

Dashboard  $DASH_URL       admin@example.com / .state/dashboard-admin-password
Portal     $PORTAL_URL       admin@example.com / .state/portal-admin-password (admin UI: /admin)
Gateway    $GW_URL
Argo CD    $ARGO_URL       admin / .state/argocd-admin-password
Postgres   localhost:15432 postgres/postgres (dbs tyk_analytics, portal)
GitOps     https://github.com/$GH_OWNER/$GITOPS_REPO   clone: $WORK/gitops
Images     operator $(state_get operator-image || echo -)  portal $(state_get portal-image || echo -)
INFO

echo
k -n "$NS_ARGO" get applications.argoproj.io 2>/dev/null || true
echo
for kind in operatorcontexts tykoasapidefinitions tykportalproviders tykportalorganisations tykportalteams \
  tykportalproducts tykportalplans tykportalcatalogues; do
  k -n "$NS_CR" get "$kind" -o json 2>/dev/null | jq -r --arg k "$kind" '.items[] |
    ([.status.conditions[]? | select(.type=="Ready")][0]) as $r |
    "\($k)/\(.metadata.name)\t\($r.status // "-")\t\($r.reason // "")\t\(($r.message // "")[0:90])"'
done | column -t -s $'\t'

if [[ -n "$(state_get portal-token || true)" ]]; then
  echo
  echo "Portal: providers / organisations / catalogues / products / plans"
  portal_api GET '/providers?per_page=100' | jq -r '.[]? | "  provider  \(.ID)\t\(.CID)\t\(.Name)\t\(.Status)"'
  portal_api GET '/organisations?per_page=100' | jq -r '.[]? | "  org       \(.ID)\t\(.CID)\t\(.Name)"'
  portal_api GET '/v2/catalogues?per_page=100' | jq -r '.[]? | "  catalogue \(.CID)\t\(.Name)\t\(.VisibilityStatus)"'
  portal_api GET '/products?per_page=100' | jq -r '.[]? | "  product   \(.ID)\t\(.CID)\t\(.Name)"'
  portal_api GET '/plans?per_page=100' | jq -r '.[]? | "  plan      \(.ID)\t\(.CID)\t\(.Name)"'
fi
