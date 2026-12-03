# Portal CRDs through GitOps: test bed

Stands up a local kind cluster to test Tyk Operator's Developer Portal CRDs (providers,
organisations, teams, products, plans, catalogues) managed through Argo CD:

- Tyk Dashboard and Gateway (v5.14.0 by default), on Postgres
- Developer Portal built from source (`master` by default), Client IdP Registry on
- Tyk Operator built from source (`feat/TT-18389/add-portal-crds` by default)
- Argo CD, syncing Portal CRs from a GitHub repo of your own
- Portal content created by hand, without the operator, to test the operator next to existing data

## Prerequisites

- Docker, kind, kubectl, Helm 4, Go 1.26 or later, jq, python3, openssl, zip
- `gh`, logged in. The GitOps repo is created under that account as a public repo.
- Read access to the private repos `TykTechnologies/tyk-operator-internal` and
  `TykTechnologies/portal`, and to the Portal's private Go modules (git over HTTPS or SSH, as
  `go mod download` uses it)
- A Tyk Dashboard licence. The Portal and the operator use the same key.
- Free host ports 13000, 13001, 18080, 18081, 15432

## Quick start

```
git clone https://github.com/bsten-tyk/tyk-portal-gitops-qa.git
git clone git@github.com:TykTechnologies/tyk-operator-internal.git
git clone git@github.com:TykTechnologies/portal.git

export TYK_DB_LICENSEKEY=...                     # Dashboard licence
export OPERATOR_REPO=$PWD/tyk-operator-internal
export PORTAL_REPO=$PWD/portal

./tyk-portal-gitops-qa/test-bed/up.sh            # the first run builds both images, so it takes a while
./tyk-portal-gitops-qa/test-bed/status.sh
```

`up.sh` creates `<your gh user>/tyk-portal-gitops-qa` on GitHub with Portal CRs rendered for
your cluster, and points Argo CD at it. You cannot use the repo this README is in: the CRs
in it carry IDs from another cluster, and you cannot push to it.

The scripts keep their state next to themselves: `.state/` (passwords, the Portal token, IDs
of the hand-made content; mode 700) and `.work/` (source exports, the operator worktree and
the clone of your GitOps repo). Both are ignored by git.

## Settings

All optional, as environment variables.

| Variable | Default | |
|---|---|---|
| `TYK_DB_LICENSEKEY` | read from `../kyt/.env` if present | Dashboard licence |
| `PORTAL_LICENSEKEY`, `TYK_OPERATOR_LICENSEKEY` | `TYK_DB_LICENSEKEY` | |
| `OPERATOR_REPO` | `../tyk-operator-internal` | local clone; the scripts fetch `OPERATOR_REF` into it |
| `OPERATOR_REF` | `origin/feat/TT-18389/add-portal-crds` | |
| `PORTAL_REPO` | `../portal` | local clone |
| `PORTAL_REF` | `origin/master` | |
| `TYK_VERSION` | `v5.14.0` | Dashboard and Gateway; the IdP registry needs 5.14 or later |
| `GH_OWNER` | the logged-in `gh` user | owner of the GitOps repo |
| `GITOPS_REPO` | `tyk-portal-gitops-qa` | |
| `CLUSTER` | `portal-gitops-qa` | kind cluster name |

`../` is the folder that holds `test-bed/`.

## Commands

```
./up.sh                    # every step: cluster images infra stack portal operator seed gitops argo
./up.sh images operator    # rebuild the operator after new commits, then roll it (also rebuilds the Portal if its ref moved)
./up.sh images portal      # same for the Portal
./status.sh                # endpoints, Argo CD app, CR Ready conditions, Portal objects
./gitops.sh --render       # re-render the template over your GitOps repo and push
./down.sh                  # delete the cluster and .state; the GitHub repo and images stay
```

Each step can be rerun.

## Endpoints

| | URL | Login |
|---|---|---|
| Dashboard | http://localhost:13000 | `admin@example.com`, `.state/dashboard-admin-password` |
| Portal | http://localhost:13001 (admin UI `/admin`) | `admin@example.com`, `.state/portal-admin-password` |
| Gateway | http://localhost:18080 | |
| Argo CD | http://localhost:18081 | `admin`, `.state/argocd-admin-password` |
| Postgres | localhost:15432 | `postgres`/`postgres`, databases `tyk_analytics` and `portal` |

## How the GitOps flow works

Argo CD application `portal-qa` syncs the `portal/` folder of your GitOps repo into namespace
`portal-qa`, with prune and self-heal on. Its health comes from each CR's `Ready` condition.
Folders other than `portal/` are not synced.

Edit the clone in `.work/gitops`, commit and push. Argo CD checks the repo about once a
minute; to sync at once:

```
kubectl --context kind-portal-gitops-qa -n argocd annotate application portal-qa argocd.argoproj.io/refresh=hard --overwrite
```

Credentials are not in git. The scripts create Secret `portal-conn` (for OperatorContext
`portal`) and Secret `dashboard-key` (for the provider) in the namespace.

## Hand-made content

`seed.sh` creates these through the Dashboard and Portal admin APIs, before Argo CD runs. IDs
are written to `.state/seed.env`.

| Object | Used to test |
|---|---|
| Dashboard API `handmade-httpbin`; policies "Handmade Product" and "Handmade Plan" tagged `handmade` | imported by the hand-made provider's sync |
| Provider "Handmade Dashboard" | product `httpbin-on-handmade-provider` uses it through `providerID` |
| Organisation "Handmade Org" with team "Handmade Team" and developer `dev@handmade.example` | team `handmade-org-gitops-team` joins it through `organisationID` |
| Catalogue "Handmade Catalogue" (custom ID `handmade-catalogue`) | must keep its links while the operator writes its own catalogues |
| Organisation at the custom ID of CR `takeover-org` | the operator takes it over and renames it |
| Organisation "Conflict Corp" | `scenarios/conflict-org.yaml` must fail with 422 "already registered" |

## Test ideas

- Change `displayName`, plan limits or a catalogue's audience; check the Portal, and that nothing else changed.
- Change an immutable field (`policiesTags`, `isDocumentationOnly`, `providerRef`): the Argo CD sync must fail with the validation message.
- Delete a file: Argo CD prunes the CR, and the operator deletes the Portal record.
- Edit a managed object in the Portal UI: the operator puts it back at the next resync.
- Edit a CR with kubectl: Argo CD self-heal puts it back.
- Move a file from `scenarios/` into `portal/` and push.
- After each step, check the hand-made objects are untouched (`./status.sh`).
- Set `TYK_PORTAL_ENABLEIDPREGISTRY` to `false` in `values/portal.yaml` and run `./up.sh portal`: every Portal CR should go `Ready=False` with reason `IdPRegistryDisabled`.

## Known issues

- `ApiDefinition` and `TykOasApiDefinition` read a `contextRef` without namespace as
  `default`, while the Portal kinds use their own namespace. The template sets the namespace
  on them.
- `seed.sh` does not report every failed Portal call; check `./status.sh` after it runs.
