# Suite 3 migration retired

Hive 4.0.11 and later support fresh installations and upgrades within the
same server kind. A Suite 3 configuration or archive cannot initialize
a Hive 4 deployment. The split command and the related Agent adoption
option have been removed.

For a new tenant, follow [the first-agent walkthrough](FIRST_AGENT.md).
For an existing tenant, [upgrade Ops first](../UPGRADING.md), then
[upgrade each linked Agent server](AGENT_SERVERS.md#upgrading-an-existing-agent-server).

Keep historical backups, approvals and controller checkouts together.
If an older installation is held during a change, preserve its evidence
and use its original signed controller for recovery. Never initialize a
new installation over an existing data directory.
