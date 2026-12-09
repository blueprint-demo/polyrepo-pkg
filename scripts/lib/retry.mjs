// The one place that asks again after a transient error of GitHub (decision transient-error-shared-retry).
// A transient error is HTTP 500, 502, 503 or 504 (gh and git word it differently; gh also words a bad answer of a request it makes itself
// as `non-200 OK status code: 503 Service Unavailable`, with no `HTTP` before the code), a connect timeout (Linux, macOS and Go wordings), a
// connection that could not be made at all (gh's `error connecting to <host>`, git's `Could not resolve host` and `Couldn't connect to server`) and a break of the connection itself:
// a TLS handshake timeout, a socket the host could not open (no local address, no network, no route), a connection reset by the peer, and a Go net/http read that ends in EOF (`Get "<url>": EOF`, `unexpected EOF`).
// npm reads of GitHub Packages and of npmjs word the same errors as error codes: `code E503` (also `"code": "E503"` in --json), and
// the Node socket codes ECONNRESET, ETIMEDOUT, ESOCKETTIMEDOUT, EAI_AGAIN and ENOTFOUND.
// Nothing else counts: another 5xx, a 4xx, a refused write, a dropped credential and a text that only has the letters EOF in it (a
// heredoc marker, EOFError) do not get better by asking again.
//
//   transientOf(text)   "HTTP 502" | "Connect Timeout" | "Connect Failure" | "TLS Handshake Timeout" | "Connection Reset" | null
//   retryMove(...)      the pure rule: after a failure, retry, stop or check first. Every caller decides through it.
//   retryTransient      the async loop around retryMove; retryTransientSync is the same loop for a caller that cannot await
//   CLI                 node retry.mjs <read|push|merge> -- <cmd> [args...]
//
// What each kind retries (a failure of any other text stops at once, with the error as it was):
//   read      a transient error, the GraphQL timeout of GitHub (`Something went wrong while executing your query`), a command of the CLI
//             that ran past its timeout (`Command Timeout`), in the CLI with RETRY_FRESH_TOKEN=1 a repository that is not found
//             (FRESH_NOT_FOUND: the token was just made and not every GitHub server knows it yet; with a token that is not new it is the answer),
//             what the caller adds through `also` (local.mjs adds the HTTP 404 of a run that was just dispatched), and
//             in the CLI an answer that exits 0 but is not whole JSON, of a command with --json or of a `gh api` that prints the body as it
//             is (both with no --jq or --template; jsonProblem): gh has cut such an answer short now and then, and asking again gets the whole of it
//   push      a transient error (not `unexpected end of JSON input`: a write may have happened), and never a force or a delete (--force, -f, --force-with-lease, --force-if-includes, --delete, -d, +refspec,
//             :ref, --mirror, --prune): the retry of a write that rewrites or removes history is a decision, not a reflex
//   merge     a transient error (not `unexpected end of JSON input`) and "Base branch was modified" (the base moved between the pull request being opened and merged)
//   dispatch  a transient error, but first `exists()` asks whether the dispatch made its run; a run that is there is returned and the
//             dispatch is not made again. Without a nonce `exists` cannot be written, so such a dispatch is not retried at all.
// In the CLI every attempt of a read has a timeout of RETRY_TIMEOUT seconds (120 by default); a push or a merge has one only when
// RETRY_TIMEOUT is set, because a push runs the pre-push hook of the repository, which may build and check for longer than any default
// (attemptTimeoutOf). A command that runs longer is killed with SIGKILL
// (a gh that hangs may ignore SIGTERM, and then the sequence would still wait), one line on stderr says so, and the failure text is
// `Command Timeout`. Only a read asks again after it; a push or a merge stops, because the write may have happened.
// The pause between rounds is the caller's (`pause`): this file sleeps only in the CLI, whose interval is RETRY_SLEEP seconds.
import { spawnSync } from "node:child_process";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

export const ROUNDS = 5;
export const SLEEP_SECONDS = 5;
export const KINDS = ["read", "push", "merge", "dispatch"];
export const CLI_KINDS = ["read", "push", "merge"];

