// Runs inside the isolated rehearsal container. Credentials and token bytes stay in that container.
import { readFileSync } from 'node:fs';
import { request } from 'node:https';

const ca = readFileSync('/config/authority.pem');
const id = 'magnus-agent-directory';
const secret = JSON.parse(process.env.IAM_MACHINE_CLIENT_SECRETS ?? '{}')[id];
const scope = 'iam:installations:read';
if (typeof secret !== 'string' || !secret) throw new Error('Missing the restored installation directory credential');

async function call(path, headers, body) {
  return new Promise((resolve, reject) => {
    const req = request('https://localhost:4200/api/v1' + path, {
      method: body ? 'POST' : 'GET', headers, ca, signal: AbortSignal.timeout(15_000),
    }, response => {
      const chunks = [];
      response.on('data', chunk => chunks.push(chunk));
      response.on('error', reject);
      response.on('end', () => resolve({ status: response.statusCode, body: Buffer.concat(chunks).toString('utf8') }));
    });
    req.on('error', reject);
    req.end(body);
  });
}

const input = new URLSearchParams({ grant_type: 'client_credentials', client_id: id, client_secret: secret, scope }).toString();
const token = await call('/oauth/token', {
  'content-type': 'application/x-www-form-urlencoded', 'content-length': Buffer.byteLength(input),
}, input);
if (token.status !== 200) throw new Error('The restored Oathweave token endpoint refused the directory credential');
const accessToken = JSON.parse(token.body).access_token;
if (typeof accessToken !== 'string') throw new Error('The restored Oathweave did not issue a token');
const claims = JSON.parse(Buffer.from(accessToken.split('.')[1], 'base64url').toString('utf8'));
if (claims.scope !== scope || claims.iss !== process.env.IAM_BROWSER_ISSUER) {
  throw new Error('The migrated credential has an unexpected issuer or scope');
}
const directory = await call('/installations', { authorization: 'Bearer ' + accessToken });
if (directory.status !== 200) throw new Error('The restored installation directory refused its scoped client');
console.log(JSON.stringify({ directoryAccessible: true, scopeVerified: true }));
