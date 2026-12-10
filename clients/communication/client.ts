import { request as httpRequest, type IncomingMessage } from "node:http"

const OPERATIONS = ["understand_conversation", "generate_reply", "evaluate_reply"] as const
export type Operation = typeof OPERATIONS[number]
type JsonObject = Record<string, unknown>

const MAX_BYTES = 65_536
const TIMEOUT_MS = 2_000
const INSTANT = /^([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]+))?(Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])$/i
type Instant = { seconds: number; fraction: string }

function isOperation(value: unknown): value is Operation {
  return OPERATIONS.some((operation) => operation === value)
}

function isObject(value: unknown): value is JsonObject {
  return value !== null && typeof value === "object" && !Array.isArray(value)
}

function instant(value: unknown): Instant | undefined {
  const match = typeof value === "string" ? INSTANT.exec(value) : null
  if (!match || match[0] !== value) return undefined

  const [, whole, fraction = "", offset] = match
  const stamp = Date.parse(whole + "Z")
  if (!Number.isFinite(stamp) || new Date(stamp).toISOString().slice(0, 19) !== whole.toUpperCase()
    || whole.startsWith("0000-")) return undefined

  const seconds = Date.parse(whole + offset) / 1_000
  const year = new Date(seconds * 1_000).getUTCFullYear()
  if (!Number.isFinite(seconds) || year < 1 || year > 9_999) return undefined

  let end = fraction.length
  while (end > 0 && fraction[end - 1] === "0") end--
  return { seconds, fraction: fraction.slice(0, end) }
}

function before(left: Instant, right: Instant): boolean {
  return left.seconds < right.seconds
    || left.seconds === right.seconds && left.fraction < right.fraction
}

function matchesResult(request: unknown, result: JsonObject): boolean {
  if (!isObject(request)) return false
  const { context } = request
  if (!isObject(context) || (result.status !== "ok" && result.status !== "abstain")) return false
  for (const [field, expected] of Object.entries({
    request_id: request.request_id, conversation_id: context.conversation_id, session_id: context.session_id,
  })) {
    if (typeof expected !== "string" || !expected.trim() || result[field] !== expected) return false
  }
  for (const [field, expected] of Object.entries({
    context_version: context.version, draft_version: context.draft_version,
  })) {
    if (typeof expected !== "number" || !Number.isSafeInteger(expected) || expected < 0
      || result[field] !== expected) return false
  }
  const observed = instant(context.observed_at)
  const requested = instant(request.expires_at)
  const received = instant(result.expires_at)
  return !!observed && !!requested && !!received && before(observed, received) && !before(requested, received)
}

export class CommunicationHTTPError extends Error {
  readonly status: number

  constructor(status: number) {
    super(`Communication API returned HTTP ${status}`)
    this.status = status
  }
}

export class CommunicationClient {
  readonly #origin: string
  readonly #bearerToken: string

  constructor(origin: string, bearerToken: string) {
    const address = /^http:\/\/127\.0\.0\.1:([1-9][0-9]{0,4})$/.exec(origin)
    if (!address || address[0] !== origin || Number(address[1]) > 65_535) {
      throw new Error("a literal IPv4 loopback origin and port are required")
    }
    if (bearerToken.length < 32 || /[^A-Za-z0-9_-]/.test(bearerToken)) {
      throw new Error("a URL-safe fixture bearer is required")
    }
    this.#origin = origin
    this.#bearerToken = bearerToken
  }

  async discover(): Promise<Operation[]> {
    const { version, operations } = await this.#request("GET", "/v1/communication/capabilities")
    if (version !== "1" || !Array.isArray(operations) || !operations.every(isOperation)
      || new Set(operations).size !== operations.length) {
      throw new Error("incompatible Communication API capabilities")
    }
    return operations
  }

  async invoke(operation: Operation, request: JsonObject): Promise<JsonObject> {
    if (!isOperation(operation) || !isObject(request)) {
      throw new Error("known operation and Runtime request object required")
    }
    const body = Buffer.from(JSON.stringify({ version: "1", operation, request }), "utf8")
    if (body.length > MAX_BYTES) {
      throw new Error("Communication API request exceeds size limit")
    }
    const result = await this.#request("POST", "/v1/communication", body)
    if (!matchesResult(JSON.parse(body.toString("utf8")).request, result)) {
      throw new Error("Communication API result does not match the request")
    }
    return result
  }

  async #request(method: "GET" | "POST", path: string, body?: Buffer): Promise<JsonObject> {
    const headers: Record<string, string> = {
      authorization: `Bearer ${this.#bearerToken}`,
      accept: "application/json",
    }
    if (body) {
      headers["content-type"] = "application/json"
      headers["content-length"] = String(body.length)
    }
    const response = await new Promise<IncomingMessage>((resolve, reject) => {
      const request = httpRequest(this.#origin + path, {
        method, headers, agent: false, signal: AbortSignal.timeout(TIMEOUT_MS),
      }, resolve)
      request.once("error", () => reject(new Error("Communication API connection failed or exceeded its deadline")))
      request.end(body)
    })

    try {
      if (response.statusCode !== 200) {
        throw new CommunicationHTTPError(response.statusCode ?? 0)
      }
      if (response.headers["content-type"]?.split(";", 1)[0]?.trim().toLowerCase() !== "application/json") {
        throw new Error("Communication API returned a non-JSON response")
      }
      const chunks: Buffer[] = []
      let bytes = 0
      for await (const chunk of response) {
        bytes += chunk.length
        if (bytes > MAX_BYTES) {
          throw new Error("Communication API response exceeds size limit")
        }
        chunks.push(chunk)
      }
      let result: unknown
      try {
        result = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(Buffer.concat(chunks)))
      } catch {
        throw new Error("Communication API returned invalid JSON")
      }
      if (!isObject(result)) {
        throw new Error("Communication API response must be a JSON object")
      }
      return result
    } finally {
      response.destroy()
    }
  }
}
