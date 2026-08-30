/**
 * har-web: a browser UI for the `har` bash agent harness.
 *
 * It serves pi-web's finished browser client (the @jmfederico/pi-web npm package, MIT) and
 * implements the small backend surface that client actually calls - the session REST routes
 * and two WebSockets - mapping each onto har. pi-web's client has no coupling to any
 * particular agent engine, so the whole adapter is this one file.
 *
 * Engine: har's chat.sh, one long-lived process per open session. Prompts are written to its
 * stdin and its transcript (messages.json, OpenAI-format) is translated into pi-web's event
 * stream. If chat.sh persists per-turn token usage to <session>/usage.json (see the optional
 * companion patch), the footer shows real tokens/cost; otherwise those read zero.
 *
 * Config (all optional): PORT, HOST, HAR_ROOT (chat.sh location), HAR_WEB_DATA (session dir),
 * MINTCN_API_URL / MINTCN_MODEL / MINTCN_API_KEY (passed through to har only if set),
 * HAR_WEB_USER / HAR_WEB_PASS (Basic+cookie auth; auth is OFF unless HAR_WEB_PASS is set).
 */

import { createServer } from "node:http";
import { spawn } from "node:child_process";
import { readFileSync, writeFileSync, existsSync, mkdirSync, readdirSync, statSync, rmSync } from "node:fs";
import { join, extname, resolve, dirname, sep } from "node:path";
import { fileURLToPath } from "node:url";
import { randomBytes, timingSafeEqual as cryptoTimingSafeEqual } from "node:crypto";
import { WebSocketServer } from "ws";

// This file's own directory, used for every default path (HAR_ROOT, data dir, the pi-web client)
// so the server works regardless of the cwd it is launched from. Derived from import.meta.url,
// which works on Node 18, rather than import.meta.dirname, which only landed in Node 20.11 and
// would be undefined on the Node 18 LTS many desktops still run.
const HERE = dirname(fileURLToPath(import.meta.url));


const PORT = Number(process.env.PORT ?? 8791);
// Default to localhost: har runs arbitrary shell, so an out-of-the-box instance must not be
// reachable off-host. Set HOST=0.0.0.0 explicitly to expose it - and only behind HAR_WEB_PASS.
const HOST = process.env.HOST ?? "127.0.0.1";

// Ceilings so a single client cannot exhaust the host by spawning unbounded processes.
const MAX_SESSIONS = Number(process.env.HAR_WEB_MAX_SESSIONS ?? 64);
const MAX_TERMINALS = Number(process.env.HAR_WEB_MAX_TERMINALS ?? 32);
const MAX_BODY_BYTES = Number(process.env.HAR_WEB_MAX_BODY_BYTES ?? 8 * 1024 * 1024);
const BUFFER_CAP = 200_000; // per-session stdout replay buffer, matching the terminal cap

/**
 * A session id becomes a filesystem path component (SESSION_ROOT/<id>/messages.json, and
 * rmSync on delete), so it MUST be a single safe path segment. Reject anything with a slash,
 * a dot-segment, a NUL, or that isn't a plain name - this is the guard against
 * `DELETE /sessions/..%2f..%2ffoo` deleting arbitrary directories.
 */
function safeSessionId(raw) {
	const id = typeof raw === "string" ? raw : "";
	return /^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$/.test(id) && !id.includes("..") ? id : null;
}

/** A handler-thrown error carrying an HTTP status; the request wrapper turns it into a JSON response. */
class HttpError extends Error {
	constructor(status, message) {
		super(message);
		this.status = status;
	}
}
// har's chat.sh. Defaults to the repo checkout one level up (this server lives in har/webui/);
// override with HAR_ROOT for an install elsewhere.
const HAR_ROOT = process.env.HAR_ROOT ?? resolve(HERE, "..");
const HAR_SCRIPT = join(HAR_ROOT, "chat.sh");
const DATA_ROOT = process.env.HAR_WEB_DATA ?? join(HERE, "data");
const AGENT_HOME = join(DATA_ROOT, ".agent");
const SESSION_ROOT = join(AGENT_HOME, "session");

// The browser client is pi-web's built frontend, pulled from the @jmfederico/pi-web npm
// package (MIT, © Federico Jaramillo Martinez) - NOT vendored. We serve its dist/client.
// The package's "exports" field blocks require.resolve, so locate it by checking node_modules
// at the likely install depths (co-located, then hoisted), then a vendored ./public fallback.
const PUBLIC_DIR = (() => {
	const rel = join("node_modules", "@jmfederico", "pi-web", "dist", "client");
	const candidates = [
		join(HERE, rel),
		join(HERE, "..", rel),
		join(HERE, "..", "..", rel),
		process.env.PI_WEB_CLIENT_DIR ?? "",
		join(HERE, "public"),
	];
	for (const c of candidates) {
		if (c && existsSync(join(c, "index.html"))) return c;
	}
	return join(HERE, "public");
})();

// Model wiring is pure pass-through to har. If these env vars are set they override har's own
// config (chat.sh reads MINTCN_API_URL / MINTCN_MODEL / MINTCN_API_KEY); if unset, har uses
// the endpoint in its own config file. har-web is endpoint-agnostic - no hardcoded provider.
const API_URL = process.env.MINTCN_API_URL ?? "";
const MODEL = process.env.MINTCN_MODEL ?? "";
const API_KEY = process.env.MINTCN_API_KEY ?? "";

const PROJECTS_DB = join(DATA_ROOT, "projects.json");
mkdirSync(SESSION_ROOT, { recursive: true });

// ---------------------------------------------------------------- projects
/**
 * pi-web's model is project -> workspace -> session. har has no such hierarchy: a session is
 * just a cwd. So a "project" here is exactly a directory on disk, and every project has one
 * implicit "main" workspace which IS that directory. That collapses pi-web's three levels
 * onto har's one without lying to the client: every field the client's parsers require is
 * real (the path exists, the workspace is the project root).
 */
function loadProjects() {
	try {
		return JSON.parse(readFileSync(PROJECTS_DB, "utf-8"));
	} catch {
		return [];
	}
}
function saveProjects(list) {
	writeFileSync(PROJECTS_DB, `${JSON.stringify(list, null, 2)}\n`);
}
function projectRecord(p) {
	return { id: p.id, name: p.name, path: p.path, createdAt: p.createdAt };
}
/** The single implicit workspace for a project: the project directory itself. */
function mainWorkspace(p) {
	return {
		id: `${p.id}:main`,
		projectId: p.id,
		path: p.path,
		label: p.name,
		isMain: true,
		// required by parseWorkspace; only needs to be an object. `uploads` is optional and har
		// has no per-workspace upload config, so an empty object is the honest value.
		effectiveConfig: {},
	};
}
function workspaceResolution(p) {
	return {
		status: "folder",
		projectId: p.id,
		workspaces: [mainWorkspace(p)],
		diagnostics: [],
	};
}

// ---------------------------------------------------------------- request logging
// Every unimplemented /api call is logged rather than silently 404'd, so the client itself
// tells us what still needs building instead of us guessing from the source.
const unimplemented = new Map();
function noteUnimplemented(method, path) {
	const key = `${method} ${path.replace(/\/[^/]*\d[^/]*(?=\/|$)/g, "/:id")}`;
	unimplemented.set(key, (unimplemented.get(key) ?? 0) + 1);
}

