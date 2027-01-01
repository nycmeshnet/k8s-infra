#!/usr/bin/env bash
# Bootstrap OpenBao so the garage helm chart can pull its secrets from OpenBao.
#
# Creates/updates:
#   kv/<cluster>/garage              KV v2 secret (rpc_secret, admin_token, metrics_token)
#   policy/<cluster>-garage         read-only policy on that path
#   auth/kubernetes/role/<cluster>-garage   role bound to the garage ServiceAccount
#
# Requires a token with permission to write secrets, policies and auth roles.
#
#   BAO_ADDR=https://bao.mesh.nycmesh.net BAO_TOKEN=<root> \
#     ./scripts/openbao_bootstrap_garage.sh prod3
#
# Re-running is safe: existing secret values are left alone unless --force.

set -euo pipefail

# openssl is not everywhere (CI images, some Nix setups); /dev/urandom works
# for the byte lengths garage wants.
rand_hex32() {
  if command -v openssl >/dev/null 2>&1; then openssl rand -hex 32
  else head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'
  fi
}
rand_base64_32() {
  if command -v openssl >/dev/null 2>&1; then openssl rand -base64 32
  else head -c 32 /dev/urandom | base64 | tr -d '\n'
  fi
}

CLUSTER="${1:-prod3}"
BAO_ADDR="${BAO_ADDR:-https://bao.mesh.nycmesh.net}"
export BAO_ADDR

FORCE=0
for arg in "$@"; do
  [[ "$arg" == "--force" ]] && FORCE=1
done

ROLE="${CLUSTER}-garage"
KV_MOUNT="kv"
KV_PATH="${CLUSTER}/garage"

echo "== OpenBao at ${BAO_ADDR}"
bao status | sed -n '1,6p'

if ! bao kv get -mount="$KV_MOUNT" "$KV_PATH" >/dev/null 2>&1; then
  echo "== ${KV_PATH} not found, generating secrets"
  bao kv put -mount="$KV_MOUNT" "$KV_PATH" \
    rpc_secret="$(rand_hex32)" \
    admin_token="$(rand_base64_32)" \
    metrics_token="$(rand_base64_32)"
elif [[ "$FORCE" == 1 ]]; then
  echo "== ${KV_PATH} already exists; --force given, regenerating secrets"
  echo "   (rotating rpc_secret invalidates existing garage credentials, and"
  echo "    garage only reads its config at startup, so restart the pod after)"
  bao kv put -mount="$KV_MOUNT" "$KV_PATH" \
    rpc_secret="$(rand_hex32)" \
    admin_token="$(rand_base64_32)" \
    metrics_token="$(rand_base64_32)"
else
  echo "== ${KV_PATH} already exists, leaving values untouched (use --force to rotate)"
fi

echo "== policy ${ROLE}"
bao policy write "$ROLE" - <<EOF
path "${KV_MOUNT}/data/${KV_PATH}"
{
    capabilities = ["read"]
}

path "${KV_MOUNT}/metadata/${KV_PATH}"
{
    capabilities = ["read"]
}
EOF

# Kubernetes auth has to exist for the injector to work, and its config must be
# written from inside the openbao pod so the pod's own service account is used
# as the TokenReview reviewer (no long-lived reviewer JWT to store).
if ! bao read auth/kubernetes/config >/dev/null 2>&1; then
  echo "== enabling kubernetes auth via the openbao pod"
  bao auth enable kubernetes
  kubectl --context "${KUBE_CONTEXT:-prod3}" exec -n openbao openbao-0 -- /bin/sh -c \
    "BAO_TOKEN='$BAO_TOKEN' bao write auth/kubernetes/config kubernetes_host=\"https://\$KUBERNETES_SERVICE_HOST:\$KUBERNETES_SERVICE_PORT\""
fi

echo "== kubernetes auth role ${ROLE} (bound to service account 'garage' in namespace 'garage')"
bao write "auth/kubernetes/role/${ROLE}" \
  bound_service_account_names=garage \
  bound_service_account_namespaces=garage \
  policies="$ROLE" \
  ttl=1h

echo "== verify"
if command -v jq >/dev/null 2>&1; then
  bao kv get -format=json -mount="$KV_MOUNT" "$KV_PATH" | jq -r '.data.data | keys[]'
else
  bao kv get -mount="$KV_MOUNT" "$KV_PATH" | sed -n '/Data/,$p'
fi
bao policy read "$ROLE"
bao read "auth/kubernetes/role/${ROLE}"

cat <<EOF

Next: helm --namespace garage upgrade --install garage garage
Then: kubectl -n garage exec garage-0 -- cat /etc/garage.toml
EOF
