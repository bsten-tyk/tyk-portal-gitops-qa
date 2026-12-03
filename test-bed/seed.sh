#!/usr/bin/env bash
# Creates "customer" content by hand, through the Dashboard and Portal admin APIs and without
# the operator, so tests can show the operator working next to it and taking parts of it over.
# Safe to rerun: objects are found by name and created only when missing. IDs go to
# .state/seed.env, which gitops.sh reads.
set -euo pipefail
set +x
source "$(dirname "$0")/lib.sh"

dash_creds
log "seed: Dashboard API and policies tagged 'handmade'"

api_id="$(dash_api GET '/api/apis?p=-1' | jq -r '.apis[]? | select(.api_definition.name=="handmade-httpbin") | .api_definition.api_id' | head -1)"
if [[ -z "$api_id" ]]; then
  body="$(jq -n --arg org "$DASH_ORG" '{api_definition: {
    name: "handmade-httpbin", slug: "handmade-httpbin", org_id: $org, active: true,
    use_keyless: false, use_standard_auth: true,
    auth: {auth_header_name: "Authorization"},
    proxy: {listen_path: "/handmade-httpbin/", target_url: "http://httpbin.org", strip_listen_path: true},
    version_data: {not_versioned: true, versions: {Default: {name: "Default", use_extended_paths: true}}}
  }}')"
  dash_api POST /api/apis "$body" >/dev/null
  api_id="$(dash_api GET '/api/apis?p=-1' | jq -r '.apis[]? | select(.api_definition.name=="handmade-httpbin") | .api_definition.api_id' | head -1)"
fi
[[ -n "$api_id" ]] || die "could not create the Dashboard API"

policy() { # name, json partitions+limits fragment
  local id
  id="$(dash_api GET '/api/portal/policies?p=-1' | jq -r --arg n "$1" '.Data[]? | select(.name==$n) | ._id' | head -1)"
  if [[ -z "$id" ]]; then
    dash_api POST /api/portal/policies "$(jq -n --arg n "$1" --arg org "$DASH_ORG" --argjson extra "$2" \
      '{name: $n, org_id: $org, active: true, state: "active", tags: ["handmade"],
        rate: -1, per: -1, quota_max: -1, quota_renewal_rate: -1, access_rights: {}} + $extra')" >/dev/null
  fi
}
policy "Handmade Product" "$(jq -n --arg id "$api_id" '{partitions: {acl: true, quota: false, rate_limit: false},
  access_rights: {($id): {api_id: $id, api_name: "handmade-httpbin", versions: ["Default"]}}}')"
policy "Handmade Plan" '{"partitions": {"acl": false, "quota": true, "rate_limit": true}, "rate": 50, "per": 60, "quota_max": 1000, "quota_renewal_rate": 3600}'

log "seed: Portal provider 'Handmade Dashboard'"
find_by_name() { jq -r --arg n "$1" '(if type=="array" then . else (.data // .Data // []) end)[] | select(.Name==$n) | .'"$2" | head -1; }

prov_id="$(portal_api GET '/providers?per_page=100' | find_by_name "Handmade Dashboard" ID)"
if [[ -z "$prov_id" ]]; then
  meta="$(jq -n --arg url "$DASH_INCLUSTER" --arg key "$DASH_KEY" --arg org "$DASH_ORG" \
    '{URL: $url, Secret: $key, OrgID: $org, Gateway: "", PoliciesTags: ["handmade"], InsecureSkipVerify: false}' | jq -c .)"
  portal_api POST /providers "$(jq -n --arg m "$meta" '{Name: "Handmade Dashboard", Type: "tyk-pro", Configuration: {MetaData: $m}}')" >/dev/null
  prov_id="$(portal_api GET '/providers?per_page=100' | find_by_name "Handmade Dashboard" ID)"
fi
[[ -n "$prov_id" ]] || die "could not create the handmade provider"
portal_api PUT "/providers/$prov_id/synchronize" >/dev/null || true

product_cid=""
for _ in $(seq 30); do
  product_cid="$(portal_api GET '/products?per_page=100' | find_by_name "Handmade Product" CID)"
  [[ -n "$product_cid" ]] && break
  sleep 2
done
plan_cid="$(portal_api GET '/plans?per_page=100' | find_by_name "Handmade Plan" CID)"
[[ -n "$product_cid" && -n "$plan_cid" ]] || die "provider sync did not import 'Handmade Product' and 'Handmade Plan'"

log "seed: organisations, team, developer, catalogue"
org() { # name [cid]
  local cid
  cid="$(portal_api GET '/organisations?per_page=100' | find_by_name "$1" CID)"
  if [[ -z "$cid" ]]; then
    if [[ -n "${2:-}" ]]; then
      portal_api POST /organisations "$(jq -n --arg n "$1" --arg c "$2" '{Name: $n, CID: $c}')" >/dev/null
    else
      portal_api POST /organisations "$(jq -n --arg n "$1" '{Name: $n}')" >/dev/null
    fi
    cid="$(portal_api GET '/organisations?per_page=100' | find_by_name "$1" CID)"
  fi
  printf '%s' "$cid"
}
org_cid="$(org "Handmade Org")"
org_id="$(portal_api GET '/organisations?per_page=100' | find_by_name "Handmade Org" ID)"
# a record at the custom id a CR in git will have: the operator takes it over (decision 0019)
takeover_cid="$(org "Takeover Org (handmade name)" "$(encode_ns "$NS_CR/takeover-org")")"
# same name as a CR in scenarios/: that CR must report the 422 "already registered"
org "Conflict Corp" >/dev/null

team_cid="$(portal_api GET "/organisations/$org_cid/teams?per_page=100" | find_by_name "Handmade Team" CID)"
if [[ -z "$team_cid" ]]; then
  portal_api POST "/organisations/$org_cid/teams" '{"Name":"Handmade Team"}' >/dev/null
  team_cid="$(portal_api GET "/organisations/$org_cid/teams?per_page=100" | find_by_name "Handmade Team" CID)"
fi

if ! portal_api GET '/users?per_page=100' | jq -e '.[]? | select(.Email=="dev@handmade.example")' >/dev/null; then
  portal_api POST /users "$(jq -n --argjson o "$org_id" '{Email: "dev@handmade.example", First: "Hand", Last: "Made",
    Role: "consumer-team-member", OrganisationID: $o, Active: true, Provider: "password"}')" >/dev/null || true
fi

if ! portal_api GET '/v2/catalogues?per_page=100' | find_by_name "Handmade Catalogue" CID | grep -q .; then
  portal_api POST /v2/catalogues "$(jq -n --arg p "$product_cid" --arg pl "$plan_cid" --arg o "$org_cid" --arg t "$team_cid" \
    '{CID: "handmade-catalogue", Name: "Handmade Catalogue", NameWithSlug: "handmade-catalogue", VisibilityStatus: "Private",
      Products: [$p], Plans: [$pl], Organisations: [$o], Teams: [$t]}')" >/dev/null
fi

umask 077
cat >"$STATE/seed.env" <<EOF
HANDMADE_API_ID=$api_id
HANDMADE_PROVIDER_ID=$prov_id
HANDMADE_PRODUCT_CID=$product_cid
HANDMADE_PLAN_CID=$plan_cid
HANDMADE_ORG_CID=$org_cid
HANDMADE_TEAM_CID=$team_cid
TAKEOVER_ORG_CID=$takeover_cid
DASH_ORG=$DASH_ORG
EOF
cat "$STATE/seed.env"
