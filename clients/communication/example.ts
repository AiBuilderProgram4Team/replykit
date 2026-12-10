import { readFile } from "node:fs/promises"

import { CommunicationClient } from "./client.ts"

const origin = process.argv[2]
const token = process.env.REPLYKIT_COMMUNICATION_TOKEN
if (!origin || !token) {
  throw new Error("a loopback origin and REPLYKIT_COMMUNICATION_TOKEN are required")
}

const client = new CommunicationClient(origin, token)
const operations = await client.discover()
if (!operations.includes("generate_reply")) {
  throw new Error("the fixture does not grant generate_reply")
}
const { request } = JSON.parse(await readFile(
  new URL("../../tests/fixtures/contracts/execute.json", import.meta.url), "utf8",
))
const result = await client.invoke("generate_reply", request)
const candidates = result.candidates
if (!Array.isArray(candidates)) {
  throw new Error("fixture returned an invalid candidate list")
}
console.log(JSON.stringify({ ops: operations, status: result.status, candidate_count: candidates.length }))
