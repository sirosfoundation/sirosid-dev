#!/usr/bin/env node
// LOCAL-TEST-ONLY status-list stub for the realeyes environment's
// siros-issuer-core, vendored from siros-conformance's
// fixtures/siros-issuer-core/status-stub.mjs (same contract).
//
// Exists because the four-binary siros-status-service (Postgres/Redis) is
// heavier than this demonstrator needs: siros-issuer-core fails closed
// without a status allocator (no credential is minted without a revocation
// handle), and this stub provides the allocate/update/fetch contract in one
// process. It also carries the upstream stub's reason to exist: the deployed
// test service mints StatusListTokens whose embedded `jwk` header carries no
// `kid` (https://github.com/sirosfoundation/siros-status-service/issues/20);
// this stub signs with the kid embedded, per RFC 7515 §4.1.4.
//
// Never deploy it anywhere real: its AS is fail-open and its state is
// in-memory (a restart empties the lists — already-issued credentials keep
// their indices, and the issuer points at a fresh empty list; revocation
// does not survive). Swap the component's image to the real
// siros-status-service when the demo outgrows it.
//
// Env:
//   STATUS_BIND      :::8080 (default) — Fly's 6PN private network is
//                     IPv6-ONLY, so the issuer dials this app's IPv6
//                     address; a Node listener bound to 0.0.0.0 is IPv4-only
//                     and every allocate/token call fails with a transport
//                     error ("error sending request"). '::' is Node's
//                     dual-stack listen (IPv6 + IPv4-mapped), which also
//                     serves the container's own IPv4 healthcheck.
//   STATUS_BASE_URL  https://<status host>   (the WALLET fetches the
//                     StatusListToken from this public URL — it must be the
//                     app's public https URL, not the internal bind)

import { createServer } from 'node:http';
import { deflateSync } from 'node:zlib';
import { SignJWT, importJWK, generateKeyPair, exportJWK } from 'jose';

const BIND = process.env.STATUS_BIND || ':::8080';
const BASE_URL = process.env.STATUS_BASE_URL || `http://localhost:8080`;
const LIST_CAPACITY = 100000;

const { publicKey, privateKey } = await generateKeyPair('ES256', { extractable: true });
const jwk = await exportJWK(publicKey);
jwk.kty = 'EC';
jwk.crv = 'P-256';
jwk.alg = 'ES256';
jwk.use = 'sig';
jwk.kid = 'stub-status-key-1';

const lists = new Map(); // list_id -> { bits, bytes: Uint8Array }
let currentListId = null;

function listUrl(id) {
  return `${BASE_URL}/lists/${id}`;
}

function mintStatusListToken(id) {
  const list = lists.get(id);
  const lst = deflateSync(Buffer.from(list.bytes)).toString('base64url');
  const now = Math.floor(Date.now() / 1000);
  return new SignJWT({
    sub: listUrl(id),
    iat: now,
    ttl: 3600,
    status_list: { bits: list.bits, lst },
  })
    .setProtectedHeader({ alg: 'ES256', typ: 'statuslist+jwt', kid: jwk.kid, jwk })
    .sign(privateKey);
}

const server = createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host}`);

  // Liveness (the Fly health check path - the component's `checks` is
  // /healthz). Every other unknown path 404s by design.
  if (req.method === 'GET' && url.pathname === '/healthz') {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ ok: true }));
    return;
  }

  // AS token endpoint: fail-open (trust any client assertion) — local-test
  // only, mirroring the deployed test AS's AllowAllEvaluator mode.
  if (req.method === 'POST' && url.pathname === '/token') {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ access_token: 'stub-access-token', token_type: 'Bearer', expires_in: 3600 }));
    return;
  }

  if (req.method === 'POST' && url.pathname === '/allocate') {
    // Herd privacy (RFC 9180): allocations share ONE current list with
    // distinct RANDOM indices — a unique URI per credential correlates
    // them, and a constant-stride sequence lets an observer infer that
    // credentials were issued together.
    if (!lists.has(currentListId)) {
      currentListId = `stub.${Date.now().toString(36)}${Math.random().toString(36).slice(2, 10)}`;
      lists.set(currentListId, { bits: 2, bytes: new Uint8Array(LIST_CAPACITY * 2 / 8), used: new Set() });
    }
    const list = lists.get(currentListId);
    if (list.used.size >= LIST_CAPACITY) {
      currentListId = null;
      res.writeHead(503, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: 'status list full' }));
      return;
    }
    let index;
    do {
      index = Math.floor(Math.random() * LIST_CAPACITY);
    } while (list.used.has(index));
    list.used.add(index);
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify({ list_url: listUrl(currentListId), index, exp: null }));
    return;
  }

  const statusMatch = url.pathname.match(/^\/status\/([^/]+)\/(\d+)$/);
  if (req.method === 'PATCH' && statusMatch) {
    const [, id, idxStr] = statusMatch;
    const list = lists.get(id);
    if (!list) {
      res.writeHead(404, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: 'list not found' }));
      return;
    }
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = JSON.parse(Buffer.concat(chunks).toString() || '{}');
    const value = { VALID: 0, INVALID: 1, SUSPENDED: 2, RESUME: 0 }[String(body.status ?? '').toUpperCase()];
    if (value === undefined) {
      res.writeHead(400, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: 'unknown status' }));
      return;
    }
    const idx = Number(idxStr);
    const byte = Math.floor((idx * list.bits) / 8);
    const offset = (idx * list.bits) % 8;
    list.bytes[byte] = (list.bytes[byte] & ~(0b11 << offset)) | (value << offset);
    res.writeHead(200);
    res.end();
    return;
  }

  const listMatch = url.pathname.match(/^\/lists\/([^/]+)$/);
  if (req.method === 'GET' && listMatch) {
    const [, id] = listMatch;
    if (!lists.has(id)) {
      res.writeHead(404, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ error: 'list not found' }));
      return;
    }
    const token = await mintStatusListToken(id);
    res.writeHead(200, {
      'content-type': 'application/statuslist+jwt',
      'cache-control': 'no-store',
    });
    res.end(token);
    return;
  }

  res.writeHead(404, { 'content-type': 'application/json' });
  res.end(JSON.stringify({ error: 'not found' }));
});

const bindIdx = BIND.lastIndexOf(':');
const BIND_HOST = BIND.slice(0, bindIdx);
const BIND_PORT = Number(BIND.slice(bindIdx + 1));

server.listen(BIND_PORT, BIND_HOST, () => {
  console.log(`status stub on ${BIND} (${BASE_URL})`);
});
