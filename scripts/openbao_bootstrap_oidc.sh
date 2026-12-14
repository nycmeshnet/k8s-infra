#!/usr/bin/env bash
# Reproducible bootstrap of OpenBao's Keycloak/OIDC auth on prod3.
#
# Effect: members of the Keycloak group "openbao-admin" get root-equivalent
# access; everyone else in the realm is denied.
#
# Env:
#   BAO_ADDR               default https://bao.mesh.nycmesh.net
#   BAO_TOKEN              token with write on auth/oidc/* and sys/policies/acl/*
#   BAO_OIDC_DISCOVERY_URL default https://keycloak.nycmesh.net/realms/nycmesh
#   BAO_OIDC_CLIENT_ID     default bao
#   BAO_OIDC_CLIENT_SECRET required (Keycloak client secret for that client)
#   OPENBAO_ADMIN_GROUP    default openbao-admin
#
# Idempotent: safe to re-run.
#
# Gotchas this script encodes (all verified against OpenBao 2.7.2):
#  - auth/oidc/config is a REPLACE, not a merge. Any write must include
#    oidc_discovery_url (+ the client id/secret) or those fields are cleared.
#  - OIDC/JWT roles have NO `bound_groups` parameter; it is silently ignored.
#    Group enforcement has to use bound_claims.
#  - `bao write key=value` cannot pass maps, so bound_claims is sent as JSON.
#  - The built-in `root` policy cannot be attached to an identity group, so an
#    explicit policy is used.
#  - Identity group aliases can only be created on `type = external` groups.

set -euo pipefail

BAO_ADDR="${BAO_ADDR:-https://bao.mesh.nycmesh.net}"
BAO_OIDC_DISCOVERY_URL="${BAO_OIDC_DISCOVERY_URL:-https://keycloak.nycmesh.net/realms/nycmesh}"
BAO_OIDC_CLIENT_ID="${BAO_OIDC_CLIENT_ID:-bao}"
BAO_OIDC_CLIENT_SECRET="${BAO_OIDC_CLIENT_SECRET:?set BAO_OIDC_CLIENT_SECRET to the Keycloak client secret}"
GROUP="${OPENBAO_ADMIN_GROUP:-openbao-admin}"

if [[ -z "${BAO_TOKEN:-}" ]]; then
  echo "BAO_TOKEN is required (root token, or one with auth/oidc/* + sys/policies/acl/* write)" >&2
  exit 1
fi

api() { # api METHOD PATH JSON  -> prints response body, errors to stderr
  resp=$(curl -sS -X "$1" "$BAO_ADDR/v1$2" -H "X-Vault-Token: $BAO_TOKEN" -d "$3")
  err=$(printf '%s' "$resp" | jq -r '.errors // empty')
  if [[ -n "$err" && "$err" != "null" ]]; then
    echo "   ERROR: $err" >&2
  fi
  printf '%s' "$resp"
}

echo "== policy: $GROUP (root-equivalent; root cannot be used on identity groups)"
api PUT "/sys/policies/acl/$GROUP" '{
  "policy": "path \"*\"\n{\n    capabilities = [\"create\", \"read\", \"update\", \"patch\", \"delete\", \"list\"]\n}\n"
}'

echo "== OIDC config (write is a full replace - every field must be present)"
api POST "/auth/oidc/config" "{
  \"oidc_discovery_url\": \"${BAO_OIDC_DISCOVERY_URL}\",
  \"oidc_client_id\": \"${BAO_OIDC_CLIENT_ID}\",
  \"oidc_client_secret\": \"${BAO_OIDC_CLIENT_SECRET}\",
  \"default_role\": \"${GROUP}\"
}"

ACCESSOR=$(curl -sS "$BAO_ADDR/v1/sys/auth" -H "X-Vault-Token: $BAO_TOKEN" \
  | jq -r '.data | to_entries[] | select(.key | startswith("oidc")) | .value.accessor')
