# AGENTS.md — instructions for AI coding agents

This repo is **AnyGravity**: it routes **Google Antigravity** on macOS through any OpenAI-compatible provider using a patched copy of the user's own Antigravity.app plus a local TLS intercept proxy. Read this before acting. It is the shortest reliable path to installing, updating, verifying, or reverting.

## Hard rules

1. **Never print, log, commit, or paste secrets.** That includes `~/.anygravity/key.txt`, any provider API key, `~/.anygravity/{ca,server}.key`, `~/.anygravity/config.env` if it ever contains secrets, and captured request bodies (`last_request.json`, `antigravity_sample.json`) which contain private chat data. Ask the user to type the key in their own terminal or set `PROVIDER_API_KEY` in their environment.
2. **Never blind-kill port 443.** `lsof -ti :443` (without `-nP` and filtering) can return unrelated macOS processes. Use only:
   ```bash
   lsof -nP -iTCP:443 -sTCP:LISTEN
   ```
   and stop only an old `proxy.py` / the `local.anygravity` LaunchAgent. Prefer `launchctl bootout "gui/$(id -u)/local.anygravity"` over `kill`.
3. **Do not touch `/Applications` without a stock backup.** `scripts/install.sh` and `scripts/revert.sh` handle backup/restore. If macOS privacy controls (TCC/App Management) block the agent from writing `/Applications`, do **not** work around it by disabling protections — tell the user the exact `sudo` commands or ask them to run `install.sh` / `revert.sh` from Terminal.
4. **Never run `scripts/revert.sh` unless the user asks to go back to stock.** The live setup may be in use. Reverting restores stock Antigravity (Google account, free 5-hour quota mode).
5. **Provider-neutral.** Never hardcode a provider name, base URL, model, or API key in shared code. Any values the user supplies must come from installer flags/env, `~/.anygravity/config.env`, or the LaunchAgent. An API key is optional (empty/missing key = no `Authorization` header, for local endpoints).
6. **Verify before claiming success.** Run `python3 -m unittest discover -s tests -v` after changing the converter, and use the checks below after install/update/revert.

## What the system does

- Patches a **copy** of `/Applications/Antigravity.app`:
  - `Contents/Resources/app.asar` (`dist/lsDefaults.js`): `LS_API_SERVER_URL` → `https://antigrav.localhost.localdomain.in` (same 33-byte length, asar header SHA-256 integrity updated)
  - `Contents/Resources/bin/language_server`: all 22 occurrences of `generativelanguage.googleapis.com` → `antigrav.localhost.localdomain.in`
  - ad-hoc re-sign (`codesign --force --sign -` on `language_server`, then `--deep` on the app)
  - stock original saved at `~/antigravity_original.app`; patched copy at `~/antigravity_patched/Antigravity.app`
- `/etc/hosts`: `127.0.0.1 antigrav.localhost.localdomain.in`
- Local CA trusted in `/Library/Keychains/System.keychain` (CN `AnyGravity Local Root CA`); leaf cert SAN includes the proxy host + `generativelanguage.googleapis.com`, valid 825 days (macOS max).
- LaunchAgent `local.anygravity` (`~/Library/LaunchAgents/local.anygravity.plist`) runs `/usr/bin/python3 ~/.anygravity/proxy.py` on **127.0.0.1:443** (unprivileged, loopback only).
  - Do not run the proxy as root to bind 443. On macOS a normal user gets `PermissionError` binding `127.0.0.1:443`, so `LoopbackHTTPServer` binds the IPv4 wildcard `0.0.0.0` with `IP_BOUND_IF=lo0` and `verify_request` rejects non-loopback peers. This stays reachable only from the Mac.
- `proxy/proxy.py` converts Gemini native API requests (Antigravity) ⇄ OpenAI chat completions for the user's configured provider:
  - `PROVIDER_BASE_URL` (base URL such as `https://host/v1` or a full `.../chat/completions` URL; normalized to end in `/chat/completions`)
  - `PROVIDER_MODEL`
  - `PROVIDER_API_KEY_FILE` (default `~/.anygravity/key.txt`; optional; empty = no auth)
  - `PROVIDER_SEND_REASONING_EFFORT` / `PROVIDER_SEND_SIGNATURES` (default `1`; `0` omits those optional upstream fields for strict/local endpoints)
- `~/.anygravity/config.env` stores `CFG_BASE_URL`, `CFG_MODEL`, `CFG_SEND_REASONING_EFFORT`, `CFG_SEND_SIGNATURES` (non-secret). `~/.anygravity/key.txt` stores the optional API key (mode 600).

