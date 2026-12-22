# From two empty hosts to a running agent

Tested on 13 December 2026 with the signed Hive 4.0.11 pair on Ubuntu 24.04.
Ops manages identity and the fleet. The Agent server runs the profile, memory
and model gateway. This walkthrough uses a llama.cpp endpoint directly.

## Before you start

- Two supported Linux hosts, each with the verified 4.0.17 checkout, Git and
  a sudo-capable operator. Use a fresh account with UID and GID 1000. The
  installer can set up Docker and the native agent’s Node.js runtime.
- Two HTTPS names, each resolving from the other server and the browser.
  Each host needs its own matching certificate and protected key. Keep the
  public CA certificates available on both hosts. Use a browser that trusts
  them. Examples below use separate certificates in the operators’ home directories.
- The trusted source networks for the [firewall](FIREWALL.md). Include
  the operator and browser addresses, the Agent source that reaches Ops
  and the Ops source that reaches the Agent. Allow the node to reach the
  Ops HTTPS origin. Allow the Ops control plane to reach the Agent HTTPS origin.
  Keep the native management socket private to the ingress.
- A protected channel for two different single-use tokens. For the fresh-node
  inspection, set up SSH from Ops to the Agent operator with a verified host
  key and non-interactive sudo. The example uses `$HOME/review.ssh` for SSH
  settings. The inspection runs as the installer operator, never as the profile owner.
- An OpenAI-compatible model endpoint reachable from the Agent host and the
  exact model name it serves. The trial used Qwen4-35B-A3B on llama.cpp.

Run commands from the checkout on the indicated machine. Keep both terminals open.
The examples use `ops` for both the Ops installation and the tenant, and
`agents` for the Agent installation. Substitute your addresses and account names.

## 1. Install Ops

On the Ops host, as the operator, run

```sh
./hive.sh --release 4.0.17
```

Answer **yes** to local preparation and review the proposed prerequisite
changes before allowing sudo. The installer starts a shell with Docker group
access. Members control Docker and effectively have root privileges.

| Prompt | Ops answer | Agent answer in step 3 |
| --- | --- | --- |
| Installation kind (ops/agents) | `ops` | `agents` |
| Installation name | `ops` | `agents` |
| Tenant name | `ops` | `ops` |
| Installation directory on this host | `/opt/ops` | `/opt/agents` |
| Console HTTPS origin | `https://ops.example.com` | `https://agents.example.com` |
| HTTPS bind address | Ops interface address | Agent interface address |
| HTTPS listener port | `443` | `443` |
| Console certificate file on this host | Absolute path to the Ops certificate | Absolute path to the Agent certificate |
| Protected console private key file on this host | Absolute path to the Ops key | Absolute path to the Agent key |
| Bootstrap account name | `admin` | `admin` |
| Bootstrap account email | `admin@example.com` | Same address |
| Operator source CIDRs (comma separated) | Trusted operator sources | Trusted operator sources |
| Managed node source CIDRs (blank for none) | Agent host source | Agent host source |

Allow creation of the installation directory. On Ops, pin the public CA for
this console, enter additional browser sign-in sources and the linked Agent
server source CIDRs. At **Write protected
installation configuration to**, press Enter to keep the proposed path. Check
the exact plan, then approve it. Accept the offer to install the `hive` command.
Open a new login shell for Docker group access and return to the checkout.

Sign in to the Ops console using the initial account in
`/opt/ops/config/initial-credentials.env`. Keep that file private.
Open **Agent servers**. The list should be empty.

## 2. Obtain a join token on Ops

If the Ops host itself is outside the console access list, a local login
request can return 404. Keep the access list narrow. Create the join token
in **Agent servers** from an allowed workstation. For step 3, pass a recent
authorized operator access token from a protected file on that workstation
over SSH to the verified Ops host, substituting your SSH destination:

```sh
ssh ops.example.com 'cd hive && ./hive.sh agent-servers reconcile --config ~/.config/hive/ops/installation.json --operator-token-file - --non-interactive' < "$protected_file"
```

Remove the temporary token file after use. Skip the local login example
below when using this route.

In the Ops terminal, use the following function for the fresh bootstrap
account. It reads the protected credentials, verifies TLS and passes a recent
Oathweave access token directly to the controller. The example trusts the
same self-signed Ops certificate used in the trial. For a CA-issued certificate,
point `ca` at the trusted CA bundle. After changing the bootstrap password
or enabling MFA, use a fresh authorized operator session instead.