// ---------------------------------------------------------------- har session model
/** har stores each session as $AGENT_HOME/session/<name>/messages.json in OpenAI format. */
function readMessages(sessionId) {
	const file = join(SESSION_ROOT, sessionId, "messages.json");
	if (!existsSync(file)) return [];
	try {
		const parsed = JSON.parse(readFileSync(file, "utf-8"));
		return Array.isArray(parsed) ? parsed : [];
	} catch {
		return [];
	}
}

/** Shape required by the client's parseSessionInfo: id, path, cwd, created, modified, messageCount, firstMessage. */
function sessionInfo(sessionId, cwd) {
	const dir = join(SESSION_ROOT, sessionId);
	const file = join(dir, "messages.json");
	let created = new Date().toISOString();
	let modified = created;
	try {
		const st = statSync(existsSync(file) ? file : dir);
		created = st.birthtime.toISOString();
		modified = st.mtime.toISOString();
	} catch {
		// a session directory that vanished mid-listing is simply reported with now()
	}
	const messages = readMessages(sessionId);
	// the system prompt is har's, not the user's, so it never counts as the first message
	const firstUser = messages.find((m) => m?.role === "user");
	return {
		id: sessionId,
		path: file,
		cwd: cwd ?? DATA_ROOT,
		persisted: true,
		created,
		modified,
		messageCount: messages.filter((m) => m?.role !== "system").length,
		firstMessage: typeof firstUser?.content === "string" ? firstUser.content.slice(0, 500) : "",
	};
}

function listSessions(cwd) {
	if (!existsSync(SESSION_ROOT)) return [];
	return readdirSync(SESSION_ROOT, { withFileTypes: true })
		.filter((e) => e.isDirectory())
		.map((e) => sessionInfo(e.name, recallCwd(e.name) ?? cwd))
		.sort((a, b) => b.modified.localeCompare(a.modified));
}

// ---------------------------------------------------------------- har -> SessionUiEvent
/**
 * Translate har's messages.json into pi-web's `SessionUiEvent` union (shared/apiTypes.ts).
 *
 * The mapping is close to 1:1 and that is not luck: har speaks plain OpenAI messages with
 * real `tool_calls[].id` values, and its four tools are `bash`/`read`/`write`/`edit`, which
 * are exactly the ones pi-web's client already knows how to render.
 *
 * Structure comes from the FILE, never from stdout. har's stdout is human-readable prose and
 * parsing it would be guesswork; messages.json is the same data with the tool ids intact.
 */
function toolSummary(name, argsJson) {
	try {
		const a = JSON.parse(argsJson ?? "{}");
		if (name === "bash") return String(a.code ?? "").split("\n")[0].slice(0, 120);
		if (name === "read" || name === "write") return String(a.path ?? "");
		if (name === "edit") return String(a.path ?? "");
	} catch {
		// unparsable arguments still deserve a tool row, just without a summary
	}
	return "";
}

/** har stores function.arguments as a JSON STRING; the client wants a raw object. */
function parseArgs(argsJson) {
	try {
		const v = JSON.parse(argsJson ?? "{}");
		return v !== null && typeof v === "object" ? v : {};
	} catch {
		return {};
	}
}

/** har has no explicit error flag; its tool failures are phrased "invalid ..." / "... failed". */
function toolResultIsError(text) {
	return /^(invalid|error|failed)\b/i.test(text);
}

function buildEvents(messages, from, state, out) {
	const send = (body) => out.push(body);
	// har records no per-message time; stamp with "now" so meta is present and the UI stops
	// printing "No Pi message metadata available". Model is set on assistant lines too.
	const now = () => new Date().toISOString();

	for (let i = from; i < messages.length; i += 1) {
		const m = messages[i];
		if (m?.role === "system") continue;

		if (m?.role === "user") {
			if (state.turnOpen) {
				send({ type: "agent.end" });
				state.turnOpen = false;
			}
			// pi-shaped user message (not raw): role "user", string content, a timestamp for meta
			send({ type: "message.append", message: { role: "user", content: typeof m.content === "string" ? m.content : "", timestamp: now() } });
			send({ type: "agent.start" });
			state.turnOpen = true;
			continue;
		}

		if (m?.role === "assistant") {
			// Assistant TEXT goes as an atomic message.append (carries meta). Tool calls do NOT
			// go in this message: on the live path normalizeMessage does not coalesce, so an
			// inline toolCall part would render as an orphan row. Tools go via tool.start/tool.end,
			// which build and pair the toolExecution card live.
			if (typeof m.content === "string" && m.content.length > 0) {
				send({ type: "message.append", message: { role: "assistant", content: m.content, model: MODEL, timestamp: now() } });
			}
			for (const call of m.tool_calls ?? []) {
				const name = call?.function?.name ?? "tool";
				state.toolNames.set(call?.id, name);
				send({
					type: "tool.start",
					toolName: name,
					toolCallId: call?.id ?? "",
					summary: toolSummary(name, call?.function?.arguments),
					args: parseArgs(call?.function?.arguments),
				});
			}
			continue;
		}

		if (m?.role === "tool") {
			const id = m.tool_call_id ?? "";
			const text = typeof m.content === "string" ? m.content : JSON.stringify(m.content ?? "");
			send({
				type: "tool.end",
				toolName: state.toolNames.get(id) ?? "tool",
				toolCallId: id,
				text,
				isError: toolResultIsError(text),
			});
			continue;
		}
	}

	// a trailing assistant message with no tool calls means the turn is finished
	const last = messages[messages.length - 1];
	if (state.turnOpen && last?.role === "assistant" && (last.tool_calls ?? []).length === 0) {
		send({ type: "agent.end" });
		state.turnOpen = false;
	}
}

/**
 * Convert har's raw OpenAI messages.json into pi-web's AgentMessage shape for GET /messages
 * (the committed-history baseline the client re-fetches on select/reconnect).
 *
 * This is the REST counterpart to buildEvents and MUST render identically: the client runs
 * normalizeMessages -> coalesceToolExecutions, which merges a `toolCall` part (inside the
 * assistant's content array) with a following role:"toolResult" message by shared toolCallId
 * into one toolExecution card. So: tool calls live INSIDE assistant content (raw fields
 * name/id/arguments-as-object), and each result is its own role:"toolResult" message. The
 * literal role "toolResult" is required - raw "tool" falls through normalizeRole to "system"
 * and renders as a red SYSTEM line, which was the reported bug.
 */
function toPiMessages(sessionId) {
	const messages = readMessages(sessionId);
	// tool_call_id -> toolName, so a toolResult message can name its tool (har's result
	// messages carry only the id and content).
	const names = new Map();
	for (const m of messages) for (const call of m?.tool_calls ?? []) names.set(call?.id, call?.function?.name ?? "tool");

	const ts = new Date().toISOString();
	const out = [];
	for (const m of messages) {
		if (m?.role === "system") continue; // har's system prompt is not a chat line

		if (m?.role === "user") {
			out.push({ role: "user", content: typeof m.content === "string" ? m.content : "", timestamp: ts });
			continue;
		}
		if (m?.role === "assistant") {
			const parts = [];
			if (typeof m.content === "string" && m.content.length > 0) parts.push({ type: "text", text: m.content });
			for (const call of m.tool_calls ?? []) {
				parts.push({ type: "toolCall", name: call?.function?.name ?? "tool", id: call?.id, arguments: parseArgs(call?.function?.arguments) });
			}
			// content must be an ARRAY of pi parts here (never OpenAI's top-level tool_calls)
			out.push({ role: "assistant", content: parts, model: MODEL, timestamp: ts });
			continue;
		}
		if (m?.role === "tool") {
			const id = m.tool_call_id;
			const text = typeof m.content === "string" ? m.content : JSON.stringify(m.content ?? "");
			// content MUST be an array of parts, not a string: normalizeContent only routes text
			// through toolResultPartFromText (which makes it a coalesce-able toolResult part) on
			// the array path. A string content returns early as a plain text part and never merges
			// into its tool card - the card would stay "pending" with a stray text line beside it.
			out.push({ role: "toolResult", toolCallId: id, toolName: names.get(id) ?? "tool", content: [{ type: "text", text }], isError: toolResultIsError(text), timestamp: ts });
			continue;
		}
	}
	return out;
}

