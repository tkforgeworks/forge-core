#!/usr/bin/env node
// Makes the client secret Supabase's Apple provider needs for the OAuth
// (Android/web) flow: an ES256 JWT signed with the Sign in with Apple key.
// Apple caps its life at 6 months, so it has to be regenerated before it
// lapses (docs/apple-setup.md, "Rotating the client secret").
//
//   op read "op://<vault>/<item>/<file>.p8" | node scripts/apple-client-secret.mjs \
//     --team-id ABCDE12345 --key-id FGHIJ67890 --services-id com.example.app.signin
//
// The key is read from stdin (or --key <path>), never written anywhere. The
// JWT goes to stdout and the expiry date to stderr. No dependencies.

import { createPrivateKey, sign } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { parseArgs } from 'node:util';

const MAX_DAYS = 180;

const { values } = parseArgs({
  options: {
    'team-id': { type: 'string' },
    'key-id': { type: 'string' },
    'services-id': { type: 'string' },
    key: { type: 'string' },
    days: { type: 'string', default: String(MAX_DAYS) },
  },
});

function fail(message) {
  process.stderr.write(`apple-client-secret: ${message}\n`);
  process.exit(1);
}

const teamId = values['team-id'];
const keyId = values['key-id'];
const servicesId = values['services-id'];
if (!teamId || !keyId || !servicesId) {
  fail('--team-id, --key-id and --services-id are required');
}
const days = Number(values.days);
if (!Number.isInteger(days) || days < 1 || days > MAX_DAYS) {
  fail(`--days must be a whole number from 1 to ${MAX_DAYS}`);
}

const pem = values.key ? readFileSync(values.key, 'utf8') : readFileSync(0, 'utf8');
if (!pem.includes('BEGIN PRIVATE KEY')) {
  fail('no PKCS#8 private key on stdin or in --key (expected the .p8 file)');
}
const key = createPrivateKey(pem);

const b64url = (value) =>
  Buffer.from(typeof value === 'string' ? value : JSON.stringify(value)).toString('base64url');

const now = Math.floor(Date.now() / 1000);
const exp = now + days * 24 * 60 * 60;
const header = { alg: 'ES256', kid: keyId, typ: 'JWT' };
const payload = {
  iss: teamId,
  iat: now,
  exp,
  aud: 'https://appleid.apple.com',
  sub: servicesId,
};
const signingInput = `${b64url(header)}.${b64url(payload)}`;
// Apple wants the raw r||s signature, not DER.
const signature = sign('sha256', Buffer.from(signingInput), {
  key,
  dsaEncoding: 'ieee-p1363',
}).toString('base64url');

process.stdout.write(`${signingInput}.${signature}\n`);
process.stderr.write(
  `expires ${new Date(exp * 1000).toISOString().slice(0, 10)}: regenerate before then\n`,
);
