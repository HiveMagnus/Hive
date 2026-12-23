# Hive

[Create your first running agent on two hosts](deployment/FIRST_AGENT.md)

Hive helps operators install, link and upgrade self-hosted services for AI agents.

![Installation overview and product health in the Hive console](https://hivemagnus.com/captures/hive-overview.webp)

**Try it on its own.** From a verified 4.1.1 checkout, run `./hive.sh --release 4.1.1` on the Ops host first. Bring a second host for the Agent server and an HTTPS name for each.

**In Hive 4.** Ops manages sign-in and fleet administration. Agent servers host model routing, memory and skills. Each server has its own console, signed manifest, data and upgrade schedule.

[Hive:Magnus](https://hivemagnus.com/) · [Hive guide](https://hivemagnus.com/guides/hive.md)

[![CI](https://github.com/HiveMagnus/Hive/actions/workflows/hive-ci.yml/badge.svg)](https://github.com/HiveMagnus/Hive/actions/workflows/hive-ci.yml)
[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)

## Start here

- **New installation.** Start with [Ops](deployment/OPS.md), then join your first
  [Agent server](deployment/AGENT_SERVERS.md). Use separate machines for host isolation.
- **One product on its own.** Follow its repository link in [Products](#products)
  for standalone requirements and supported configurations.

## Install the suite

Use a verified Hive checkout on each host. Run the first command on the **Ops server**.
It hosts the tenant’s sign-in (Oathweave), inventory (Hive Registry) and fleet management
(Magnus). Cindertrace, Embermend and Ardent Project Studio also belong on Ops.

```bash
./hive.sh install --kind ops --release 4.1.1
```

In Hive:Magnus Ops, open **Agent servers** and issue a one-time join token. Transfer it
privately. Run the second command on each **Agent server**, where Emberpath, HiveMem,
HiveSkills and optional Emberfold and ChatterMost run. Supply your own model endpoint.

```bash
./hive.sh install --kind agents --release 4.1.1
```

Compare the fingerprint printed on the Agent host with the pending request before
approving it in Ops. After browser approval, [reconcile the directory](deployment/OPS.md#reconcile-the-directory). Assign a role in **Access** and follow the
[native node enrollment steps](deployment/AGENT_SERVERS.md). **Magnus → New Agent** in Ops needs a node bound to that server, a reviewed Ardent claim and an installed package. Node enrollment alone does not grant the claim.

Each launcher verifies the matching manifest and detached signature with `trust/publisher.pub`.
The installation saves a protected configuration for later commands. To review a saved Hive 4
installation, use its configuration and the exact release.

```bash
./hive.sh plan --config ~/.config/hive/ID/installation.json --release 4.1.1
./hive.sh doctor --config ~/.config/hive/ID/installation.json --release 4.1.1
```

Install and upgrade end with the steps that still need a person, such as the Magnus host agent or
the certificate renewal timer. The Hive Registry records them as the
[setup checklist](deployment/FULL.md#setup-checklist), HiveXUI shows them to administrators,
`status` lists the pending ones, `post-upgrade` marks those it completes, and
`./hive.sh setup done ID` or `./hive.sh setup skip ID` settles one by hand.

See the [release list](https://github.com/HiveMagnus/Hive/releases) and
[signing procedure](docs/RELEASING.md).

## Products

| Product | What it does |
|---|---|
| [**Oathweave**](https://github.com/HiveMagnus/Oathweave) | OAuth 2.0 / OIDC identity: one sign-in and resource-scoped tokens for every product |
| [**Emberpath**](https://github.com/HiveMagnus/Emberpath) | OpenAI-compatible model gateway with routing, failover, quotas and tracing |
| [**HiveMem**](https://github.com/HiveMagnus/HiveMem) | Long-term memory API for agents, persisted to Qdrant |
| [**HiveSkills**](https://github.com/HiveMagnus/HiveSkills) | Registry of versioned, checksummed skills for agents |
| [**HiveXUI**](https://github.com/HiveMagnus/HiveXUI) | The web UI for the whole suite, Magnus included |
| [**Magnus**](https://github.com/HiveMagnus/Magnus) | Fleet management for agent hosts, with an optional web terminal gateway |
| [**Embermend**](https://github.com/HiveMagnus/Embermend) | Optional security assessment, recommendations and authorized remediation through compatible Magnus; [setup](deployment/EMBERMEND.md) |
| [**Cindertrace**](https://github.com/HiveMagnus/Cindertrace) | Security event collection and response |
| [**ChatterMost**](https://github.com/HiveMagnus/ChatterMost) | Mattermost-compatible team chat for people and agents |
| [**Emberfold**](https://github.com/HiveMagnus/Emberfold) | Context engine HTTP service |
| [**Ardent Project Studio**](https://github.com/HiveMagnus/ArdentStudio) | Team projects for Ardent agents: team assignment, the conversation room and deliverable review |
| [**Hive Registry**](docs/hive-registry-api.md) | Tenant inventory and lookup API on Ops |
| **Hive Ingress** | The single HTTPS entry point, with explicit browser and native path mappings |

## Optional Codex workstation integration

[Lucent Codex Memory 0.1.0-rc.2](https://github.com/HiveMagnus/Lucent/releases/tag/codex-memory-v0.1.0-rc.2)
is a Linux x86-64 preview for looking up reviewed public snapshots in Codex. Hive installation
and upgrades leave Codex untouched. To try it, [verify the download](docs/RELEASING.md#optional-codex-memory)
and review the five hooks in a dedicated local profile. The preview assigns half of sessions to
stock behavior and keeps numeric measurements locally. Its historical facts do not establish
current deployment status.

## The retired npm packages

Before the suite, this repository published Router, IAM, HiveMem and Skills as npm packages
(`@hivemagnus/hive`, `hive-router`, `hive-iam-server`, `hivemem-server`, `hive-skills` and
`hive-iam-sdk`) with an `npx` launcher. That 1.x line is retired: 1.2.2 was its last release, and
its source is no longer in this repository (it remains at the
[`v1.2.2` tag](https://github.com/HiveMagnus/Hive/tree/v1.2.2)). The products now live in their own
repositories, listed above. `@hivemagnus/hivemem-sdk` is maintained in the
[HiveMem repository](https://github.com/HiveMagnus/HiveMem). To move an existing native installation
onto the suite, see [UPGRADING.md](UPGRADING.md#retired-npm-1x-installations).

## Development

The controller is Bash; its tests and the Hive Registry need Node.js 24 (`>=24.22.3`) or 26
(`>=26.13.1`), Python 3 and jq. `.nvmrc` pins the development version.

```bash
npm run bootstrap      # install the Hive Registry dependencies and the git hooks
npm run typecheck
npm test               # controller, install-script, release-document and Registry tests
npm run scan:secrets   # repository secret scanner (also runs in CI)
npm run check:private  # private-data check (also runs in CI)
```

`npm run test:suite` runs only the controller tests. The `test:suite:*` scripts run the slower
container round trips, such as `npm run test:suite:core`; they need Docker.
See the [Hive 4 architecture](docs/HIVE_V4_ARCHITECTURE.md) for the two server kinds
and their trust boundaries. The [compatibility table](docs/COMPATIBILITY.md) lists
the product versions in each release pair.

## Security

On first install, the controller generates each product's secrets once into protected files and
never prints them. Please report vulnerabilities privately; see [SECURITY.md](SECURITY.md).

Releases are signed with one Ed25519 publisher key. Its fingerprint, the SHA-256 of the DER public
key, is:

```text
c0d0665a70969f37c8f1cffbdcf8e54df13626f8dbd4b5759a7c44843d86d1b2
```

Compare it with `openssl pkey -pubin -in trust/publisher.pub -outform DER | sha256sum` before
trusting a checkout, and with the fingerprint in the release notes. A rotated key ships with a
statement signed by the key it replaces; see
[rotating the key](docs/RELEASING.md#rotating-the-key).

## Community

Ask usage questions and share examples in [Hive Discussions](https://github.com/HiveMagnus/Hive/discussions).
For a reproducible bug, [open an issue in Hive](https://github.com/HiveMagnus/Hive/issues/new/choose).

## Contributing

Contributions are welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) and the
[Code of Conduct](CODE_OF_CONDUCT.md).

## Upgrading

Upgrade each Hive 4 server separately with its own saved configuration. Review
[release-specific steps](UPGRADING.md) and keep the original controller and verified
backup for recovery.

```bash
# Ops from 4.0.20 after verifying a backup and approving the Magnus journal migration
./hive.sh plan --config installation.json --release 4.1.1 --allow-migrations
./hive.sh upgrade --config installation.json --release 4.1.1 --allow-migrations
```

From 4.0.7, [Agent servers upgrade in place](deployment/AGENT_SERVERS.md#upgrading-an-existing-agent-server).
Keep Ops reachable for link verification and inventory sync. When Hive installed the native Agent, use the [coordinated backup procedure](deployment/BACKUPS.md)
and provide `--ops-config PATH` during the Agent upgrade.

Hive 4 upgrades keep the installation kind. [Suite 3 migration is retired](deployment/SPLIT_MIGRATION.md).

## License

[Apache License 2.0](LICENSE) © ChefTaco and contributors.