/** Broadcast any events produced since the last pump. */
function pumpEvents(sessionId, entry) {
	// fanout fires this on every stdout chunk AND a 750ms timer; re-parsing the whole transcript
	// each time is an event-loop cliff. Skip when messages.json is unchanged since the last read.
	// Key on mtime AND size: a coarse filesystem mtime can leave two appends in the same tick, but
	// an append always grows the file, so size catches a write that mtime alone would miss.
	try {
		const st = statSync(join(SESSION_ROOT, sessionId, "messages.json"));
		if (entry.lastMtime === st.mtimeMs && entry.lastSize === st.size) return;
		entry.lastMtime = st.mtimeMs;
		entry.lastSize = st.size;
	} catch {
		// no file yet, or it vanished, fall through and let readMessages return []
	}
	const messages = readMessages(sessionId);
	if (messages.length <= entry.emitted) return;
	const out = [];
	buildEvents(messages, entry.emitted, entry, out);
	entry.emitted = messages.length;
	for (const body of out) {
		entry.seq += 1;
		const frame = JSON.stringify({ ...body, seq: entry.seq });
		for (const ws of entry.subscribers) if (ws.readyState === ws.OPEN) ws.send(frame);
	}
}

/**
 * Replay the full transcript to ONE socket as the initial snapshot. Events are sent WITHOUT a
 * seq: they are a wholesale rebuild the client applies in order, not resumable increments. Only
 * live pumpEvents frames carry a seq (the entry.seq space that stream-snapshot advertises), so
 * the two never collide - a reconnect that replays history won't shadow subsequent live seqs.
 */
function replayTo(ws, sessionId) {
	const out = [];
	buildEvents(readMessages(sessionId), 0, { toolNames: new Map(), turnOpen: false }, out);
	for (const body of out) {
		if (ws.readyState === ws.OPEN) ws.send(JSON.stringify(body));
	}
}

// ---------------------------------------------------------------- live har processes
/** One long-lived chat.sh per open session. har is a REPL: prompts go to stdin. */
const live = new Map();

/** Remember a session's cwd on disk so a respawn (crash/stop/restart) reuses it, not DATA_ROOT. */
function rememberCwd(sessionId, cwd) {
	if (typeof cwd !== "string" || cwd === "") return;
	try {
		mkdirSync(join(SESSION_ROOT, sessionId), { recursive: true });
		writeFileSync(join(SESSION_ROOT, sessionId, "cwd"), cwd);
	} catch {
		// a cwd we cannot persist just falls back to DATA_ROOT on respawn; not fatal
	}
}
function recallCwd(sessionId) {
	try {
		const c = readFileSync(join(SESSION_ROOT, sessionId, "cwd"), "utf-8").trim();
		return c !== "" ? c : undefined;
	} catch {
		return undefined;
	}
}

function ensureHar(sessionId, cwd) {
	const existing = live.get(sessionId);
	if (existing !== undefined && existing.child.exitCode === null) return existing;

	// bound concurrent live processes (prune dead entries first)
	for (const [id, e] of live) if (e.child.exitCode !== null) reapSession(id);
	if (!live.has(sessionId) && live.size >= MAX_SESSIONS) {
		throw new HttpError(429, `session limit reached (${MAX_SESSIONS})`);
	}

	const workdir = cwd ?? recallCwd(sessionId) ?? DATA_ROOT;
	rememberCwd(sessionId, workdir);
	mkdirSync(workdir, { recursive: true });
	const child = spawn("bash", [HAR_SCRIPT, sessionId], {
		cwd: workdir,
		env: {
			...process.env,
			AGENT_HOME,
			// pass model overrides through to har ONLY if configured; otherwise har uses its
			// own config file. Empty values are omitted so they never blank out har's config.
			...(API_URL ? { MINTCN_API_URL: API_URL } : {}),
			...(MODEL ? { MINTCN_MODEL: MODEL } : {}),
			...(API_KEY ? { MINTCN_API_KEY: API_KEY } : {}),
		},
		stdio: ["pipe", "pipe", "pipe"],
	});
	// Start the broadcast cursor at the END of the existing transcript. History is delivered
	// per-socket by replayTo(); if this began at 0 the first poll would broadcast the whole
	// session again and every connected client would render it twice.
	const priorMessages = readMessages(sessionId);
	const entry = {
		child,
		subscribers: new Set(),
		buffer: "",
		emitted: priorMessages.length,
		toolNames: new Map(),
		seq: 0,
		// resumed mid-transcript, so carry the turn state the replay would have left behind
		turnOpen: priorMessages.length > 0 && priorMessages[priorMessages.length - 1]?.role !== "assistant",
	};
	// tool names from prior turns, so a tool.end arriving after a restart still names its tool
	for (const m of priorMessages) {
		for (const call of m?.tool_calls ?? []) entry.toolNames.set(call?.id, call?.function?.name ?? "tool");
	}
	const fanout = (chunk, stream) => {
		const text = chunk.toString();
		entry.buffer += text;
		if (entry.buffer.length > BUFFER_CAP) entry.buffer = entry.buffer.slice(-BUFFER_CAP);
		for (const ws of entry.subscribers) {
			if (ws.readyState === ws.OPEN) ws.send(JSON.stringify({ type: "har.output", stream, text }));
		}
		// har appends to messages.json as the turn progresses, so every chunk is a cue to
		// re-diff it. The file is the structured truth; stdout is only the trigger.
		pumpEvents(sessionId, entry);
	};
	child.stdout.on("data", (c) => fanout(c, "stdout"));
	child.stderr.on("data", (c) => fanout(c, "stderr"));
	// spawn failure (bash missing, or EAGAIN/EMFILE/ENOMEM under load) emits 'error'; without a
	// listener that throws and takes down the whole server. Reap the entry and move on.
	child.on("error", (err) => {
		console.error(`har spawn error for session ${sessionId}: ${err?.message}`);
		reapSession(sessionId);
	});
	// a dead child makes stdin writes emit EPIPE; swallow it (the exit handler cleans up)
	child.stdin.on("error", () => {});
	child.stdout.on("error", () => {});
	child.stderr.on("error", () => {});
	// a turn can settle without a final stdout chunk, so also poll while the process lives
	entry.timer = setInterval(() => pumpEvents(sessionId, entry), 750);
	child.on("exit", (code) => {
		for (const ws of entry.subscribers) {
			if (ws.readyState === ws.OPEN) ws.send(JSON.stringify({ type: "har.exit", code }));
		}
		reapSession(sessionId);
	});
	live.set(sessionId, entry);
	return entry;
}