if [[ -z "$ACCESSOR" || "$ACCESSOR" == "null" ]]; then
  echo "oidc auth method is not mounted; run: bao auth enable oidc" >&2
  exit 1
fi

echo "== OIDC role: $GROUP  (accessor $ACCESSOR)"
api PUT "/auth/oidc/role/$GROUP" "{
  \"role_type\": \"oidc\",
  \"user_claim\": \"sub\",
  \"groups_claim\": \"groups\",
  \"bound_claims\": {\"groups\": [\"${GROUP}\"]},
  \"bound_claims_type\": \"string\",
  \"policies\": [\"${GROUP}\", \"default\"],
  \"oidc_scopes\": \"profile,email\",
  \"token_ttl\": \"1h\",
  \"token_explicit_max_ttl\": \"2h\",
  \"allowed_redirect_uris\": [
    \"https://bao.mesh.nycmesh.net/v1/auth/oidc/callback\",
    \"https://bao.mesh.nycmesh.net/ui/vault/auth/oidc/oidc/callback\",
    \"http://localhost:8250/oidc/callback\"
  ]
}"

echo "== identity group $GROUP (external, so the OIDC mount can alias it)"
GID=$(curl -sS "$BAO_ADDR/v1/identity/group/name/$GROUP" -H "X-Vault-Token: $BAO_TOKEN" | jq -r '.data.id // empty')
GTYPE=$(curl -sS "$BAO_ADDR/v1/identity/group/name/$GROUP" -H "X-Vault-Token: $BAO_TOKEN" | jq -r '.data.type // empty')

if [[ -z "$GID" ]]; then
  GID=$(api POST "/identity/group" "{\"name\": \"${GROUP}\", \"type\": \"external\", \"policies\": [\"${GROUP}\"]}" | jq -r '.data.id')
  echo "   created group $GROUP (id $GID)"
elif [[ "$GTYPE" != "external" ]]; then
  echo "   group $GROUP is type $GTYPE; type cannot be changed, deleting and recreating as external"
  api DELETE "/identity/group/name/$GROUP" '{}'
  GID=$(api POST "/identity/group" "{\"name\": \"${GROUP}\", \"type\": \"external\", \"policies\": [\"${GROUP}\"]}" | jq -r '.data.id')
  echo "   recreated group $GROUP (id $GID)"
else
  api PUT "/identity/group/name/$GROUP" "{\"policies\": [\"${GROUP}\"]}"
  echo "   group $GROUP already exists (id $GID)"
fi

HAS_ALIAS=$(curl -sS "$BAO_ADDR/v1/identity/group/name/$GROUP" -H "X-Vault-Token: $BAO_TOKEN" | jq -r '.data.alias.name // empty')
if [[ -z "$HAS_ALIAS" ]]; then
  api POST "/identity/group-alias" "{\"canonical_id\": \"$GID\", \"mount_accessor\": \"$ACCESSOR\", \"name\": \"${GROUP}\"}" >/dev/null
  echo "   alias $GROUP -> $ACCESSOR created"
else
  echo "   alias $GROUP already present on $ACCESSOR"
fi

# The old catch-all role lets any realm user get the legacy 'admin' policy by
# asking for it explicitly. Remove it once openbao-admin is the default.
if bao list auth/oidc/role 2>/dev/null | grep -q '^admin-sso$'; then
  echo "== deleting legacy role admin-sso"
  bao delete auth/oidc/role/admin-sso
fi

echo
echo "== verify"
bao read auth/oidc/config
bao read "auth/oidc/role/$GROUP"
bao read "identity/group/name/$GROUP"

cat <<EOF

Test with a Keycloak account that is NOT in the ${GROUP} group:
  bao login -method=oidc
should fail with: claim "groups" does not match any associated bound claim values

Test with a member:
  bao login -method=oidc
  bao token lookup   # policies should include ${GROUP}
EOF
