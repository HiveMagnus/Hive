# Hive 4: one Ops server, many Agent servers

> **Status: planned.** This document records the design decided on 2026-12-10 for the next major
> release, Hive 4.0.0. Nothing here is released yet. Every 3.x release installs and upgrades as
> the [README](../README.md), [the architecture](HIVE_ARCHITECTURE.md) and the
> [deployment guides](../deployment/README.md) describe.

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
│ Cindertrace    security events (+ collector)           │   │ Emberfold     context engine     │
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
| Cindertrace with its collector and stores | Emberfold |
| Embermend with its worker and PostgreSQL (optional) | ChatterMost with its PostgreSQL |
| Ardent Project Studio (optional) | |

An Agent server has no Oathweave and no Registry of its own. It trusts the Ops server's Oathweave
and reports its inventory to the Ops server's Registry. Inference stays external, as before.

## The isolation rule

A break-in on one Agent server may affect only the data on that server and the agents on nodes
bound to it. It must not be able to mint identity, command nodes bound elsewhere, or reach
another Agent server.

The Ops server is the trust root: whoever controls it controls the fleet. It therefore carries
as little as possible and is reachable by operators only.

## The rules the design holds to

1. **Oathweave runs on the Ops server only.** An Agent server can never issue identity.
2. **Ardent Project Studio runs on the Ops server**, because it holds a Magnus credential.
3. **Cindertrace and its collector run on the Ops server.** The collector pulls audit records
   from Agent servers; nothing on an Agent server pushes to it.
4. **An Agent server calls the Ops server for three things only**, all on one HTTPS origin:
   Oathweave's public endpoints and the server's own link endpoints; the server's own record in
   the Registry; and the Magnus link of the server's own host agent. It never calls the Magnus
   API, Cindertrace, Embermend, Studio or a database.
5. **Everything else flows from Ops to the Agent server**: the Ops ingress, Magnus (agent
   identities and skills), Studio (memory) and the Cindertrace collector.
6. **Agent nodes** use the product ports of their own Agent server, and reach the Ops server
   only over the Magnus agent link.
7. **The Ops server never runs agents.** Magnus refuses agent profiles on the Ops node. An Agent
   server may run them, and that is the usual setup: several profiles on the Agent server itself,
   bound to that server's products. Other nodes can run agents bound to an Agent server too.
   Profiles are created from Hive:Magnus Ops.
8. **The Ops controller never runs from an Agent server.** An Agent server's installer holds
   only that server's own credentials.
9. **The Ops server is reachable by operators only.** An installation may add a second source
   class that reaches only the sign-in and token paths, for people who use an Agents UI but do
   not operate the fleet. The firewall rules behind rules 4 to 6 are written at install and
   checked by `doctor`.

Two calls that exist in 3.x break rule 4 and are removed: Emberpath's administrative client in
Oathweave, and the HiveSkills executor's call into Magnus. In Hive 4, Magnus fetches pending
skill deployments from each Agent server instead.

### What the split does not protect against

- **A compromised Ops server.** It is the trust root.
- **Two kinds on one machine.** An Ops server and an Agent server may share a machine, and a
  converted 3.x installation starts that way. The software boundaries apply, but a shared kernel
  is not isolation; `doctor` says so until the Agent server has a machine of its own.
- **Agents beside their own services.** Profiles on an Agent server share that machine with its
  products. Their account stays unprivileged, without Docker or sudo rights, and `doctor` checks
  it.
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

An Agent server can rotate its key and secrets, leave, or be suspended or revoked by an
operator. Its tokens stop working within fifteen minutes of a revocation.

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
observations. An Agent server may write only its own record. When the Ops server cannot be
reached, an Agent server's commands still run locally and the record is brought up to date
afterwards; only joining, leaving gracefully and adding a product need the Ops server.

## The two UIs

HiveXUI remains one code base and is built in two editions:

| Hive:Magnus Ops | Hive:Magnus Agents |
|---|---|
| Installation, setup and installed software | Its own installation, setup and installed software |
| Fleet (Magnus) and Ardent Project Studio | Model gateway (Emberpath) |
| Identity (Oathweave) and actors | Memory (HiveMem) |
| Security (Cindertrace) and incidents | Skills (HiveSkills) |
| Embermend | Chat (ChatterMost) |
| Agent servers: list, approve, suspend, revoke | |

Agent 360, search and the inbox are in both, each over the data its own server holds. In 4.0 a
record that lives on another server opens there through a link, with single sign-on. Merged
views in Hive:Magnus Ops are planned for 4.1.

## Installing

Each release carries two signed manifests under one version number, one per kind, and the site
offers one script for each:

- `install-ops.sh` installs the Ops server. A tenant runs it once.
- `install-agents.sh` installs an Agent server and joins it to an Ops server with a join token.
  The token is read from a file or typed at the prompt, never passed on the command line.

Each kind is then upgraded, backed up and restored on its own schedule with the same `hive`
commands as today. An Ops server accepts Agent servers of the same major version. In 4.0 each
kind lives on one host.

## Coming from 3.x

An existing installation is converted in place:

1. Upgrade to the last 3.x release. It is the only release 4.0 converts from.
2. Run the conversion. It takes a full backup, rehearses on a restored copy, and then turns the
   installation into an Ops server plus an Agent server on the same machine, already joined. The
   data of Emberpath, HiveMem, HiveSkills, Emberfold and ChatterMost moves to the Agent server.
3. Agent profiles on the machine keep running and belong to the Agent server.

The console address, sign-ins and node agents do not change. Addresses that agents already use
keep working through compatibility routes until the agents are pointed at the Agent server.
From the first start of 4.0 the way back is the backup taken in step 2.

Moving that Agent server to a machine of its own, which is what gives a converted installation
real isolation, is planned as the first addition in 4.1.

## What is planned when

| Stage | Content |
|---|---|
| Groundwork, in 3.x-compatible product releases | Configurable token audiences; run-time registration in Oathweave; Agent-server bindings in Magnus; pulled skill deployments; multi-source audit collection, with new audit exports in ChatterMost and Emberfold; UI editions; the multi-installation Registry; two manifests |
| 4.0.0 | The two installation kinds and their installers; joining and leaving; the firewall checks; redirect sign-in for the Agents UI; in-place conversion of 3.x; removal of the two calls that break rule 4 |
| 4.1 | Moving an Agent server to another machine; merged views in Hive:Magnus Ops; multi-host kinds |

This document is updated as the stages land. Until 4.0.0 is released, the
[3.x architecture](HIVE_ARCHITECTURE.md) is the description of what runs.
