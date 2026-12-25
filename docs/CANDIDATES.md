# Private Hive candidates

Use this workflow on isolated lab hosts. It has no public tag, package, GitHub Release or
`latest` step. Production continues to use the publisher key and signed stable installations.
A candidate bundles the exact tracked controller tree, two role manifests, dependency inputs,
lab signatures and a signed file and scan inventory. Its identity includes the full Git SHA.
The version suffix orders repeated tests of one proposed version.

## Build and sign

Use a clean Linux checkout of the current `origin/main`, the repository Node version,
Python 3.10+, Git, OpenSSL 3, jq, Bubblewrap, Docker and Buildx. Use a dedicated private
directory outside every checkout. Restrict the lab key to the signing account.

```bash
umask 077
rc=scripts/release/candidate.py
lab="$HOME/.local/share/hive-lab"
mkdir -p "$lab"
"$rc" keygen "$lab/keys"                     # once per signing identity
trust="$lab/keys/lab.pub"
sha=$(git rev-parse HEAD)
"$rc" build --commit "$sha" --version 4.0.10 --number 1 \
  --store "$lab/builds" --key "$lab/keys/lab.key" --trust "$trust"
bundle="$lab/builds/4.0.10-rc.1.${sha:0:12}"
"$rc" verify --trust "$trust" "$bundle"
```

Choose the next intended stable version and increase the number on every retry. The default
inputs use the most recent stable pins in the checkout. Pass `--inputs /private/inputs.json`
to review new product versions, contracts or platform requirements. Follow the stable input
format, use the intended version and keep reviewed extensions inline with a fixed issue time.
Build verifies the current main SHA, resolves the required platforms, scans both architectures,
signs offline in a network namespace, checks the pair and runs controller plans. Raw scan
reports stay beside the build in the private store.

A candidate testing a newer Magnus patch can retain the exact native-agent package
from the immediately preceding suite release. This retains the reviewed extensions
and covers the new container with the published agent. Stable promotion requires the
matching native-agent package and a candidate that tested that combination.
Native enrollment in a lab also needs an identical reviewed-extension list with a
stable publisher signature. The agent verifies that signature using its pinned key.
For a newly reviewed list, have the offline publisher sign only the approved list bytes
after checking all package pins. Pass that owner-only detached signature to
`build --publisher-list-signature FILE`. The builder and verifier check it against
the embedded publisher key and cover it in the candidate inventory. The suite and
the candidate list still need their independent lab signatures. Keep the publisher
private key out of the builder. With an unchanged list the existing signed release
can supply the same approval.

### Check a published fleet combination privately

