# Separate Ops and Agent management origins

This procedure applies to linked Hive 4 installations. In the examples,
`https://hive.example.com/api/oathweave` remains the issuer, `https://ops.example.com` becomes
the Ops console and browser authorization origin, and `https://hive.example.com/` serves one
linked Agent console. Each Agent can continue to serve its enrolled console URL.

## Stage Ops and preserve the issuer

1. Back up Ops and the linked Agents. Record the issuer and JWKS, the approved Agent link
   fingerprints and callbacks, and the Registry inventory. Keep the prior installation
   configurations, certificates and ingress configuration available for rollback.
2. Set `console.managementOrigin` to the exact Ops HTTPS origin and set
   `firewall.managementOperators` to the operator source CIDRs. The origin uses the installation's
   configured console HTTPS port. Put the certificate chain and owner-only private key at
   `management.crt` and `management.key` in the ingress configuration directory, owned by the
   same account as the existing ingress certificate files. Renew this certificate through the
   process that owns it. Keep the original console certificate.
3. Keep `IAM_BROWSER_ISSUER` and `IAM_BROWSER_API_BASE_URL` at the existing issuer. Set
   `IAM_BROWSER_AUTHORIZATION_URL` to `https://ops.example.com/auth/authorize` and allow the
   exact Ops origin in the Oathweave browser CORS configuration. Add the exact new Ops callback
   `https://ops.example.com/auth/callback` to the existing Ops browser clients' redirect URIs.
   Preserve their existing callbacks, grants and audiences.
4. For existing passkeys, keep `WEBAUTHN_RP_ID` and set `WEBAUTHN_RP_ORIGIN` to the exact Ops
   origin. On the relying party's existing HTTPS hostname, route `GET /.well-known/webauthn` to
   Oathweave's `/api/v1/mfa/webauthn/related-origins` endpoint. This response lets compatible
   browsers use existing passkeys at the Ops origin. Rehearse with an existing credential and
   confirm passkey support on the operators' browsers before switching ingress.
5. Apply the signed Ops upgrade and confirm that the new hostname is reachable directly by
   operators, while clients still see the original issuer and signing keys.

## Publish the Agent console at the issuer hostname

1. Use a recent authenticated Ops operator session to send
   `PUT /api/oathweave/installations/{id}/browser-callback` with the reviewed active link's
   `keyFingerprint`, `redirectUri: "https://hive.example.com/auth/callback"` and `enabled: true`. This adds
   exactly that callback while preserving the existing Agent callback and enrollment.
2. Add `identity.authorizationOrigin: "https://ops.example.com"` to the linked Agents' public
   `runtime.json`. Keep the enrolled installation ID and issuer. When changing an existing
   installation configuration, use a new `configurationRevision`. Apply signed upgrades one
   installation at a time and verify the Ops link and Registry inventory after each upgrade.
3. Configure the existing issuer edge with
   [Caddyfile.management-edge](Caddyfile.management-edge). Set `HIVE_EDGE_CONSOLE_HOST` to the
   canonical host, `HIVE_EDGE_BIND` to its listener address and
   `HIVE_EDGE_AUTHORIZATION_ORIGIN` to the exact Ops origin. Use authenticated HTTPS connections
   to both upstreams with `HIVE_EDGE_OPS_UPSTREAM`, `HIVE_EDGE_AGENT_UPSTREAM` and the
   independent trust bundles under `/relay`. Set `HIVE_EDGE_AGENT_HOST` to the Agent's enrolled
   HTTP authority and `HIVE_EDGE_AGENT_TLS_NAME` to its TLS hostname. Set
   `HIVE_EDGE_AGENT_CLIENTS` to the Agent console's source policy.
4. Allow upstreams to trust forwarded client addresses from the exact relay peer only. Preserve
   the original HTTPS host for identity and control requests. Route the legacy authorization
   navigation to the new Ops host with its query intact. Keep other issuer and signed Agent
   traffic at the existing URLs.

Verify fresh sign-ins at both console URLs and the existing Agent URL. Check callback and final
origins, Ops cookie scope, step-up, existing passkeys, authenticated Agent reads, sibling denial,
Registry synchronization and Magnus heartbeats. If activation fails, restore the previous edge
and Ops authorization settings before rolling back product and suite revisions. Keep the
approved Agent link records and original redirect URIs throughout.