/** Fully tear down a session: stop its timer, kill the child, drop it from the live map. */
function reapSession(sessionId) {
	const entry = live.get(sessionId);
	if (entry === undefined) return;
	clearInterval(entry.timer);
	if (entry.reapTimer !== undefined) clearTimeout(entry.reapTimer);
	try {
		if (entry.child.exitCode === null) entry.child.kill("SIGTERM");
	} catch {
		// already gone
	}
	live.delete(sessionId);
}

// ---------------------------------------------------------------- auth
/**
 * HTTP Basic, checked on EVERY request and on the WebSocket upgrade.
 *
 * Per-request, never per-connection: behind Cloudflare, keep-alive reuses one TCP connection
 * for many requests, so authenticating once per connection is a complete bypass. It also
 * looks clean to curl, which opens a fresh connection each time. Test valid-then-invalid on
 * the SAME connection before believing this works.
 *
 * This matters more than usual here: har's whole job is running arbitrary shell commands on
 * the host, so an unauthenticated instance is a remote shell. Never expose without HAR_WEB_PASS.
 */
const AUTH_USER = process.env.HAR_WEB_USER ?? "har";
const AUTH_PASS = process.env.HAR_WEB_PASS ?? "";

function timingSafeEqual(a, b) {
	if (a.length !== b.length) return false;
	let diff = 0;
	for (let i = 0; i < a.length; i += 1) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
	return diff === 0;
}

function hasValidBasic(req) {
	const header = req.headers.authorization ?? "";
	if (!header.startsWith("Basic ")) return false;
	let decoded = "";
	try {
		decoded = Buffer.from(header.slice(6), "base64").toString("utf-8");
	} catch {
		return false;
	}
	const idx = decoded.indexOf(":");
	if (idx < 0) return false;
	return timingSafeEqual(decoded.slice(0, idx), AUTH_USER) && timingSafeEqual(decoded.slice(idx + 1), AUTH_PASS);
}

/**
 * Safari does NOT attach cached Basic credentials to WebSocket upgrades or background
 * subresource fetches, and re-shows the login dialog on any resulting 401. It DOES send
 * same-origin cookies on those. So on the first Basic-authenticated HTTP response we plant an
 * httpOnly cookie; every later request and WS upgrade then authenticates by cookie, and the
 * dialog stops. The credentialed document/REST load runs before any socket opens, so the
 * cookie is present by the time the first WS handshake arrives. No client change needed.
 */
const SESSION_COOKIE = "har_sess";
const SESSION_TTL_MS = 7 * 24 * 60 * 60 * 1000;
const sessionsTokens = new Map(); // token -> expiry epoch ms (in-memory; single long-lived process)

function parseCookies(header) {
	const out = {};
	for (const part of (header ?? "").split(";")) {
		const eq = part.indexOf("=");
		if (eq < 0) continue;
		const k = part.slice(0, eq).trim();
		if (k !== "") out[k] = part.slice(eq + 1).trim();
	}
	return out;
}

const MAX_SESSION_TOKENS = 10_000;
function issueSessionToken() {
	// prune expired first so a non-browser client re-authing with Basic every request (and never
	// returning the cookie) can't grow this map unboundedly; then bound it with an oldest-first evict.
	const now = Date.now();
	for (const [t, exp] of sessionsTokens) if (exp < now) sessionsTokens.delete(t);
	while (sessionsTokens.size >= MAX_SESSION_TOKENS) sessionsTokens.delete(sessionsTokens.keys().next().value);
	const token = randomBytes(32).toString("base64url");
	sessionsTokens.set(token, now + SESSION_TTL_MS);
	return token;
}

function tokensMatch(presented, stored) {
	const a = Buffer.from(presented);
	const b = Buffer.from(stored);
	return a.length === b.length && cryptoTimingSafeEqual(a, b);
}

function hasValidSessionCookie(req) {
	const token = parseCookies(req.headers.cookie)[SESSION_COOKIE];
	if (token === undefined || token === "") return false;
	const now = Date.now();
	let ok = false;
	for (const [candidate, expiry] of sessionsTokens) {
		if (expiry < now) { sessionsTokens.delete(candidate); continue; }
		if (tokensMatch(token, candidate)) ok = true; // no early return: constant-time over all
	}
	return ok;
}

/** True when the request reached us over TLS, directly or via a terminating proxy (Cloudflare). */
function reqIsSecure(req) {
	return req.socket?.encrypted === true || req.headers["x-forwarded-proto"] === "https";
}
function sessionCookieHeader(token, secure) {
	// Secure only over https/wss: on the documented http://127.0.0.1 default a Secure cookie is
	// never sent back, which would break the WebSocket (it cannot carry Basic auth). Path=/ so it
	// rides both /api and the WS upgrade.
	const secureAttr = secure ? " Secure;" : "";
	return `${SESSION_COOKIE}=${token}; HttpOnly;${secureAttr} SameSite=Lax; Path=/; Max-Age=${Math.floor(SESSION_TTL_MS / 1000)}`;
}

// EITHER a live cookie OR valid Basic, evaluated per request AND per WS upgrade (no per-connection cache)
function isAuthorized(req) {
	if (AUTH_PASS === "") return true; // explicitly unset means local-only development
	return hasValidSessionCookie(req) || hasValidBasic(req);
}

// ---------------------------------------------------------------- http helpers
function json(res, status, body) {
	const payload = JSON.stringify(body);
	res.writeHead(status, { "content-type": "application/json", "content-length": Buffer.byteLength(payload) });
	res.end(payload);
}

const MIME = {
	".html": "text/html; charset=utf-8",
	".js": "text/javascript; charset=utf-8",
	".css": "text/css; charset=utf-8",
	".json": "application/json",
	".svg": "image/svg+xml",
	".png": "image/png",
	".webmanifest": "application/manifest+json",
};

function serveStatic(req, res, pathname) {
	const rel = pathname === "/" ? "/index.html" : pathname;
	const file = resolve(join(PUBLIC_DIR, rel));
	// never serve outside ./public, whatever the client asks for
	if (!file.startsWith(PUBLIC_DIR) || !existsSync(file) || !statSync(file).isFile()) {
		const index = join(PUBLIC_DIR, "index.html"); // SPA fallback
		if (!existsSync(index)) return json(res, 404, { error: "not found" });
		const body = readFileSync(index);
		res.writeHead(200, { "content-type": MIME[".html"] });
		return res.end(body);
	}
	const body = readFileSync(file);
	res.writeHead(200, { "content-type": MIME[extname(file)] ?? "application/octet-stream" });
	res.end(body);
}

// ---------------------------------------------------------------- session status
// Generic, provider-agnostic model info for the footer + picker. har-web does not know your
// endpoint's pricing or context window, so these are conservative defaults overridable by env:
//   HAR_WEB_MODEL_NAME, HAR_WEB_CONTEXT_WINDOW, HAR_WEB_COST_INPUT/OUTPUT ($/million tokens).
// The model id is whatever har is configured to use (MINTCN_MODEL), or a placeholder.
const MODEL_ID = MODEL || "model";
const CONTEXT_WINDOW = Number(process.env.HAR_WEB_CONTEXT_WINDOW ?? 128_000);
const MODEL_INFO = {
	provider: "har",
	id: MODEL_ID,
	name: process.env.HAR_WEB_MODEL_NAME || MODEL_ID,
	contextWindow: CONTEXT_WINDOW,
	reasoning: true,
	cost: {
		input: Number(process.env.HAR_WEB_COST_INPUT ?? 0),
		output: Number(process.env.HAR_WEB_COST_OUTPUT ?? 0),
		cacheRead: 0,
		cacheWrite: 0,
	},
};
const CATALOG_MODELS = [{ provider: MODEL_INFO.provider, id: MODEL_INFO.id, name: MODEL_INFO.name }];

