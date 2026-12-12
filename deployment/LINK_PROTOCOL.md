# Hive Ops and Agent links

An Ops operator mints a one-time join token for the tenant. The token binds the Ops HTTPS origin
and certificate fingerprint. The Agent host generates its own signing key, keeps the private
key in protected local state and sends its origin, public key, public CA and selected products
to Ops. An operator compares the key fingerprint before approving the link.

The signed self-service route returns the link status and, after approval, the public connection
configuration. Agent clients use the exact issuer, per-server audiences and client IDs from the
link. A join retry after a lost reply uses the prepared key to confirm its own status.

Browser sign-in takes place on Ops. The Agent console exchanges the returned authorization
code using PKCE and rotates short-lived credentials for each product audience. The Ops cookie
stays on the Ops hostname. The Agent installation claim and local product permission checks
limit each access token to the authorized server.

An active Agent server can obtain a signed-link Registry credential. Inventory and
observations are retained locally with a revision and link epoch, then sent to that
installation's Registry record. A retry retains the original sequence. When Ops suspends or
ends the link, token issuance stops.

## Credential rotation (unreleased)

From the Agent controller, rotate the signing key or all linked product client
secrets using the installed configuration. Keep the state directory private.

```sh
./hive.sh link rotate-key --config installation.json
./hive.sh link rotate-secret --config installation.json
./hive.sh link status --config installation.json
./hive.sh link sync --config installation.json
```

The controller writes a protected replacement before contacting Ops. The current
key signs the request and the replacement proves possession. A signed read checks
the new key before promotion. Secret rotation sends each product's SHA-256 digest.
After an interruption, repeat the same command. Keep `rotation.json` and the old
state together. A retry checks whether the key was already accepted or reapplies
the same secret hashes. Finish one rotation before starting another.
