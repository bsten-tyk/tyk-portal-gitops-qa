# tyk-portal-gitops-qa

Dummy GitOps repository for testing Tyk Operator's Developer Portal CRDs with Argo CD.
Test data only. Argo CD syncs `portal/` into namespace `portal-qa`.

- `portal/`: what Argo CD applies. Edit, commit and push to drive the operator.
- `scenarios/`: manifests for one-off tests. Move a file into `portal/` to run it.
- `test-bed/`: scripts that build the kind test bed and create your own copy of this repo. To run it yourself, start at `test-bed/README.md`.

Secrets are not in git. The test bed creates `portal-conn` (OperatorContext credentials) and
`dashboard-key` (the provider's Dashboard key) in the namespace.