## Recipes

### 1. Install / route Antigravity through a provider

Preconditions: macOS, stock Antigravity in `/Applications/Antigravity.app` (launch once), Python 3, provider base URL + model (+ key if required), Antigravity **quit**.

```bash
# Interactive: prompts for base URL, model, API key (blank if not required)
bash scripts/install.sh

# Non-interactive / partial flags
PROVIDER_API_KEY="$(cat /path/to/key)" bash scripts/install.sh \
  --base-url https://provider.example/v1 \
  --model provider/model-id

# Local endpoint (no key): omit PROVIDER_API_KEY; interactive prompt can be left blank
bash scripts/install.sh \
  --base-url http://127.0.0.1:11434/v1 \
  --model qwen3:8b
```

Flags: `--base-url URL`, `--model MODEL`, `--reconfigure` (ignore saved config/key and prompt again), `--help`. Env overrides: `PROVIDER_BASE_URL`, `PROVIDER_MODEL`, `PROVIDER_API_KEY`, `PROVIDER_SEND_REASONING_EFFORT`, `PROVIDER_SEND_SIGNATURES`, `PROXY_DIR`, `SOURCE_APP`, `APP_PATH`, `BACKUP_APP`, `PATCHED_APP`, `NO_APP=1`, `SKIP_APP_SWAP=1`.

The user runs this in their own terminal because it needs `sudo` for the System keychain, `/etc/hosts`, LaunchAgent/port 443 checks, and swapping `/Applications/Antigravity.app`.

After install, tell the user to:
1. Open Antigravity → **Settings → Models** → enable **"Using your Gemini API key"** (BYOK).
   - Cloud provider: paste the same provider API key.
   - Local/unauthenticated provider: enter any non-empty placeholder (e.g. `local`). The proxy ignores the app-supplied key and uses `~/.anygravity/key.txt` (empty = no auth).
2. Start a chat and check `tail -f ~/.anygravity/proxy.err.log`.

Verify:

```bash
# Offline tests — expect 13 tests OK
python3 -m unittest discover -s tests -v

# Local TLS + proxy health (no provider tokens)
curl -sS --noproxy '*' --cacert ~/.anygravity/ca.pem \
  --resolve antigrav.localhost.localdomain.in:443:127.0.0.1 \
  -o /dev/null -w '%{http_code}\n' https://antigrav.localhost.localdomain.in/   # expect 200

# Live E2E (2 small real provider requests; cloud may cost a few tokens)
python3 tests/e2e_live.py   # expect: E2E ANTIGRAVITY-SHAPE PASSED
```

### 2. Update the running proxy after code changes

```bash
cp proxy/proxy.py ~/.anygravity/proxy.py
launchctl kickstart -k "gui/$(id -u)/local.anygravity"
# verify no startup errors:
tail -20 ~/.anygravity/proxy.err.log
```

If a chat was poisoned by an earlier converter version (tool results like `{"error": "no response provided"}` in its history), the user should start a **new chat**; history replay is fixed for new requests but old bad tool outputs remain in that chat's context.

### 3. Revert to stock Antigravity (free 5-hour Google quota)

Only when the user asks to go back:

```bash
bash scripts/revert.sh            # restore stock app + clean hosts/keychain, keep files
bash scripts/revert.sh --purge    # also delete ~/.anygravity, patched app, backup, saved key
```

What it does: boots out the LaunchAgent and removes the plist; restores `/Applications/Antigravity.app` from `~/antigravity_original.app`; removes `antigrav.localhost.localdomain.in` + localhost `generativelanguage.googleapis.com` lines from `/etc/hosts`; deletes `AnyGravity Local Root CA` from System/login keychains (by certificate hash, with `-t` fallback); `--purge` deletes the proxy dir, patched copy, and backup.

After revert: user opens stock Antigravity, signs in with their **Google account** (not API key), and switches the model setting back from BYOK to Google account. That uses the normal free 5-hour refresh quota. If `~/antigravity_original.app` is missing, the script warns and the user must reinstall official Antigravity.

### 4. Re-patch after an Antigravity update

Antigravity updates overwrite `/Applications/Antigravity.app` with a stock build. Re-run `bash scripts/install.sh` (no flags needed: reuses saved provider config and key); `patch_app.py` detects the stock source, refreshes `~/antigravity_original.app`, rebuilds and re-signs `~/antigravity_patched/Antigravity.app`, and swaps it in. If the new version no longer contains the expected hostname strings, `patch_app.py` fails with a clear error — do not force offsets.

