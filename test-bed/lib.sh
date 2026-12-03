# shared settings and helpers; sourced by the step scripts.
# never enable `set -x`: helpers handle the licence and tokens.

QA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
W1="$(cd "$QA_DIR/.." && pwd)"

CLUSTER="${CLUSTER:-portal-gitops-qa}"
KCTX="kind-$CLUSTER"

OPERATOR_REPO="${OPERATOR_REPO:-$W1/tyk-operator-internal}"
OPERATOR_REF="${OPERATOR_REF:-origin/feat/TT-18389/add-portal-crds}"
PORTAL_REPO="${PORTAL_REPO:-$W1/portal}"
PORTAL_REF="${PORTAL_REF:-origin/master}"

TYK_VERSION="${TYK_VERSION:-v5.14.0}"
TYK_STACK_CHART_VERSION="${TYK_STACK_CHART_VERSION:-5.5.0}"
PORTAL_CHART_VERSION="${PORTAL_CHART_VERSION:-5.5.0}"
GO_IMAGE="${GO_IMAGE:-golang:1.26-trixie}"

# owner of the GitOps repo; defaults to the gh account that is logged in
GH_OWNER="${GH_OWNER:-$(cd / && gh api user --jq .login 2>/dev/null || true)}"
[[ -n "$GH_OWNER" ]] || { echo "error: set GH_OWNER or log in with gh" >&2; exit 1; }
GITOPS_REPO="${GITOPS_REPO:-tyk-portal-gitops-qa}"
GITOPS_BRANCH="${GITOPS_BRANCH:-main}"

NS_TYK=tyk
NS_OP=tyk-operator-system
NS_ARGO=argocd
NS_CR="${NS_CR:-portal-qa}"

# host ports, mapped into kind through NodePorts (see kind.yaml)
DASH_URL=http://localhost:13000
PORTAL_URL=http://localhost:13001
GW_URL=http://localhost:18080
ARGO_URL=http://localhost:18081

DASH_SVC=dashboard-svc-tyk-stack-tyk-dashboard
GW_SVC=gateway-svc-tyk-stack-tyk-gateway
PORTAL_SVC=dev-portal-svc-portal-tyk-dev-portal
PORTAL_STS=portal-portal-tyk-dev-portal
DASH_INCLUSTER="http://$DASH_SVC.$NS_TYK.svc:3000"
PORTAL_INCLUSTER="http://$PORTAL_SVC.$NS_TYK.svc:3001/portal-api"

STATE="$QA_DIR/.state"
WORK="$QA_DIR/.work"
mkdir -p "$STATE" "$WORK"
chmod 700 "$STATE"

k() { kubectl --context "$KCTX" "$@"; }
h() { helm --kube-context "$KCTX" "$@"; }
log() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

state_get() { [[ -f "$STATE/$1" ]] && cat "$STATE/$1"; }
state_put() { umask 077; printf '%s' "$2" >"$STATE/$1"; }

# licence: TYK_DB_LICENSEKEY from the environment, else from kyt/.env. The Portal takes the same key.
load_licence() {
  if [[ -z "${TYK_DB_LICENSEKEY:-}" && -f "$W1/kyt/.env" ]]; then
    TYK_DB_LICENSEKEY="$(sed -n 's/^TYK_DB_LICENSEKEY=//p' "$W1/kyt/.env" | head -1 | sed -e 's/^"//' -e 's/"$//')"
  fi
  [[ -n "${TYK_DB_LICENSEKEY:-}" ]] || die "set TYK_DB_LICENSEKEY (or add it to $W1/kyt/.env)"
  PORTAL_LICENSEKEY="${PORTAL_LICENSEKEY:-$TYK_DB_LICENSEKEY}"
}

# json-quote stdin, for writing secrets into values files on stdin
jq_str() { python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))'; }

wait_http() { # url, tries
  local i
  for ((i = 0; i < ${2:-90}; i++)); do
    curl -s -o /dev/null -m 3 "$1" && return 0
    sleep 2
  done
  die "no answer from $1"
}

# Portal admin api. Token stays in a file and goes to curl through a config on stdin.
portal_api() { # method path [json body]
  local method=$1 path=$2 body=${3:-}
  local token
  token="$(state_get portal-token)" || die "no Portal token; run ./up.sh portal"
  {
    printf 'header = "Authorization: %s"\n' "$token"
  } | if [[ -n "$body" ]]; then
    curl -sS -m 120 -X "$method" -K - -H 'Content-Type: application/json' --data-binary "$body" "$PORTAL_URL/portal-api$path"
  else
    curl -sS -m 120 -X "$method" -K - "$PORTAL_URL/portal-api$path"
  fi
}

dash_creds() {
  DASH_KEY="$(k -n "$NS_TYK" get secret tyk-operator-conf -o jsonpath='{.data.TYK_AUTH}' | base64 -d)"
  DASH_ORG="$(k -n "$NS_TYK" get secret tyk-operator-conf -o jsonpath='{.data.TYK_ORG}' | base64 -d)"
  [[ -n "$DASH_KEY" && -n "$DASH_ORG" ]] || die "Dashboard bootstrap secret $NS_TYK/tyk-operator-conf is missing"
}

dash_api() { # method path [json body]
  local method=$1 path=$2 body=${3:-}
  printf 'header = "Authorization: %s"\n' "$DASH_KEY" | if [[ -n "$body" ]]; then
    curl -sS -m 60 -X "$method" -K - -H 'Content-Type: application/json' --data-binary "$body" "$DASH_URL$path"
  else
    curl -sS -m 60 -X "$method" -K - "$DASH_URL$path"
  fi
}

need_repo() { # dir, what
  [[ -d "$1/.git" || -f "$1/.git" ]] || die "$2 not found at $1; clone it there or set ${3}"
}

encode_ns() { printf '%s' "$1" | base64 | tr '+/' '-_' | tr -d '=\n'; }
