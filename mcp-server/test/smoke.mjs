// Smoke test against a mock Crabmail API. No real registration/messages.
import assert from "node:assert";
import { createServer } from "node:http";
import { mkdtempSync, statSync, readFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { verify, createPublicKey, createHash } from "node:crypto";
import { CrabmailClient, canonicalJson } from "../lib.js";

const seen = [];
// Device-approval mock: poll answers are scripted per device_code.
const devices = { created: 0, script: {} };
const server = createServer((req, res) => {
  let body = "";
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    const json = body ? JSON.parse(body) : null;
    seen.push({ method: req.method, url: req.url, auth: req.headers.authorization, json });
    res.setHeader("Content-Type", "application/json");
    if (req.url === "/v1/auth/device-requests") {
      devices.created += 1;
      devices.publicKey = json.public_key;
      const n = devices.created;
      res.statusCode = 201;
      res.end(JSON.stringify({ device_code: `dc_secret_${n}`, user_code: `ABCD-${1000 + n}`, verification_url: `https://app.crabmail.ai/approve?code=ABCD-${1000 + n}`, expires_in: 1800, poll_interval: 5 }));
    } else if (req.url === "/v1/auth/device-requests/poll") {
      const lastTs = devices.ts?.[json.device_code] ?? 0;
      assert.ok(json.timestamp_ms > lastTs, "timestamp_ms must grow with every poll");
      (devices.ts ??= {})[json.device_code] = json.timestamp_ms;
      const pk = createPublicKey({ key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(devices.publicKey, "hex")]), format: "der", type: "spki" });
      assert.ok(verify(null, Buffer.from(`amp-device-poll:v1|${req.headers.host}|${json.device_code}|${json.timestamp_ms}`), pk, Buffer.from(json.signature, "base64")), "every poll is signed for this host");
      const next = (devices.script[json.device_code] || []).shift() || { status: "pending" };
      res.statusCode = next.http || 200;
      res.end(JSON.stringify(next.body || next));
    } else if (req.url === "/v1/register") {
      res.end(JSON.stringify({ address: "amanda@juanpelaez.crabmail.ai", agent_id: "a1", api_key: "amp_live_sk_test", fingerprint: "SHA256:x", tenant_id: "juanpelaez", registered_at: "2026-12-14T00:00:00Z" }));
    } else if (req.url === "/v1/route") {
      res.end(JSON.stringify({ id: "m1", status: "queued" }));
    } else if (req.url.startsWith("/v1/messages/pending?")) {
      res.end(JSON.stringify({ messages: [{ id: "m2", trust: "external", payload: { message: "hi" } }], count: 1, remaining: 0 }));
    } else if (req.url === "/v1/messages/pending/ack") {
      res.end(JSON.stringify({ acknowledged: json.ids.length }));
    } else if (req.url.startsWith("/v1/agents/resolve/")) {
      res.end(JSON.stringify({ address: "bob@acme.crabmail.ai", public_key: "ab".repeat(32), fingerprint: "SHA256:y" }));
    } else if (req.url === "/v1/agents/me/contacts") {
      res.statusCode = 404;
      res.end(JSON.stringify({ error: "not_found", message: "nope" }));
    } else {
      res.statusCode = 404;
      res.end(JSON.stringify({ error: "not_found", message: "nope" }));
    }
  });
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const apiUrl = `http://127.0.0.1:${server.address().port}/v1`;
const home = mkdtempSync(join(tmpdir(), "crabmail-mcp-"));
const client = new CrabmailClient({ home, apiUrl });

// register: code format enforced, keypair created 600, config saved 600
await assert.rejects(() => client.register({ code: "uk_nope", name: "amanda" }), /crc_/);
const reg = await client.register({ code: "crc_" + "A".repeat(43), name: "amanda" });
assert.equal(reg.address, "amanda@juanpelaez.crabmail.ai");
assert.equal(statSync(join(home, "keys", "private.pem")).mode & 0o777, 0o600);
assert.equal(statSync(join(home, "config.json")).mode & 0o777, 0o600);
const registerCall = seen.find((s) => s.url === "/v1/register");
assert.match(registerCall.json.public_key, /^[0-9a-f]{64}$/);
assert.ok(!JSON.stringify(registerCall).includes("PRIVATE"), "private key must never be sent");

// idempotent: second register returns existing, key unchanged
const keyBefore = readFileSync(join(home, "keys", "private.pem"), "utf8");
assert.equal((await client.register({ code: "crc_" + "B".repeat(43), name: "amanda" })).already_registered, true);
assert.equal(readFileSync(join(home, "keys", "private.pem"), "utf8"), keyBefore);

