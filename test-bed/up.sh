#!/usr/bin/env bash
# Stands up the Portal + Operator + Argo CD test bed on kind.
#
#   ./up.sh                 every step, in order
#   ./up.sh <step>...       only those steps; each is safe to rerun
#
# Steps: cluster images infra stack portal operator seed gitops argo
#
# Licence: TYK_DB_LICENSEKEY from the environment or from ../kyt/.env. The Portal and the
# operator take the same key unless PORTAL_LICENSEKEY or TYK_OPERATOR_LICENSEKEY is set.
set -euo pipefail
set +x
source "$(dirname "$0")/lib.sh"

ALL_STEPS=(cluster images infra stack portal operator seed gitops argo)

step_cluster() {
  log "kind cluster $CLUSTER"
  if kind get clusters 2>/dev/null | grep -qx "$CLUSTER"; then
    echo "exists"
  else
    kind create cluster --name "$CLUSTER" --config "$QA_DIR/kind.yaml" --wait 120s
  fi
}

host_arch() {
  case "$(docker info --format '{{.Architecture}}')" in
    aarch64 | arm64) echo arm64 ;;
    *) echo amd64 ;;
  esac
}

build_operator() {
  need_repo "$OPERATOR_REPO" "tyk-operator-internal" OPERATOR_REPO
  log "operator image from $OPERATOR_REF"
  git -C "$OPERATOR_REPO" fetch -q origin "${OPERATOR_REF#origin/}"
  local sha tag src="$WORK/operator"
  sha="$(git -C "$OPERATOR_REPO" rev-parse "$OPERATOR_REF")"
  tag="qa-${sha:0:8}"
  if [[ -d "$src" ]]; then
    git -C "$src" checkout -q --detach "$sha"
  else
    git -C "$OPERATOR_REPO" worktree add -q --detach "$src" "$sha"
  fi
  if ! docker image inspect "tyk-operator:$tag" >/dev/null 2>&1; then
    (cd "$src" && CGO_ENABLED=0 GOOS=linux GOARCH="$(host_arch)" go build -o manager.linux cmd/main.go)
    docker build -q -f "$src/cross.Dockerfile" -t "tyk-operator:$tag" "$src"
  fi
  kind load docker-image "tyk-operator:$tag" --name "$CLUSTER"
  state_put operator-image "tyk-operator:$tag"
  state_put operator-sha "$sha"
}

build_portal() {
  need_repo "$PORTAL_REPO" "portal" PORTAL_REPO
  log "Portal image from $PORTAL_REF"
  git -C "$PORTAL_REPO" fetch -q origin "${PORTAL_REF#origin/}"
  local sha tag src
  sha="$(git -C "$PORTAL_REPO" rev-parse "$PORTAL_REF")"
  tag="qa-${sha:0:8}"
  src="$WORK/portal-$tag"
  if ! docker image inspect "tykio/portal:$tag" >/dev/null 2>&1; then
    rm -rf "$src"
    mkdir -p "$src"
    git -C "$PORTAL_REPO" archive "$sha" | tar -x -C "$src"
    # private modules are fetched on the host, where git has credentials; the build runs offline
    (cd "$src" && GOPRIVATE=github.com/TykTechnologies GOFLAGS=-mod=mod go mod download)
    (cd "$src/themes/default" && zip -qr9 ../../default.zip . -x 'assets/vendor/mcp-inspector*/*.md')
    docker run --rm \
      -v "$src:/src" -v "$(go env GOMODCACHE):/go/pkg/mod" -v portal-qa-gocache:/root/.cache/go-build \
      -w /src -e GOFLAGS="-mod=mod -buildvcs=false" -e GOPROXY=off -e GOSUMDB=off -e GOTOOLCHAIN=local \
      -e CGO_ENABLED=1 -e GOPATH=/go \
      "$GO_IMAGE" bash -c "./ci/copy-framework-files.sh >/dev/null && go build -o dev-portal \
        -ldflags '-X github.com/TykTechnologies/portal/model/version.Version=master-${sha:0:8} -X github.com/TykTechnologies/portal/model/version.Commit=$sha'"
    docker build -q -f "$QA_DIR/docker/portal.Dockerfile" -t "tykio/portal:$tag" "$src"
  fi
  kind load docker-image "tykio/portal:$tag" --name "$CLUSTER"
  state_put portal-image "tykio/portal:$tag"
  state_put portal-sha "$sha"
}

step_images() {
  build_operator
  build_portal
}