const CODES = ["500", "502", "503", "504"];
export function transientOf(text) {
  const s = String(text ?? "");
  const codes = [...s.matchAll(/\bHTTP\/?\s*(\d{3})\b/gi), ...s.matchAll(/requested URL returned error:\s*(\d{3})\b/gi)].map((m) => m[1]);
  // gh's `error fetching labels: non-200 OK status code: 503 Service Unavailable`: the same error as `HTTP 503`
  codes.push(...[...s.matchAll(/non-200 OK status code:\s*(\d{3})\b/gi)].map((m) => m[1]));
  // npm's `npm error code E503` and, with --json, `"code": "E503"`
  codes.push(...[...s.matchAll(/\bcode"?:?\s*"?E(\d{3})\b/g)].map((m) => m[1]));
  const code = codes.find((c) => CODES.includes(c));
  if (code) return `HTTP ${code}`;
  // the Node socket codes npm prints as `code ECONNRESET` or in `request to <url> failed, reason: ...`
  if (/\bECONNRESET\b/.test(s)) return "Connection Reset";
  if (/\b(?:ETIMEDOUT|ESOCKETTIMEDOUT)\b/.test(s)) return "Connect Timeout";
  if (/\b(?:EAI_AGAIN|ENOTFOUND)\b/.test(s)) return "Connect Failure";
  // the connect timeout in its three wordings: Linux `connect: connection timed out`, macOS `connect: operation timed out`, and Go's
  // `dial tcp <addr>: i/o timeout`; only the text after `connect:` or `dial tcp ...:` counts, not any text that says timed out
  if (/Connect Timeout|connect: (?:connection|operation) timed out|Connection timed out|\bdial tcp [^\n]*:\s*i\/o timeout\b/i.test(s)) return "Connect Timeout";
  // a connection that was not made: gh prints `error connecting to api.github.com` for a failed dial or lookup, git and curl print
  // `Could not resolve host: github.com`, and for a connect that failed without a timeout in the text (curl error 7)
  // `Failed to connect to github.com port 443 after 136308 ms: Couldn't connect to server`
  if (/\berror connecting to [\w-]+(?:\.[\w-]+)+|Could not resolve host:|Couldn't connect to server/i.test(s)) return "Connect Failure";
  // a socket the host could not open, only after the `connect:`, `read:` or `write:` of a Go socket error: no free local address (macOS
  // `can't assign requested address`, Linux `cannot assign requested address`), no network and no route
  if (/\b(?:connect|read|write): (?:can't|cannot) assign requested address|\bconnect: (?:network is unreachable|no route to host)/i.test(s)) return "Connect Failure";
  if (/TLS handshake timeout/i.test(s)) return "TLS Handshake Timeout";
  // EOF only in the shape of a dropped connection: after the quoted URL of a Go request, after `read tcp ...:`, or as `unexpected EOF`
  if (/connection reset by peer|"\s*:\s*(?:unexpected\s+)?EOF\b|\b(?:read|write) tcp [^\n]*:\s*EOF\b|\bunexpected EOF\b/i.test(s)) return "Connection Reset";
  return null;
}

export const BASE_MODIFIED = "Base branch was modified";
export const INCOMPLETE_JSON = "Incomplete JSON";
// what gh prints when it cannot parse the answer of a request (exit status non-zero); only a read asks again after it
export const GH_JSON_END = "unexpected end of JSON input";
// the GraphQL errors of GitHub that go away when asked again (a read only: a write may have happened)
export const GRAPHQL_TRANSIENT = ["Something went wrong while executing your query"];
// what git and gh answer for a repository the token cannot see yet: asked again only for a token that was just made (RETRY_FRESH_TOKEN=1 in
// the CLI, notFoundOfFreshToken in scripts/sync/sync.mjs), because a 404 of a token that is not new is the answer
export const FRESH_NOT_FOUND = /Repository not found|Could not resolve to a Repository|HTTP 404/i;
export const FRESH_NOT_FOUND_REASON = "Repository not found (fresh token)";
// the failure text of an attempt of the CLI that ran past its timeout
export const COMMAND_TIMEOUT = "Command Timeout";
export const TIMEOUT_SECONDS = 120;
// The timeout of one attempt of the CLI in seconds, or 0 for none: RETRY_TIMEOUT when it is set, else TIMEOUT_SECONDS for a read and none for a write
export function attemptTimeoutOf(kind, env = {}) {
  if (env.RETRY_TIMEOUT !== undefined && env.RETRY_TIMEOUT !== "") return Number(env.RETRY_TIMEOUT);
  return kind === "read" ? TIMEOUT_SECONDS : 0;
}

// Whether a `gh api` command line prints the JSON body of GitHub as it is: no --include, --silent or --verbose (other text around the
// body), no --paginate without --slurp (one JSON document per page), and no Accept header other than JSON (a raw file, a diff or a patch).
// argv may start with `gh` or with `api`.
export function ghApiPrintsJson(argv = []) {
  if (argv[argv[0] === "gh" ? 1 : 0] !== "api") return false;
  if (argv.some((a) => /^(?:-i|--include|--silent|--verbose)$/.test(a))) return false;
  if (argv.includes("--paginate") && !argv.includes("--slurp")) return false;
  const headers = argv.flatMap((a, i) => (a === "-H" || a === "--header" ? [argv[i + 1] ?? ""] : a.startsWith("--header=") ? [a.slice(9)] : []));
  return headers.every((h) => !/^\s*accept\s*:/i.test(h) || /^\s*accept\s*:\s*application\/(?:vnd\.github(?:\.v3)?\+)?json\s*$/i.test(h));
}

// For a read that prints the JSON it was given as it is (no --jq, -q, --template, -t): the parse error of what it printed, or null when it
// is whole JSON or the command does not print JSON. Two kinds of command print JSON: one that asks for it (--json), whose empty answer
// is cut too, and `gh api` (ghApiPrintsJson), whose empty answer is a body GitHub did not send (HTTP 204) and so is whole. gh has cut an
// answer of the first kind short now and then, and `gh api` has exited 0 with a text of a proxy (`upstream connect error ...`) or a body
// followed by more text; asking again gets the whole of it.
export function jsonProblem(argv = [], stdout = "") {
  if (argv.some((a) => /^(?:--jq|-q|--template|-t)(?:=.*)?$/.test(a))) return null;
  const asksJson = argv.some((a) => a === "--json" || a.startsWith("--json="));
  if (!asksJson && !ghApiPrintsJson(argv)) return null;
  if (!asksJson && String(stdout).trim() === "") return null;
  try { JSON.parse(stdout); return null; } catch (e) { return e.message; }
}

const LONG_REWRITE = /^--(?:force(?:-with-lease|-if-includes)?|delete|mirror|prune)(?:=.*)?$/;
const SHORT_REWRITE = /^-[A-Za-z]*[fd][A-Za-z]*$/;
// true when the command line of a git push rewrites or removes something on the remote
export function rewritesRemote(argv = []) {
  const at = argv.indexOf("push");
  const args = at >= 0 ? argv.slice(at + 1) : argv;
  return args.some((a) => LONG_REWRITE.test(a) || SHORT_REWRITE.test(a) || a.startsWith("+") || /^:[^:]/.test(a));
}

/**
 * The rule after a failure. Pure: it reads the text of the failure and the round, nothing else.
 * @param {object} p
 * @param {"read"|"push"|"merge"|"dispatch"} p.kind
 * @param {string} p.text the text of the failure (message, stderr, stdout)
 * @param {number} p.round the round that just failed, from 1
 * @param {number} [p.rounds]
 * @param {string[]} [p.argv] the command line, for push
 * @param {(text:string) => string|null} [p.also] an extra reason to retry a read, as text, or null
 * @returns {{move:"retry"|"stop"|"check", reason:string|null, why?:"not-transient"|"force"|"exhausted", final?:boolean}}
 *   check (dispatch only): ask exists() before anything else; `final` says this was the last round, so a missing run ends it
 */
export function retryMove({ kind, text, round, rounds = ROUNDS, argv = [], also = null }) {
  if (!KINDS.includes(kind)) throw new Error(`retry kind ${kind}: expected ${KINDS.join(", ")}`);
  let reason = transientOf(text);
  if (reason === null && kind === "merge" && new RegExp(BASE_MODIFIED, "i").test(String(text ?? ""))) reason = BASE_MODIFIED;
  if (reason === null && kind === "read" && String(text ?? "").includes(INCOMPLETE_JSON)) reason = INCOMPLETE_JSON;
  if (reason === null && kind === "read" && String(text ?? "").includes(GH_JSON_END)) reason = GH_JSON_END;
  if (reason === null && kind === "read") reason = GRAPHQL_TRANSIENT.find((g) => String(text ?? "").includes(g)) ?? null;
  if (reason === null && kind === "read" && String(text ?? "").includes(COMMAND_TIMEOUT)) reason = COMMAND_TIMEOUT;
  if (reason === null && kind === "read" && also) reason = also(String(text ?? "")) ?? null;
  if (reason === null) return { move: "stop", reason: null, why: "not-transient" };
  if (kind === "push" && rewritesRemote(argv)) return { move: "stop", reason, why: "force" };
  if (kind === "dispatch") return { move: "check", reason, final: round >= rounds };
  if (round >= rounds) return { move: "stop", reason, why: "exhausted" };
  return { move: "retry", reason };
}

// the failure that ended a retry loop because the rounds were used up
export class RetryExhausted extends Error {
  constructor(cause, tries, reason) {
    super(`${cause?.message ?? cause}（試了 ${tries} 次，最後的理由 ${reason}）`);
    Object.assign(this, { cause, tries, reason });
  }
}

export const errorText = (e) => [e?.message ?? e, e?.stderr, e?.stdout].filter((x) => x !== undefined && x !== null && x !== "").join("\n");

// What a failure leads to, shared by the async and the sync loop: { done } (return it), { fail } (throw it) or { wait } (pause, go on)
function settle(error, round, { kind, also, rounds, argv }, found) {
  const move = retryMove({ kind, text: errorText(error), round, rounds, argv, also });
  if (move.move === "stop") return { fail: move.why === "exhausted" ? new RetryExhausted(error, round, move.reason) : error };
  if (move.move === "check") {
    if (found) return { done: found.value };
    return move.final ? { fail: new RetryExhausted(error, round, move.reason) } : { wait: move.reason };
  }
  return { wait: move.reason };
}
const need = (kind, exists) => { if (kind === "dispatch" && typeof exists !== "function") throw new Error("retry kind dispatch needs exists(): a dispatch that cannot be looked up is not retried"); };
const isCheck = (error, round, o) => retryMove({ kind: o.kind, text: errorText(error), round, rounds: o.rounds, argv: o.argv, also: o.also }).move === "check";

/**
 * Runs attempt(round) until it returns, asking retryMove after each failure.
 * @param {object} p
 * @param {string} p.kind read | push | merge | dispatch
 * @param {(round:number) => Promise<any>} p.attempt
 * @param {() => Promise<any>} [p.exists] dispatch: the run the dispatch made, or null (a falsy answer means none)
 * @param {(text:string) => string|null} [p.also]
 * @param {number} [p.rounds]
 * @param {(round:number, reason:string) => Promise<void>} [p.pause] called between two rounds; the default does not wait
 * @param {string[]} [p.argv]
 */
export async function retryTransient({ kind, attempt, exists, also = null, rounds = ROUNDS, pause = async () => {}, argv = [] }) {
  need(kind, exists);
  const o = { kind, exists, also, rounds, argv };
  for (let round = 1; ; round++) {
    let error;
    try { return await attempt(round); } catch (e) { error = e; }
    const found = isCheck(error, round, o) ? { value: await exists() } : null;
    const s = settle(error, round, o, found?.value ? found : null);
    if ("done" in s) return s.done;
    if (s.fail) throw s.fail;
    await pause(round, s.wait);
  }
}

// The same for a caller that cannot await (the scenario world runs its commands with spawnSync): attempt, exists and pause are sync.
export function retryTransientSync({ kind, attempt, exists, also = null, rounds = ROUNDS, pause = () => {}, argv = [] }) {
  need(kind, exists);
  const o = { kind, exists, also, rounds, argv };
  for (let round = 1; ; round++) {
    let error;
    try { return attempt(round); } catch (e) { error = e; }
    const found = isCheck(error, round, o) ? { value: exists() } : null;
    const s = settle(error, round, o, found?.value ? found : null);
    if ("done" in s) return s.done;
    if (s.fail) throw s.fail;
    pause(round, s.wait);
  }
}

// --- CLI ---------------------------------------------------------------------------------------------------------------------
class CommandFailed extends Error {
  constructor(r) {
    super(`exit status ${r.status ?? 1}`);
    Object.assign(this, { status: r.status ?? 1, stdout: r.stdout ?? "", stderr: r.stderr ?? "" });
  }
}

// Runs the command and asks again after a failure the kind retries. The exit status is the status of the last run. stderr of every run
// is printed as it comes; stdout is printed once, of the last run: a run that failed and was asked again prints nothing on stdout, so
// the caller never gets the body of an error (`gh api` prints the body of an HTTP 5xx on stdout) or a cut answer in front of the whole
// one. A read whose JSON is not whole is a failure with status 1 whose stdout is not passed on even when it is the last run. `sleep` is how the CLI waits (seconds); the default really waits.
export async function main(args, { env = process.env, out = process.stdout, err = process.stderr, sleep = (s) => new Promise((r) => setTimeout(r, s * 1000)) } = {}) {
  const [kind, sep, ...cmd] = args;
  if (!CLI_KINDS.includes(kind) || sep !== "--" || cmd.length === 0) {
    err.write(`usage: node retry.mjs <${CLI_KINDS.join("|")}> -- <cmd> [args...]\n`);
    return 2;
  }
  const seconds = Number(env.RETRY_SLEEP ?? SLEEP_SECONDS);
  const limit = attemptTimeoutOf(kind, env);
  const attempt = async () => {
    const r = spawnSync(cmd[0], cmd.slice(1), { encoding: "utf8", stdio: ["inherit", "pipe", "pipe"], maxBuffer: 256 * 1024 * 1024, env, ...(limit > 0 ? { timeout: limit * 1000, killSignal: "SIGKILL" } : {}) });
    if (r.error?.code === "ETIMEDOUT") {
      const stderr = `${r.stderr ?? ""}${cmd[0]} 超過 ${limit} 秒沒有結束，已終止\n${COMMAND_TIMEOUT}\n`;
      err.write(`${cmd[0]} 超過 ${limit} 秒沒有結束，已終止\n`);
      throw new CommandFailed({ status: 124, stderr });
    }
    if (r.error) throw new CommandFailed({ status: 127, stderr: `${cmd[0]}: ${r.error.message}\n` });
    const cut = kind === "read" && r.status === 0 ? jsonProblem(cmd, r.stdout ?? "") : null;
    if (cut !== null) {
      const stderr = `${r.stderr ?? ""}${INCOMPLETE_JSON}: ${cut}\n`;
      err.write(stderr);
      throw new CommandFailed({ status: 1, stderr });
    }
    err.write(r.stderr ?? "");
    if (r.status !== 0) throw new CommandFailed(r);
    out.write(r.stdout ?? "");
    return r;
  };
  try {
    await retryTransient({
      kind, attempt, argv: cmd,
      also: kind === "read" && env.RETRY_FRESH_TOKEN === "1" ? (text) => (FRESH_NOT_FOUND.test(text) ? FRESH_NOT_FOUND_REASON : null) : null,
      pause: async (round, reason) => {
        err.write(`! 第 ${round} 次失敗（${reason}），${seconds} 秒後重試\n`);
        await sleep(seconds);
      },
    });
    return 0;
  } catch (e) {
    const failed = e instanceof RetryExhausted ? e.cause : e;
    out.write(failed?.stdout ?? "");
    if (e instanceof RetryExhausted) err.write(`✗ 重試 ${e.tries} 次仍失敗，最後的理由：${e.reason}\n`);
    return failed?.status ?? 1;
  }
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  process.exitCode = await main(process.argv.slice(2));
}
