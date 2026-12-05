# Proxmox (PVE 8.4, jon.mesh.nycmesh.net) + Keycloak

Keycloak groups -> PVE groups -> PVE roles. PVE appends `-<realm>` to every OIDC group name,
so Keycloak `pve-admin` becomes PVE group `pve-admin-keycloak`.

## One-time setup

Keycloak (realm `nycmesh`, client `jon`): create a **flat** group (no spaces, no nesting —
nested groups become `parent/child` and PVE silently skips them; allowed chars `[A-Za-z0-9._-]`),
then Client -> Advanced -> **Token Claims -> Groups** = on.

Proxmox:

```bash
ssh root@jon.mesh.nycmesh.net 'pveum realm add keycloak --type openid \
  --issuer-url https://keycloak.nycmesh.net/realms/nycmesh \
  --client-id jon --client-key "<secret>" \
  --username-claim username --autocreate 1 \
  --groups-claim groups --groups-autocreate 1'
```

Grant a role to a synced group:

```bash
ssh root@jon.mesh.nycmesh.net 'pveum group add pve-admin-keycloak --comment "Keycloak: pve-admin"; \
  pveum acl modify / --groups pve-admin-keycloak --roles PVEAdmin'
```

Roles must be attached to the **PVE** group before the user ever logs in —
`--groups-autocreate` creates the group on first login but an ACL on a non-existent group
fails, so pre-create it.

## Day-to-day oneliners

```bash
# who is in which synced group
ssh root@jon.mesh.nycmesh.net 'pveum group list'

# full effective permissions of a user
ssh root@jon.mesh.nycmesh.net 'pveum user permissions willard.nilges@keycloak'

# list every ACL entry
ssh root@jon.mesh.nycmesh.net 'pveum acl list'

# read/write the realm config directly
ssh root@jon.mesh.nycmesh.net 'cat /etc/pve/domains.cfg'

# add a read-only auditor group (Keycloak group must be named "pve-auditor")
ssh root@jon.mesh.nycmesh.net 'pveum group add pve-auditor-keycloak; \
  pveum acl modify / --groups pve-auditor-keycloak --roles PVEAuditor'

# scoped admin (one pool only)
ssh root@jon.mesh.nycmesh.net 'pveum acl modify /pool/poolMeshDbDev --groups pve-admin-keycloak --roles PVEAdmin'

# remove an ACL
ssh root@jon.mesh.nycmesh.net 'pveum acl delete / --groups pve-admin-keycloak --roles PVEAdmin'

# custom role instead of a builtin one
ssh root@jon.mesh.nycmesh.net 'pveum role add VMOperator -privs "VM.Allocate VM.Audit VM.Console VM.PowerMgmt"'

# kick a Keycloak user out of Proxmox (group no longer synced, user stays until deleted)
ssh root@jon.mesh.nycmesh.net 'pveum user delete willard.nilges@keycloak'
```

## Self-service: one pool per member of `pve-user`

Pool ACLs propagate to every VM inside the pool (`check_vm_perm` in
`PVE/RPCEnvironment.pm`), and VM creation needs `VM.Allocate` on `/pool/<pool>` plus
`Datastore.AllocateSpace` on the storage (`PVE/API2/Qemu.pm:1243`). So pool = ownership.

```bash
# full sync (idempotent) - scripts/pve-selfservice-sync.sh
ssh root@jon.mesh.nycmesh.net 'bash -s' < ~/Code/nycmeshnet/k8s-infra/scripts/pve-selfservice-sync.sh

# manual grant for one user
ssh root@jon.mesh.nycmesh.net 'pveum pool add pool-willard.nilges; \
  pveum acl modify /pool/pool-willard.nilges --users willard.nilges@keycloak --roles PVEUser'

# who is in the synced group (PVE stores it in /etc/pve/user.cfg)
ssh root@jon.mesh.nycmesh.net "awk -F: '$1==\"group\" && $2==\"pve-user-keycloak\" { print $3 }' /etc/pve/user.cfg"

# revoke
ssh root@jon.mesh.nycmesh.net 'pveum acl delete /pool/pool-willard.nilges --users willard.nilges@keycloak --roles PVEUser; pveum pool delete pool-willard.nilges'
```

## Gotchas

- **Group sync only happens on login** (token exchange). Add someone to a Keycloak group,
  they must sign in to Proxmox again for the PVE membership to appear.
- `groups-overwrite 1` is currently set on the `keycloak` realm: every login **deletes all**
  of that user's other PVE group memberships. Don't hand-manage memberships for
  Keycloak-realm users; turn it off with `pveum realm modify keycloak --groups-overwrite 0`
  if you want to mix sources.
- `--propagate` on the realm only matters for multi-node clusters.
- Keycloak mirrors its realm-role pseudo-groups, so `pveum group list` shows
  `default-roles-nycmesh-keycloak`, `offline_access-keycloak`, `uma_authorization-keycloak`.
  Harmless; don't build on those names.
- Pool names may contain dots (`verify_poolname` allows `[A-Za-z0-9._-]`), so
  `pool-willard.nilges` is valid. VMs must be created **with** their pool set (UI Pool
  field, terraform `pm_poolid`) — creating without one fails with a permission error.
- The client secret is stored in cleartext in `/etc/pve/domains.cfg` (replicated over the
  cluster via PVE's datastore).
- Builtin roles: `Administrator`, `PVEAdmin`, `PVEVMAdmin`, `PVEAuditor`, `PVEDatastoreAdmin`,
  `PVESDNAdmin`, `PVEUserAdmin`, ... (`pveum role list`).
- Verify a mapping went through by grepping the daemon log for the sync messages:

```bash
ssh root@jon.mesh.nycmesh.net 'journalctl -u proxmox -g "openid" | tail -20'
# -> "openid user 'x@keycloak' added to groups: pve-admin-keycloak"
```