After building with reviewed inputs, compare the candidate with a separate
review of the published images and native package. Keep the review outside
the candidate. For the [Magnus 5.0.0](https://github.com/HiveMagnus/Magnus/releases/tag/v5.0.0)
and [HiveXUI 0.31.0](https://github.com/HiveMagnus/HiveXUI/releases/tag/v0.31.0)
transition with extension list 4, run

```bash
"$rc" verify --trust "$trust" \
  --fleet-pins scripts/release/fleet-pins/magnus-5.0.0-hivexui-0.31.0.json "$bundle"
```

Check each index digest against its release notes. Review the
[upgrade floor](https://github.com/HiveMagnus/Magnus/blob/v5.0.0/release/5.0.0.json)
and cumulative environment changes starting with
[Magnus 4.0.0](https://github.com/HiveMagnus/Magnus/blob/v5.0.0/release/4.0.0.json).
Check the native agent integrity against
`npm view @hivemagnus/magnus-agent@5.0.0 dist.integrity`. The verifier checks
the lab signatures, exact public image names, tags and index digests, both
platform requirements, migration image, Embermend protocol, matching native
agent and extension list on both roles, and the list’s detached signature.
This additional offline check rejects a retained older patch agent and mirrored
fleet images. Normal lab verification
remains available for those other test cases. Keep image scans, agent enrollment
and browser checks in the acceptance process.

### Local builds or private images

Stage locally built multi-platform indexes in an existing lab-only OCI registry. Both hosts
must be able to pull by digest. An unqualified Docker daemon tag cannot identify immutable
bytes on another host. Keep the eventual public tag in the inputs. Supply `--images FILE`
with a JSON object mapping product names to exact private image references, for example

```json
{"hivexui":"registry.example.com:5443/lab/hivexui-ops@sha256:REPLACE_WITH_64_HEX_DIGITS"}
```

Keep the same product basename, edition and required architectures. The Agent UI key is
`hivexui-agents`. To test a rebuilt datastore from the chosen profile, use
`datastore:redis`, `datastore:qdrant`, `datastore:postgres17` or `datastore:postgres18`.
These keys retain the profile's version, platforms and storage contract. Authenticate Buildx
and each lab host independently. For an authenticated
registry, set `HIVE_LAB_DOCKER_CONFIG` to an absolute, owner-only Docker config file with
read-only registry access for the scanner. Keep it out of the bundle. Use a registry and CA
trusted by the hosts and scanner. No plaintext registry or TLS bypass is required.

## Run on each lab host

Provision the runner from reviewed source and the public lab key through a trusted channel.
Compare its SHA-256 fingerprint with the one printed by keygen using
`openssl pkey -pubin -in lab.pub -outform DER | sha256sum`. Never use a verifier or a trust
anchor supplied by the unverified bundle. Transfer just the bundle directory privately.
Keep the directory mode 0700 and the external trust file mode 0600 under the invoking user.
Never install either key as the publisher key. Never copy the signing key to a deployment.

For a fresh guided installation, start in the terminal of each lab host as the
intended operator. The controller verifies the candidate role and source before
it offers to prepare the machine with sudo. Have Python 3.10+, jq and OpenSSL
available to verify the candidate and the selected manifest.

```bash
"$rc" guided --trust "$trust" --kind ops "$bundle"
"$rc" guided --trust "$trust" --kind agents "$bundle"
```

Install Ops first. Create a one-time join token in Ops and compare the Agent
fingerprint before approving the link. Save the generated configuration for
subsequent commands with the candidate runner.
The Ops wizard installs the core services. Use `run --config FILE BUNDLE -- add PRODUCT`
to test the optional Ops products from the same signed candidate.

For a preconfigured installation, use the host's own local installation JSON.
The CLI chooses the role from `kind`. Set
`release` to the bundle name for new configurations. Preserve the existing ID, tenant, TLS
material, links, directories and settings for upgrades. Prepare prerequisites separately.
Explicit manifests use the saved configuration path and skip guided host preparation.

```bash
candidate() {
  "$rc" run --trust "$trust" --config "$config" "$bundle" -- "$@"
}
candidate plan --non-interactive
candidate init --yes                     # prepare a fresh configuration
candidate install --yes                  # fresh host
candidate upgrade --yes                  # existing installation instead
candidate doctor
```

Install or upgrade [Ops](../deployment/OPS.md) first. For a new [Agent](../deployment/AGENT_SERVERS.md)
run `candidate join --agent-ca-file PATH --join-token-file FILE`, compare and approve its
fingerprint in Ops, then install. Check `candidate link status` and `candidate link sync`.
The standard approval, firewall, role, backup and migration requirements still apply.
Check [both browser paths](../deployment/FIREWALL.md#browser-access-on-a-new-installation)
from an authorized second device. Keep using the candidate CLI for subsequent lab commands.

For an existing installation, keep the original configuration for recovery.
Set the target release in a protected copy **before** planning. Use that exact
file for the upgrade, doctor and link sync. Changing its bytes afterwards
changes the plan digest.

After the Agent suite upgrade, check the installed native version with
`candidate magnus-agent status`. To update an older bound node in the same
major version, verify the signed package and its integrity, then run
`candidate magnus-agent upgrade --yes` on the Agent host. This requires a
complete matching Agent plan, active Ops link and running service. It checks
the node ID and key fingerprint across the update. It accepts no host,
credential or endpoint override. Use guided setup for new enrollment.
Stop profiles before updating the staged Ardent package in Fleet.

For a disposable Ops installation, `candidate uninstall --yes` removes services while retaining
data and backups. Linked Agent servers do not support this command. Before retiring both hosts,
run `candidate leave` on the Agent and confirm [disconnection](../deployment/AGENT_SERVERS.md)
while Ops is still running. Leaving the tenant ends the link only. For repeatable lab teardown,
save the evidence outside the VMs and revert both disposable VM snapshots together.

### Recovery

Keep the original configuration, controller, signed pair, keys, verified archive and rehearsal
together with their installation. Run `candidate backup --archive NAME --yes` and
`candidate rehearse --archive NAME`. For native profile backups include `--ops-config PATH`
with the paired Ops configuration at the same candidate version. For a compatible Ops binary
rollback, select the previous bundle and its configuration and run `candidate rollback --yes`.
Linked Agent servers reject binary rollback. Keep the original signed controller and
configuration, rehearse the verified pre-upgrade archive and follow the
[restore approval procedure](../deployment/BACKUPS.md#preparing-a-restore-approval).
Reconcile writes and link state before restoring the pair.
If returning to stable, use its original signed controller and configuration instead.
For a storage boundary or a held transaction follow [recovery](../deployment/README.md#when-a-command-stops-transactions-and-recovery)
with the matching controller, using `candidate restore --archive NAME` where indicated.
Do not replace receipts, skip a rehearsal or discard intervening writes.

## Browser acceptance and promotion

On each host run the following command, with `role` set to `ops` or `agents`, and securely
copy the resulting proof back to the signing workstation.

```bash
"$rc" run --trust "$trust" --config "$config" --proof "$lab/$role.json" "$bundle" -- doctor
```

Inspect the two receipt proofs and their origins. The lab operator vouches for the hosts
and their transport. The proofs are local observations, not remote attestation.
Use a protected `browser.json` with exact HTTPS origins and a Playwright project root.
For example, using a synthetic lab account

```json
{
  "ops":"https://ops.example.com",
  "agents":"https://agents.example.com",
  "playwrightRoot":"/opt/lab-browser",
  "username":"lab-user",
  "password":"REPLACE_LOCALLY"
}
```

Install Playwright and Chromium in the indicated project. For passkey-only sign-in replace
the credentials with `passkeyFile`, the path to an owner-only Chromium virtual authenticator
credential. Its counter is updated. Optional `channel`, `chromeHome` and `opsIP` select Chrome,
its lab trust store and a DNS override for the configured Ops name. TLS verification stays on.

```bash
"$rc" accept --trust "$trust" --key "$lab/keys/lab.key" \
  --ops "$lab/ops.json" --agents "$lab/agents.json" \
  --browser "$lab/browser.json" --evidence "$lab/accepted.json" "$bundle"
"$rc" promote --trust "$trust" --evidence "$lab/accepted.json" \
  --output "$lab/unsigned" "$bundle"
```

Acceptance checks both active manifest hashes, controller, completed transactions, direct
Ops sign-in, the Agent redirect, PKCE, callback and cookie scope. Promotion rebuilds unsigned
manifests from the current clean main and the reviewed inputs. The intended stable image tags
must now resolve to the tested digests. Only the RC version suffix and declared mirror
locations may differ. A new digest or controller requires another candidate. Retain the
comparison and signed acceptance privately. Follow [stable publication](RELEASING.md) with
fresh publisher signatures, checks, approvals and published installer testing. Never commit
the candidate, lab keys, scan reports or acceptance evidence.

## Retention

Preview with `"$rc" prune --store "$lab/builds" --trust "$trust" --keep 3`. Add `--apply`
to remove older verified bundles and their matching scan directories. A sibling
`BUNDLE.keep` file protects any build. The runner creates a sibling `BUNDLE.state`
directory to protect deployments. Pin all build-store copies referenced by remote hosts,
rollbacks and evidence before pruning. Cleanup never contacts hosts or removes backups.