/**
 * Real per-turn token usage the patched har wrote to <session>/usage.json from the API's
 * `usage` block (prompt_tokens/completion_tokens/total_tokens). Undefined until the first
 * turn completes.
 */
function readUsage(sid) {
	try {
		const u = JSON.parse(readFileSync(join(SESSION_ROOT, sid, "usage.json"), "utf-8"));
		return {
			input: Number(u.prompt_tokens ?? 0),
			output: Number(u.completion_tokens ?? 0),
			total: Number(u.total_tokens ?? (Number(u.prompt_tokens ?? 0) + Number(u.completion_tokens ?? 0))),
			reasoning: Number(u.reasoning_tokens ?? 0),
		};
	} catch {
		return undefined;
	}
}

/** $ from real tokens using the model's $/million pricing. */
function costFromTokens(u) {
	const c = MODEL_INFO.cost;
	return (u.input / 1e6) * c.input + (u.output / 1e6) * c.output;
}

function sessionStatus(sid, cwd) {
	const entry = live.get(sid);
	const streaming = entry !== undefined && entry.child.exitCode === null && entry.turnOpen === true;
	const messages = readMessages(sid).filter((x) => x?.role !== "system");
	const u = readUsage(sid) ?? { input: 0, output: 0, total: 0 };
	return {
		sessionId: sid,
		persisted: true,
		isStreaming: streaming,
		isCompacting: false,
		isBashRunning: false,
		pendingMessageCount: 0,
		queuedMessages: [],
		messageCount: messages.length,
		// real API usage; the last turn's prompt_tokens is the current context size
		tokens: { input: u.input, output: u.output, cacheRead: 0, cacheWrite: 0, total: u.total },
		cost: costFromTokens(u),
		model: MODEL_INFO,
		contextUsage: { tokens: u.total, contextWindow: CONTEXT_WINDOW, percent: Math.min(100, (u.total / CONTEXT_WINDOW) * 100) },
	};
}

// ---------------------------------------------------------------- terminals (real PTY)
/**
 * A genuine PTY per terminal, via node-pty (borrowed from pi-web's node_modules). This is a
 * real bash, not har: the UI's terminal panel is a plain shell, separate from the agent's
 * `bash` tool. Falls back to a plain message if node-pty is unavailable so the panel degrades
 * instead of erroring.
 */
// Real PTY via node-pty, giving xterm.js a genuine TTY: colors, cursor control, and
// full-screen programs (vim/top) all work. node-pty is a native module - `npm install` builds
// it, which needs a C++ toolchain. Falls back to null if the native module is
// somehow unavailable, in which case the terminal panel reports the error rather than hanging.
let pty = null;
try {
	const mod = await import("node-pty");
	pty = mod.default ?? mod;
} catch (err) {
	console.error("node-pty unavailable, terminal disabled:", err?.message);
}
const terminals = new Map(); // terminalId -> { proc, cwd, name, createdAt, exited, exitCode, subscribers, buffer }

function listTerminals(workspaceId) {
	return [...terminals.values()]
		.filter((t) => t.workspaceId === workspaceId)
		.map((t) => ({ id: t.id, cwd: t.cwd, name: t.name, createdAt: t.createdAt, exited: t.exited, ...(t.exitCode === undefined ? {} : { exitCode: t.exitCode }) }));
}

function startTerminal(workspaceId, cwd, opts) {
	const id = `t${Date.now().toString(36)}${randomBytes(3).toString("hex")}`;
	const name = typeof opts?.name === "string" && opts.name !== "" ? opts.name : "bash";
	const rec = { id, workspaceId, cwd, name, createdAt: new Date().toISOString(), exited: false, exitCode: undefined, subscribers: new Set(), buffer: "", proc: null };
	if (pty === null) {
		rec.exited = true;
		rec.write = () => {};
		rec.resize = () => {};
		rec.kill = () => {};
		terminals.set(id, rec);
		return { id, cwd, name, createdAt: rec.createdAt, exited: true };
	}
	// prune exited terminals, then bound the live count
	for (const [tid, t] of terminals) if (t.exited) terminals.delete(tid);
	const liveCount = [...terminals.values()].filter((t) => !t.exited).length;
	if (liveCount >= MAX_TERMINALS) throw new HttpError(429, `terminal limit reached (${MAX_TERMINALS})`);
	let proc;
	try {
		// pty.spawn throws synchronously if the cwd is gone or the fork fails; without this the
		// throw escapes the request handler and crashes the server.
		proc = pty.spawn("bash", [], {
			name: "xterm-color",
			cols: Number(opts?.cols) || 80,
			rows: Number(opts?.rows) || 24,
			cwd: existsSync(cwd) ? cwd : DATA_ROOT,
			env: { ...process.env, TERM: "xterm-256color" },
		});
	} catch (err) {
		throw new HttpError(500, `could not start terminal: ${err?.message ?? "spawn failed"}`);
	}
	rec.proc = proc;
	// frame output as pi-web's client expects: {type:"output", data}
	proc.onData((d) => {
		rec.buffer += d;
		if (rec.buffer.length > BUFFER_CAP) rec.buffer = rec.buffer.slice(-BUFFER_CAP);
		const frame = JSON.stringify({ type: "output", data: d });
		for (const ws of rec.subscribers) if (ws.readyState === ws.OPEN) ws.send(frame);
	});
	proc.onExit(({ exitCode }) => {
		rec.exited = true;
		rec.exitCode = exitCode ?? 0;
		const frame = JSON.stringify({ type: "exit", exitCode: rec.exitCode });
		for (const ws of rec.subscribers) if (ws.readyState === ws.OPEN) ws.send(frame);
		// drop the record shortly after so listTerminals stops returning it and the map stays bounded
		setTimeout(() => { if (terminals.get(id)?.exited) terminals.delete(id); }, 5000);
	});
	rec.write = (s) => proc.write(s);
	rec.resize = (cols, rows) => { try { proc.resize(Number(cols) || 80, Number(rows) || 24); } catch { /* bad size */ } };
	rec.kill = () => { try { proc.kill(); } catch { /* already dead */ } };
	terminals.set(id, rec);
	return { id, cwd, name, createdAt: rec.createdAt, exited: rec.exited };
}

function closeTerminal(id) {
	const rec = terminals.get(id);
	if (rec === undefined) return;
	rec.kill?.();
	terminals.delete(id);
}
function closeWorkspaceTerminals(workspaceId) {
	for (const [id, rec] of terminals) if (rec.workspaceId === workspaceId) closeTerminal(id);
}

// ---------------------------------------------------------------- fs helpers for the UI
/**
 * Read a JSON body, capped at MAX_BODY_BYTES so one request can't OOM the process. `done` is
 * invoked exactly once: if it throws (a handler error), that is surfaced to the caller's own
 * error handling rather than swallowed-and-retried - the earlier retry re-ran side-effecting
 * handlers and, on a second throw, escaped and crashed the server.
 */
