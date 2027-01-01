# Install Hive 4

[Create your first running agent on two hosts](FIRST_AGENT.md)

Install one **Ops server** for identity and fleet management. Join an **Agent
server** for model routing, memory and skills. Repeat the Agent steps for each
additional host.

Hive 4 upgrades keep each server’s kind. [Suite 3 migration is retired](SPLIT_MIGRATION.md).

## What you need

- Two Linux machines for host isolation. Use Ubuntu 22.04 or 24.04 or Debian 12
  or 13 on amd64 or arm64, with Git and a sudo-capable installer account.
  Use UID and GID 1000 for the service owner.
- A stable HTTPS name for each console, its certificate and private key, and
  the public CA certificate that validates it. Keep private keys on their hosts.
- Trusted source ranges for operators, browser users, servers and nodes.
  Check [browser access](FIREWALL.md#browser-access-on-a-new-installation) in both directions.
- A protected channel for one-time tokens. Keep each server’s saved configuration
  and credentials private. Provide an external model endpoint for your agents.

## 1. Get the launcher

On each host, use an interactive terminal as the installer account.

```bash
git clone https://github.com/HiveMagnus/Hive.git hive
cd hive
```

Review the [publisher fingerprint](../README.md#security). Keep the verified
release checkout the launcher prints for subsequent commands and recovery.

## Guided local setup

Run the command for the host you are preparing in [step 4](#4-run-the-setup).
The following two steps describe what to have ready when the installer asks.

## 2. Install the prerequisites

Review the prerequisites offered by setup. When it adds Docker group membership,
log out and back in before using Docker in your original terminal. To check an
already prepared machine, run `./scripts/install-prerequisites.sh --check`.

## 3. Get a console certificate

For an eligible Tailscale login, guided setup can request the certificate.
Otherwise supply the certificate chain and protected private key. Share only
the public Ops CA with the operator who joins the Agent server. Pick the Ops
address before registering passkeys.

## 4. Run the setup

On the [Ops server](OPS.md), choose a tenant ID and record the installation name,
console HTTPS origin and allowed node sources. Linked nodes use this same
origin. Each Agent server publishes its own HTTPS origin.

```bash
./hive.sh install --kind ops --release 4.3.1
```

Sign in to Ops as described in [step 6](#6-sign-in). Open **Agent servers** and
create a one-time join token. Transfer it privately to the Agent operator.

On the [Agent host](AGENT_SERVERS.md), use the same tenant ID and a new
installation name. Choose core for Emberpath, HiveMem and HiveSkills. Full
also includes ChatterMost and Emberfold.

```bash
./hive.sh install --kind agents --release 4.3.1
```

Supply the Ops origin, installation name and public CA when prompted. Enter
the token at the protected prompt. Compare the fingerprint from the Agent
terminal with the pending request on Ops before approving it. Continue the
Agent installation. In **Access** assign the intended users a role on this server.

A role can allow sign-in without granting product access. To test a read-only
view, create a role in **Oathweave → Roles** with `router:providers:read`, assign
it to the user under **Agent servers → Access**, and open **Providers** on the
Agent server after a fresh sign-in. For HiveMem the 4.0.11 browser client accepts
only `hivemem:admin:all`. Reserve that permission for memory administrators.
For ChatterMost on a full Agent, grant `chattermost:session` to the
appropriate server role and sign in again before checking readiness.

After approving in the browser, [reconcile the Ops directory](OPS.md#reconcile-the-directory)
so Registry can accept the Agent inventory. A pending inventory can remain queued
even while the link is active. The Agent timer retries automatically.

## 5. Check the installation

On each host substitute its own installation ID for `ID`.

```bash
./hive.sh status --config ~/.config/hive/ID/installation.json --release 4.3.1
./hive.sh doctor --config ~/.config/hive/ID/installation.json --release 4.3.1
```

On the Agent host also run `./hive.sh link status --config ~/.config/hive/ID/installation.json`
and verify the approved server ID and active status.

## 6. Sign in

Use the initial credentials in the Ops installation’s
`config/initial-credentials.env` on the Ops console. On the Agent console
choose **Continue to Ops sign-in**. Check the Ops address before entering
credentials and verify you return to the intended Agent server.

### Administrator product access

Create a personal administrator account on Ops. From its controller, run
`./hive.sh admin-access setup --config ~/.config/hive/ID/installation.json`.
Assign linked server roles separately in **Access**.

## 7. Back up

Back up each installation independently. For a stores-only Agent backup or
an Ops backup, choose a new archive ID and run the command on the owning controller.

```bash
./hive.sh backup --config ~/.config/hive/ID/installation.json --archive first-backup --yes
```

To include managed native profiles, use a trusted controller with both
configurations and add `--ops-config PATH` to the Agent backup. Check the
[receipt and rehearsal procedure](BACKUPS.md) before relying on the backup.

## 8. Upgrade

Review [upgrade notes](../UPGRADING.md) and use the target release controller
with the appropriate configuration for each server. Keep Ops reachable while
[upgrading an Agent server](AGENT_SERVERS.md#upgrading-an-existing-agent-server).
In-place Agent upgrades are available from 4.0.7. Starting with 4.0.14, supply
`--ops-config PATH` for an Agent with an installer-owned native account.

After the new services start, the current controller verifies Magnus node
keys, Oathweave browser clients and Ardent packages wherever they apply. It
records successful checks in Setup and reports the affected nodes or clients
for checks that need attention. If a check could not complete, resolve the
reported issue and run `./hive.sh post-upgrade` to check again.

<details>
<summary>Upgrade matrix by destination, source and migration requirement</summary>

<!-- upgrade-matrix:start (generated from deployment/upgrade-matrix.json by scripts/release/upgrade-matrix.mjs --write) -->
| To | From | `--allow-migrations` | Notes |
| --- | --- | --- | --- |
| [3.11.0](../UPGRADING.md#suite-3110-guided-administrator-product-access) | 3.10.0 | No | HiveMem moves to 1.8.0, ChatterMost and its migrator to 0.7.0; other pins and storage formats stay unchanged. |
| [3.11.1](../UPGRADING.md#suite-3111-cindertrace-072) | 3.11.0 | No | Only Cindertrace moves, to 0.7.2; the controller and every other pin stay those of 3.11.0. |
| [3.11.2](../UPGRADING.md#suite-3112-product-maintenance-releases) | 3.11.1 | No | Oathweave 2.3.1, HiveMem 1.8.1, Emberpath 2.5.2, Magnus and its host agent 3.1.2, Ardent Project Studio 0.4.3; no storage format changes. New controller: run it from its own release checkout. |
| [3.12.0](../UPGRADING.md#suite-3120-cindertrace-080-and-the-emberpath-memory-principal) | 3.11.2 | Only when HiveMem has data owned by `hive-router` (an installation migrated from the native Hive Router), which moves to `emberpath` | Cindertrace 0.8.0, HiveXUI 0.10.0, HiveMem 1.9.0, Emberpath 2.5.3, Magnus and its host agent 3.1.3. New controller. |
| [3.12.1](../UPGRADING.md#suite-3121-memory-identity-relink-fixes) | 3.12.0 | No | Every product pin stays that of 3.12.0; new controller. From 3.11.2 straight, the flag of 3.12.0 applies. |
| [3.12.2](../UPGRADING.md#suite-3122-cindertrace-081) | 3.12.1 | No | Cindertrace 0.8.1, with no schema migration; new controller. From 3.11.2 straight, the flag of 3.12.0 applies. |
| [3.12.3](../UPGRADING.md#suite-3123-bounded-container-logs-and-security-updates) | 3.12.2 | No | HiveMem 1.9.1, HiveXUI 0.10.1, Hive Registry 1.3.2, none with a schema migration. Every container gets a bounded Docker log, so the first upgrade to 3.12.3 recreates every container, datastores included; data is kept, but `docker logs` loses the history of each replaced container. New controller. From 3.11.2 straight, the flag of 3.12.0 applies. |
| [3.12.9](../UPGRADING.md#suite-3129-effect-3221-in-the-prisma-based-products) | 3.12.7 | No | The controller is that of 3.12.7; the launcher still runs 3.12.9 from its own release checkout. 3.12.8 was tagged but never published. |
| [3.13.0](../UPGRADING.md#suite-3130-hive-registry-141-and-the-installed-software-view) | 3.12.9 | No | New controller. HiveXUI's Installed software view: before the upgrade add the `hivexui-registry` browser client policy to Oathweave, and after it run `./hive.sh console-clients add`. |
| [3.13.1](../UPGRADING.md#suite-3131-controller-fixes) | 3.13.0 | No | The same products; controller fixes for the rehearsal before an upgrade and for installations migrated from native services. |
| [3.13.2](../UPGRADING.md#suite-3132-console-clients-checklist) | 3.13.0 or 3.13.1 | No | The same products; `post-upgrade` records the browser-clients checklist item when Oathweave already has every client. |
| [3.13.3](../UPGRADING.md#suite-3133-magnus-321) | an earlier 3.13 release | No | Magnus 3.2.1 (server, fleet gateway and host agent); otherwise 3.13.2. |
| [3.13.4](../UPGRADING.md#suite-3134-hive-registry-142) | 3.13.0 or later | No | 3.13.3 with the Hive Registry 1.4.2. |
| [3.13.5](../UPGRADING.md#suite-3135-agent-checklist-item) | 3.13.0 or later | No | The products of 3.13.4; `magnus-agent install` on the Magnus host records the agent checklist item. |
| [3.14.0](../UPGRADING.md#suite-3140-ardent-execution-recovery-lineage-and-artifact-transfer-v2) | any earlier release | Yes | Emberpath 2.6.0's data format, `emberpath-managed-format-3`. Ardent Project Studio 0.5.1 also runs one-way migrations on its first start: keep the pre-change backup. |
| [3.14.1](../UPGRADING.md#suite-3141-agent-model-route-magnus-333-and-zstandard-160) | 3.14.0 | No | Magnus 3.3.3, HiveSkills 1.9.1, Cindertrace 0.8.2 and PostgreSQL images with Zstandard 1.6.0; new controller. Upgrade the Magnus host agent first. |
| [3.14.2](../UPGRADING.md#suite-3142-magnus-335-agent-definitions-and-ardent-321) | 3.14.0 or 3.14.1 | Only when the installation has a suite-managed Magnus (the full profile): one fast, additive Magnus migration | Magnus 3.3.5, agent definitions and Ardent 3.2.1. |
| [3.14.3](../UPGRADING.md#suite-3143-magnus-336-xml-dependency-fixes) | 3.14.2 | No | Magnus 3.3.6. From 3.14.0 or 3.14.1, the flag of 3.14.2 applies. |
| [3.15.0](../UPGRADING.md#suite-3150-product-security-round) | 3.14.0 or later | Yes | Oathweave 2.6.0 (`oathweave-managed-format-2`, one-way) and HiveSkills 1.11.1 (`hiveskills-managed-format-5`) change their data formats; full installations also apply Cindertrace, Embermend and Magnus migrations, and Ardent Project Studio 0.7.0 runs one-way migrations on its first start. ChatterMost moves from 0.7.2 to 0.10.0 directly. The way back is the pre-upgrade backup. Upgrade the Magnus host agent first. |
| [3.15.1](../UPGRADING.md#suite-3151-browser-sign-in-on-every-installation-no-password-relay) | 3.15.0 | No | Oathweave 2.7.0, Emberpath 2.10.0 and HiveXUI 0.14.0 together, none with a data format change; new controller. Run `post-upgrade` afterwards: it adds the browser sign-in settings and turns the Emberpath password relay off. From 3.14.x, the flag of 3.15.0 applies. |
| [3.15.2](../UPGRADING.md#suite-3152-emberpath-client-keys-for-agents-and-step-up-only-before-a-change) | 3.15.0 or 3.15.1 | Only when the installation has a suite-managed Magnus (the full profile): one fast Magnus migration, safe under 3.15.1's Magnus | Emberpath 2.11.0, Magnus 3.5.0, Ardent Project Studio 0.8.0 and HiveXUI 0.15.0: Emberpath client keys for agents, and a step-up only before a change. Install the 3.5.0 Magnus host agent first. From 3.15.0, run `post-upgrade` afterwards (3.15.1's browser sign-in settings); from 3.14.x, the flag of 3.15.0 applies. |
| [3.15.3](../UPGRADING.md#suite-3153-magnus-351-ardent-setup-and-agent-directory-fixes) | 3.15.2 | No | Magnus 3.5.1 (its host agents stage Ardent 3.6.0; no migration) and controller fixes: `ardent setup` checks enrollment first, and agent removal deletes only the directory the installer created. Install the 3.5.1 Magnus host agent first. From 3.15.0 or 3.15.1, the flag of 3.15.2 applies. |
| [3.16.0](../UPGRADING.md#suite-3160-hivecommon-011-across-the-suite) | 3.15.3 | No | Oathweave 2.8.0, Emberpath 2.12.0, HiveXUI 0.16.0, Magnus 3.6.0, Cindertrace 0.11.0, ChatterMost 0.11.0, Emberfold 0.5.1 and Ardent Project Studio 0.9.0 on HiveCommon 0.11, none with a migration; on a `migrate-native` installation the upgrade moves Emberpath's `HIVE_ROUTER_IAM_ISSUER` to `OATHWEAVE_NATIVE_ISSUERS`. Install the 3.6.0 Magnus host agent first. From 3.15.2 or earlier, the flags of the releases in between apply. |
| [3.17.0](../UPGRADING.md#suite-3170-hiveskills-format-6-cindertraces-magnus-inventory-and-embermend-jobsrecover) | 3.16.0 | Yes | Withdrawn, refused from 3.18.0: upgrade to 3.17.1 instead, which pins the same products. HiveSkills 1.12.0 (`hiveskills-managed-format-6`, one-way) changes its data format, and full installations also apply Cindertrace 0.12.0's and ChatterMost 0.12.0's migrations; the way back is the pre-upgrade backup. Oathweave 2.9.0, HiveXUI 0.17.0 (serves `/theme-boot.js`), Magnus 3.7.0, Embermend 0.7.0 and Hive Registry 1.6.1 have none. Install the 3.7.0 Magnus host agent first, then run `post-upgrade` and sign in again for Embermend `jobs:recover`; with an external Magnus, add the printed `SECURITY_INVENTORY_TOKEN_SHA256` to it. From 3.15.3 or earlier, the flags of the releases in between apply. |
| [3.17.1](../UPGRADING.md#suite-3171-environment-values-as-docker-compose-reads-them) | 3.16.0 | Yes | The products of 3.17.0 with a controller that reads environment values as Docker Compose does, double-quoted escaped JSON included, and checks them before anything stops; upgrade to 3.17.1 instead of 3.17.0 (withdrawn with a warning, refused from 3.18.0). HiveSkills 1.12.0's format is one-way, so the way back is the pre-upgrade backup. Install the 3.7.0 Magnus host agent first, then run `post-upgrade`. From 3.15.3 or earlier, the flags of the releases in between apply. |
| [3.17.1](../UPGRADING.md#suite-3171-environment-values-as-docker-compose-reads-them) | 3.17.0 | No | Only the controller changes; every product pin stays that of 3.17.0, and a code-only rollback to 3.17.0 works only while no Embermend grant is written double-quoted (see UPGRADING). |
| [3.18.0](../UPGRADING.md#suite-3180-magnus-400) | 3.17.1 | No | Magnus 4.0.0 (server, fleet gateway and host agent), no migration; every other pin is that of 3.17.1. Install the 4.0.0 Magnus host agent first. A suite-managed Magnus older than 3.7.0 is refused, naming 3.17.1; an IAM-mode Magnus or a JWT_SECRET changed without a restart is refused before anything stops. An external Magnus keeps working on 3.x. |
| [3.18.1](../UPGRADING.md#suite-3181-certificate-refresh-after-the-native-files-are-retired) | 3.17.1 | No | The products of 3.18.0 (Magnus 4.0.0) with its controller fixes: the steps of 3.18.0 apply. Install the 4.0.0 Magnus host agent first. |
| [3.18.1](../UPGRADING.md#suite-3181-certificate-refresh-after-the-native-files-are-retired) | 3.18.0 | No | Only the controller changes: `migrate-native tls-refresh` works after the native files are retired and checks every served certificate. A code-only rollback to 3.18.0 works. |
| [3.18.2](../UPGRADING.md#suite-3182-the-hiveskills-executor-through-oathweave) | 3.17.1 | No | The products of 3.18.0 (Magnus 4.0.0) with the newer controller: the steps of 3.18.0 apply. Install the 4.0.0 Magnus host agent first. |
| [3.18.2](../UPGRADING.md#suite-3182-the-hiveskills-executor-through-oathweave) | 3.18.0 or 3.18.1 | No | Only the controller changes: `hive.sh skills-executor` (migrate, status, rollback) moves HiveSkills's Magnus executor from the static bearer to its Oathweave client when you run it. A code-only rollback works. |
| [3.19.1](../UPGRADING.md#suite-3191-lucent-in-new-agent) | 3.18.0, 3.18.1 or 3.18.2 | No | Install the Magnus 4.1.1 host agent first. HiveXUI 0.18.0, Ardent Project Studio 0.10.0, Ardent 3.7.0 and Emberfold 0.6.0 support the optional Lucent 0.1.0 extension. |
| [3.20.0](../UPGRADING.md#suite-3200-the-cognitive-lab) | 3.18.0, 3.18.1, 3.18.2 or 3.19.1 | No | Magnus 4.2.1 (stages Ardent 3.8.1 and the reviewed Lucent 0.2.2), HiveXUI 0.19.0 and Ardent Project Studio 0.11.0 (the Cognitive Lab), HiveMem 1.13.0, Emberpath 2.13.0 and Emberfold 0.7.0, none with a migration. Install the 4.2.1 Magnus host agent first. |
| [3.20.1](../UPGRADING.md#suite-3201-ardent-thinking-setting-and-the-release-default) | 3.18.0, 3.18.1, 3.18.2, 3.19.1 or 3.20.0 | No | Magnus 4.2.2 (stages Ardent 3.8.2 with the llama.cpp thinking setting; reviewed Lucent 0.2.2) and the controller's default to a newer shared-controller checkout, no migration. |
| [3.20.2](../UPGRADING.md#suite-3202-native-backups-of-lucent-02-profiles) | 3.18.0, 3.18.1, 3.18.2, 3.19.1, 3.20.0 or 3.20.1 | No | Magnus 4.2.3 (stages Ardent 3.8.3, which lets Lucent 0.2 profiles be backed up natively; reviewed Lucent 0.2.2), no migration. |
| [3.21.0](../UPGRADING.md#suite-3210-lucent-030-and-guided-setup-fixes) | 3.18.0, 3.18.1, 3.18.2, 3.19.1, 3.20.0, 3.20.1 or 3.20.2 | No | Magnus 4.3.0 (stages Ardent 3.8.4; reviewed Lucent 0.3.0 with the safety-only screen rubric), HiveXUI 0.20.0, guided-setup fixes and security rebuilds of Oathweave, Emberpath, Embermend, Cindertrace and the ingress, no migration. |
| [3.21.1](../UPGRADING.md#suite-3211-fresh-agent-dependency-report) | 3.18.0, 3.18.1, 3.18.2, 3.19.1, 3.20.0, 3.20.1, 3.20.2 or 3.21.0 | No | Controller fix only (doctor and ardent setup ask Magnus for a fresh agent-dependency report); every product pin is that of 3.21.0, no migration. |
| [3.21.3](../UPGRADING.md#suite-3213-magnus-433-and-security-rebuilds) | 3.18.0, 3.18.1, 3.18.2, 3.19.1, 3.20.0, 3.20.1, 3.20.2, 3.21.0 or 3.21.1 | No | Magnus 4.3.3 (resource enrollment without a console participant, scheduler discovery and historical-mutation fixes) and OpenSSL security rebuilds of every product and datastore image, with ChatterMost 0.12.3 (ws 8.23.0) and HiveXUI 0.20.1; no migration. 3.21.2 was tagged but never published. |
| [3.22.0](../UPGRADING.md#suite-3220-reviewed-agent-workflows-and-studio-schema-17) | 3.21.3 | Only when Studio is installed and its data is on the earlier format | Studio applies schema migrations 13–17. Retain the pre-upgrade backup for rollback. The new Magnus host agent stages Ardent 3.9.0. |
| [3.22.1](../UPGRADING.md#suite-3221-node-unenrollment) | 3.21.3 or 3.22.0 | Only when Studio is installed and its data is on the earlier format | HiveXUI 0.21.1 adds Danger Operations. Magnus 4.4.1 supports unenrolling retired nodes. No migration from 3.22.0. |
| [3.22.2](../UPGRADING.md#suite-3222-oathweave-293) | 3.21.3, 3.22.0 or 3.22.1 | Only when Studio is installed and its data is on the earlier format | Oathweave 2.9.3 stops returning TOTP secrets from its user routes; re-enroll authenticator apps afterwards. No migration from 3.22.0 or 3.22.1. |
| [3.23.0](../UPGRADING.md#suite-3230-product-security-releases-the-oathweave-key-store-and-signed-backups) | 3.21.3, 3.22.0, 3.22.1 or 3.22.2 | Yes | Security releases of every product. Oathweave 2.10.0 migrates its store (the key store, `oathweave-managed-format-3`), and full installations also apply one Magnus 4.5.0 and one Embermend 0.8.0 migration; the way back is the pre-upgrade backup. Backup exports are signed from this release. With an external Magnus, upgrade it to 4.5.0 first. Run `post-upgrade` afterwards for the Magnus 4.5.0 host agent, which stages Ardent 3.10.0. From 3.21.3 with Studio, the upgrade also crosses the Studio schema 17 boundary of 3.22.0. |
| [3.23.1](../UPGRADING.md#suite-3231-magnus-can-renew-hivemem-identities-it-did-not-enroll) | 3.21.3, 3.22.0, 3.22.1 or 3.22.2 | Yes | The upgrade to 3.23.0 and this release in one step: everything in the notes for 3.23.0 applies (Oathweave's key store migration, one Magnus and one Embermend migration on full installations, the pre-upgrade backup as the way back), and `post-upgrade` installs the Magnus 4.5.1 host agent. |
| [3.23.1](../UPGRADING.md#suite-3231-magnus-can-renew-hivemem-identities-it-did-not-enroll) | 3.23.0 | No | HiveMem 1.15.0 and Magnus 4.5.1: Magnus can renew the HiveMem identity of an Ardent profile it did not enroll, once a HiveMem administrator assigns it. No migration and no setting change; the controller is that of 3.23.0. Run `post-upgrade` afterwards for the Magnus 4.5.1 host agent, which differs from 4.5.0 in its version only. |
| [3.23.2](../UPGRADING.md#suite-3232-merge-an-old-hivemem-identity-into-a-live-one) | 3.21.3, 3.22.0, 3.22.1 or 3.22.2 | Yes | The upgrade to 3.23.0 and this release in one step: everything in the notes for 3.23.0 applies (Oathweave's key store migration, one Magnus and one Embermend migration on full installations, the pre-upgrade backup as the way back), and `post-upgrade` installs the Magnus 4.5.1 host agent. |
| [3.23.2](../UPGRADING.md#suite-3232-merge-an-old-hivemem-identity-into-a-live-one) | 3.23.0 or 3.23.1 | No | HiveMem 1.15.1: `rename-agent` can merge an old identity into a live one, keeping the live one's credentials, and move the merged records to its workspace. No migration and no setting change; the controller is that of 3.23.1. From 3.23.0, run `post-upgrade` afterwards for the Magnus 4.5.1 host agent. |
| [3.23.3](../UPGRADING.md#suite-3233-status-and-doctor-on-a-long-registry-history) | 3.21.3, 3.22.0, 3.22.1 or 3.22.2 | Yes | The upgrade to 3.23.0 and this release in one step: everything in the notes for 3.23.0 applies (Oathweave's key store migration, one Magnus and one Embermend migration on full installations, the pre-upgrade backup as the way back), and `post-upgrade` installs the Magnus 4.5.1 host agent. |
| [3.23.3](../UPGRADING.md#suite-3233-status-and-doctor-on-a-long-registry-history) | 3.23.0, 3.23.1 or 3.23.2 | No | A controller fix: `status` and `doctor` no longer stop with `jq: Argument list too long` once the Hive Registry's product list passes 128 KiB. Every product pin is that of 3.23.2; no migration and no setting change. From 3.23.0, run `post-upgrade` afterwards for the Magnus 4.5.1 host agent. |
| [3.24.0](../UPGRADING.md#suite-3240-pruned-migration-copies-and-larger-registry-answers) | 3.21.3, 3.22.0, 3.22.1 or 3.22.2 | Yes | The upgrade to 3.23.0 and this release in one step: everything in the notes for 3.23.0 applies (Oathweave's key store migration, one Magnus and one Embermend migration on full installations, the pre-upgrade backup as the way back), and `post-upgrade` installs the Magnus 4.5.1 host agent. |
| [3.24.0](../UPGRADING.md#suite-3240-pruned-migration-copies-and-larger-registry-answers) | 3.23.0, 3.23.1, 3.23.2 or 3.23.3 | No | Hive Registry 1.8.1 and a controller that prunes old product migration copies and passes large Registry and diagnostics data through files. No migration and no setting change. From 3.23.0, run `post-upgrade` afterwards for the Magnus 4.5.1 host agent. |
| [3.25.0](../UPGRADING.md#suite-3250-scale-fixes-for-hive-products) | 3.21.3, 3.22.0, 3.22.1 or 3.22.2 | Yes | Crosses the 3.23.0 Oathweave key-store migration. Embermend and ChatterMost apply paging indexes when installed. Upgrade external Oathweave verifiers first. |
| [3.25.0](../UPGRADING.md#suite-3250-scale-fixes-for-hive-products) | 3.23.0, 3.23.1, 3.23.2, 3.23.3 or 3.24.0 | Only when suite-managed Embermend or ChatterMost is selected | Upgrade external Oathweave verifiers first. Run post-upgrade for the Magnus 4.5.2 host agent. |
| [3.25.1](../UPGRADING.md#suite-3251-ingress-node-runtime-and-magnus-453) | 3.25.0 | No | Ingress 2.0.9, Registry 1.8.3 image 2.0.22, and Magnus 4.5.3. Run post-upgrade for the host agent. |
| [3.25.2](../UPGRADING.md#suite-3252-magnus-454-and-optional-hermes-health) | 3.25.1 | No | Magnus 4.5.4 makes Hermes CLI health checks opt-in. Run post-upgrade for the host agent. |
| [3.25.3](../UPGRADING.md#suite-3253-installer-and-hivemagnus-images) | 3.25.2 | No | Same image digests under HiveMagnus GHCR, with guided full-node enrollment fixes. |
| [3.25.4](../UPGRADING.md#suite-3254-registry-node-runtime-magnus-455-and-studio-0132) | 3.25.3 | No | Registry image 2.0.23, Magnus 4.5.5, and Ardent Project Studio 0.13.2. Run post-upgrade for the host agent. |
| [3.25.5](../UPGRADING.md#suite-3255-wolfi-ingress-redis-and-hivexui) | 3.25.4 | No | Wolfi ingress, Redis 8.2.12 and HiveXUI 0.22.2. |
| [3.25.6](../UPGRADING.md#suite-3256-ingress-security-update) | 3.25.5 | No | Ingress 2.0.11 with Go 1.27.5 and patched OTLP exporters. |
| [3.25.7](../UPGRADING.md#suite-3257-registry-node-security-update) | 3.25.5 or 3.25.6 | No | Registry image 2.0.24 with Node 26.15.0. From 3.25.5, this also applies the 3.25.6 ingress fixes. |
| [3.25.8](../UPGRADING.md#suite-3258-product-node-security-update) | 3.25.7 | No | 12 product images rebuilt with Node 26.15.0 at their existing application versions. |
| [3.25.9](../UPGRADING.md#suite-3259-native-node-security-update) | 3.25.8 | No | Patched Node.js minimum for the native Magnus agent and Node 26.15.0 for backup and recovery. |
| [4.0.0](../UPGRADING.md#suite-400-separate-ops-and-agent-servers) | Unpublished | No | No published upgrade target. |
| [4.0.1](../UPGRADING.md#suite-401-separate-ops-and-agent-servers) | First published Hive 4 release | No | Historical installation baseline for both server kinds. |
| [4.0.2](../UPGRADING.md#suite-402-activate-reviewed-agent-data) | 4.0.1 Ops | No | The product pins stay unchanged. |
| [4.0.3](../UPGRADING.md#suite-403-reliable-split-promotion) | 4.0.2 Ops | No | The product pins stay unchanged. |
| [4.0.5](../UPGRADING.md#suite-405-magnus-and-agent-access) | 4.0.3 Ops | Only when crossing the Magnus storage transition. | Registry 2.0.26 records the signed storage format for Magnus 4.6.0. The signed controller applies and verifies the Magnus Agent-server schema before promotion. Rollback across the storage transition requires the verified pre-migration backup. |
| [4.0.6](../UPGRADING.md#suite-406-refreshed-ui) | 4.0.5 | No | HiveXUI 0.24.0 on Ops and Agent servers: a calmer look, a home page for each server, a violet accent on Agent servers, a sidebar filter and sortable tables. No other pin changes and no migration from 4.0.5. |
| [4.0.7](../UPGRADING.md#suite-407-linked-agent-upgrades) | 4.0.6 Ops, 4.0.1 through 4.0.6 Agents | No | Upgrade linked Agent servers in place after Ops. Product pins are the same as 4.0.6. |
| [4.0.8](../UPGRADING.md#suite-408-separate-ops-and-agent-management-origins) | 4.0.7 Ops and Agents | No | Upgrade Ops first, then each linked Agent. See the management origins procedure for the optional second hostname. |
| [4.0.9](../UPGRADING.md#suite-409-tailscale-access-for-ops-and-agent-consoles) | 4.0.8 Ops and Agents | No | Upgrade Ops first, then each linked Agent. Check saved UI source ranges and test sign-in from a second device. |
| [4.0.10](../UPGRADING.md#suite-4010-linked-agent-review-and-proxy-retirement) | Withdrawn | No | Unpublished. Use 4.0.11. |
| [4.0.11](../UPGRADING.md#suite-4011-linked-agent-review-and-proxy-retirement) | 4.0.9 Ops and Agents | Only when upgrading Ops. | Upgrade Ops first. Use the verified backup for rollback across the Oathweave migration. Same-kind upgrades only. |
| [4.0.12](../UPGRADING.md#suite-4012-decision-history-and-review) | 4.0.11 Ops and Agents | No | Upgrade Ops first, then each linked Agent. Verify the reviewed extension list and memory services. |
| [4.0.13](../UPGRADING.md#suite-4013-preference-recovery-and-model-pins) | 4.0.12 Ops and Agents | No | Upgrade Ops first, then each linked Agent. Check reviewed list 4, Emberpath and HiveMem. |
| [4.0.14](../UPGRADING.md#suite-4014-coordinated-agent-upgrades) | 4.0.13 Ops and Agents | No | Upgrade Ops first. Provide --ops-config for installer-owned native Agents and verify native backup coverage. |
| [4.0.15](../UPGRADING.md#suite-4015-linked-recovery-and-installation-checks) | 4.0.14 Ops and Agents | No | Upgrade Ops first. Verify timer ownership and native profile backup coverage. Review retained evidence before a repeat restore. |
| [4.0.16](../UPGRADING.md#suite-4016-product-fixes) | Unpublished | No | No published upgrade target. Use 4.0.17. |
| [4.0.17](../UPGRADING.md#suite-4017-product-fixes) | 4.0.15 Ops and Agents | No | Upgrade Ops first. Update native Magnus agents to 4.8.0. Oathweave enrollment no longer returns iamApiKey. Keep the 4.0.15 controller for rollback. |
| [4.0.18](../UPGRADING.md#suite-4018-nodejs-security-update) | 4.0.15 or 4.0.17 Ops and Agents | No | Upgrade Ops first, then linked Agents. Verify each installation and retain its recovery archive. |
| [4.0.19](../UPGRADING.md#suite-4019-emberfold-update) | 4.0.18 Ops and Agents | No | Upgrade Ops first, then linked Agents. Verify each installation and retain its recovery archive. |
| [4.0.20](../UPGRADING.md#suite-4020-wolfi-glibc-update) | 4.0.19 Ops and Agents | No | Upgrade Ops first, then linked Agents. Verify the running image digests and retain recovery archives. |
| [4.1.0](../UPGRADING.md#suite-410-shared-https-and-fleet-operations) | 4.0.20 Ops and Agents | Only when the Magnus callback journal migration is pending on Ops | Upgrade Ops first. Verify sign-in and signed traffic before upgrading linked Agents. Review callback moves separately and preserve the previous controller and backup. |
| [4.1.1](../UPGRADING.md#suite-411-linked-agent-ingress) | 4.0.20 Ops and Agents | Only when the Magnus callback journal migration is pending on Ops | Review the Ops migration first. Verify each linked Agent’s ingress ownership and retain the original split evidence where applicable. |
| [4.1.1](../UPGRADING.md#suite-411-linked-agent-ingress) | 4.1.0 Ops and Agents | No | Upgrade Ops first, then each linked Agent separately. Verify the signed ingress file, service health and inventory sync. |
| [4.2.0](../UPGRADING.md#suite-420-agent-access-and-restricted-inference) | 4.1.1 Ops and Agents | No | Upgrade Ops first. Verify mixed-version links before updating each Agent server, its native Magnus Agent and the managed Ardent package. |
| [4.2.1](../UPGRADING.md#suite-421-linked-emberfold-routing-and-managed-key-edits) | 4.2.0 Ops and Agents | No | Upgrade Ops first. Review any legacy Emberfold route before upgrading linked servers and their native Magnus agents. |
| [4.2.2](../UPGRADING.md#suite-422-websocket-dependency-updates) | 4.2.1 Ops and Agents | No | Upgrade Ops first, then linked servers and their native Magnus agents. Apply the staged Ardent update to each installation. |
| [4.3.0](../UPGRADING.md#suite-430-hermes-profile-skills) | 4.2.2 Ops and Agents | No | Upgrade Ops first, then each linked server. Only the two HiveXUI images change, to 0.34.0. |
| [4.3.1](../UPGRADING.md#suite-431-magnus-530) | 4.3.0 Ops and Agents | Only when upgrading Ops with Magnus | Rehearse the Prisma 8 migration on Ops. Keep the pre-upgrade archive for rollback. Upgrade linked servers individually and verify signed host agent heartbeats. |
<!-- upgrade-matrix:end -->

</details>

## 9. Keep the certificate current

After renewing the source certificate on each host, run
`./hive.sh tls-refresh --config ~/.config/hive/ID/installation.json`.
Review the renewal timer offered by guided setup for Tailscale certificates.

## 10. Optional: add this host to the Magnus fleet

To run profiles on the Agent server, enroll its Magnus host agent with a
node token bound to that server. Use the Ops listener you chose during
setup. Follow the [native enrollment procedure](AGENT_SERVERS.md).

## Firewall and ports

Check the [firewall source classes](FIREWALL.md) and test both console names
from the networks that will actually use them. Keep database ports private.

## Managing the host from another machine

Keep the [controller configuration](README.md) on a trusted operator machine.
An Agent host must never hold the Ops controller credentials.

## Create an Ardent assistant

Open **Magnus → New Agent** in Hive:Magnus Ops and choose a node bound to
the Agent server. The [Suite 3 command](QUICKSTART_SUITE3.md#create-an-ardent-assistant)
applies to the older combined installation only.

## When something goes wrong

Check `doctor` and `status` on each host. For an interrupted join, verify the
fingerprint and link state before issuing another token. Preserve the original
controller and verified backups for [recovery](BACKUPS.md).
