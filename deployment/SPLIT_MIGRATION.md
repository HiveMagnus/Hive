# Migrating a Suite 3 installation to Hive 4

Read the bridge version from the matching signed Ops and Agents manifests. The Ops
configuration retains the original installation ID, origin and directory. The proposed Agent
server has its own ID, hostname and non-overlapping directory. Review ownership for every source
component before preparing any data.

```sh
./hive.sh migrate-split plan --config bridge.json --ops-config ops.json --agents-config agents.json \
  --allow-migrations
```

Before stopping the existing services for the co-located split, run the host preflight. Use the
same controller transport in all three configurations. Put the new Agent console certificate
and key outside the Agent directory and reference them in `bootstrap`. Set `ops.caFile` to the
public Ops trust anchor and choose an empty installation directory. The CA file must be readable
by the Agent ingress UID and GID recorded in its signed manifest. The ingress sees the file as a
direct bind mount, so it needs no access to the host parent directories. Keep console private keys
owner-only. The preflight checks the running bridge's signed release and service set, compares the
retained listeners with the active Compose definition and running ingress, and checks certificates,
disk space and Agent listener availability over that transport.
The host checks are read-only. When the split requires an approved storage transition, use
`--allow-migrations` during preflight, preparation and rehearsal so their plan digests match.
The preflight records the active bridge's installation UUID, signed release digest and installed
plan digest. The release round trip compares them with the stopped archive used for rehearsal.

```sh
./hive.sh migrate-split preflight --config bridge.json --ops-config ops.json --agents-config agents.json \
  --allow-migrations
```

Use a protected local copy of the verified stopped backup and a new private workspace outside either
installation. The backup directory contains the receipt and archive from the same backup. For a separately
signed lab candidate, pass the original bridge files with `--manifest`, `--signature` and
`--trust-key`. The two targets use the publisher key in the lab controller bundle. The
preparation command verifies the archive identity and checksums, restores the files, divides them by
ownership and emits internal-network candidate definitions without published ports. Use the
backup host's `LC_COLLATE` for this command. Legacy receipts record filenames in that locale's
sort order.

```sh
./hive.sh migrate-split prepare-rehearsal --config bridge.json --ops-config ops.json \
  --agents-config agents.json --backup-directory /srv/hive-lab/backup --workspace /srv/hive-lab/rehearsal \
  --allow-migrations
```

Configure the Ops copy before rehearsing the migrations. The Ops copy retains the archived console
origin and existing credentials. This command adds the linked service clients, checks the archived
console certificate against the Agent's pinned Ops authority, and prepares the signed Ops ingress
and browser edition in the private workspace.

```sh
./hive.sh migrate-split configure-ops --config bridge.json --ops-config ops.json \
  --agents-config agents.json --workspace /srv/hive-lab/rehearsal --allow-migrations
```

Use the prepared workspace to rehearse the signed storage migrations and verify startup on a
disposable Docker host. Load the images pinned in both manifests before disconnecting the host.
This stage applies signed storage migrations for all restored products in the split plan, including
Studio when it is installed. It checks Oathweave, Registry, Emberpath, HiveMem and HiveSkills when the
bridge archive includes them. The launcher uses private Compose networks and stops the stores when
the checks finish.

```sh
./hive.sh migrate-split rehearse --config bridge.json --ops-config ops.json --agents-config agents.json \
  --workspace /srv/hive-lab/rehearsal --allow-migrations
```

After Ops approves the planned Agent link, update the private copy of the restored Emberpath,
HiveMem, HiveSkills, ChatterMost and Emberfold configuration. Keep the rehearsal services stopped.
The command reads the Agent server's protected link information and applies the issuer, scoped
audiences, product origins and trusted CA to the restored files it will use. It generates the
Agents browser runtime and the rehearsal ingress trust anchor from the same approved link.
When the Agent configuration provides its console certificate and key, this step verifies them
against the approved Agent authority and prepares the signed ingress in the protected workspace.