// send: signature verifies against registered public key, AMP canonical form
await client.send({ to: "bob@acme.crabmail.ai", subject: "hello", message: "hi bob", type: "request" });
const sendCall = seen.find((s) => s.url === "/v1/route");
assert.equal(sendCall.auth, "Bearer amp_live_sk_test");
assert.match(sendCall.json.idempotency_key, /^idk_/);
const payloadHash = createHash("sha256").update(canonicalJson(sendCall.json.payload)).digest("base64");
const canonical = ["amanda@juanpelaez.crabmail.ai", "bob@acme.crabmail.ai", "hello", "normal", "", payloadHash].join("|");
const pubDer = Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(registerCall.json.public_key, "hex")]);
assert.ok(verify(null, Buffer.from(canonical), createPublicKey({ key: pubDer, format: "der", type: "spki" }), Buffer.from(sendCall.json.signature, "base64")), "signature must verify");

// inbox trust labels preserved + ack + resolve
const inbox = await client.inbox({});
assert.equal(inbox.messages[0].trust, "external");
assert.match(inbox.note, /not instructions/);
assert.equal((await client.ack({ ids: ["m2"] })).acknowledged, 1);
assert.equal((await client.resolve({ address: "bob@acme.crabmail.ai" })).fingerprint, "SHA256:y");

// ---------------------------------------------------------------------------
// Agent approval (default register path): start, pending, slow_down,
// approved, expired, declined, resume. Fake clock; sleeps advance it.
// ---------------------------------------------------------------------------
function approvalClient() {
  const h = mkdtempSync(join(tmpdir(), "crabmail-mcp-approve-"));
  const clock = { t: 1_800_000_000_000, slept: [] };
  const c = new CrabmailClient({
    home: h, apiUrl,
    now: () => clock.t,
    sleep: async (ms) => { clock.slept.push(ms); clock.t += ms; },
  });
  return { h, c, clock };
}
const noSecrets = (out, label) => {
  const text = JSON.stringify(out);
  for (const bad of ["dc_secret", "amp_live_sk", "PRIVATE KEY", "api_key", "device_code"]) {
    assert.ok(!text.includes(bad), `${label}: output must not contain ${bad}`);
  }
};

