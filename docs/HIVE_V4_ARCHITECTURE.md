# Hive 4: one Ops server, many Agent servers

**Released in 4.0.1.** This page describes Hive through 4.0.10. See the
[release notes](../CHANGELOG.md) and the [Suite 3 architecture](HIVE_ARCHITECTURE.md).

## Why Hive 4 splits the suite

Through 3.x, one signed release installs every product into one installation, usually on one
host. That is simple, but it has two costs:

- **Everything shares one blast radius.** A break-in through a service that takes agent input
  (the model gateway, memory, skills, chat) lands beside the identity keys and the fleet-control
  database.
- **Everything upgrades together.** The services agents call all day cannot be upgraded or
  restarted apart from the services operators use to run the fleet.

Hive 4 splits one installation into two kinds that are installed, upgraded and backed up
separately:

- an **Ops server**, exactly one per tenant, with the UI **Hive:Magnus Ops**;
- **Agent servers**, as many as a tenant needs, each installed with its own script and joined to
  the Ops server, with the UI **Hive:Magnus Agents**.

```
   Operators                                              Agents, apps, people who use agents
       │                                                                  │
       ▼                                                                  ▼
┌──────────────── Ops server (one per tenant) ───────────┐   ┌────── Agent server (1..N) ──────┐
│ Hive Ingress · Hive:Magnus Ops                         │   │ Hive Ingress · Hive:Magnus Agents│
│ Oathweave      identity for the whole tenant           │◄──┤ Emberpath     model gateway      │
│ Hive Registry  inventory of every installation         │   │ HiveMem       memory (+ Qdrant)  │
│ Magnus         fleet management (+ terminal gateway)   ├──►│ HiveSkills    skills             │
│ Cindertrace    optional security events               │   │ Emberfold     context engine     │
│ Embermend      optional                                │   │ ChatterMost   chat               │
│ Ardent Project Studio   optional                       │   │ agent profiles (through Magnus)  │
└────────────────────────────────────────────────────────┘   └──────────────────────────────────┘
        ──►  Ops calls the Agent server            ◄──  the three allowed calls back (see rule 4)
```

## What each kind installs

| Ops server | Agent server |
|---|---|
| Hive Ingress and the Hive:Magnus Ops UI | Hive Ingress and the Hive:Magnus Agents UI |
| Oathweave with its Redis: the tenant's only identity service | Emberpath |
| Hive Registry: the tenant's only one | HiveMem with its Qdrant |
| Magnus with its PostgreSQL and Redis, and the optional web terminal gateway | HiveSkills |
| Cindertrace with its collector and stores (optional) | Emberfold |
| Embermend with its worker and PostgreSQL (optional) | ChatterMost with its PostgreSQL |
| Ardent Project Studio (optional) | |

An Agent server has no Oathweave and no Registry of its own. It trusts the Ops server's Oathweave
and reports its inventory to the Ops server's Registry. Inference stays external, as before.

## The isolation rule

A break-in on one Agent server may affect only the data on that server and the agents on nodes
bound to it. It must not be able to mint identity, command nodes bound elsewhere, or reach
another Agent server.

The Ops server is the trust root: whoever controls it controls the fleet. It therefore carries
as little as possible and restricts management access to operators.

## The rules the design holds to

