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

If a link operation succeeded in Oathweave while the Registry was unavailable, reconcile it
from the Ops controller using a private file containing the recent operator token.

```sh
./hive.sh agent-servers reconcile --config installation.json --operator-token-file /run/hive/operator-token
```

See [Agent servers](AGENT_SERVERS.md) for the join and native node setup.

## Cindertrace and Agent server audit

Cindertrace and its managed collector run on Ops. In 4.0.9 the managed collector
receives external source settings only. The following changes require the next
controller and the corrected Cindertrace collector.

The managed credential also admits HiveMem, HiveSkills, ChatterMost and Emberfold
audit records. The collector discovers active servers through Oathweave, checks
each Agent certificate and keeps a separate checkpoint per product and server.
External collectors keep their own source lists.

Allow the Ops collector’s outbound address in each Agent server’s `firewall.ops`
source list. Check the directory and Agent routes with `./hive.sh doctor` on Ops.
If discovery fails, linked polling pauses while configured external sources continue.
See [collector setup](FULL.md#events-from-a-separate-logging-host).
