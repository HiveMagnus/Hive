# Hive 4 ingress firewall

Hive applies each installation's ingress source policy at the Docker forwarding boundary.
Configure CIDRs in the installation file, including IPv6 ranges for clients that use IPv6.
The same policy is restored before ingress starts after reboot.

| Installation | Source class | Access |
| --- | --- | --- |
| Ops | `operators` | Ops console and operator API routes |
| Ops | `signIn` | Browser sign-in and identity endpoints needed by Agents |
| Ops | `links` | Signed join and link operations, Registry synchronization and scoped token endpoints |
| Ops | `nodes` | The separate Magnus listener when configured |
| Agents | `operators` | Agent console on the installation ingress |
| Agents | `clients` | The Agent console and its product routes |
| Agents | `ops` | Product calls from the Ops server |
| Agents | `nodes` | Managed node traffic to the local installation ingress |

Every request still passes the product's token, audience and permission checks. Use
`hive.sh doctor --config installation.json` to check the running policy and its saved boot
configuration. Include both allowed and refused requests from the intended network segments in
the installation acceptance run.
