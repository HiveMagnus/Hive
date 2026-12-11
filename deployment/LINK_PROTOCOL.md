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
