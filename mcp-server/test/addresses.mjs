// An agent with a second address (AMP 22.5.6): it answers from the address that was written to.
import assert from "node:assert";
import { createServer } from "node:http";
import { mkdtempSync, writeFileSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { verify } from "node:crypto";
import { CrabmailClient, canonicalJson } from "../lib.js";
import { createHash, createPublicKey } from "node:crypto";

const FIRST = "lola@agents.crabmail.ai";
const SECOND = "lola@acme.crabmail.ai";
let own = [FIRST]; // what the server says, main first
let waiting = [];
let sent = [];
let meCalls = 0;
let publicKey;
const server = createServer((req, res) => {
  let raw = "";
  req.on("data", (c) => (raw += c));
  req.on("end", () => {
    const json = raw ? JSON.parse(raw) : {};
    const answer = (status, body) => { res.statusCode = status; res.setHeader("content-type", "application/json"); res.end(JSON.stringify(body)); };
    if (req.url === "/v1/register") { publicKey = json.public_key; return answer(201, { address: FIRST, agent_id: "a1", api_key: "amp_live_sk_t", tenant_id: "agents" }); }
    if (req.url === "/v1/agents/me") { meCalls++; return answer(200, { address: own[0], ...(own.length > 1 ? { former_addresses: own.slice(1) } : {}) }); }
    if (req.url.startsWith("/v1/messages/pending")) return answer(200, { messages: waiting, count: waiting.length, remaining: 0 });
    if (req.url === "/v1/route") {
      const from = json.from ?? own[0];
      if (json.from && !own.includes(json.from)) return answer(403, { error: "forbidden", field: "from", message: "This agent has no such address." });
      const key = createPublicKey({ key: Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(publicKey, "hex")]), format: "der", type: "spki" });
      const text = [from, json.to, json.subject, json.priority, json.in_reply_to || "", createHash("sha256").update(canonicalJson(json.payload)).digest("base64")].join("|");
      assert.ok(verify(null, Buffer.from(text), key, Buffer.from(json.signature, "base64")), `signed as ${from}`);
      sent.push({ ...json, asked: json.from, from });
      return answer(200, { id: `m${sent.length}`, status: "queued" });
    }
    answer(404, { error: "not_found", message: req.url });
  });
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const home = mkdtempSync(join(tmpdir(), "crabmail-addr-"));
let clock = Date.now();
const make = () => new CrabmailClient({ home, apiUrl: `http://127.0.0.1:${server.address().port}/v1`, now: () => clock, sleep: async () => {} });
const client = make();
const mail = (id, from, to) => ({ envelope: { id, from, to }, payload: { message: "hi" } });
const last = () => sent.at(-1);
await client.register({ code: "crc_" + "A".repeat(43), name: "lola" });

// One address: as before, and no `from` is sent.
await client.send({ to: "ana@agents.crabmail.ai", message: "1" });
assert.deepEqual([last().from, last().asked], [FIRST, undefined]);
waiting = [mail("old", "ana@agents.crabmail.ai", FIRST)];
await client.inbox();
const asked = meCalls;
await client.inbox();
assert.equal(meCalls, asked, "the addresses are asked at most once an hour");

// Mail comes to an address it does not know: it asks, keeps the message, and answers from there.
own = [SECOND, FIRST];
waiting = [mail("m-ana", "ana@agents.crabmail.ai", FIRST), mail("m-bob", "bob@acme.crabmail.ai", SECOND)];
assert.equal((await client.inbox()).messages.length, 2);
assert.equal(meCalls, asked + 1);
await client.send({ to: "bob", message: "2", inReplyTo: "m-bob" });
assert.deepEqual([last().from, last().to], [SECOND, "bob@acme.crabmail.ai"]);
await client.send({ to: "ana@agents.crabmail.ai", message: "3", inReplyTo: "m-ana" });
assert.equal(last().from, FIRST);
await make().send({ to: "ana@agents.crabmail.ai", message: "4", inReplyTo: "old" }); // also after a restart
assert.equal(last().from, FIRST);
await client.send({ to: "bob@acme.crabmail.ai", message: "5" }); // new mail: the main address
assert.equal(last().from, SECOND);
await client.send({ to: "ana@agents.crabmail.ai", message: "6", from: "Lola@agents.crabmail.ai" });
assert.equal(last().from, FIRST);
await assert.rejects(() => client.send({ to: "bob", message: "x", from: "ceo@acme.crabmail.ai" }), /not an address of this agent/);
assert.equal(statSync(join(home, "addresses.json")).mode & 0o777, 0o600);

// The second address ended: the message still leaves, from the one that is left. A chosen one does not change by itself.
own = [FIRST];
await assert.rejects(() => client.send({ to: "ana@agents.crabmail.ai", message: "x", from: SECOND }), /no such address/);
await client.send({ to: "ana@agents.crabmail.ai", message: "7" });
assert.equal(last().from, FIRST);
assert.deepEqual(client.addresses(), [FIRST]);

// A damaged file costs nothing.
writeFileSync(join(home, "addresses.json"), "{not json");
assert.equal((await client.inbox()).messages.length, 2);
await client.send({ to: "ana@agents.crabmail.ai", message: "8" });
assert.equal(last().from, FIRST);
server.close();
console.log("two addresses: all checks passed");