function readBody(req, res, done) {
	let body = "";
	let bodyBytes = 0;
	let aborted = false;
	req.on("data", (c) => {
		if (aborted) return;
		body += c;
		// MAX_BODY_BYTES is a byte ceiling, so measure bytes: body.length counts UTF-16 units and
		// would let a multibyte payload grow several times past the limit before tripping.
		bodyBytes += Buffer.byteLength(c);
		if (bodyBytes > MAX_BODY_BYTES) {
			aborted = true;
			try { res.writeHead(413, { "content-type": "application/json" }); } catch { /* headers sent */ }
			res.end('{"error":"request body too large"}');
			req.destroy();
		}
	});
	req.on("end", () => {
		if (aborted) return;
		let parsed;
		try {
			parsed = JSON.parse(body || "{}");
		} catch {
			return json(res, 400, { error: "invalid JSON body" });
		}
		// done runs async (here in req.on('end')), so the request-level try/catch cannot see a
		// throw from it - guard it here: HttpError -> its status, anything else -> 500.
		try {
			done(parsed);
		} catch (err) {
			const status = err instanceof HttpError ? err.status : 500;
			if (!(err instanceof HttpError)) console.error(`handler error ${req.method} ${req.url}: ${err?.stack ?? err}`);
			try { json(res, status, { error: err?.message ?? "internal error" }); } catch { /* sent */ }
		}
	});
	req.on("error", () => { aborted = true; });
}

/** Directory suggestions for the add-project dialog. kind is always "other" (not a git listing). */
function suggestDirectories(q) {
	const base = q === "" ? DATA_ROOT : q;
	const dir = q.endsWith("/") ? q : (existsSync(q) && statSync(q).isDirectory() ? q : resolve(base, ".."));
	try {
		return readdirSync(dir, { withFileTypes: true })
			.filter((e) => e.isDirectory() && !e.name.startsWith("."))
			.slice(0, 50)
			.map((e) => ({ path: join(dir, e.name), kind: "other" }));
	} catch {
		return [];
	}
}

/** One directory level as the client's FileTreeResponse. */
function fileTree(root, rel) {
	const dir = resolve(root, rel);
	// never escape the project root, whatever ?path= says. Require an exact match or a real path
	// boundary (root + separator): a bare startsWith would let ../project-sibling pass because it
	// shares the root's string prefix.
	const base = resolve(root);
	if (dir !== base && !dir.startsWith(base + sep)) return { path: rel, entries: [], scannedAt: new Date().toISOString(), truncated: false };
	let entries = [];
	try {
		entries = readdirSync(dir, { withFileTypes: true })
			.filter((e) => !e.name.startsWith(".git"))
			.slice(0, 1000)
			.map((e) => {
				const abs = join(dir, e.name);
				let size;
				let modifiedAt;
				try {
					const st = statSync(abs);
					size = st.size;
					modifiedAt = st.mtime.toISOString();
				} catch {
					// a file that vanished between readdir and stat is simply reported without size
				}
				return {
					name: e.name,
					path: join(rel, e.name),
					type: e.isDirectory() ? "directory" : e.isSymbolicLink() ? "symlink" : "file",
					...(size === undefined ? {} : { size }),
					...(modifiedAt === undefined ? {} : { modifiedAt }),
				};
			});
	} catch {
		// unreadable directory returns empty rather than erroring the whole tree view
	}
	return { path: rel, entries, scannedAt: new Date().toISOString(), truncated: entries.length >= 1000 };
}

// ---------------------------------------------------------------- api
const EMPTY_FLAGS = {};
const EPOCH = `har-web-${process.pid}`;
let revision = 0;

function machineStatus() {
	revision += 1;
	return {
		epochId: EPOCH,
		revision,
		machine: EMPTY_FLAGS,
		projects: {},
		workspaces: {},
		unattributed: EMPTY_FLAGS,
		generatedAt: new Date().toISOString(),
	};
}

function piWebConfig() {
	return {
		path: join(DATA_ROOT, "config.json"),
		exists: false,
		config: {},
		effectiveConfig: { host: HOST, port: PORT },
		envOverrides: {},
	};
}

