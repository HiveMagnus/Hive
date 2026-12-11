# Hive Agent servers

Each Agent server has its own HTTPS origin and local product state. Use the tenant ID, Ops
origin and public CA provided by the Ops operator. Obtain a one-time join token and keep it
in a protected file or enter it at the installer prompt.

```sh
./hive.sh install --kind agents --release VERSION
```

The installer shows the Agent key's fingerprint. The Ops operator approves that exact fingerprint
before the installer starts the products. After activation, open the Agent console and sign in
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

`hive.sh link sync` retries delivery of queued inventory and observations. To leave the tenant,
run `hive.sh leave --config installation.json` and confirm the prompt. Ops ends the link, and
the host retains its local product data.
