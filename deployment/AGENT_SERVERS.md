# Hive Agent servers

Each Agent server has its own HTTPS origin and local product state. Use the tenant ID, Ops
origin and public CA provided by the Ops operator. Obtain a one-time join token and keep it
in a protected file or enter it at the installer prompt.

```sh
./hive.sh install --kind agents --release VERSION
```

Check [browser access on both servers](FIREWALL.md#browser-access-on-a-new-installation)
before joining. The installer shows the Agent key's fingerprint. The Ops operator approves
that exact fingerprint before the installer starts the products.
After activation, open the Agent console and sign in
with an Ops account that has a role on this server.

For a saved configuration, submit the join first. Use the public CA that validates the Agent
console certificate. After Ops approves the key, check the link and run the signed installation.

```sh
./hive.sh join --config installation.json --agent-ca-file /opt/hive/agent-ca.pem --join-token-file /run/hive/join-token
./hive.sh link status --config installation.json
./hive.sh install --config installation.json --release VERSION --yes
```

To install the native Magnus node, use an Ops-issued node enrollment token bound to this Agent
server. The agent uses the exact HTTPS origin in the approved Ops link, including a custom
console port. The signed Agents manifest pins the package and the
Agent link pins its Ops trust anchor.

The guided Agent installer offers native enrollment after the products start. Have the bound
enrollment token ready. The privileged host service uses the
root-owned `/opt/magnus-agent` directory. Review and re-enroll any independent native
installation before assigning it to this Agent server.

If issuance returns HTTP 409 with `AGENT_SERVER_UNAVAILABLE`, verify approval,
[reconcile on Ops](OPS.md#reconcile-the-directory) and wait for **Current**
inventory. Other conflicts require checking the specific node binding.

From the Ops controller, use the registered Magnus node ID and the linked Agent server ID to
issue the token into a new owner-only file. Deliver it securely to the Agent host operator.

```sh
./hive.sh magnus-agent issue-node-token NODE-ID SERVER-ID --config installation.json --token-output /run/hive/node-token
```

```sh
./hive.sh magnus-agent install --config installation.json --enrollment-token-file /run/hive/node-token
./hive.sh magnus-agent status --config installation.json
```

For callbacks, register the Agent’s approved HTTPS origin in Fleet and include
the actual control-plane source addresses in `firewall.ops`. The native agent
remains bound to loopback. The ingress reaches it through a private socket and
verifies the server certificate. See [callback migration](../UPGRADING.md#move-callbacks-to-the-hive-server-origin)
for nodes that already use a direct listener.

### Approve managed Ardent actions

After the first healthy heartbeat, run this from the Ops controller. Use the SSH operator
of the Agent host and its installation directory. Verify the SSH host key before connecting.
The operator needs sudo on the Agent host to inspect the installation and native account.
Use `--ssh-config FILE` and `--sudo-password-file FILE` for the Agent host if needed.

```sh
./hive.sh magnus-agent prepare-ardent NODE-ID SERVER-ID /opt/agents --host deploy@agent.example.com --config installation.json
```

Check the server origin, node ID, account and empty history before confirming. Ops checks
the directory and both keys, then repeats the host inspection after approval. Restart the
review if it expires after two minutes. Existing work or unexpected owner privileges require
independent review. This grant leaves general commands, cron and web terminals disabled.

`hive.sh link sync` retries delivery of queued inventory and observations. To leave the tenant,
run `hive.sh leave --config installation.json` and confirm the prompt. Ops ends the link, and
the host retains its local product data.

## Upgrading an existing Agent server

Starting with Hive 4.0.7, use the new signed controller with the existing Agent configuration.
The controller checks the active Ops link and its approved origins, protocol and products before
staging. It takes a stopped backup, rehearses the signed release on a copy, and synchronizes the
new inventory with Ops after activation.

```sh
./hive.sh upgrade --config installation.json --ops-config ops.json --release VERSION
./hive.sh link sync --config installation.json --release VERSION
```

Run the upgrade from one trusted controller with both host transports. For
remote hosts, set the SSH target, pinned `sshConfig` and protected
`sudoPasswordFile` in each controller-side host entry as needed. The two
files can stay on the controller. The Registry tool uses the private link
directory owner for existing links even when SSH uses sudo. If that owner
differs from the installation owner, check installation provenance before
retrying. Keep the original keys and permissions.

An installer-owned Agent
requires `--ops-config` for upgrades. Without its ownership marker the option
can be omitted. A stores-only backup cannot restore a native profile. Rehearse
a coordinated backup before upgrading and keep the original signed pair. To recover the previous Agent release,
use the verified pre-change archive and its original signed controller.

For 4.1.1, use the ordinary upgrade command above on installations with
an initializer receipt. The service reading the ingress file may have a
different owner from the controller that manages the receipt. Keep both
owners and the original file permissions.

An Agent created by a completed 4.0.3 split may never have had an initializer
receipt. For that installation only, set `HIVE_SPLIT_INGRESS_SOURCE` for the
upgrade to the absolute path of the retained source suite on the Agent host.
Verify the original split transaction, promotion record, signed Agent release
and deployment input pins before proceeding. Preserve the previous file and
the upgrade evidence. If proof is missing, stop and recover it from the
matching installation. Never copy another server's receipt, change ownership
to force a match or repeat the split.

### Rehearsing a 4.0.20 Agent archive after 4.1.0

The 4.1.0 and 4.1.1 upgrades refresh the signed Agent Caddyfile before
taking the automatic stopped backup. When staging a rehearsal, the 4.0.20 controller
checks the current file against the original installation plan. A changed
input stops staging before quiescence. Preserve the original configuration
and all plan receipts.

1. Verify the exact archive, installation identity, current configuration
   and both signed controllers. Confirm the previous Caddyfile matches the
   old template and the active file matches the new template, the initializer
   receipt and the archive. Compare the original deployment input digest
   with the old template substituted offline. Stop on any other difference.
   The [isolated test](../scripts/ci/split/review-agent-recovery.sh) shows
   that comparison for a local core installation.
2. For **rehearsal only**, make an owner-only copy of the original Agent
   configuration beside it, changing only `configurationRevision` to an unused
   value. Review the 4.0.20 plan and run `rehearse` on the verified archive
   with that copy. Confirm the archive hash, isolation and successful result.
3. For an approved [restore](BACKUPS.md), use the **original** configuration
   and matching signed controller for reconciliation, restore and link sync.
   Retain the required Ops peer and native coverage. Reconcile subsequent
   writes before authorizing any restore. Verify the link fingerprint, inventory,
   data, ingress and any native bindings before resuming service.

## Maintain an approved server

On an Agent server use `./hive.sh link rotate-key --config installation.json` for
its signing key or `./hive.sh link rotate-secret --config installation.json` for its
product credentials. Repeat an interrupted operation before another rotation.
See [rotation and recovery](LINK_PROTOCOL.md#credential-rotation).

On Ops, choose the access mode with a recent operator credential. The default
`explicit` requires per-server grants. Review tenant roles before selecting
`tenant-wide`, which can give more people access.

```sh
./hive.sh agent-servers access-mode SERVER-ID explicit --config installation.json --operator-token-file /run/hive/operator-token
```
## Move an existing Emberfold provider to the linked HTTPS origin

An upgraded Agent server may still point its default Emberfold provider at a
retired standalone Emberpath port. Check the route before upgrading. If the
installation has an Emberfold HTTP provider named `emberpath` using
`EMBERPATH_API_KEY` and the issuer hostname on port 4020, the signed controller
can stage the new route. The target is always the approved Agent origin plus
`/v1`. Verify that the running Emberfold service can reach that exact origin
over trusted HTTPS, that its key lists the intended model, and that a synthetic
request reaches the approved provider. Keep the key out of command arguments.

Use the new signed controller with a protected copy of the Agent configuration
that names the new release. Keep the original file and its signed controller.
The staging command requires the active link, a completed transaction and the
original pinned inputs. It accepts only the standard source directory containing
`service.json` and `authority.pem`. It keeps the certificate, key reference,
model, other providers, enrollment and original configuration intact.

```bash
umask 077
./hive.sh emberfold-route --config candidate.json > route-plan.json
jq . route-plan.json
# Check the installation, active plan, release, target, file digests and destination.
./hive.sh emberfold-route --config candidate.json \
  --apply-plan "$(jq -er .plan route-plan.json)" > staged.json
jq -e '.staged' staged.json
jq --slurpfile route staged.json \
  '.components.emberfold.configDirectory=$route[0].configDirectory |
   .configurationRevision=("route-"+$route[0].plan)' candidate.json > linked.json
./hive.sh plan --config linked.json
```

Staging creates a separate protected directory. No service restarts. A changed
plan, a different approval or an unexpected existing directory stops staging.
Take the normal verified backup **after staging** with the active controller
so the archive contains both configurations. Rehearse it with the candidate
controller and `linked.json`. Verify the isolated Emberfold config and mount,
then upgrade with that same reviewed file. The upgrade also backs up the stopped
system and rehearses the change before activation. Verify link sync, health and
a synthetic summary through Emberfold itself. Retire temporary transport only
after successful HTTPS verification. For recovery retain the original archive,
both configuration files and the signed controllers. Follow [backup and restore](BACKUPS.md)
with write reconciliation. Never change a pin or admission receipt by hand.
