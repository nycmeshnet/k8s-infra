# Deploying on Kube

## Secrets

Garage's secrets live in OpenBao (`bao.mesh.nycmesh.net`), not in git and not in
Kubernetes Secrets. The OpenBao agent injector already running in the cluster
(`openbao/openbao-agent-injector`) renders each secret into an ephemeral volume
at `/vault/secrets/<name>` before garage starts, and garage reads them through
its `GARAGE_*_FILE` flags. The non-secret `garage.toml` stays in the chart.

One-time bootstrap (needs an OpenBao token that can write secrets/policies/auth):

```
BAO_ADDR=https://bao.mesh.nycmesh.net BAO_TOKEN=<token> \
  ../../scripts/openbao_bootstrap_garage.sh prod3
```

That creates `kv/prod3/garage` (`rpc_secret`, `admin_token`, `metrics_token`),
a `prod3-garage` policy, enables/sets `auth/kubernetes`, and creates an
`auth/kubernetes/role/prod3-garage` role bound to the `garage` service account in
the `garage` namespace. OpenBao's admin-side OIDC mapping is bootstrapped by
`scripts/openbao_bootstrap_oidc.sh` (Keycloak group `openbao-admin` == root).

Deploy (no secret files needed):

```
helm --namespace garage upgrade --install garage -f garage/values-prod3.yaml garage
```

Verify injection worked:

```
kubectl -n garage exec garage-0 -- sh -c 'cat /etc/garage.toml'
kubectl -n garage get pod garage-0 -o jsonpath='{.spec.containers[*].name}'
```

Notes:

- `helm install` fails closed if OpenBao is unreachable or the role/policy is
  wrong: the agent init container errors and the garage container never starts.
  Injection errors are reported on the pod / replicaset (`kubectl describe`).
- You cannot reference the injector's volume in the manifest — the webhook adds
  it to the pod at admission time, so `kubectl`/helm validation rejects a
  volumeMount for a volume that does not exist yet. Mounting config files from
  the injected volume must go through the injector's own `secret-volume-path`.
- The sidecar re-renders the file periodically, but garage only reads its config
  at startup. After changing a secret, restart the pod:
  `kubectl -n garage rollout restart statefulset/garage`.
- Rotating `rpc_secret` invalidates existing garage credentials — do it
  deliberately.

### Garage/longhorn troubleshooting

Access the longhorn frontend:
```
prod1 -n longhorn-system port-forward service/longhorn-frontend 8080:80
```
