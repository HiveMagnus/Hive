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
server and the Ops Magnus listener port. The signed Agents manifest pins the package and the
Agent link pins its Ops trust anchor.

The guided Agent installer offers native enrollment after the products start. Have the Ops
listener port and bound enrollment token ready. The privileged host service uses the
root-owned `/opt/magnus-agent` directory. Review and re-enroll any independent native
installation before assigning it to this Agent server.

From the Ops controller, use the registered Magnus node ID and the linked Agent server ID to
issue the token into a new owner-only file. Deliver it securely to the Agent host operator.

```sh
./hive.sh magnus-agent issue-node-token NODE-ID SERVER-ID --config installation.json --token-output /run/hive/node-token
```

```sh
./hive.sh magnus-agent install --config installation.json --magnus-port 4000 --enrollment-token-file /run/hive/node-token
./hive.sh magnus-agent status --config installation.json
```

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
./hive.sh upgrade --config installation.json --release VERSION
./hive.sh link sync --config installation.json --release VERSION
```

Supply `--ops-config PATH` alongside the Agent configuration to include installer-owned native
profiles through their linked Ops backup coordinator. To recover the previous Agent release,
use the verified pre-change archive and its original signed controller.

## Activating reviewed recovered product stores

For a cross-tenant adoption, first join and approve a **new** Agent in the destination tenant.
Run `init` with its fresh bootstrap configuration to generate the Agent's TLS, runtime and link
configuration. Use the same signed release for initialization, rehearsal and adoption. An
initializer from an earlier release needs a fresh target layout. Keep the target inactive.
Prepare an explicit deployment configuration without `bootstrap` and run `plan`.

The adoption path is limited to the Emberpath, HiveMem and Qdrant stores of a qualified stopped
Suite 3 bridge, plus the new Agent's HiveXUI and ingress. Both signed releases must agree on all
three storage formats and service owners. Keep the original Suite 3 installation fenced.
Rehearse the exact archive in isolation, then stage only the reviewed product data and config
under the initialized Agent. Rebind the old account to its reviewed new issuer and subject while
preserving the product-local account IDs and store keys. Preserve the generated Agent runtime,
link, trust and TLS independently of the recovered files. Remove HiveMem's initial-account
setting from the recovered environment.

Keep four private evidence files under the new Agent's `config/.agent-adoption` directory.

- `held.json` records the qualified, held bridge and exact stopped archive.
- `rehearsal.json` records the successful stock isolated rehearsal of that archive.
- `staged.json` binds that source to the target plan, initializer and Agent link and records the
  exact file hashes, modes and numeric owners in the staged product trees.
- `plan.json` is the exact signed plan for the no-bootstrap Agent deployment configuration.

Use an owner-only approval file on the controller with `schema` 1 and the
`planDigest`, `manifestSHA256`, `reviewSHA256`, `heldReceiptSHA256`,
`rehearsalReceiptSHA256`, `stagedReceiptSHA256`, `targetPlanSHA256` and
`linkKeyFingerprint` reached during independent operator review.

```sh
./hive.sh install --config agent-deployment.json --release VERSION --agent-adoption approval.json --yes
```

The controller verifies that the approved Ops key is active and checks the staged evidence and
empty target Docker project under the host lock. It checks the payload again before starting
anything. This path skips fresh product initialization so the recovered stores keep their
existing accounts. Keep external writers fenced until both Agent link and product checks pass.
If activation was interrupted after any target container started, use the held receipts to
review recovery before retrying. Preserve and reconcile any newly accepted writes before
returning to the original bridge.

## Maintain an approved server (unreleased)

On an Agent server use `./hive.sh link rotate-key --config installation.json` for
its signing key or `./hive.sh link rotate-secret --config installation.json` for its
product credentials. Repeat an interrupted operation before another rotation.
See [rotation and recovery](LINK_PROTOCOL.md#credential-rotation-unreleased).

On Ops, choose the access mode with a recent operator credential. The default
`explicit` requires per-server grants. Review tenant roles before selecting
`tenant-wide`, which can give more people access.

```sh
./hive.sh agent-servers access-mode SERVER-ID explicit --config installation.json --operator-token-file /run/hive/operator-token
```