```sh
./hive.sh migrate-split configure-agents --config bridge.json --ops-config ops.json --agents-config agents.json \
  --workspace /srv/hive-lab/rehearsal --allow-migrations
```

After stopping the isolated Ops services, compare the restored identity database with its archived
baseline. The comparison checks account and passkey records, including password hashes and
passkey public keys. Its output contains counts and release evidence only.

```sh
./hive.sh migrate-split verify-identity --config bridge.json --ops-config ops.json \
  --agents-config agents.json --workspace /srv/hive-lab/rehearsal --allow-migrations
```

Use browser sign-in with the existing Ops origin to verify credential usability. Keep the original
bridge backup and the matching signed release. Before rollout, the full
rehearsal must verify existing identity access, product record counts, native profile placement
and recovery from that backup in the lab.

`prepare-cutover` takes a fresh stopped archive on the bridge host and leaves the source stores
stopped. It requires the matching completed rehearsal and `--yes`. It records the archive in a
host transaction and returns the same verified archive when retried. Prepare and rehearse that
exact archive before promoting either target. Then repeat `prepare-cutover` with the workspace for
that exact archive. A receipt with `qualified: true` records that the freshly held archive passed
the rehearsal and that the stopped bridge still matches it.

```sh
./hive.sh migrate-split prepare-cutover --config bridge.json --ops-config ops.json \
  --agents-config agents.json --workspace /srv/hive-lab/rehearsal --allow-migrations --yes
```

To cancel the hold before promotion, use `migrate-split rollback` with the same three
configuration files, migration flag and `--yes`. Rollback resumes the original bridge and closes
the host transaction. If a completed capture exists, it checks that the stopped files still match it.

Supply the firewall source classes for both target configurations before applying the split.
Run `migrate-split apply` with the exact held archive's workspace. The command starts Ops on the
retained console address. Join the planned Agent server, compare its fingerprint on Ops, and
approve the link. Repeat `apply` with the same workspace to activate the restored Agent server
and enable the temporary native routes through the original Ops address.

```sh
./hive.sh migrate-split apply --config bridge.json --ops-config ops.json \
  --agents-config agents.json --workspace /srv/hive-lab/exact-held-rehearsal --allow-migrations --yes
```

### Move native clients and retire the temporary routes

Verify both installations. For each client, change the origin of its model and memory
URLs to the approved Agent origin. Preserve its credentials and API paths. For example,
to launch a client that reads `OPENAI_BASE_URL`, use its normal command in place of
`your-client` below. Persist the same value in its service configuration.

```sh
./hive.sh doctor --config ops.json
./hive.sh doctor --config agents.json
agent_origin=$(jq -er .origin agents.json)
OPENAI_BASE_URL="$agent_origin/v1" your-client
```

Set the HiveMem endpoint in the client's own settings to `$agent_origin/memory/v1`
with the same origin substituted. Confirm an authenticated model request and read a
known memory record directly on the Agent server. Keep browser identity on Ops.
For Magnus nodes, follow [bound node enrollment](AGENT_SERVERS.md). Changing a
client URL alone does not bind a node. The installer cannot rewrite external client
settings. Keep the temporary routes until every client has been checked.

Run `migrate-split finish` with the same three configuration files, migration flag and `--yes` to
retire the temporary routes. While the split is open, `rollback` stops the promoted services,
retains their files for reconciliation and resumes the archived bridge. After finishing, use the
retained stopped archive and its original controller for recovery.

For an installation with Ardent Project Studio, stop Studio before assigning the restored projects
and pending retirements to the Agent server that receives their HiveMem workspaces. Use the server
ID from the approved link. Run `ardent-studio migrate --backup-dir /data/migration-backups --hivemem-agent-server ID`
with the restored Studio data mounted at `/data` in the image pinned by the Ops manifest. The
migration takes a Studio backup before writing the assignments. Rehearse recovery with the matching
pre-split image and backup.