```bash
set -o pipefail
umask 077
config=$HOME/.config/hive/ops/installation.json
origin=$(jq -er .origin "$config")
ca=$(jq -er .bootstrap.certificateFile "$config")
dir=$(jq -er '.hosts[.console.host].directory' "$config")
operator() (
  jq -Rn '[inputs|capture("^(?<key>SEED_ADMIN_USERNAME|SEED_ADMIN_PASSWORD)=(?<value>.*)$")]|from_entries|{username:.SEED_ADMIN_USERNAME,password:.SEED_ADMIN_PASSWORD}' < "$dir/config/initial-credentials.env" |
    curl -fsS --cacert "$ca" -H 'Content-Type: application/json' --data-binary @- "$origin/api/oathweave/auth/login" |
    jq -er .accessToken
)
operator | ./hive.sh agent-servers token --config "$config" --operator-token-file - --non-interactive |
  jq -er '.token|select(startswith("hjt_1."))' > "$HOME/join.token"
```

Transfer the contents of `join.token` through the protected channel. Keep
the Ops shell open for reconciliation. Never put the token in a command line.

## 3. Join the Agent server

On the Agent host run

```sh
./hive.sh --release 4.0.17
```

Follow the preparation prompts and the Agent column in step 1. Choose
`core` at **Agent product profile (core/full)**. Paste the join token at
**One-time Ops join token**. Check that the displayed Ops address matches
your Ops origin before proceeding. Enter `ops` for **Ops installation name**,
the path to the public CA pinned by the join token, the Agent console client
source CIDRs and the Ops source CIDRs for product access.

Keep the default configuration path. Review and accept the plan. Supply
the Agent’s public CA at **Agent console public CA certificate to register
with Ops**. Leave the terminal waiting at the fingerprint prompt.

1. On Ops, refresh **Agent servers**. Verify the pending server ID and origin.
   Choose **Approve**, enter the fingerprint printed by the Agent terminal
   and choose **Approve link**. Stop on any mismatch.
2. Once the row says **Active**, answer yes to **The fingerprint has been
   approved in Ops. Continue?** in the Agent terminal.
3. After browser approval, reconcile the Ops Registry in the Ops terminal.

```bash
operator | ./hive.sh agent-servers reconcile --config "$config" --operator-token-file - --non-interactive
```

Before issuing a node token, check **Agent servers** for **Current**
inventory. Approval alone can leave a short interval when Magnus refuses
issuance with HTTP 409. Check reconciliation and allow the Agent timer to
sync before trying again.

On Ops, open **Agent servers → Access**. Search for `admin`, select that
user and the **Operator** role, then choose **Assign role**. Confirm the
assignment appears. This allows sign-in. Product permissions depend on the
role’s grants. Verify **Continue to Ops sign-in** on the Agent console.
Keep the Agent terminal at the offer to install the linked Magnus host agent.

## 4. Register and enroll the node

On Ops open **Magnus → Fleet → Nodes → Register node**. Enter `agents` as
the node name and the Agent’s exact DNS hostname without the scheme or
port if using separate fields. Set the port to the Agent server’s HTTPS port.
In a console with **Connection**, choose **Hive server** and enter the exact
enrolled Agent HTTPS origin instead. Select the host’s OS and architecture. Choose
**Register node**, then click the **node name** in the table. Copy the last
segment of `/fleet/nodes/NODE-ID`. This is the Magnus node ID. The server ID
is the installation name `agents`.

In the Ops terminal, substitute that node ID and review both IDs before
running the command. The token output path must be new.

```sh
./hive.sh magnus-agent issue-node-token NODE-ID agents --config "$config" --token-output "$HOME/node-token" --non-interactive --yes
```

Deliver this second token securely. In the Agent terminal answer yes to
**Install the linked Magnus host agent and its Node.js runtime on this Agent
server?** The approved link supplies the exact Ops origin. Paste the
node token at **One-time Magnus node token issued for this Agent server**.
Allow installation to finish and accept the `hive` command. Remove the two
spent token files from Ops. From a new Agent login shell, verify the service
is active and its credential is bound.

