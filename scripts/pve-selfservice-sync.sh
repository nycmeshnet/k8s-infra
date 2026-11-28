#!/usr/bin/env bash
# pve-selfservice-sync.sh
# Give every member of a Keycloak-synced PVE group their OWN pool and the
# rights to create/edit VMs inside it. Idempotent; run as root on the PVE node.
#
# Keycloak group "pve-user"  ->  PVE group "pve-user-keycloak"  (synced at login)
# user willard.nilges@keycloak -> pool "pool-willard.nilges", ACL on /pool/pool-willard.nilges
set -euo pipefail

GROUP=${GROUP:-pve-user-keycloak}
ROLE=${ROLE:-PVEUser}
STORAGE=${STORAGE:-local}
TEMPLATE_POOL=${TEMPLATE_POOL:-poolTemplates}
TEMPLATES=${TEMPLATES:-5000,5001,5002,5003}

PRIVS="VM.Allocate VM.Audit VM.Backup VM.Clone VM.Config.CDROM VM.Config.CPU
VM.Config.Cloudinit VM.Config.Disk VM.Config.HWType VM.Config.Memory
VM.Config.Network VM.Config.Options VM.Console VM.Monitor VM.PowerMgmt
VM.Snapshot VM.Snapshot.Rollback Pool.Audit Pool.Allocate
Datastore.Audit Datastore.AllocateSpace"

# 1. custom role
pveum role add "$ROLE" -privs "$PRIVS" 2>/dev/null || pveum role modify "$ROLE" -privs "$PRIVS"

# 2. shared grants: templates to clone from, storage to allocate disks on
pveum pool add "$TEMPLATE_POOL" 2>/dev/null || true
pveum pool modify "$TEMPLATE_POOL" --vms "$TEMPLATES" --allow-move 1
pveum acl modify "/pool/$TEMPLATE_POOL" --groups "$GROUP" --roles "$ROLE"
pveum acl modify "/storage/$STORAGE"    --groups "$GROUP" --roles "$ROLE"

# 3. one pool per member. PVE stores group membership in /etc/pve/user.cfg as
#   "group:<name>:<user1>,<user2>::<comment>" - no jq/python needed.
members=$(awk -v g="$GROUP" -F: '$1 == "group" && $2 == g { print $3 }' /etc/pve/user.cfg)

IFS=',' read -ra users <<< "$members"
for user in "${users[@]}"; do
  [ -z "$user" ] && continue
  pool="pool-${user%%@*}"          # willard.nilges@keycloak -> pool-willard.nilges
  pveum pool add "$pool" --comment "self-service: $user" 2>/dev/null || true
  pveum acl modify "/pool/$pool" --users "$user" --roles "$ROLE"
  echo "$user -> $pool"
done