step_infra() {
  log "namespaces, cert-manager, Redis, Postgres"
  for ns in "$NS_TYK" "$NS_OP" "$NS_ARGO" "$NS_CR"; do
    k create namespace "$ns" --dry-run=client -o yaml | k apply -f - >/dev/null
  done
  helm repo add jetstack https://charts.jetstack.io >/dev/null 2>&1 || true
  helm repo add tyk-helm https://helm.tyk.io/public/helm/charts/ >/dev/null 2>&1 || true
  helm repo add argo https://argoproj.github.io/argo-helm >/dev/null 2>&1 || true
  helm repo update jetstack tyk-helm argo >/dev/null
  h upgrade --install cert-manager jetstack/cert-manager -n cert-manager --create-namespace \
    --set crds.enabled=true --wait --timeout 5m >/dev/null
  h upgrade --install redis tyk-helm/simple-redis -n "$NS_TYK" --wait --timeout 5m >/dev/null
  k -n "$NS_TYK" apply -f "$QA_DIR/manifests/postgres.yaml" >/dev/null
  k -n "$NS_TYK" rollout status statefulset/postgres --timeout 5m
}

# kind maps host ports to these NodePorts (kind.yaml)
expose() { # svc port nodePort
  k -n "$NS_TYK" patch service "$1" \
    -p "{\"spec\":{\"type\":\"NodePort\",\"ports\":[{\"port\":$2,\"nodePort\":$3}]}}" >/dev/null
}

step_stack() {
  load_licence
  log "Tyk stack $TYK_VERSION (chart tyk-stack $TYK_STACK_CHART_VERSION)"
  local pass
  pass="$(state_get dashboard-admin-password || true)"
  if [[ -z "$pass" ]]; then
    pass="$(openssl rand -hex 12)"
    state_put dashboard-admin-password "$pass"
  fi
  {
    printf 'global:\n  license:\n    dashboard: %s\n' "$(printf '%s' "$TYK_DB_LICENSEKEY" | jq_str)"
    printf '  adminUser:\n    password: %s\n' "$(printf '%s' "$pass" | jq_str)"
  } | h upgrade --install tyk-stack tyk-helm/tyk-stack --version "$TYK_STACK_CHART_VERSION" -n "$NS_TYK" \
    -f "$QA_DIR/values/tyk-stack.yaml" -f - \
    --set "tyk-dashboard.dashboard.image.tag=$TYK_VERSION" --set "tyk-gateway.gateway.image.tag=$TYK_VERSION" \
    --force-conflicts --wait --timeout 15m
  expose "$DASH_SVC" 3000 30000
  expose "$GW_SVC" 8080 30080
  wait_http "$DASH_URL/hello"
  dash_creds
  # the Client IdP Registry needs this endpoint to answer JSON (Dashboard 5.14 or later)
  dash_api GET /api/clientidps | jq -e . >/dev/null || die "Dashboard /api/clientidps does not answer JSON"
  echo "Dashboard ready at $DASH_URL"
}

# the Portal's admin api token: HS256 JWT {UserID: users.api_token, Provider: "none"} signed with
# configuration_tables.jwt_signing_key (model/user/user.go GetJWT). Values go through stdin only.
portal_token_from_db() {
  k -n "$NS_TYK" exec postgres-0 -- psql -U postgres -d portal -At -F ' ' -c \
    "select u.api_token, c.jwt_signing_key from users u, configuration_tables c where u.email = 'admin@example.com' limit 1" |
    python3 -c '
import base64, hashlib, hmac, json, sys
parts = sys.stdin.read().split()
if len(parts) != 2:
    sys.exit(0)
api_token, key = parts
b64 = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=").decode()
head = b64(json.dumps({"alg": "HS256", "typ": "JWT"}, separators=(",", ":")).encode())
body = b64(json.dumps({"Provider": "none", "UserID": api_token}, separators=(",", ":")).encode())
sig = b64(hmac.new(key.encode(), (head + "." + body).encode(), hashlib.sha256).digest())
print(head + "." + body + "." + sig)
'
}

