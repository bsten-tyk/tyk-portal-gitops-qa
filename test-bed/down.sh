#!/usr/bin/env bash
# Deletes the kind cluster and the local state (tokens, seed IDs). The GitHub repo and the
# images are kept.
set -euo pipefail
source "$(dirname "$0")/lib.sh"
kind delete cluster --name "$CLUSTER"
rm -rf "$STATE"
echo "removed cluster $CLUSTER and $STATE"
echo "GitHub repo kept; delete it with: gh repo delete $GH_OWNER/$GITOPS_REPO"
