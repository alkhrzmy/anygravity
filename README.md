<p align="center">
  <img src="assets/logo.svg" width="112" height="112" alt="AnyGravity logo">
</p>

# AnyGravity

> **Platform: macOS only.** This project currently supports the macOS build of Google Antigravity. Windows and Linux are not supported yet — see [Limitations](#limitations).

**Bring your own provider to Google Antigravity.** Run Antigravity on any OpenAI-compatible chat endpoint — a cloud gateway like ZenMux or OpenRouter, a local LLM server like Ollama, LM Studio, vLLM or llama.cpp, or your own proxy — instead of Google's built-in quota.

It is a small local TLS intercept proxy plus a reproducible patcher. No Antigravity fork and no modified releases: the patcher copies your own installed app to a backup, changes its API hostname in place (same byte length), ad-hoc re-signs the copy, and routes Antigravity's Gemini traffic to the provider base URL and API key you choose.

> Unofficial, community-made project. Not affiliated with Google or any provider. Use at your own risk; automating or redirecting a client may be against its terms of service.

## How it works

![How a request travels: Antigravity.app sends HTTPS to the local proxy, which posts to your provider](assets/architecture.svg)

Any provider works as long as its OpenAI-compatible endpoint accepts chat completions with tools and streaming. The API key is **optional** (leave it blank for local or unauthenticated endpoints).

What the patcher changes in the copied app (byte-for-byte same length, so no offsets or archive repacking):

| File in `Antigravity.app` | Change |
| --- | --- |
| `Contents/Resources/app.asar` → `dist/lsDefaults.js` | `LS_API_SERVER_URL` becomes `https://antigrav.localhost.localdomain.in`; the file's SHA-256 integrity entries in the asar header are updated |
| `Contents/Resources/bin/language_server` | 22 occurrences of `generativelanguage.googleapis.com` → `antigrav.localhost.localdomain.in` |

The copy is ad-hoc signed (`language_server` first, then the whole app). Your original app is kept at `~/antigravity_original.app` for reverting.

## Requirements

- macOS (tested with Antigravity **2.43.1**)
- Stock Antigravity installed at `/Applications/Antigravity.app` (launch it once before installing)
- `python3` (Xcode Command Line Tools: `xcode-select --install`), `openssl`, `curl`
- A provider base URL and model id. An API key is optional.
- Quit Antigravity before running the installer

### Provider compatibility

| Provider type | Example base URL | Notes |
| --- | --- | --- |
| Cloud OpenAI-compatible gateway | `https://zenmux.ai/api/v1` | Use your own key and model id (for example `google/gemini-4-hydrogen` on ZenMux). Any gateway with `/chat/completions` works. |
| Ollama (local) | `http://127.0.0.1:11434/v1` | Use an installed model that supports tools (for example `qwen3:8b`). Usually no API key. |
| LM Studio (local) | `http://127.0.0.1:1234/v1` | Start the local server in LM Studio and use the loaded model id. Usually no API key. |
| vLLM / llama.cpp / custom | `http://127.0.0.1:8000/v1` | Must support OpenAI chat completions with streaming and tool calls. Pass a key if your server requires one. |

You can pass either the base URL (`https://host/v1`) or the full endpoint (`https://host/v1/chat/completions`); AnyGravity appends `/chat/completions` when needed.

Your model/server must support **tool calling** and streaming (Antigravity is an agent and calls tools). Reasoning-capable models work best; if your endpoint rejects the optional `reasoning_effort` or `reasoning_details` request fields, reinstall with `PROVIDER_SEND_REASONING_EFFORT=0` and/or `PROVIDER_SEND_SIGNATURES=0`.

## Quick start

```bash
git clone https://github.com/alkhrzmy/anygravity.git
cd anygravity

# Quit Antigravity first. Prompts for provider base URL, model and API key.
bash scripts/install.sh
```

The interactive installer asks for:

1. **Provider base URL** — for example `https://zenmux.ai/api/v1` or `http://127.0.0.1:11434/v1`
2. **Model id** — for example `google/gemini-4-hydrogen` or `qwen3:8b`
3. **API key** — hidden input; leave blank if your provider does not need one

Or pass the values directly (the key is still prompted unless set through the `PROVIDER_API_KEY` environment variable):

```bash
# Cloud provider example
bash scripts/install.sh \
  --base-url https://zenmux.ai/api/v1 \
  --model google/gemini-4-hydrogen

# Local Ollama example (press Enter at the API key prompt)
bash scripts/install.sh \
  --base-url http://127.0.0.1:11434/v1 \
  --model qwen3:8b
```

The installer:

1. saves the provider base URL and model in `~/.anygravity/config.env`, and your API key (if any) in `~/.anygravity/key.txt` (`chmod 600`, never printed)
2. creates a local root CA + TLS certificate for `antigrav.localhost.localdomain.in` (leaf cert valid 825 days, the macOS maximum)
3. trusts the root CA in the System keychain
4. adds `127.0.0.1 antigrav.localhost.localdomain.in` to `/etc/hosts`
5. installs and starts the LaunchAgent (`~/Library/LaunchAgents/local.anygravity.plist`), proxy reachable on `127.0.0.1:443` (loopback only)
6. backs up stock Antigravity to `~/antigravity_original.app`, builds + signs a patched copy in `~/antigravity_patched/Antigravity.app`, and installs it to `/Applications/Antigravity.app`

Then:

1. Open **Antigravity**.
2. Go to **Settings → Models**, enable **"Using your Gemini API key"** (BYOK).
   - If your provider uses a key, paste the **same** provider key.
   - If your provider is local/unauthenticated, enter **any non-empty placeholder** (for example `local`).
   - The proxy ignores the key the app sends and reads `~/.anygravity/key.txt` instead.
3. Start a chat. Watch requests arrive:

   ```bash
   tail -f ~/.anygravity/proxy.err.log
   ```

### Verify

```bash
# Offline unit tests (no network, no key)
python3 -m unittest discover -s tests -v

# Local TLS + proxy health (no provider tokens)
curl -sS --noproxy '*' --cacert ~/.anygravity/ca.pem \
  --resolve antigrav.localhost.localdomain.in:443:127.0.0.1 \
  -o /dev/null -w '%{http_code}\n' https://antigrav.localhost.localdomain.in/   # expect 200

# Live end-to-end check through the running proxy.
# Sends two small real requests to your configured provider (cloud providers
# may cost a few tokens; local providers are free).
python3 tests/e2e_live.py
```

Expected live output ends with `E2E ANTIGRAVITY-SHAPE PASSED` (most models support two parallel tool calls; the script only warns if the model chooses one).

### Change provider, model or API key

```bash
bash scripts/install.sh --reconfigure
```

`--reconfigure` ignores the saved provider/key and prompts again. You can also pass just the fields you want to change; re-running the installer without flags reuses the saved config and key, which is what you want after an Antigravity update.

```bash
# Only change the model (reuses saved base URL and key)
bash scripts/install.sh --model qwen3:14b
```

Supported environment variables for automation:

| Variable | Purpose |
| --- | --- |
| `PROVIDER_BASE_URL` | Provider base URL or full `/chat/completions` URL |
| `PROVIDER_MODEL` | Provider model id |
| `PROVIDER_API_KEY` | Provider API key; leave unset/empty for no auth |
| `PROVIDER_SEND_REASONING_EFFORT` | `1` (default) or `0`; omit `reasoning_effort` from upstream requests |
| `PROVIDER_SEND_SIGNATURES` | `1` (default) or `0`; omit `reasoning_details` tool signatures from upstream requests |
| `PROXY_DIR` | Config directory (default `~/.anygravity`) |

### Update the proxy after pulling changes

```bash
cp proxy/proxy.py ~/.anygravity/proxy.py
launchctl kickstart -k "gui/$(id -u)/local.anygravity"
```

## Revert to stock Antigravity (free 5-hour quota mode)

```bash
bash scripts/revert.sh          # keeps ~/.anygravity and the stock backup
bash scripts/revert.sh --purge  # also deletes the saved API key, certs, patched app, backup
```

Quit Antigravity first. The script:

1. stops and removes the `local.anygravity` LaunchAgent
2. restores the untouched stock app from `~/antigravity_original.app` to `/Applications/Antigravity.app`
3. removes `antigrav.localhost.localdomain.in` (and any localhost `generativelanguage.googleapis.com`) mappings from `/etc/hosts`
4. removes **AnyGravity Local Root CA** from the System/login keychains

Then open Antigravity, sign in with your **Google account** (not an API key), and switch the model setting back from BYOK to the Google account option. That is the stock app talking to Google again with the normal 5-hour refresh quota.

If the script cannot finish (for example `/Applications` writes are blocked by macOS privacy settings), the manual fallback is:

```bash
launchctl bootout "gui/$(id -u)/local.anygravity" 2>/dev/null || true
rm -f ~/Library/LaunchAgents/local.anygravity.plist
osascript -e 'tell application "Antigravity" to quit' 2>/dev/null || true

sudo rm -rf /Applications/Antigravity.app
sudo ditto ~/antigravity_original.app /Applications/Antigravity.app
sudo xattr -cr /Applications/Antigravity.app
```

…then remove the localhost lines from `/etc/hosts`, delete the `AnyGravity Local Root CA` certificate from Keychain Access (System keychain), and optionally delete `~/.anygravity`, `~/antigravity_patched`, `~/antigravity_original.app`. If `~/antigravity_original.app` is missing, reinstall the official Antigravity app from Google.

## Antigravity updates

An Antigravity update replaces `/Applications/Antigravity.app` with a fresh, stock, Google-signed app. Until you re-run the installer, requests go back to Google (and your provider config does not apply). To re-patch the new version:

```bash
bash scripts/install.sh
```

The installer reuses your saved provider config and key, refreshes `~/antigravity_original.app` from the new stock app, and rebuilds `~/antigravity_patched/Antigravity.app`.

## Troubleshooting

| Symptom | Check / fix |
| --- | --- |
| Antigravity shows **"Model produced invalid output"** or errors repeatedly | Look at `~/.anygravity/proxy.err.log` for `UPSTREAM ERROR`. Usually a bad/expired provider key, no credit, wrong base URL, a model id your account cannot use, or an endpoint that does not support tools. The proxy returns upstream error details in the 502 body. |
| Provider rejects unknown fields (`reasoning_effort`, `reasoning_details`) | Reinstall with `PROVIDER_SEND_REASONING_EFFORT=0` and/or `PROVIDER_SEND_SIGNATURES=0`. For example: `PROVIDER_SEND_REASONING_EFFORT=0 PROVIDER_SEND_SIGNATURES=0 bash scripts/install.sh --reconfigure`. |
| Tools return `{"error": "no response provided"}` or model ignores tool results | You are running an old `proxy.py`. Antigravity wraps **both** `functionCall` and `functionResponse` in `role: "model"` contents; the current converter dispatches on part type. Update with the "Update the proxy" steps above and start a **new chat** (old chats may still contain the poisoned tool results from the old proxy). |
| Model never calls tools on a local LLM | Make sure the loaded model supports tool calling and the local server exposes OpenAI tools/streaming. Try a tool-capable model such as `qwen3:8b` in Ollama. |
| TLS / certificate errors in the app | `security verify-cert -c ~/.anygravity/server.pem -p ssl -s antigrav.localhost.localdomain.in` should succeed. If not, re-run the CA trust step by running `bash scripts/install.sh` again. |
| Installer says **port 443 is already in use** | Run `lsof -nP -iTCP:443 -sTCP:LISTEN` to see the process. Stop only the old proxy — never blind-kill a port (on macOS, `lsof -ti :443` without `-nP` can return unrelated PIDs). |
| Proxy log shows `PermissionError: [Errno 13] Permission denied` binding port 443 | You are running an old `proxy.py` that binds `127.0.0.1:443` directly; macOS denies that to a normal user. Update to the current proxy (it binds a wildcard socket pinned to `lo0` and rejects non-loopback peers). Do **not** run the proxy as root. |
| Installer cannot write `/Applications` | macOS App Management/privacy restriction. Run `install.sh` from Terminal (grant Full Disk Access if asked), or do the final swap manually: `sudo rm -rf /Applications/Antigravity.app`, `sudo ditto ~/antigravity_patched/Antigravity.app /Applications/Antigravity.app`, `sudo xattr -cr /Applications/Antigravity.app`. |
| No requests in the proxy log, app still answers normally | Patch or hosts entry is missing. Check `grep antigrav /etc/hosts`, confirm the installed app has `antigrav` (re-run `bash scripts/install.sh`), and confirm the LaunchAgent is running: `launchctl print "gui/$(id -u)/local.anygravity" | grep -E "state|pid"`. |
| Can't log in to Antigravity after reverting | Make sure the stock app was restored (reinstall from Google if needed), localhost hosts lines are gone, and you are signing in with Google rather than the BYOK key field. |
| Local provider connection refused | Make sure your local server is running and uses the URL you configured. From the proxy's point of view `127.0.0.1` is this Mac; keep the local server running while using Antigravity. |

### Useful commands

```bash
# Proxy service status
launchctl print "gui/$(id -u)/local.anygravity" | grep -E "state|pid|path"

# Restart proxy
launchctl kickstart -k "gui/$(id -u)/local.anygravity"

# Logs
tail -f ~/.anygravity/proxy.err.log

# Who owns port 443 (always include -nP)
lsof -nP -iTCP:443 -sTCP:LISTEN
```

## Files

```text
assets/logo.svg                           project logo
assets/architecture.svg                   request-flow diagram
assets/social-preview.svg                 GitHub social preview source (1280x640)
proxy/proxy.py                           local TLS intercept proxy + Gemini ⇄ OpenAI converter
scripts/install.sh                       one-shot installer (certs, hosts, launchd, patch, swap)
scripts/revert.sh                        restore stock Antigravity / free quota mode
scripts/patch_app.py                     app.asar + language_server patcher, integrity hash update, ad-hoc signing
scripts/make_certs.sh                    local root CA + 825-day server certificate
scripts/local.anygravity.plist.template  LaunchAgent template
tests/test_proxy.py                      offline converter unit tests
tests/e2e_live.py                        live two-request E2E check
AGENTS.md                                instructions for AI coding agents working in this repo
```

## How the converter handles Antigravity

- **Antigravity's non-standard tool replay:** in `contents`, `functionCall` parts and their `functionResponse` parts both appear in contents with `role: "model"` (often as separate contents), instead of `functionResponse` being in a `user` content. `gemini_to_openai()` dispatches on part type, not content role, and matches responses to calls by `id` (falling back to tool name, then order). A dangling-call safety net exists, but real Antigravity payloads should never trigger it.
- **Parallel tool calls:** Antigravity attaches `thoughtSignature` only to the first of several parallel `functionCall` parts. Signatures are relayed as OpenAI `reasoning_details` entries with `type: "function_call_signature"` (disable with `PROVIDER_SEND_SIGNATURES=0`) and restored onto the matching Gemini part when the provider returns them.
- **Tool declarations:** all `functionDeclarations` are forwarded, preferring `parametersJsonSchema` over `parameters`; schema keys are normalized (`type` lowercased, `nullable`/`propertyOrdering` removed).
- **Generation config:** `thinkingConfig.thinkingLevel` → `reasoning_effort` (budget fallback: ≥16384 → high, ≥4096 → medium, else low; disable with `PROVIDER_SEND_REASONING_EFFORT=0`), `toolConfig.functionCallingConfig.mode` → `tool_choice`, `inlineData` images → OpenAI `image_url` data URIs.
- **Streaming:** OpenAI-compatible providers stream `tool_calls` fragments by index; the converter accumulates them and emits a single Gemini `functionCall` chunk followed by `finishReason: STOP`. Thought parts (`thought: true`) are skipped when replaying history.
- **API key:** if `~/.anygravity/key.txt` is empty or missing, no `Authorization` header is sent upstream (for local/unauthenticated providers). Otherwise `Authorization: Bearer <key>` is added.

## Security notes

- The proxy creates a local root CA trusted by your macOS System keychain. Its private key lives in `~/.anygravity/ca.key` (directory mode `700`, files mode `600`). Anyone who obtains that key can sign certificates your Mac trusts — protect it, and run `bash scripts/revert.sh` when you no longer need the setup.
- The proxy is reachable on **127.0.0.1:443 only** (loopback). On macOS a normal user cannot bind `127.0.0.1:443`, so `proxy.py` binds a wildcard IPv4 socket pinned to the loopback interface (`IP_BOUND_IF=lo0`) and rejects any non-loopback peer address in `verify_request`. Never run it as root to work around the permission error.
- Your provider API key is stored in plain text in `~/.anygravity/key.txt` (mode `600`) because the LaunchAgent needs to read it at boot. `bash scripts/revert.sh --purge` deletes it. Never commit `key.txt`, `config.env`, `*.pem`, `*.key`, or captured request bodies; `.gitignore` covers the usual names.
- The proxy ignores the API key Antigravity sends and uses `~/.anygravity/key.txt` for upstream requests. For cloud providers, keep the key pasted into Antigravity's BYOK setting the same as the one in `key.txt`.

## Limitations

- macOS only. The patcher expects the current Antigravity bundle layout (`dist/lsDefaults.js` in `app.asar` + `language_server` with 22 hostname occurrences); new major app versions may change this and cause the patcher to fail loudly rather than corrupt the app.
- Only `generateContent` / `streamGenerateContent` are translated (that is what Antigravity uses). Images are supported; audio/video inline data are not.
- Your provider must accept OpenAI-style `messages`, `tools`, `tool_choice`, and optionally `reasoning_effort`/`reasoning_details`. Providers that require their own proprietary protocol need an OpenAI-compatible gateway in front.
- Thought signatures from Gemini-family models are preserved only if your provider returns them in `reasoning_details`; if it does not, tool calls still work but signatures are omitted.
- Local LLM output quality and tool-calling reliability depend on the model you run.

## License

MIT — see [LICENSE](LICENSE).