step_portal() {
  load_licence
  local image
  image="$(state_get portal-image)" || die "no Portal image; run ./up.sh images"
  log "Portal $image"
  printf 'license: %s\n' "$(printf '%s' "$PORTAL_LICENSEKEY" | jq_str)" |
    h upgrade --install portal tyk-helm/tyk-dev-portal --version "$PORTAL_CHART_VERSION" -n "$NS_TYK" \
      -f "$QA_DIR/values/portal.yaml" -f - \
      --set "image.repository=${image%:*}" --set "image.tag=${image##*:}" \
      --force-conflicts --wait --timeout 10m
  # the chart's probes (3s timeout, threshold 2) restart the Portal under load; relax them
  k -n "$NS_TYK" patch statefulset "$PORTAL_STS" --type=json -p '[
    {"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/timeoutSeconds","value":10},
    {"op":"replace","path":"/spec/template/spec/containers/0/livenessProbe/failureThreshold","value":6},
    {"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/timeoutSeconds","value":10},
    {"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/failureThreshold","value":6}
  ]' >/dev/null
  k -n "$NS_TYK" rollout status "statefulset/$PORTAL_STS" --timeout 10m
  expose "$PORTAL_SVC" 3001 30001
  wait_http "$PORTAL_URL/ready"

  if [[ -z "$(state_get portal-token || true)" ]]; then
    local pass token
    pass="$(state_get portal-admin-password || true)"
    if [[ -z "$pass" ]]; then
      pass="$(openssl rand -hex 12)"
      state_put portal-admin-password "$pass"
    fi
    token="$(printf '{"username":"admin@example.com","password":"%s","first_name":"Portal","last_name":"Admin"}' "$pass" |
      curl -sS -m 60 -X POST "$PORTAL_URL/portal-api/bootstrap" -H 'Content-Type: application/json' --data-binary @- |
      jq -r '.data.api_token // .api_token // empty')"
    if [[ -z "$token" ]]; then
      # the Portal can close the bootstrap server before the reply is sent, after creating
      # the admin; rebuild the admin's token from the database in that case
      echo "bootstrap reply lost; reading the admin token from the Portal database"
      sleep 5
      token="$(portal_token_from_db)"
    fi
    [[ -n "$token" ]] || die "no Portal admin token (bootstrap failed; reset with ./down.sh)"
    state_put portal-token "$token"
  fi
  local flag
  flag="$(portal_api GET /configs | jq -r '.[0].EnableIDPRegistry')"
  [[ "$flag" == "true" ]] || die "Portal EnableIDPRegistry is '$flag', expected true"
  echo "Portal ready at $PORTAL_URL (IdP registry on, admin admin@example.com)"
}

step_operator() {
  load_licence
  local image src="$WORK/operator"
  image="$(state_get operator-image)" || die "no operator image; run ./up.sh images"
  log "operator $image"
  dash_creds
  # the operator's default connection: Dashboard and Portal. CRs in git use their own
  # OperatorContext; this one serves CRs without contextRef.
  {
    printf 'apiVersion: v1\nkind: Secret\nmetadata:\n  name: tyk-operator-conf\n  namespace: %s\ntype: Opaque\nstringData:\n' "$NS_OP"
    printf '  TYK_MODE: pro\n  TYK_URL: %s\n' "$DASH_INCLUSTER"
    printf '  TYK_AUTH: %s\n  TYK_ORG: %s\n' "$(printf '%s' "$DASH_KEY" | jq_str)" "$(printf '%s' "$DASH_ORG" | jq_str)"
    printf '  TYK_PORTAL_URL: %s\n' "$PORTAL_INCLUSTER"
    printf '  TYK_PORTAL_AUTH: %s\n' "$(state_get portal-token | jq_str)"
    printf '  TYK_OPERATOR_LICENSEKEY: %s\n' "$(printf '%s' "${TYK_OPERATOR_LICENSEKEY:-$TYK_DB_LICENSEKEY}" | jq_str)"
  } | k apply -f - >/dev/null
  # CRDs: helm installs crds/ only on first install, so apply them every time
  k apply --server-side --force-conflicts -f "$src/helm/crds/crds.yaml" >/dev/null
  h upgrade --install tyk-operator "$src/helm" -n "$NS_OP" \
    --set "image.repository=${image%:*}" --set "image.tag=${image##*:}" \
    --set secureMetrics=false --wait --timeout 5m >/dev/null
  k -n "$NS_OP" rollout restart deployment >/dev/null
  k -n "$NS_OP" rollout status deployment --timeout 5m
}

step_seed() { "$QA_DIR/seed.sh"; }
step_gitops() { "$QA_DIR/gitops.sh"; }

step_argo() {
  log "Argo CD"
  h upgrade --install argocd argo/argo-cd -n "$NS_ARGO" -f "$QA_DIR/values/argocd.yaml" --wait --timeout 10m >/dev/null
  local pass
  pass="$(k -n "$NS_ARGO" get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d)"
  state_put argocd-admin-password "$pass"
  local url="https://github.com/$GH_OWNER/$GITOPS_REPO.git"
  sed -e "s|__REPO_URL__|$url|" -e "s|__BRANCH__|$GITOPS_BRANCH|" -e "s|__NS__|$NS_CR|" \
    "$QA_DIR/manifests/argocd-app.yaml" | k apply -f - >/dev/null
  echo "Argo CD at $ARGO_URL (admin, password in .state/argocd-admin-password); app portal-qa -> $url"
}

steps=("$@")
[[ ${#steps[@]} -gt 0 ]] || steps=("${ALL_STEPS[@]}")
for s in "${steps[@]}"; do
  declare -F "step_$s" >/dev/null || die "unknown step '$s' (steps: ${ALL_STEPS[*]})"
  "step_$s"
done
[[ " ${steps[*]} " == *" argo "* ]] && "$QA_DIR/status.sh" || true