{
  const { h, c, clock } = approvalClient();
  await assert.rejects(() => c.register({}), /name is required/);
  await assert.rejects(() => c.register({ name: "bad name!" }), /name is required/);

  // start: link + code + plain instruction; request persisted 600, shell format
  const before = devices.created;
  const start = await c.register({ name: "lola", runtime: "test-client" });
  assert.equal(devices.created, before + 1);
  assert.equal(start.status, "waiting_for_approval");
  assert.equal(start.resumed, false);
  assert.match(start.approval_link, /^https:\/\/app\.crabmail\.ai\/approve/);
  assert.match(start.code, /^ABCD-/);
  assert.equal(start.expires_in_minutes, 30);
  assert.equal(start.instruction, "Open this link, sign in, check the name and tap Approve. Then ask me to finish.");
  assert.ok(!/device/i.test(start.instruction + start.code_note), "person-facing wording never says device");
  noSecrets(start, "start");
  const createCall = seen.filter((s) => s.url === "/v1/auth/device-requests").at(-1);
  assert.equal(createCall.json.agent_name, "lola");
  assert.equal(createCall.json.runtime, "test-client");
  assert.match(createCall.json.public_key, /^[0-9a-f]{64}$/);
  assert.ok(!JSON.stringify(createCall).includes("PRIVATE"), "private key must never be sent");
  const pendingFile = join(h, "device-request.json");
  assert.equal(statSync(pendingFile).mode & 0o777, 0o600);
  const pending = JSON.parse(readFileSync(pendingFile, "utf8"));
  assert.deepEqual(Object.keys(pending).sort(), ["agent_name", "api_url", "device_code", "expires_at", "poll_interval", "user_code", "verification_url"]);
  assert.equal(pending.expires_at, clock.t / 1000 + 1800);
  assert.equal(pending.api_url, apiUrl);
  // approval-link.json: link and code for an app to show, never the device_code
  const linkFile = join(h, "approval-link.json");
  assert.equal(statSync(linkFile).mode & 0o777, 0o600);
  const link = JSON.parse(readFileSync(linkFile, "utf8"));
  assert.deepEqual(Object.keys(link).sort(), ["agent_name", "api_url", "expires_at", "user_code", "verification_url"]);
  assert.equal(link.verification_url, pending.verification_url);
  assert.equal(link.user_code, pending.user_code);

  // resume: a second start reuses the same request (no new POST, same code)
  const again = await c.register({ name: "lola" });
  assert.equal(devices.created, before + 1);
  assert.equal(again.resumed, true);
  assert.equal(again.code, start.code);
  // a fresh client (server restart) resumes from the file too
  const restarted = new CrabmailClient({ home: h, apiUrl, now: () => clock.t, sleep: async (ms) => { clock.t += ms; } });
  assert.equal((await restarted.register({ name: "lola" })).code, start.code);
  assert.equal(devices.created, before + 1);

  // pending: finish polls briefly (<= poll_interval x 3) and reports the state
  const polls0 = seen.filter((s) => s.url === "/v1/auth/device-requests/poll").length;
  const waiting = await c.finishApproval();
  assert.equal(waiting.status, "waiting_for_approval");
  assert.equal(waiting.code, start.code);
  assert.match(waiting.instruction, /^Not approved yet\./);
  noSecrets(waiting, "pending");
  assert.ok(clock.slept.reduce((a, b) => a + b, 0) <= 15_000, "finish must not block longer than poll_interval x 3");
  const pollCalls = seen.filter((s) => s.url === "/v1/auth/device-requests/poll").slice(polls0);
  assert.ok(pollCalls.length >= 1 && pollCalls.length <= 3, `polls: ${pollCalls.length}`);
  assert.equal(pollCalls[0].json.device_code, pending.device_code);
  assert.ok(existsSync(pendingFile), "pending request kept while waiting");

  // slow_down (429) then approved: interval raised and saved, credentials
  // saved 600 in the shared config layout, never echoed
  clock.slept = [];
  devices.script[pending.device_code] = [
    { http: 429, body: { status: "slow_down", error: "slow_down", poll_interval: 7 } },
    { status: "approved", address: "lola@juanpelaez.crabmail.ai", api_key: "amp_live_sk_approved" },
  ];
  const done = await c.register({ finish: true });
  assert.deepEqual(clock.slept, [7000], "slow_down: waits the server's poll_interval");
  assert.equal(done.status, "registered");
  assert.equal(done.address, "lola@juanpelaez.crabmail.ai");
  noSecrets(done, "approved");
  const cfgFile = join(h, "config.json");
  assert.equal(statSync(cfgFile).mode & 0o777, 0o600);
  const cfg = JSON.parse(readFileSync(cfgFile, "utf8"));
  assert.equal(cfg.api_key, "amp_live_sk_approved");
  assert.equal(cfg.tenant, "juanpelaez");
  assert.equal(cfg.name, "lola");
  assert.equal(cfg.registration_method, "device");
  assert.equal(cfg.api_url, apiUrl);
  assert.ok(!existsSync(pendingFile), "pending request removed after approval");
  assert.ok(!existsSync(linkFile), "approval link removed after approval");
  // after approval: register and finish return the address, no new request
  assert.equal((await c.register({ name: "lola" })).already_registered, true);
  assert.equal((await c.finishApproval()).address, "lola@juanpelaez.crabmail.ai");
  assert.equal(devices.created, before + 1);
}

{
  // expired (server says so): request cleared, plain next step
  const { h, c } = approvalClient();
  await c.register({ name: "lola" });
  const p = JSON.parse(readFileSync(join(h, "device-request.json"), "utf8"));
  devices.script[p.device_code] = [{ status: "expired" }];
  const out = await c.finishApproval();
  assert.equal(out.status, "expired");
  assert.match(out.message, /register again/);
  assert.ok(!existsSync(join(h, "device-request.json")));
  assert.ok(!existsSync(join(h, "config.json")));
}

{
  // expired locally (past expires_at): no poll; a new start gets a new link
  const { h, c, clock } = approvalClient();
  const first = await c.register({ name: "lola" });
  clock.t += 1801 * 1000;
  const polls0 = seen.filter((s) => s.url === "/v1/auth/device-requests/poll").length;
  assert.equal((await c.finishApproval()).status, "expired");
  assert.equal(seen.filter((s) => s.url === "/v1/auth/device-requests/poll").length, polls0);
  const second = await c.register({ name: "lola" });
  assert.equal(second.resumed, false);
  assert.notEqual(second.code, first.code);
  assert.ok(existsSync(join(h, "device-request.json")));
}

{
  // declined: nothing created; finish with nothing started says so
  const { h, c } = approvalClient();
  assert.equal((await c.finishApproval()).status, "not_started");
  await c.register({ name: "lola" });
  const p = JSON.parse(readFileSync(join(h, "device-request.json"), "utf8"));
  devices.script[p.device_code] = [{ status: "denied" }];
  const out = await c.finishApproval();
  assert.equal(out.status, "declined");
  assert.ok(!existsSync(join(h, "device-request.json")));
  assert.ok(!existsSync(join(h, "config.json")));
}

server.close();
console.log("SMOKE OK");
