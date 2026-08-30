# har-web

A browser UI for [har](https://github.com/trotsky1997/har).

It serves [pi-web](https://www.npmjs.com/package/@jmfederico/pi-web)'s frontend and wires it to
har, so you get a real chat interface (messages, tool-execution cards, a file tree,
and an interactive terminal) driven by the same `chat.sh` you already run in the terminal,
against whatever OpenAI-compatible endpoint har is pointed at.

The backend is a single file, `server.mjs`, with no framework. It implements the REST routes
and two WebSockets that pi-web's client calls, and maps them onto har's on-disk sessions. The
client itself comes from the `@jmfederico/pi-web` npm package (MIT), so it is a dependency
rather than a copy checked into this repo.

## Requirements

Node 18 or newer, and `bash`, since har itself is a bash program. macOS and Linux have bash
already; on Windows run it under WSL. A C++ toolchain is only needed if you want the terminal
panel (see below), not for the default setup.

## Run

```sh
cd webui
npm install
node server.mjs        # http://127.0.0.1:8791
```

One thing to set up first: har needs an API key to reach a model. Either set `MINTCN_API_KEY`
here (along with `MINTCN_API_URL` and `MINTCN_MODEL` if you are not using har's default endpoint),
or configure the key in har itself. Without a key a prompt simply produces no reply, because har
cannot make the request, so set this before you try to chat.

Then open the URL. On a first visit the project list is empty, so add a project (point it at a
directory on this machine), start a session, and chat. har runs one `chat.sh` process per open
session in that directory. Sessions and the project list are kept under `webui/data` by default,
created on first run, so you do not need to choose a data directory.

`npm install` skips native build scripts on purpose (there is an `.npmrc` with
`ignore-scripts=true`). pi-web depends on `node-pty`, whose C++ build fails on older compilers,
and this UI only needs pi-web's browser bundle, not its server, so the build is unnecessary for
the default setup. Everything works except the interactive terminal panel.

To turn on the terminal, build `node-pty` (needs a C++ toolchain):

```sh
npm rebuild node-pty --foreground-scripts
```

Without it the server runs normally and the terminal is disabled with a notice.

## Configuration

All optional, via environment variables.

| var | default | meaning |
| --- | --- | --- |
| `PORT`, `HOST` | `8791`, `127.0.0.1` | listen address. It binds to localhost because har runs arbitrary shell; set `HOST=0.0.0.0` only together with `HAR_WEB_PASS` |
| `HAR_ROOT` | the har repo (`..`) | where `chat.sh` lives |
| `HAR_WEB_DATA` | `webui/data` | session and project storage |
| `MINTCN_API_URL`, `MINTCN_MODEL`, `MINTCN_API_KEY` | unset | forwarded to har when set, otherwise har uses its own config file. har needs an API key, so set `MINTCN_API_KEY` here or configure it in har, or turns will fail |
| `HAR_WEB_USER`, `HAR_WEB_PASS` | `har`, unset | HTTP Basic and cookie auth. Auth is off unless `HAR_WEB_PASS` is set, so do not expose the server without it |
| `HAR_WEB_MAX_SESSIONS`, `HAR_WEB_MAX_TERMINALS`, `HAR_WEB_MAX_BODY_BYTES` | 64, 32, 8 MiB | resource ceilings |
| `HAR_WEB_MODEL_NAME`, `HAR_WEB_CONTEXT_WINDOW`, `HAR_WEB_COST_INPUT`, `HAR_WEB_COST_OUTPUT` | unset | cosmetic values for the footer, since har-web cannot know your endpoint's specs |

## How it maps onto har

- Sessions. pi-web's project, workspace, session hierarchy becomes: a project is a directory,
  its one workspace is that directory, and a session is a `chat.sh` process with that cwd.
- Messages. har writes each turn to `messages.json` (OpenAI format). har-web reads that and
  emits pi-web's event stream: user and assistant text as `message.append`, and har's
  `bash`, `read`, `write`, `edit` tool calls as the incremental `tool.start` and `tool.end`
  events that render as tool-execution cards.
- Terminal. a real PTY via `node-pty`, framed as pi-web's terminal protocol.
- Tokens and cost. read from `<session>/usage.json` if har writes it (see below), otherwise the
  footer shows zeros.

## Optional: real token and cost in the footer

har does not record per-turn token usage by default, so the footer's token and cost figures are
zero. To fill them in, have `chat.sh` request and save the API's usage block. See
[usage-patch.md](./usage-patch.md) for the two-line change.

## Not wired up yet

- Token-by-token streaming. har streams from the API, but the UI shows each assistant message
  once the turn completes rather than as it types. Tool calls do update live as they run.
- The model's reasoning/thinking. har discards `reasoning_content`, so there is nothing to show.

Both are natural follow-ups and neither needs changes to pi-web's client.

## Notes

- The pi-web client is copyright Federico Jaramillo Martinez, MIT, used as a dependency.
- Auth is checked on every request and on the WebSocket upgrade, so it holds behind a
  keep-alive reverse proxy. A cookie is issued on the first Basic auth so browsers do not
  re-prompt.
