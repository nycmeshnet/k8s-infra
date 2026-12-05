#!/usr/bin/env bash
# Bootstrap shared by every step of .woodpecker/deploy_helm_charts.yaml
#
# debian:trixie-slim does not ship helm or kubectl, and every Woodpecker step
# runs in a fresh container, so each step re-bootstraps itself here.
#
# Required env (injected by the workflow from Woodpecker secrets):
#   KUBECONFIG_YAML  - raw kubeconfig text for the target cluster
set -euo pipefail

apt-get update -qq
apt-get install -y -qq --no-install-recommends curl ca-certificates tar kubectl

# get-helm-3 verifies the upstream checksum, which a bare tarball download does not
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash

# Helm repos used by the charts under ./helm
helm repo add openbao https://openbao.github.io/openbao-helm >/dev/null
helm repo add cnpg https://cloudnative-pg.github.io/charts >/dev/null
helm repo update >/dev/null

if [[ -z "${KUBECONFIG_YAML:-}" ]]; then
  echo "KUBECONFIG_YAML is empty - is the ${ENV:-<env>}-KUBECONFIG secret set?" >&2
  exit 1
fi

printf '%s\n' "$KUBECONFIG_YAML" > kubeconfig.yaml
chmod 600 kubeconfig.yaml

helm version
kubectl version --client