function handleApi(req, res, url) {
	const p = url.pathname;
	const m = req.method ?? "GET";

	if (p === "/api/config") return json(res, 200, piWebConfig());

	// pi-web self-status: report a healthy single-component app
	if (p === "/api/pi-web/status" || /^\/api\/machines\/[^/]+\/pi-web\/status$/.test(p)) {
		return json(res, 200, {
			packageName: "har-web",
			generatedAt: new Date().toISOString(),
			components: [],
			release: { current: "0.1.0", severity: "info" },
			commands: [],
			messages: [],
		});
	}

	// terminal command runs (the "run this in a terminal" history): empty list
	if (m === "GET" && /^\/api\/machines\/[^/]+\/terminal-command-runs$/.test(p)) return json(res, 200, []);

	// thinking levels har supports (har does not expose a thinking control; report none)
	if (m === "GET" && /^\/api\/machines\/[^/]+\/sessions\/[^/]+\/thinking-levels/.test(p)) {
		return json(res, 200, { levels: [] });
	}

	// per-session notification inbox: a valid EMPTY snapshot
	const notif = /^\/api\/machines\/[^/]+\/sessions\/([^/]+)\/notifications$/.exec(p);
	if (m === "GET" && notif !== null) {
		const sid = decodeURIComponent(notif[1]);
		const cwd = url.searchParams.get("cwd") || DATA_ROOT;
		return json(res, 200, {
			summary: { sessionId: sid, cwd, inboxRevision: 0, retainedCount: 0, discardedCount: 0 },
			notifications: [],
			dismissThrough: { order: 0, overflowWatermark: 0 },
		});
	}
	if (/^\/api\/machines\/[^/]+\/config$/.test(p)) return json(res, 200, piWebConfig());
	if (/^\/api\/machines\/[^/]+\/status$/.test(p)) return json(res, 200, machineStatus());
	if (/^\/api\/machines\/[^/]+\/health$/.test(p)) return json(res, 200, { ok: true });
	if (p === "/api/machines") return json(res, 200, []);
	if (p === "/api/plugins" || /^\/api\/machines\/[^/]+\/plugins$/.test(p)) return json(res, 200, []);
	if (p === "/api/pi-packages" || /^\/api\/machines\/[^/]+\/pi-packages$/.test(p)) return json(res, 200, []);
	// list projects
	if (m === "GET" && /^\/api\/machines\/[^/]+\/projects$/.test(p)) {
		return json(res, 200, loadProjects().map(projectRecord));
	}

	// create / add a project (a directory)
	if (m === "POST" && /^\/api\/machines\/[^/]+\/projects$/.test(p)) {
		return readBody(req, res, (parsed) => {
			const path = typeof parsed?.path === "string" ? parsed.path.trim() : "";
			if (path === "") return json(res, 400, { error: "path required" });
			const abs = resolve(path);
			if (parsed?.create === true) mkdirSync(abs, { recursive: true });
			if (!existsSync(abs) || !statSync(abs).isDirectory()) {
				return json(res, 400, { error: `not a directory: ${abs}` });
			}
			const projects = loadProjects();
			let proj = projects.find((x) => x.path === abs);
			if (proj === undefined) {
				proj = {
					id: `p${Date.now().toString(36)}${randomBytes(3).toString("hex")}`,
					name: typeof parsed?.name === "string" && parsed.name.trim() !== "" ? parsed.name.trim() : abs.split("/").filter(Boolean).pop() || abs,
					path: abs,
					createdAt: new Date().toISOString(),
				};
				projects.push(proj);
				saveProjects(projects);
			}
			return json(res, 200, projectRecord(proj));
		});
	}

	// close / remove a project (forget it; the directory is left on disk)
	if (m === "DELETE" && /^\/api\/machines\/[^/]+\/projects\/[^/]+$/.test(p)) {
		const id = decodeURIComponent(p.split("/").pop());
		saveProjects(loadProjects().filter((x) => x.id !== id));
		return json(res, 200, { closed: true });
	}

	// workspaces for a project: always the single implicit main workspace
	if (m === "GET" && /^\/api\/machines\/[^/]+\/projects\/[^/]+\/workspaces$/.test(p)) {
		const id = decodeURIComponent(p.split("/")[5]);
		const proj = loadProjects().find((x) => x.id === id);
		if (proj === undefined) return json(res, 404, { error: "unknown project" });
		return json(res, 200, workspaceResolution(proj));
	}

	// directory autocomplete for the "add project" dialog
	if (m === "GET" && /^\/api\/machines\/[^/]+\/project-directories$/.test(p)) {
		const q = url.searchParams.get("q") ?? "";
		return json(res, 200, suggestDirectories(q));
	}

	// file tree of a workspace (the project directory)
	if (m === "GET" && /^\/api\/machines\/[^/]+\/projects\/[^/]+\/workspaces\/[^/]+\/tree$/.test(p)) {
		const projId = decodeURIComponent(p.split("/")[5]);
		const proj = loadProjects().find((x) => x.id === projId);
		if (proj === undefined) return json(res, 404, { error: "unknown project" });
		return json(res, 200, fileTree(proj.path, url.searchParams.get("path") ?? ""));
	}
	if (/^\/api\/machines\/[^/]+\/auth\/providers/.test(p)) return json(res, 200, { providers: [] });
	if (/^\/api\/machines\/[^/]+\/sessions\/unread$/.test(p)) return json(res, 200, { sessions: {}, generatedAt: new Date().toISOString() });

	// sessions list
	if (m === "GET" && /^\/api\/machines\/[^/]+\/sessions$/.test(p)) {
		return json(res, 200, listSessions(url.searchParams.get("cwd") ?? undefined));
	}

	// start a session
	if (m === "POST" && /^\/api\/machines\/[^/]+\/sessions$/.test(p)) {
		return readBody(req, res, (parsed) => {
			const cwd = typeof parsed?.cwd === "string" && parsed.cwd !== "" ? parsed.cwd : DATA_ROOT;
			const id = `s${Date.now().toString(36)}${randomBytes(3).toString("hex")}`;
			ensureHar(id, cwd);
			json(res, 200, sessionInfo(id, cwd));
		});
	}

	// per-session endpoints: /sessions/<id>/<verb>
	const sessionVerb = /^\/api\/machines\/[^/]+\/sessions\/([^/]+)\/(.+)$/.exec(p);
	if (sessionVerb !== null) {
		const sid = safeSessionId(decodeURIComponent(sessionVerb[1]));
		if (sid === null) return json(res, 400, { error: "invalid session id" });
		const verb = sessionVerb[2];

		// the UI sends prompts here as POST, NOT over the websocket (the socket is receive-only)
		if (m === "POST" && verb === "prompt") {
			return readBody(req, res, (parsed) => {
				const text = typeof parsed?.text === "string" ? parsed.text : "";
				const cwd = typeof parsed?.cwd === "string" && parsed.cwd !== "" ? parsed.cwd : DATA_ROOT;
				const entry = ensureHar(sid, cwd);
				if (text !== "") entry.child.stdin.write(`${text.replace(/\n/g, " ")}\n`);
				json(res, 200, { accepted: true });
			});
		}

		if (m === "GET" && verb === "status") {
			return json(res, 200, sessionStatus(sid, url.searchParams.get("cwd") ?? DATA_ROOT));
		}
		if (m === "GET" && verb.startsWith("messages")) {
			const msgs = toPiMessages(sid);
			return json(res, 200, { messages: msgs, start: 0, total: msgs.length });
		}
		if (m === "GET" && verb.startsWith("stream-snapshot")) {
			return json(res, 200, { seq: live.get(sid)?.seq ?? 0, partial: null });
		}
		// current model selection (drives the footer model label + picker)
		if (m === "GET" && verb.startsWith("models/catalog")) {
			return json(res, 200, { models: CATALOG_MODELS });
		}
		if (m === "GET" && verb.startsWith("models")) {
			return json(res, 200, { models: [MODEL_INFO] });
		}
		if (m === "POST" && verb === "abort") {
			live.get(sid)?.child.kill("SIGINT");
			return json(res, 200, { aborted: true });
		}
		if (m === "POST" && verb === "stop") {
			reapSession(sid); // kills the child AND clears the poll timer; live.delete alone leaks it
			return json(res, 200, { stopped: true });
		}
		if (m === "POST" && verb === "queue/clear") {
			return json(res, 200, sessionStatus(sid, url.searchParams.get("cwd") ?? DATA_ROOT));
		}
	}

	// delete a session: stop its process and remove its transcript directory
	if (m === "DELETE" && /^\/api\/machines\/[^/]+\/sessions\/[^/]+$/.test(p)) {
		const sid = safeSessionId(decodeURIComponent(p.split("/").pop().split("?")[0]));
		if (sid === null) return json(res, 400, { error: "invalid session id" });
		reapSession(sid);
		// belt-and-braces: rmSync only within SESSION_ROOT, never outside it
		const target = resolve(SESSION_ROOT, sid);
		if (target.startsWith(resolve(SESSION_ROOT) + "/")) rmSync(target, { recursive: true, force: true });
		return json(res, 200, { closed: true });
	}

	// terminals for a workspace
	const termList = /^\/api\/machines\/[^/]+\/projects\/([^/]+)\/workspaces\/([^/]+)\/terminals$/.exec(p);
	if (termList !== null) {
		const proj = loadProjects().find((x) => x.id === decodeURIComponent(termList[1]));
		const cwd = proj?.path ?? DATA_ROOT;
		if (m === "GET") return json(res, 200, listTerminals(termList[2]));
		if (m === "POST") return readBody(req, res, (parsed) => json(res, 200, startTerminal(termList[2], cwd, parsed)));
		if (m === "DELETE") { closeWorkspaceTerminals(termList[2]); return json(res, 200, { closed: true }); }
	}
	const termOne = /^\/api\/machines\/[^/]+\/projects\/[^/]+\/workspaces\/[^/]+\/terminals\/([^/]+)$/.exec(p);
	if (termOne !== null && m === "DELETE") {
		closeTerminal(decodeURIComponent(termOne[1]));
		return json(res, 200, { closed: true });
	}

	noteUnimplemented(m, p);
	if (process.env.HAR_WEB_DEBUG) console.log(`  404  ${m} ${p}`);
	return json(res, 404, { error: "not implemented by har-web", path: p, method: m });
}

