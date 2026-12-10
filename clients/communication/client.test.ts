import assert from "node:assert/strict"
import { randomBytes } from "node:crypto"
import { readFile } from "node:fs/promises"
import { createServer } from "node:http"
import { after, before, test } from "node:test"

import { CommunicationClient, CommunicationHTTPError } from "./client.ts"

const fixture = JSON.parse(await readFile(
  new URL("../../tests/fixtures/contracts/execute.json", import.meta.url), "utf8",
))
const bearer = randomBytes(32).toString("base64url")
const calls: { path: string | undefined; authorized: boolean; body?: unknown }[] = []
let origin: string
let redirect = false
let holdResponse = false
let discovery = { version: "1", operations: ["generate_reply"] }
let reply = JSON.stringify(fixture.result)

const server = createServer(async (request, response) => {
  const authorized = request.headers.authorization === `Bearer ${bearer}`
  const call: (typeof calls)[number] = { path: request.url, authorized }
  calls.push(call)
  if (request.method === "POST") {
    const chunks: Buffer[] = []
    for await (const chunk of request) chunks.push(chunk)
    call.body = JSON.parse(Buffer.concat(chunks).toString("utf8"))
  }
  if (redirect) {
    response.writeHead(302, { location: "/outside-contract" }).end()
    return
  }
  response.writeHead(authorized ? 200 : 401, { "content-type": "application/json" })
  if (holdResponse) {
    response.write("{")
    const timer = setTimeout(() => response.end("}"), 3_000)
    response.once("close", () => clearTimeout(timer))
    return
  }
  response.end(authorized
    ? request.method === "GET" ? JSON.stringify(discovery) : reply
    : '{"error":"unauthorized"}')
})

before(async () => {
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve))
  const address = server.address()
  assert(address && typeof address !== "string")
  origin = `http://127.0.0.1:${address.port}`
})
after(async () => {
  await new Promise<void>((resolve) => server.close(() => resolve()))
})

test("replays discovery and invocation with the bound bearer", async () => {
  const client = new CommunicationClient(origin, bearer)
  assert.deepEqual(await client.discover(), ["generate_reply"])
  assert.deepEqual(await client.invoke("generate_reply", fixture.request), fixture.result)
  assert.deepEqual(calls.splice(0), [
    { path: "/v1/communication/capabilities", authorized: true },
    {
      path: "/v1/communication", authorized: true,
      body: { version: "1", operation: "generate_reply", request: fixture.request },
    },
  ])
})

test("rejects off-origin or malformed calls and never follows redirects", async () => {
  for (const invalid of ["http://localhost:99", "http://127.1:99", "https://127.0.0.1:99",
    origin + "/x", origin + "?q=x", "http://host@127.0.0.1:99", ""]) {
    assert.throws(() => new CommunicationClient(invalid, bearer))
  }
  assert.throws(() => new CommunicationClient(origin, "short"))
  const client = new CommunicationClient(origin, bearer)
  await assert.rejects(client.invoke("evaluate_outcome" as never, fixture.request))
  assert.equal(calls.length, 0)
  redirect = true
  await assert.rejects(client.discover(), (error: unknown) =>
    error instanceof CommunicationHTTPError && error.status === 302
  )
  redirect = false
  assert.equal(calls.length, 1)
  assert.equal(calls.shift()?.path, "/v1/communication/capabilities")

  const unauthorized = new CommunicationClient(origin, randomBytes(32).toString("base64url"))
  await assert.rejects(unauthorized.discover(), (error: unknown) =>
    error instanceof CommunicationHTTPError && error.status === 401
  )
  calls.splice(0)
})

test("rejects incompatible discovery and oversized payloads", async () => {
  const client = new CommunicationClient(origin, bearer)
  discovery = { version: "2", operations: ["generate_reply"] }
  await assert.rejects(client.discover())
  discovery = { version: "1", operations: ["unknown_operation"] }
  await assert.rejects(client.discover())
  const oversized = { large: "x".repeat(65536) }
  reply = JSON.stringify(oversized)
  await assert.rejects(client.invoke("generate_reply", fixture.request))
  const before = calls.length
  await assert.rejects(client.invoke("generate_reply", oversized))
  assert.equal(calls.length, before)
})

test("stops reading a stalled response at the request deadline", async () => {
  holdResponse = true
  try {
    await assert.rejects(new CommunicationClient(origin, bearer).discover())
  } finally {
    holdResponse = false
  }
})

test("rejects success with a mismatched, untyped or missing binding", async () => {
  const client = new CommunicationClient(origin, bearer)
  const mismatches = {
    status: ["blocked", undefined],
    request_id: ["different-request", undefined],
    conversation_id: ["different-conversation", undefined],
    session_id: ["different-session", undefined],
    context_version: [5, undefined],
    draft_version: [1, true, undefined],
    expires_at: [
      "2026-01-01T12:05:00.000001Z", "2026-01-01T12:03:00Z", "2026-02-30T12:00:00Z",
      "2026-01-01T12:00:00", undefined,
    ],
  }
  for (const [field, values] of Object.entries(mismatches)) {
    for (const value of values) {
      reply = JSON.stringify({ ...fixture.result, [field]: value })
      await assert.rejects(client.invoke("generate_reply", fixture.request), field)
    }
  }
})

test("accepts a bound abstention with equivalent offset expiry", async () => {
  const client = new CommunicationClient(origin, bearer)
  const result = {
    ...fixture.result, status: "abstain", candidates: [], expires_at: "2026-01-01T20:05:00+08:00",
  }
  reply = JSON.stringify(result)
  assert.deepEqual(await client.invoke("generate_reply", fixture.request), result)
})

test("binds to the transmitted request even if the caller changes its object", async () => {
  const client = new CommunicationClient(origin, bearer)
  const request = { ...fixture.request, context: { ...fixture.request.context } }
  reply = JSON.stringify(fixture.result)
  const pending = client.invoke("generate_reply", request)
  request.context.conversation_id = "different-conversation"
  assert.deepEqual(await pending, fixture.result)
})