### 5. Change provider / model / key

```bash
bash scripts/install.sh --reconfigure
# or pass just the changed values:
bash scripts/install.sh --model new-model-id
```

If the provider base URL changes, the saved key is not reused; the installer prompts for a new key (or uses `PROVIDER_API_KEY`; blank is allowed for unauthenticated endpoints). For strict endpoints that reject optional fields, reinstall with `PROVIDER_SEND_REASONING_EFFORT=0` and/or `PROVIDER_SEND_SIGNATURES=0`.

## Converter facts (do not regress these)

Validated against a real 677 KB Antigravity request (71 contents, 21 tool declarations, 32 tool calls/responses). Key behaviors encoded in `tests/test_proxy.py`:

- **Antigravity puts both `functionCall` and `functionResponse` parts inside contents with `role: "model"`** (separate contents), not `functionResponse` in a `user` content. `gemini_to_openai()` must dispatch on **part type**, not content role. Ignoring model-role `functionResponse` parts caused every tool result to be dropped and replaced by synthetic `{"error": "no response provided"}` tool messages, leading to upstream 500s and "Model produced invalid output" in the app. The synthetic fallback in `flush_pending()` is only a safety net for genuinely dangling calls.
- `functionResponse.response` is usually `{"output": "<string>"}`; forward it as the OpenAI tool message JSON, matched by `id` (`call_...`) with name fallback.
- Parallel calls: Antigravity puts `thoughtSignature` only on the **first** `functionCall` part. Relay signatures as OpenAI `reasoning_details`: `{"id", "name", "thoughtSignature", "type": "function_call_signature"}` when `SEND_SIGNATURES` is on. On responses (streaming or not), the signature is restored onto the matching `functionCall` part. Some providers accept omitted signatures on replay, but preserve them by default.
- Tool declarations: forward all `functionDeclarations`; prefer `parametersJsonSchema` over `parameters`; lowercase schema `type` values, strip `nullable` and `propertyOrdering` recursively.
- `thinkingConfig.thinkingLevel` → `reasoning_effort` (lowercased) when `SEND_REASONING_EFFORT` is on; budget fallback: ≥16384 high, ≥4096 medium, else low.
- `toolConfig.functionCallingConfig.mode`: `NONE`→`none`, `AUTO`→`auto`, `ANY`→`required`; single `allowedFunctionNames` → named function choice.
- Streaming (`StreamConverter`): OpenAI-compatible providers send `tool_calls` fragments by index, then possibly a `reasoning_details` chunk with signature, then `finish_reason: "tool_calls"`, then a usage chunk with `choices: []`, then `[DONE]`. Accumulate fragments; emit a single Gemini chunk with all `functionCall` parts (id + signature) followed by a `finishReason: STOP` chunk. Map `length`→`MAX_TOKENS`, `content_filter`→`SAFETY`. Ignore `choices: []` chunks.
- Images: Gemini `inlineData` (image/*) → OpenAI `image_url` data URI. Skip `thought: true` text parts when replaying history.
- Real Antigravity request top-level keys: `contents`, `generationConfig`, `sessionId`, `systemInstruction`, `tools` (no `toolConfig`). `maxOutputTokens` can be 65536; `thinkingConfig` has `includeThoughts` + `thinkingLevel`.
- Listener: `LoopbackHTTPServer` in `proxy/proxy.py` keeps the unprivileged LaunchAgent loopback-only on macOS. Binding `127.0.0.1:443` as a non-root user raises `PermissionError`; binding `0.0.0.0:443` and setting Darwin `IP_BOUND_IF=lo0` works, with `verify_request` checking `is_loopback_host(client_address[0])` as defense in depth. Keep `PROXY_HOST` default `127.0.0.1` as the user-facing bind concept; never switch the LaunchAgent to root/sudo.
- Provider config is read at import/startup from env: `PROVIDER_BASE_URL` (normalized via `normalize_chat_url`: appends `/chat/completions` unless already present), `PROVIDER_MODEL`, optional `PROVIDER_API_KEY_FILE` (empty/missing key → no `Authorization` header), and feature flags `PROVIDER_SEND_REASONING_EFFORT` / `PROVIDER_SEND_SIGNATURES`. Missing base URL or model at startup exits with a clear error.

## Patching facts

- Target app: Antigravity **2.43.1** on macOS. Old hostname `generativelanguage.googleapis.com` = 33 bytes; new hostname `antigrav.localhost.localdomain.in` = 33 bytes. Same-length replacement only.
- `app.asar` format: 16-byte pickle header, JSON header starts at offset 16, data starts at `16 + round_up(json_len, 4)`. Every non-unpacked file has an `integrity` object with SHA-256 `hash` and `blocks`; the patcher replaces the old hash string in the JSON header (same length) so the archive stays byte-length identical and readable by `@electron/asar`.
- `language_server` has 22 occurrences of the old hostname; no length change.
- Cert leaf validity must be ≤ 825 days on macOS; root CA is 3650 days. SAN: `antigrav.localhost.localdomain.in`, `*.antigrav.localhost.localdomain.in`, `generativelanguage.googleapis.com`, `*.generativelanguage.googleapis.com`.
- Ad-hoc signing order: `codesign --force --sign - <app>/Contents/Resources/bin/language_server`, then `codesign --force --deep --sign - <app>`, then verify.
- `app.asar.unpacked` is copied by `ditto` untouched; no integrity edits needed there.
- `install.sh` generates `~/Library/LaunchAgents/local.anygravity.plist` from `scripts/local.anygravity.plist.template`, injecting `PROXY_DIR`, `PROVIDER_BASE_URL`, `PROVIDER_MODEL`, `PROVIDER_SEND_REASONING_EFFORT`, `PROVIDER_SEND_SIGNATURES` with XML escaping.

## Environment reference (typical macOS install)

| Path | Purpose |
| --- | --- |
| `/Applications/Antigravity.app` | installed app (patched when proxy active) |
| `~/antigravity_original.app` | untouched stock backup |
| `~/antigravity_patched/Antigravity.app` | patched, ad-hoc-signed build |
| `~/.anygravity/proxy.py` | installed proxy code |
| `~/.anygravity/config.env` | saved `CFG_*` provider settings (non-secret) |
| `~/.anygravity/key.txt` | optional provider API key (mode 600) — **secret** |
| `~/.anygravity/{ca,server}.pem`, `{ca,server}.key` | local TLS assets — **private keys secret** |
| `~/.anygravity/proxy.err.log` | proxy logs (includes `UPSTREAM ERROR <code>: <body>`) |
| `~/.anygravity/proxy.log` | launchd stdout |
| `~/Library/LaunchAgents/local.anygravity.plist` | LaunchAgent |
| `/etc/hosts` | `127.0.0.1 antigrav.localhost.localdomain.in` |
| `/Library/Keychains/System.keychain` | trusted `AnyGravity Local Root CA` |

## Debugging checklist

1. **App error / "Model produced invalid output"**: `tail -50 ~/.anygravity/proxy.err.log`. `UPSTREAM ERROR <code>: ...` is the real provider rejection (bad key, quota, base URL, unsupported model, invalid message sequence, endpoint not supporting tools). The proxy also returns it in the HTTP 502 body.
2. **No requests reach proxy**: `grep antigrav /etc/hosts`; ensure installed app is patched (check strings count for `antigrav.localhost.localdomain.in` in `Contents/Resources/app.asar` and `Contents/Resources/bin/language_server`); confirm LaunchAgent running and proxy listening on `127.0.0.1:443`.
3. **Tools broken**: run `python3 -m unittest discover -s tests -v`; if tests pass, confirm `~/.anygravity/proxy.py` matches repo (diff) and restart agent. Start a new chat if the old session has synthetic tool-error history. For local LLMs, confirm the loaded model supports tool calling.
4. **Strict provider rejects optional fields**: reinstall with `PROVIDER_SEND_REASONING_EFFORT=0` and/or `PROVIDER_SEND_SIGNATURES=0` (check `~/.anygravity/proxy.err.log` for the 400 body), then start a new chat.
5. **TLS failures**: `security verify-cert -c ~/.anygravity/server.pem -p ssl -s antigrav.localhost.localdomain.in` must exit 0; if not, re-run `bash scripts/install.sh` or trust `ca.pem` in System keychain.
6. **Port conflict**: `lsof -nP -iTCP:443 -sTCP:LISTEN`. Only stop the old proxy process belonging to this setup; never kill unrelated PIDs.
7. **`PermissionError: [Errno 13] Permission denied` binding :443**: an old `proxy.py` is installed. Copy the current `proxy/proxy.py` to `~/.anygravity/proxy.py` and kickstart `local.anygravity`; do not run the proxy as root.
8. **Leaked secret**: revoke/rotate the key at the provider, replace `~/.anygravity/key.txt` (mode 600) and the key in Antigravity settings (or re-run `bash scripts/install.sh --reconfigure`); if `ca.key` leaked, run `bash scripts/revert.sh` then reinstall to generate a new CA.