// ---------------------------------------------------------------- server
const server = createServer((req, res) => {
	// One error boundary for the whole request. Handler logic runs in req.on('end') callbacks,
	// so a synchronous throw there is NOT caught by Node's request-listener guard - without this
	// it becomes an uncaughtException that kills every session. HttpError carries a status; any
	// other throw is a 500. json() is guarded in case headers were already sent.
	try {
		if (AUTH_PASS !== "") {
			const cookieOk = hasValidSessionCookie(req);
			if (!cookieOk && !hasValidBasic(req)) {
				// neither cookie nor Basic: fire the one-time challenge so the login prompt appears once
				res.writeHead(401, { "www-authenticate": 'Basic realm="har-web", charset="UTF-8"' });
				return res.end("authentication required\n");
			}
			// authed by Basic but no cookie yet: plant it via setHeader so it survives the later writeHead
			if (!cookieOk) res.setHeader("Set-Cookie", sessionCookieHeader(issueSessionToken(), reqIsSecure(req)));
		}
		req.on("error", () => {}); // client aborts must not crash the process
		const url = new URL(req.url ?? "/", `http://${req.headers.host ?? "localhost"}`);
		if (url.pathname.startsWith("/api/")) return handleApi(req, res, url);
		return serveStatic(req, res, url.pathname);
	} catch (err) {
		const status = err instanceof HttpError ? err.status : 500;
		if (!(err instanceof HttpError)) console.error(`request error ${req.method} ${req.url}: ${err?.stack ?? err}`);
		try { json(res, status, { error: err?.message ?? "internal error" }); } catch { /* headers already sent */ }
	}
});

// Last-resort nets: a throw from inside an async callback (a spawn 'error' with no listener we
// missed, a timer, a socket) would otherwise terminate the process and every live session. Log
// and keep serving; the individual session is already torn down by its own reaper.
process.on("uncaughtException", (err) => console.error(`uncaughtException: ${err?.stack ?? err}`));
process.on("unhandledRejection", (err) => console.error(`unhandledRejection: ${err?.stack ?? err}`));

const wss = new WebSocketServer({ noServer: true });

server.on("upgrade", (req, socket, head) => {
	// the socket carries the same shell, so it gets the same check
	if (!isAuthorized(req)) {
		socket.write("HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"har-web\"\r\n\r\n");
		socket.destroy();
		return;
	}
	const url = new URL(req.url ?? "/", `http://${req.headers.host ?? "localhost"}`);
	const sessionMatch = /^\/api\/machines\/[^/]+\/sessions\/([^/]+)\/events$/.exec(url.pathname);
	const globalMatch = /^\/api\/machines\/[^/]+\/sessions\/events$/.test(url.pathname);
	// machine-wide realtime channel (status/notifications/etc). Accept and hold it open; har-web
	// has no cross-session realtime pushes, so an idle-but-connected socket is correct here.
	const machineEvents = /^\/api\/machines\/[^/]+\/events$/.test(url.pathname);
	const termMatch = /\/terminals\/([^/]+)\/socket$/.exec(url.pathname);

	if (machineEvents) {
		wss.handleUpgrade(req, socket, head, (ws) => {
			ws.on("error", () => {}); // a client reset must not become an uncaught 'error'
			ws.send(JSON.stringify({ type: "machine.status", status: machineStatus() }));
		});
		return;
	}

	// terminal socket: bridge browser <-> PTY
	if (termMatch !== null) {
		const rec = terminals.get(decodeURIComponent(termMatch[1]));
		if (rec === undefined) { socket.destroy(); return; }
		wss.handleUpgrade(req, socket, head, (ws) => {
			ws.on("error", () => {});
			rec.subscribers.add(ws);
			// replay scrollback as a framed output event (replay:true so the client suppresses input echo)
			if (rec.buffer.length > 0) ws.send(JSON.stringify({ type: "output", data: rec.buffer, replay: true }));
			const cols = Number(url.searchParams.get("cols")) || 80;
			const rows = Number(url.searchParams.get("rows")) || 24;
			rec.resize?.(cols, rows);
			ws.on("message", (raw) => {
				// pi-web's terminal client sends {type:"input",data} / {type:"resize",cols,rows}
				let msg;
				try { msg = JSON.parse(raw.toString()); } catch { rec.write(raw.toString()); return; }
				if (msg?.type === "input" && typeof msg.data === "string") rec.write(msg.data);
				else if (msg?.type === "resize") rec.resize?.(msg.cols ?? 80, msg.rows ?? 24);
				else if (typeof msg === "string") rec.write(msg);
			});
			ws.on("close", () => rec.subscribers.delete(ws));
		});
		return;
	}

	if (sessionMatch === null && !globalMatch) {
		noteUnimplemented("WS", url.pathname);
		if (process.env.HAR_WEB_DEBUG) console.log(`  404  WS ${url.pathname}`);
		socket.destroy();
		return;
	}

	const sessionId = globalMatch ? null : safeSessionId(decodeURIComponent(sessionMatch[1]));
	if (!globalMatch && sessionId === null) { socket.destroy(); return; }

	wss.handleUpgrade(req, socket, head, (ws) => {
		ws.on("error", () => {});
		if (globalMatch) {
			ws.send(JSON.stringify({ type: "sessions.snapshot", sessions: listSessions() }));
			return;
		}
		let entry;
		try {
			entry = ensureHar(sessionId, undefined);
		} catch (err) {
			// e.g. the session ceiling - tell the client and close rather than crash
			ws.send(JSON.stringify({ type: "session.error", message: err?.message ?? "cannot open session" }));
			ws.close();
			return;
		}
		// a (re)connect cancels any pending idle-reap for this session
		if (entry.reapTimer !== undefined) { clearTimeout(entry.reapTimer); entry.reapTimer = undefined; }
		entry.subscribers.add(ws);
		// Replay the whole session as events so a reconnecting client rebuilds the transcript
		// from the same stream it will receive live, rather than a second snapshot format.
		replayTo(ws, sessionId);

		ws.on("message", (raw) => {
			let msg;
			try {
				msg = JSON.parse(raw.toString());
			} catch {
				return;
			}
			if (typeof msg?.prompt === "string" && msg.prompt.length > 0) {
				try { entry.child.stdin.write(`${msg.prompt.replace(/\n/g, " ")}\n`); } catch { /* dead pipe */ }
			}
		});
		ws.on("close", () => {
			entry.subscribers.delete(ws);
			// last watcher gone: reap the chat.sh + poll timer after a grace period (so a quick
			// reconnect doesn't kill an in-flight turn), rather than leaking a shell forever.
			if (entry.subscribers.size === 0 && entry.reapTimer === undefined) {
				entry.reapTimer = setTimeout(() => { if (entry.subscribers.size === 0) reapSession(sessionId); }, 30_000);
			}
		});
	});
});

server.listen(PORT, HOST, () => {
	console.log(`har-web listening on http://${HOST}:${PORT}`);
	console.log(`  harness   ${HAR_SCRIPT}`);
	console.log(`  model     ${MODEL} via ${API_URL}`);
	console.log(`  api key   ${API_KEY ? "loaded" : "MISSING"}`);
	console.log(`  sessions  ${SESSION_ROOT}`);
	console.log(`  auth      ${AUTH_PASS === "" ? "DISABLED (local only, do not expose)" : `basic, user "${AUTH_USER}"`}`);
});

// print what the client asked for that we have not built yet
process.on("SIGINT", () => {
	if (unimplemented.size > 0) {
		console.log("\nunimplemented routes the client requested:");
		for (const [k, n] of [...unimplemented].sort((a, b) => b[1] - a[1])) console.log(`  ${String(n).padStart(4)}  ${k}`);
	}
	process.exit(0);
});
