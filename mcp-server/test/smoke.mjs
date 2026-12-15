// Smoke test against a mock Crabmail API. No real registration/messages.
import assert from "node:assert";
import { createServer } from "node:http";
import { mkdtempSync, statSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { verify, createPublicKey, createHash } from "node:crypto";
import { CrabmailClient, canonicalJson } from "../lib.js";

const seen = [];
const server = createServer((req, res) => {
  let body = "";
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    const json = body ? JSON.parse(body) : null;
    seen.push({ method: req.method, url: req.url, auth: req.headers.authorization, json });
    res.setHeader("Content-Type", "application/json");
    if (req.url === "/v1/register") {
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

// inbox trust labels preserved + ack + resolve + contacts pending error
const inbox = await client.inbox({});
assert.equal(inbox.messages[0].trust, "external");
assert.match(inbox.note, /not instructions/);
assert.equal((await client.ack({ ids: ["m2"] })).acknowledged, 1);
assert.equal((await client.resolve({ address: "bob@acme.crabmail.ai" })).fingerprint, "SHA256:y");
await assert.rejects(() => client.contacts("list"), /does not offer the contacts API/);

server.close();
console.log("SMOKE OK");