```sh
./hive.sh magnus-agent status --config ~/.config/hive/agents/installation.json --non-interactive
```

Wait for **Online** in Magnus and **Current** in Agent servers. On the
**Nodes** page check **Signing evidence**. On a fresh pair it must show
**1 of 1 with a key**. This can take another heartbeat after enrollment.
Wait for that count before restarting Magnus or applying the private CA
overlay. Otherwise its startup check can refuse the newly registered node.

If the node
reports a heartbeat but Ardent inventory cannot connect, check the registered HTTPS port,
`firewall.ops`, the native relay socket, hostname resolution and certificate trust
from the Magnus container.

## 5. Approve Ardent and install the package

Use a certificate chain that Magnus and the Agent runtime trust. The
[private certificate notes](#private-certificate-notes) describe the
additional steps used in the trial.

On Ops, review the empty node before granting it managed Ardent actions.
Substitute the node ID, SSH destination, Agent directory and SSH settings.

```sh
./hive.sh magnus-agent prepare-ardent NODE-ID agents /opt/agents --host ubuntu@agents.example.com --ssh-config "$HOME/review.ssh" --config "$config"
```

Check the origin, keys, node and owner, then confirm. The controlled trial
also ran this command with `--non-interactive --yes` after checking the
binding. An active result grants only managed Ardent actions. Existing
profiles or work require independent review. See [Agent servers](AGENT_SERVERS.md).

In Ops open **Magnus → Ardent → Ardent installations**. Find the node,
choose **Install package**, verify 3.10.3 and confirm **Install package**.
Wait for **Installed**.

## 6. Create the agent and check its answer

Open **Ardent profiles → New Agent**. On an empty installation the wizard
opens automatically.

1. **Node** — select the enrolled Agent node, use `first-agent` for the
   profile ID and keep the suggested free API port.
2. **Identity** — review SOUL.md and IDENTITY.md. The trial kept the defaults.
3. **Model** — choose **llama.cpp server**. Enter the reachable OpenAI-compatible
   base URL including `/v1` and the exact model name. Select **Enable Lucent**
   for the compatible version offered by the installer. Keep the required HiveMem enrollment and default skills.
4. **Review** — check the node, model and profile, then select **Deploy**.
   Wait for **HiveMem ready** and **Running**. Lucent is installed and starts
   **Off**. Changing its operating mode is separate from this test.
5. Choose **Open profile → Tasks & Artifacts**. Under **Test research request**,
   enter “Reply with just the answer to 317 plus 126. Do not use tools.”
   Choose **Submit test**, then **Refresh profile** and open the task. Check
   for a completed state, the answer `443` and a model result in the journal.

## Private certificate notes

The trial used separate self-signed certificates. The browser trusted both.
The node verified Ops through the pinned link. Magnus also needed to trust
the node, and the profile needed to trust its local HiveMem endpoint.

For this disposable test only, the Ops operator received the verified public
Agent certificate as `$HOME/agent.crt` and ran the following before step 5.
The overlay recreates Magnus and must be reapplied if the managed container
is recreated. Do this before starting work on a fresh installation.

```sh
cd "$HOME"
docker compose -f /opt/ops/compose.json exec -T magnus cat /config/authority.pem >node-trust.pem </dev/null
printf '\n' >>node-trust.pem
cat agent.crt >>node-trust.pem
chmod 644 node-trust.pem
jq -n --arg path "$HOME/node-trust.pem:/node-trust.pem:ro" '{services:{magnus:{environment:{NODE_EXTRA_CA_CERTS:"/node-trust.pem"},volumes:[$path]}}}' >magnus-trust.json
docker compose -f /opt/ops/compose.json -f "$HOME/magnus-trust.json" up -d --no-deps --wait magnus
```

Return to the checkout. On the Agent host, after enrollment and before
creating the profile, the operator ran this as root for the current boot.

```sh
uid=$(id -u hive-agent)
install -m644 /home/ubuntu/console.crt /run/agent-trust.crt
runuser -u hive-agent -- env XDG_RUNTIME_DIR=/run/user/$uid systemctl --user set-environment NODE_EXTRA_CA_CERTS=/run/agent-trust.crt
```

This user-manager setting is temporary. For a lasting installation, provide
trusted certificate chains across service restarts, upgrades and renewals.
