# Hive Ops

An Ops installation runs Oathweave, Hive Registry and Magnus for a tenant. Its Agent servers use
the tenant's Ops sign-in and report their own inventory. Choose a stable HTTPS origin before
enrolling users. Oathweave uses that origin for passkeys and browser sign-in.

From a verified Hive 4 checkout, run the guided installer on the intended Ops host.

```sh
./hive.sh install --kind ops --release VERSION
```

Give the installer a public Ops CA certificate that validates the console certificate. Share the
public CA with operators installing Agent servers. Configure the intended operator, browser,
Agent server and node source ranges in the [firewall policy](FIREWALL.md).

Open **Agent servers** in HiveXUI Ops to create a one-time join token. Give the token to the
Agent server operator through a protected channel. When the request appears, compare the key
fingerprint with the fingerprint printed on the Agent host and then approve it. In **Access**,
assign each person the role they should have on that server.

### Administrator product access

After creating a personal administrator account in Oathweave, run these commands on
the Ops controller with the Ops configuration. Replace `USERNAME` with the exact account
name. Review the proposed grants before confirming. Setup uses sudo on the product hosts.

```sh
./hive.sh admin-access list --config installation.json
./hive.sh admin-access setup USERNAME --config installation.json
./hive.sh admin-access status USERNAME --config installation.json
```

For access to a linked Agent server, open **Access** in Hive:Magnus Ops and assign
the account a role on that server.

### Reconcile the directory

After approving a link in the Ops console, run this command on the Ops controller.
The browser updates Oathweave. Only the controller writes the corresponding Registry
record. Also reconcile after a browser suspension, resumption or revocation, or if
Registry was unavailable during a command-line change.

Use a recent Ops operator access token in a file readable only by its owner. The
one-time Agent join token cannot perform this operation.

```sh
./hive.sh agent-servers reconcile --config installation.json --operator-token-file /run/hive/operator-token
```

Check the reconciled count. Wait for **Current** inventory before issuing
a bound Magnus node token. The Ops HTTPS origin accepts the allowlisted, signed node requests.
No additional control-plane port is required. See [existing installations](../UPGRADING.md#move-linked-nodes-to-the-ops-https-origin).
Running a Magnus host agent on Ops itself is optional.
The installed timer on each active Agent server
retries queued inventory. To check immediately, run `./hive.sh link sync --config
installation.json` on that server with its own configuration. A synchronized
result confirms delivery.

See [Agent servers](AGENT_SERVERS.md) for the join and native node setup.

## Optional Ops products

Use the 4.0.11 controller for these commands. On 4.0.9,
adding a product can stop at console validation or a local HiveMem requirement.

The Ops controller manages three optional applications. Choose the ones you need.

| Product | Add on Ops | Remove on Ops |
|---|---|---|
| Cindertrace for security events | `./hive.sh add cindertrace` | `./hive.sh remove cindertrace` |
| Embermend for security assessments | `./hive.sh add embermend` | `./hive.sh remove embermend` |
| Ardent Project Studio for team projects | `./hive.sh add ardentstudio` | `./hive.sh remove ardentstudio` |

Pass `--config PATH` for the Ops installation. Review the backup and change plan
before confirming. Studio uses Magnus on Ops and the linked Agent directory for
memory. Keep the Cindertrace collector separate and remove it before Cindertrace.
See [product removal](FULL.md#removing-a-product) for retention and purge options.

An Agent server's approved link names its products. Select the full Agent profile
when joining to include Emberfold and ChatterMost. Local add and remove commands
cannot change an approved product list.

## Cindertrace and Agent server audit

Cindertrace and its managed collector run on Ops. In 4.0.9 the managed collector
receives external source settings only. Hive 4.0.11 includes linked collection with Cindertrace 0.14.1.

The managed credential also admits HiveMem, HiveSkills, ChatterMost and Emberfold
audit records. The collector discovers active servers through Oathweave, checks
each Agent certificate and keeps a separate checkpoint per product and server.
External collectors keep their own source lists.

Allow the Ops collector’s outbound address in each Agent server’s `firewall.ops`
source list. Check the directory and Agent routes with `./hive.sh doctor` on Ops.
If discovery fails, linked polling pauses while configured external sources continue.
See [collector setup](FULL.md#events-from-a-separate-logging-host).
