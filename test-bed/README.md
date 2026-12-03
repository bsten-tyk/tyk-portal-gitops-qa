# Portal CRDs through GitOps: test bed

Tyk Operator (`feat/TT-18389/add-portal-crds`) against Portal master, on kind, with Argo CD
syncing Portal CRs from https://github.com/bsten-tyk/tyk-portal-gitops-qa.

## Run

```
./up.sh                 # all steps: cluster images infra stack portal operator seed gitops argo
./up.sh images operator # rebuild after new commits on the branch, then roll the operator
./up.sh images portal   # same for Portal master
./status.sh             # endpoints, Argo app, CR Ready conditions, Portal objects
./down.sh               # delete the cluster and .state (repo and images stay)
```

Licence: `TYK_DB_LICENSEKEY` from the environment or `../kyt/.env`; the Portal and the operator
use the same key. Override with `PORTAL_LICENSEKEY` or `TYK_OPERATOR_LICENSEKEY`.
Refs: `OPERATOR_REF` (default `origin/feat/TT-18389/add-portal-crds`), `PORTAL_REF`
(default `origin/master`), `TYK_VERSION` (default `v5.14.0`).

## What runs

| Piece | Where | Notes |
|---|---|---|
| Dashboard, Gateway v5.14.0 | ns `tyk`, chart `tyk-stack` 5.5.0 | Postgres storage, pump off |
| Portal | ns `tyk`, chart `tyk-dev-portal` 5.5.0 | image built from master, Postgres db `portal`, `TYK_PORTAL_ENABLEIDPREGISTRY=true` |
| Operator | ns `tyk-operator-system`, branch `helm/` | image built from the branch head |
| Argo CD | ns `argocd` | app `portal-qa` syncs `portal/` into ns `portal-qa`, prune and selfHeal on, health from `Ready` |
| Postgres, Redis | ns `tyk` | test data only |

Host ports: Dashboard 13000, Portal 13001, Gateway 18080, Argo CD 18081, Postgres 15432.
Passwords and the Portal token are in `.state/` (mode 700). `.work/` holds the operator worktree,
the Portal source export and the GitOps clone (`.work/gitops`).

## Handmade content (seed.sh)

Created through the admin APIs, without the operator. IDs in `.state/seed.env`.

| Object | Why |
|---|---|
| Dashboard API `handmade-httpbin`, policies "Handmade Product" and "Handmade Plan" (tag `handmade`) | imported by the handmade provider's sync |
| Provider "Handmade Dashboard" (id 1) | product `httpbin-on-handmade-provider` uses it through `providerID` |
| Organisation "Handmade Org", team "Handmade Team", developer `dev@handmade.example` | team `handmade-org-gitops-team` joins it through `organisationID` |
| Catalogue "Handmade Catalogue" (CID `handmade-catalogue`) | must keep its links while the operator writes its own catalogues |
| Organisation at `EncodeNS(portal-qa/takeover-org)`, "Takeover Org (handmade name)" | CR `takeover-org` takes it over and renames it |
| Organisation "Conflict Corp" | `scenarios/conflict-org.yaml` must fail with 422 "already registered" |

## Manual test ideas

Drive every change through the clone: edit, `git commit`, `git push`. Argo polls every 60s, or
run `kubectl -n argocd annotate application portal-qa argocd.argoproj.io/refresh=hard --overwrite`.

- Edit `displayName`, plan limits or catalogue audience; check the Portal and that nothing else changes.
- Change an immutable field (`policiesTags`, `isDocumentationOnly`, `providerRef`): Argo sync must fail with the CEL message.
- Delete a file: prune removes the CR, the finalizer deletes the Portal record. Order across kinds (catalogue before team before organisation).
- Edit a managed object in the Portal UI: the operator puts it back at the next resync (`portal.resyncInterval`).
- Edit a CR with kubectl: Argo selfHeal puts it back.
- Move `scenarios/*.yaml` into `portal/`: the conflict case and the no-match-by-name case.
- Check the handmade objects after each step: `./status.sh`, and `GET /portal-api/v2/catalogues/handmade-catalogue`.
- Turn off the IdP registry (`TYK_PORTAL_ENABLEIDPREGISTRY=false` in `values/portal.yaml`, `./up.sh portal`): every Portal CR goes `Ready=False IdPRegistryDisabled`.

## Known

- `TykOasApiDefinition` resolves a `contextRef` without namespace to `default`, unlike the Portal
  kinds (own namespace). The repo sets the namespace on it.
