# Hive 4 ingress firewall

Hive applies each installation's ingress source policy at the Docker forwarding boundary.
Configure CIDRs in the installation file, including IPv6 ranges for clients that use IPv6.
The same policy is restored before ingress starts after reboot.

| Installation | Source class | Access |
| --- | --- | --- |
| Ops | `operators` | Ops console and operator API routes |
| Ops | `managementOperators` | Separate Ops management and authorization origin, when configured |
| Ops | `signIn` | Browser sign-in and identity endpoints needed by Agents |
| Ops | `links` | Signed join and link operations, Registry synchronization and scoped token endpoints. On fresh Ops installations this also admits node requests over HTTPS. |
| Ops | `nodes` | Signed node routes on the Ops HTTPS origin. Migrated installations use this explicit list for node access. |
| Ops | `ops` | Explicit control-plane source CIDRs for signed callbacks to a local Ops node, when installed |
| Agents | `operators` | Agent console on the installation ingress |
| Agents | `clients` | The Agent console and its product routes |
| Agents | `ops` | Product calls and signed native callbacks from the Ops server |
| Agents | `nodes` | Managed node traffic to the local installation ingress |

Node access does not grant console access. Keep management operators, sign-in
sources and linked services separate. The shared listener preserves the signed
method, path and query and strips cookies and unrelated credentials. The
Embermend reader uses only its specific GET routes and separate bearer token
on fresh Ops deployments. The public root remains the console.

Every request still passes the product's token, audience and permission checks. Use
`hive.sh doctor --config installation.json` to check the running policy and its saved boot
configuration. Include both allowed and refused requests from the intended network segments in
the installation acceptance run.

## Browser access on a new installation

For each server choose the HTTPS address clients actually reach. With the local Tailscale
name and a valid tailnet IPv4 address, accept the guided `tailscale` bind and
`100.64.0.0/10` operator range to let peers permitted by Tailscale reach the UI.
You can narrow the range. On releases through 4.0.8 enter the host’s `tailscale ip -4`
address and operator range explicitly. A loopback bind works only locally or via a proxy
or tunnel. For another network enter its listening address and trusted client CIDRs.

On Linux, Tailscale can masquerade forwarded traffic. Hive preserves the peer IPv4
address for tailnet traffic translated to this installation's Docker HTTPS listener.
The rule leaves other bridges, ports and traffic unchanged. Check it with `hive.sh doctor`.

An Agent browser must reach both the Agent UI and the Ops authorization page.
If users only need Agent access, include their network in Agent `clients` and Ops
`signIn`. A [separate management origin](MANAGEMENT_ORIGINS.md) also requires
`managementOperators` and any upstream firewall to admit the intended browsers.
Keep node and link networks separate. Never grant public access to fix a redirect.

From a second authorized device, open Ops directly and then sign in from the Agent UI.
Check that the browser returns to the original Agent and can open an authorized product.
Verify that an unapproved network cannot reach the UI. Saved configurations retain their
existing policy. To change one, review the bind and source ranges, update
`configurationRevision`, run `hive.sh plan`, then apply the reviewed `hive.sh upgrade`.