1. **Oathweave runs on the Ops server only.** An Agent server can never issue identity.
2. **Ardent Project Studio runs on the Ops server**, because it holds a Magnus credential.
3. **Cindertrace and its collector run on the Ops server.** The managed collector
   can ingest external sources. [Linked audit collection](../deployment/OPS.md#cindertrace-and-agent-server-audit)
   is still missing.
4. **An Agent server calls the Ops server for three things only**, all on one HTTPS origin:
   Oathweave's public endpoints and the server's own link endpoints; the server's own record in
   the Registry; and the Magnus link of the server's own host agent. It never calls the Magnus
   API, Cindertrace, Embermend, Studio or a database.
5. **Everything else flows from Ops to the Agent server**: the Ops ingress, Magnus (agent
   identities and skills), and Studio (memory).
6. **Agent nodes** use the product ports of their own Agent server, and reach the Ops server
   only over the Magnus agent link.
7. **The Ops server never runs agents.** Magnus refuses agent profiles on the Ops node. An Agent
   server may run them, and that is the usual setup: several profiles on the Agent server itself,
   bound to that server's products. Other nodes can run agents bound to an Agent server too.
   Profiles are created from Hive:Magnus Ops.
8. **The Ops controller never runs from an Agent server.** An Agent server's installer holds
   only that server's own credentials.
9. **The Ops server restricts management access to operators.** An installation may add a second source
   class that reaches only the sign-in and token paths, for people who use an Agents UI but do
   not operate the fleet. The firewall rules behind rules 4 to 6 are written at install and
   checked by `doctor`.

The Agent installer disables Emberpath’s Oathweave admin bridge and sets HiveSkills to
pull mode. Magnus fetches pending deployments from the Agent server.

### What the split does not protect against

- **A compromised Ops server.** It is the trust root.
- **Two kinds on one machine.** An Ops server and an Agent server may share a machine, and a
  converted 3.x installation starts that way. The software boundaries apply, but a shared kernel
  provides no host isolation.
- **Agents beside their own services.** Profiles share the host with its products. Keep
  the profile owner unprivileged and check its group membership and sudo access yourself.

- **A compromised Agent server acting within its own reach.** It can act as the people signed in
  to it, show them a false sign-in page (passkeys resist this, passwords do not), and hand crafted
  content to Ops features that read from it.

## How an Agent server joins

Joining follows the ceremony Magnus already uses to enroll a node:

1. An operator issues a one-time join token on the Ops server. Only its hash is stored, it
   expires within an hour, and it carries the Ops address and certificate fingerprint for the
   installer to pin.
2. The Agent server's installer creates its own signing key and client secrets, and sends the
   Ops server only public material: its address, public key, product list, certificate and the
   hashes of its secrets, with a signed proof that it holds the key. The Ops server never holds
   an Agent server's secrets.
3. The new server waits as pending until an operator approves it, after comparing the key
   fingerprint shown on both sides.
4. The Agent server reads its link document from the Ops server and configures its products
   from it.

An Agent server can leave. An operator can suspend or revoke it. Existing short-lived
access tokens can remain valid until expiry.

## Identity across servers

- **Tokens name one server.** A token's audience is `product@server`, for example
  `hivemem@agents-1`, so a token accepted by one Agent server is refused by every other.
- **Access is granted per server.** An operator decides who may use which Agent server. A
  converted 3.x installation keeps its existing access unchanged.
- **Sign-in happens on the Ops server.** The Agents UI sends the browser to the Ops sign-in
  page and receives tokens for its own server only. Passwords and passkeys are entered on the
  Ops address and nowhere else, and existing ones keep working.
- **No credential of an Agent server can administer identity** or name another server.

## The Registry

The tenant has one Hive Registry, on the Ops server. It holds one record for the Ops
installation and one per Agent server: installed products, history, setup items and
observations. An Agent server may write only its own record. If Ops is unreachable,
inventory and observations queue locally. Use `hive.sh link sync` to retry delivery.
Operations such as joining and upgrading require a live connection.

## The two UIs

HiveXUI remains one code base and is built in two editions:

| Hive:Magnus Ops | Hive:Magnus Agents |
|---|---|
| Installation, setup and installed software | Its own installation, setup and installed software |
| Fleet (Magnus) and Ardent Project Studio | Model gateway (Emberpath) |
| Identity (Oathweave) | Memory (HiveMem) |
| Security (Cindertrace) and Oathweave incidents | Skills (HiveSkills) |
| Embermend | Chat (ChatterMost) |
| Agent servers: list, approve, suspend, revoke | |

Agent 360 shows local data. Open the appropriate console for records on another server.

## Installing and upgrading

Each release carries two signed manifests under one version number. Follow the
[Ops guide](../deployment/OPS.md) once per tenant and the
[Agent guide](../deployment/AGENT_SERVERS.md) once per Agent server.
Each kind occupies one host. The link requires compatible protocols.
Starting with 4.0.7, a linked Agent server can upgrade in place.
For [native profile backups](../deployment/BACKUPS.md), the coordinator needs the Ops configuration.

## Coming from 3.x

Follow the [upgrade paths](../UPGRADING.md) to 3.25.9 and the
[split procedure](../deployment/SPLIT_MIGRATION.md). Rehearse on a restored copy before
promoting the two installations on the same machine. Ops retains identity and signing keys.
Retarget native clients and verify their new routes before retiring compatibility routes.
Keep the original controller and verified backup for recovery.

## Link operations in 4.0.10

Ops can collect Agent audit records through the [managed collector](../deployment/OPS.md#cindertrace-and-agent-server-audit).
The controller [rotates link credentials](../deployment/LINK_PROTOCOL.md#credential-rotation).
Run `doctor` to check link health, owner privileges and shared-machine warnings.
The Ops Actors page shows server assignments and links to authorized product records.
Emberpath no longer proxies identity administration. Magnus pulls approved skill
deployments from linked HiveSkills registries.

## Not yet in a release

- Merged views across servers.
- Moving an Agent server to a separate host through the controller and distributing one
  installation across multiple hosts.
