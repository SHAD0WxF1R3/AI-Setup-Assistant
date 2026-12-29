# MI25 home AI assistant (Arch + llama.cpp + Hermes Agent)

Stack: **AMD Instinct MI25 (16 GB, Vega 10 / gfx900)** → **llama.cpp `llama-server`** (OpenAI-compatible API on `127.0.0.1:8080`) → **Hermes Agent** (Nous Research) as the harness.

```
./install-all.sh            # everything, with Hermes
./install-all.sh --power    # also apply a boot-time power cap
```

or run the steps one at a time:

| Step | Script | What it does |
|---|---|---|
| 0 | `00-preflight.sh` | Read-only checks: card visible, 16 GB BAR mapped, groups, Vulkan, RAM/disk |
| 1 | `10-install-system.sh` | pacman: Mesa RADV Vulkan, firmware, build deps, monitoring; adds you to `render`/`video` (ROCm too if `BACKEND=hip`) |
| 2 | `20-build-llama.sh` | Clones and builds llama.cpp for your backend |
| 3 | `30-install-service.sh` | Downloads the model, installs/starts the `mi25-llama` systemd service |
| 4 | `40-install-hermes.sh` | Installs Hermes, sets provider `custom` → your local endpoint, 64K context |
| – | `50-power-limit.sh` | Optional persistent power cap |
| – | `99-verify.sh` | Health, a chat call, and a **tool-call test** (what Hermes depends on) |

Settings live in `config.env`. Put your own overrides in `config.local.env` (it wins).

---

## Part 1: Hardware and BIOS (do this before any script)

The MI25 is a datacenter card with **no fans and no video output**.

1. **Cooling is mandatory.** It is passive and rated around 300 W. Mount a high-static-pressure blower or fan so air is forced through the heatsink. Without it the card throttles or shuts down. The `50-power-limit.sh` cap helps with heat and noise.
2. **Power.** Use the correct PCIe power cables (don't use adapters that split a single rail). Check the connectors on your specific board.
3. **Motherboard BIOS.** You need a platform recent enough to support large BARs (roughly Ryzen/Intel 6th gen or newer):
   - **Above 4G Decoding: enabled**
   - **Resizable BAR: enabled** if offered
   - **CSM: disabled**, boot in **UEFI**
4. **You need another GPU or iGPU for the display.** The stock MI25 VBIOS has no display outputs; the box can run headless over SSH, which is what an assistant server wants anyway.
5. **Flashing to the WX 9100 VBIOS is optional.** Community reports say it gives slightly better performance, fan-header support, and fewer MIOpen quirks, but it needs an SPI programmer (CH341A or Raspberry Pi) and can brick the card. You don't need it for this setup. Skip it unless you want display output.

## Part 2: Why Vulkan by default

- gfx900 is officially deprecated by AMD (supported under ROCm 4, not 5/6), but the ROCm 6 packages in Arch's repos are compiled with gfx900 and work out of the box, per the Arch wiki.
- For llama.cpp, **Vulkan (Mesa RADV) is the lowest-risk path** on older AMD cards: smaller install surface, broad GPU coverage, easy rollback. Current reports put Vulkan and ROCm roughly on par for decode.
- So `BACKEND="vulkan"` is the default. To A/B test HIP: set `BACKEND="hip"` in `config.local.env`, then re-run steps 1, 2 and 3. Pick whichever gives better tokens/s with `llama-bench`.
- Watch item: AMD's ROCm 7.13 preview builds list gfx900 packages again. Not needed here, but it's the direction of travel.

## Part 3: Sizing for 16 GB

Hermes needs a model with **good tool-calling and ≥64K context**, and the KV cache is what eats your VRAM at that length. Rough estimate for the default (Qwen3-8B Q4_K_M):

- weights ≈ 5 GB
- 64K KV cache at `q8_0` ≈ 4.8 GiB (f16 would be ≈ 9 GiB)
- compute buffers/overhead ≈ 1 GB

→ about 11 GB, leaving headroom. These are estimates; check real usage with `nvtop` after the first request.

Going bigger: a 14B Q4_K_M (≈9 GB) with `KV_CACHE_TYPE="q4_0"` is possible but tight at 64K. Reduce `CTX_SIZE` if the service fails with out-of-memory. Hermes recommends 64K minimum, so shrinking context trades away agent reliability.

The `EXTRA_ARGS` YaRN flags are for Qwen3 (native 32K). Clear them for models whose native context is already ≥64K.

Expect the MI25 to be slow at **prompt processing** (no matrix cores), so long contexts take a while to ingest the first time. Hermes sends big system prompts and tool definitions; llama.cpp's prompt cache helps on later turns.

## Part 4: Install

```bash
cd mi25-assistant
chmod +x *.sh tools/*
./00-preflight.sh          # fix any BLOCKER before continuing
./install-all.sh --power
```

When the Hermes installer asks about a provider, choose **Custom endpoint** and enter:

| Prompt | Value |
|---|---|
| API base URL | `http://127.0.0.1:8080/v1` |
| API key | *(blank)* |
| Model | `local` |
| Context length | `65536` |

(`40-install-hermes.sh` also writes these into `~/.hermes/config.yaml`.)

Then:

```bash
./99-verify.sh     # confirms a structured tool call comes back
hermes             # start the agent
hermes gateway setup   # optional: Telegram / Discord / Slack / etc.
```

## Part 5: Operations

```bash
systemctl status mi25-llama
journalctl -u mi25-llama -f
sudo systemctl restart mi25-llama      # after editing config and re-running 30-install-service.sh
nvtop                                  # live GPU load / VRAM
~/src/llama.cpp/build/bin/llama-bench -m ~/models/<file>.gguf -ngl 99 -fa 1
```

Switch model: edit `MODEL_REPO`/`MODEL_FILE`/`MODEL_ALIAS` in `config.local.env`, re-run `./30-install-service.sh`, then `hermes config set model.default <alias>`.

Update llama.cpp: `./20-build-llama.sh && sudo systemctl restart mi25-llama`.

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| Preflight BLOCKER: no AMD GPU on the PCI bus | The OS can't see the card at all: reseat, check every power cable, Above 4G Decoding on, CSM off, try another slot |
| Preflight BLOCKER: amdgpu did not bind | Read the error lines it prints; the full log is saved to `preflight-amdgpu.log`. Hints cover missing firmware, BAR assignment and an unreadable VBIOS |
| "Large BAR not detected" | Enable Above 4G Decoding + Resizable BAR; add `pci=realloc` to kernel cmdline if the BIOS can't |
| Vulkan lists only the iGPU | Set `VK_DEVICE` to the MI25 index from `vulkaninfo --summary` |
| Service OOM at start | Lower `CTX_SIZE`, or use `q4_0` KV, or a smaller quant |
| Hermes loops or ignores tools | `99-verify.sh` tool test failing → model lacks tool support or `--jinja` missing |
| Hermes says context too small | `model.context_length` must match `CTX_SIZE`; `hermes config show` |
| Hermes goes to OpenRouter | Use `config.yaml` (`provider: custom` + `base_url`), not env vars such as `OPENAI_BASE_URL` |
| HIP build: no `gfx900` | `rocminfo` after a reboot; otherwise fall back to Vulkan |
| Card gets hot | Add airflow; lower `POWER_CAP_WATTS` and re-run `50-power-limit.sh` |

## Part 10: Self-hosted web search and scraping (Firecrawl + SearXNG)

    ./70-selfhost-web.sh            # install, test, configure Hermes
    ./70-selfhost-web.sh test | status | down

What it does: clones Firecrawl at `FIRECRAWL_REF` (default `auto`: the first release containing the Rust-dependency fix described below), writes the four-variable
`.env` (random Postgres password, kept across re-runs), adds a SearXNG container with the JSON API enabled, and binds both to
127.0.0.1 only (Docker otherwise publishes on all interfaces and bypasses ufw). Firecrawl's `/search` is pointed at SearXNG.
Hermes gets `FIRECRAWL_API_URL`, a dummy `FIRECRAWL_API_KEY`, `SEARXNG_URL`, `web.search_backend`, `web.extract_backend=firecrawl`
and `agent.max_turns`.

About "1500": Hermes has no documented search quota. The cloud Firecrawl credit limit disappears when you self-host, so the
practical ceilings are `agent.max_turns` (tool-call iterations per task, default 90, set to `WEB_MAX_TURNS=1500`), the per-call
`limit` the model passes to web_search (capped by Hermes, around 100), and your own CPU/RAM (`WORKER_MAX_CPU/RAM`). Search
results come from the engines SearXNG proxies, which can rate-limit a single IP if you hammer them.

Known build failure: Firecrawl v2.11.x fails at `pnpm install` with `failed to select a version for kuchikiki`. Its Rust
module follows the unpinned HEAD of the `firecrawl/nodesig` repo, which moved to kuchikiki 0.8.9-speedreader while v2.11.x
still asks for 0.8.2. Upstream commit `7c16513e6` fixes it, and `FIRECRAWL_REF=auto` picks the first release that contains it
(or that commit itself if no release does). Set `FIRECRAWL_REF` in `config.local.env` to override. If a future build fails
the same way, `./70-selfhost-web.sh 2>&1 | tee ~/selfhost-install.log` captures the evidence.

Caveats: the stack is unauthenticated, so keep it on loopback. Firecrawl publishes no minimum host size; expect several GB of
images and a few GB of RAM at idle. SearXNG's `latest` tag is unpinned.

## Part 11: Updating everything

    ./80-update.sh                    # check only
    ./80-update.sh apply [-y]         # update what is behind (asks first)
    ./80-update.sh apply model llama  # only some components

| Component | How "behind" is detected | What apply does |
|---|---|---|
| hermes | not detected (no confirmed dry-run flag); shows `hermes --version` | runs `hermes update` |
| llama | `git fetch`, commits behind `origin/$LLAMA_REF` (a tag or commit pin is reported as pinned) | rebuild, restart, wait for /health; restores the previous binary if the build or serve fails |
| model | local sha256 vs the checksum Hugging Face publishes for the same file | downloads beside the old file, verifies the checksum, swaps, restarts; restores the old file if it will not load |
| firecrawl | newest `vX.Y.Z` tag vs `FIRECRAWL_REF` | writes the new ref to `config.local.env`, rebuilds, re-tests |
| searxng, webui | `docker pull` and compare image IDs | recreate with the new image (Open WebUI keeps its bind address and data volume) |

It never touches system packages (mesa, vulkan-radeon, docker): it lists them when `checkupdates` is installed, and you run
`sudo pacman -Syu` yourself. To move to a different model (a newer family, say), change `MODEL_REPO` / `MODEL_FILE` in
`config.local.env` and run `./30-install-service.sh`; the updater only follows new revisions of the file you already use.
Check mode pulls the SearXNG and Open WebUI images (a few hundred MB) so it can compare them. Updates restart the services, so
expect a short gap in answers. Open WebUI's `main` tag and SearXNG's `latest` are moving targets, so an update can bring behaviour changes.

## Part 12: Switching to a stronger model

    ./35-switch-model.sh list
    ./35-switch-model.sh gpt-oss-20b     # reasoning + tool calling, ~12-13 GB
    ./35-switch-model.sh qwen3-14b       # dense 14B, ~9 GB, closest to what you run now
    ./35-switch-model.sh qwen3-14b-heretic   # Qwen3-14B with refusals removed (RootMonsteR, Heretic)
    ./35-switch-model.sh qwen3-14b-huihui    # same idea, huihui-ai abliteration with bartowski quants
    ./35-switch-model.sh qwen3-8b        # back to the original

Each switch checks the Hugging Face file exists and the disk has room, rewrites `config.local.env`, reinstalls the unit, waits for
the model to load and runs the tool-call test. If the server crash-loops (almost always out of VRAM), it retries with a smaller
KV cache (`qwen3-14b`: q8_0 then q4_0), then restores your previous settings. Model files are never deleted. The served model name
stays `local`, so Hermes and Open WebUI need no changes. `--ctx N` and `--kv f16|q8_0|q4_0` override the profile.

Choices: gpt-oss-20b is a mixture-of-experts model with about 3.6B active parameters, so it should generate faster than a dense
14B on this card, and published 16 GB-card tests rank it first for agent work. Its MXFP4 weights are not a native Vega format, so
llama.cpp's Vulkan backend has to convert them: this is untested on an MI25 by me, which is why the script keeps a fallback.
Qwen3-14B Q4_K_M is the conservative step up: same chat template and YaRN settings as your 8B. Dense 24B models (Devstral Small)
need about 15 GB at Q4 and leave no room for a 64K cache on a 16 GB card, so they are not offered.

## Part 13: Agent toolkit and ready-made tasks

    ./62-agent-toolkit.sh                # Python libraries (python-docx, pandas, requests, ...), ~/hermes-work, prompts
    ./62-agent-toolkit.sh selftest       # Hermes must write a .docx with its own terminal tool, then we read it back
    ./62-agent-toolkit.sh decade 1970    # Top-1000 songs of the 1970s -> ~/hermes-work/songs-1970s/1970s-top-1000.docx

Autonomy comes from tools that compute, a stated method, and small verifiable steps. `prompts/decade-top-1000.md` fetches ten
Wikipedia year-end Billboard tables per decade, scores and merges them, adds a Rolling Stone critics' rank where one exists, builds
the .docx and checks the row count itself. Run the decades one at a time. If `selftest` fails, run `hermes tools` and enable the
terminal, file and web toolsets.

## Troubleshooting: tool calls show up as text and the agent loops

Symptom: Hermes prints `<tool_call> {"name": "web_search", ...} </tool_call>` and keeps "thinking". The server did not turn the
model's text into a structured tool call. Run `./97-toolcall-debug.sh`: it sends the same request three times with Qwen3 thinking on and
off and says whether the fault is in the server (thinking, a q4_0 KV cache, an old llama.cpp build) or in Hermes' session history.
`./97-toolcall-debug.sh fix-nothink` turns thinking off through `--chat-template-kwargs`; `fix-undo` reverses it.

## Troubleshooting: Hermes cannot reach the web or use tools

    ./96-agent-diagnose.sh             # checks server context/KV, Hermes config, web backend, prompt size, and runs real terminal + web_search calls
    ./96-agent-diagnose.sh sampling    # Qwen3's recommended defaults (temp 0.6, top-p 0.95, top-k 20, min-p 0) on the server

Usual causes, in the order the script checks them: the server returns tool calls as text (see `97-toolcall-debug.sh`); a q4_0 KV
cache or a context clamped below 64K; no web backend configured (`70-selfhost-web.sh` only writes the Hermes settings after the
Docker stack builds, so a failed build leaves web_search unconfigured); Firecrawl or SearXNG not running; the toolset not enabled
for the front end you are using (`hermes tools` is per platform; `/tools list` inside a session); and a tool prompt too large for a
14B model (turn off toolsets you do not use).

## Part 14: Two agents at once (Hermes + OpenCode)

    ./66-install-opencode.sh      # installs OpenCode (official installer), writes ~/.config/opencode/opencode.json, probes tool calls
    ./30-install-service.sh       # applies SLOTS=2 (or re-run ./35-switch-model.sh <profile> to resize the pool for it)

`SLOTS=2` runs `llama-server -np 2 --kv-unified`: both agents get their own slot, and the slots share ONE KV pool of `CTX_SIZE`
tokens, so VRAM use is the same as a single slot. Without `--kv-unified`, `-np 2` would split `-c` in half. Your build needs
`--kv-unified`; the script falls back to one slot with a warning if it is missing (`./80-update.sh apply llama`).

The pool is shared, not doubled. With gpt-oss-20b or qwen3-8b the KV cache per token is small, so `35-switch-model.sh` sizes the pool as
`HERMES_CTX + OPENCODE_CTX` (default 64K + 32K). With the 14B Qwen models one 64K cache already fills most of the card, so both
agents share 64K: that works when they take turns, and the server drops requests if both are busy and together need more than
the pool. Use one agent at a time for long jobs on those models. Each agent still has its own slot, so its prompt prefix stays cached.
OpenCode is told it has `OPENCODE_CTX` tokens (default 32768) so that it compacts before it crowds Hermes out.

## Part 15: "The agent says it cannot run code" (approvals)

Hermes checks terminal and code-execution calls against a list of dangerous patterns. With nobody to approve, it denies instead of asking:
one-shot runs (`hermes -z/-q`, `approvals.single_query_mode`), the API server that Open WebUI uses (`approvals.unattended_mode`) and cron
(`approvals.cron_mode`) all default to `deny`. A small model that sees one denial often decides it cannot run code at all and falls back
to copying lists by hand, which it cannot finish.

Options, from narrowest to widest:
- `./62-agent-toolkit.sh decade 1990 --yolo`: this one process only, via `HERMES_YOLO_MODE=1`. Hardline blocks (rm -rf /, mkfs, dd to disks) still apply.
- `hermes config set approvals.single_query_mode approve`: every one-shot run.
- `hermes config set approvals.unattended_mode approve`: everything arriving through Open WebUI. Do not do this if Open WebUI is reachable from
  the LAN (61-lan-access.sh): anyone who can use it could run commands as your user. Add `approvals.deny` patterns and consider `terminal.backend: docker`.
- `/yolo` inside an interactive `hermes` session toggles it for that session; Discord and the CLI normally ask you instead.

## Security notes

- The server binds to `127.0.0.1` only. If you set `LISTEN_HOST=0.0.0.0`, add `--api-key <secret>` to `EXTRA_ARGS` first: Hermes can run shell commands, and an open LLM endpoint is an open door.
- `40-install-hermes.sh` saves the installer to a temp file and prints its hash. Run with `HERMES_REVIEW=1` to read it before it executes.
- Hermes can execute commands on this machine. Consider running it under a dedicated user, or in a container, and reviewing its tool permissions.

## Not verified

I wrote and syntax-checked these scripts, but I could not run them against a real MI25 from my environment. A few things rest on documentation rather than testing: the exact `hermes config set` keys, the Hermes gateway-as-service command (check `hermes gateway --help`), and the Hugging Face file name for the default model. Each script fails loudly with a pointer to what to adjust.

## Part 6: Front ends (Discord, web)

`./60-hermes-frontends.sh <discord|dashboard|openwebui|status>`

| Option | Port | Notes |
|---|---|---|
| `dashboard` | 9119 | Hermes' own web UI: settings, keys, sessions, and a Chat tab. Localhost only, no login. |
| `openwebui` | 3000 | Open WebUI in Docker talking to Hermes' API server (8642) so the agent keeps its tools. |
| `discord` | n/a | Outbound connection to Discord; no open port. Prompts for token + your user ID. |

Port map: llama-server **8080**, Hermes API server **8642**, dashboard **9119**, Open WebUI **3000**.
(Hermes' own `setup_open_webui.sh` helper may use 8080, which collides with llama-server; use this script or set another port.)

Remote access: use an SSH tunnel (`ssh -L 9119:127.0.0.1:9119 you@box`) or a VPN such as Tailscale instead of binding to `0.0.0.0`.

**Anyone who can message the agent can drive its tools on this machine.** Keep `DISCORD_ALLOWED_USERS` to your own ID.

## Part 7: Using the 64 GB of system RAM, and tuning

**Host-RAM prompt cache.** `config.env` now sets `CACHE_RAM_MIB=32768` (llama-server `--cache-ram`). When a different conversation evicts your agent's prefix from the single GPU slot, the old state is parked in RAM and swapped back when it returns, so the MI25 doesn't re-process it. Change the number in `config.local.env`, then `./30-install-service.sh` (it now restarts the service). `-1` means no limit; `0` turns it off.

Check it works: `./98-cache-check.sh` runs a four-step test (cold, slot reuse, evict, restore from RAM) and prints tokens processed vs. reused.

Sizing: at q8_0 KV, one full 64K context is about 4.8 GiB, so 32 GiB holds about six. Leave RAM for the OS, Docker/Open WebUI and the model's file cache. If you switch to a sliding-window or hybrid model, set `CTX_CHECKPOINTS` low (4-8) and/or `SERVICE_MEMORY_MAX`, because checkpoints on those models can balloon.

**Hermes side**
- Leave `compression.micro_compact` off (the default). It rewrites history every turn and breaks the prefix cache.
- Every context compression rewrites history, so the next request re-processes. If compactions feel frequent, raise `compression.threshold` (default 0.50).
- Trim unused toolsets/skills: fewer tool schemas means fewer prompt tokens on every turn.
- Open WebUI: turn off automatic title, tag and follow-up generation (Admin Settings → Interface). Those background requests go through the agent and evict your cached prefix.

**llama.cpp side**
- Benchmark batch sizes with `llama-bench` (`-ub 256,512,1024`) and set the best one in `EXTRA_ARGS`.
- Qwen3 "thinking" tokens are slow to generate on this card. Disabling thinking trades some quality for speed.

## Part 8: Running it from a closet (LAN access)

```bash
./61-lan-access.sh            # bind Open WebUI to this machine's LAN IP, verify, add a ufw rule if ufw is active
./61-lan-access.sh --check    # what is listening, and is it reachable?
./61-lan-access.sh --bind 127.0.0.1   # back to localhost-only (use an SSH tunnel)
```

Only Open WebUI (port 3000) is exposed. llama-server (8080), the Hermes API (8642) and the dashboard (9119) stay on localhost; the script reports any of them that turn out to be network-reachable.

After enabling it:
1. Admin Settings → General → turn **off** new sign-ups (the env var only applies on first launch).
2. Give the machine a DHCP reservation in your router.
3. Strong admin password. Anyone logged in can make the agent run commands on this machine.
4. Headless boot checklist: BIOS "restore on AC power loss" = on; `./60-hermes-frontends.sh status` should show every service after a reboot; use SSH keys.

## Part 9: Quieter cooling

40 mm fans are the loud way to push air through a dense heatsink: they need very high RPM for the pressure.

- **Cut the heat first.** `tools/power-sweep.sh` benchmarks prefill and decode speed at several power caps (and a peak temperature). LLM decoding is mostly memory-bound, so a lower cap often costs little decode speed. Set the winner as `POWER_CAP_WATTS` and run `./50-power-limit.sh`.
- **Bigger fan, lower RPM.** Move to a 92 mm (or 80/120 mm) PWM fan on a sealed shroud, or a large server blower run at a low fixed duty. Seal the duct against the heatsink: leaks waste the pressure you paid for.
- **Fan curve.** If the fan is on the card's own header (needs the WX 9100 VBIOS), `./55-fan-control.sh` installs a temperature-driven curve that ramps up fast, down slowly, and goes to 100 % on any sensor fault. Edit `FAN_CURVE` in `config.local.env`. If the fan is on a motherboard header, use `fancontrol` (lm_sensors) instead.
- **Closet airflow.** The box recirculates its own exhaust in a sealed closet. Give it an inlet and an outlet vent, and watch `sensors` during a long run.


## Part 16 - "No reply: local didn't produce a reply" while the model is thinking

Hermes waits a limited time for the model, and a 14B on a Vega card reading a large prompt can stay silent for minutes.

    ./96-agent-diagnose.sh timeouts       # raises the wait limits to 3600 s (override: HERMES_WAIT_SECONDS=7200), retries to 5, restarts the gateway
    ./96-agent-diagnose.sh timeouts-log   # shows what the log says about the last failed turn

It sets HERMES_API_TIMEOUT, HERMES_LOCAL_STREAM_STALE_TIMEOUT, HERMES_API_CALL_STALE_TIMEOUT and HERMES_STREAM_STALE_GIVEUP=0 in ~/.hermes/.env, plus agent.local_stream_stale_timeout, agent.api_max_retries and providers.custom.* in config.yaml. Keys your Hermes version lacks are reported and skipped.
A higher limit also means a truly hung server takes that long to be noticed. If the log says "truncated" instead, the model used up its output budget thinking: run ./97-toolcall-debug.sh fix-nothink.

## Part 17 - Qwen3.6-35B-A3B (MoE with the experts in system RAM)

    ./35-switch-model.sh qwen36-35b-a3b

Downloads unsloth's UD-Q4_K_M (22.1 GB, single file) and runs it with --n-cpu-moe: the expert weights of N layers stay in RAM, attention and the rest run on the GPU. It tries N=30, then 36, then 99 (all experts in RAM) and keeps the first that loads; if none loads, your previous model is restored. It caps the prompt cache at 4 GB (CACHE_RAM_MIB) so the experts and the OS fit in 32 GB, and sets Qwen's coding/thinking sampling (temp 0.6, top-p 0.95, top-k 20, min-p 0). Switching to another profile lifts the cap again.
Untested on MI25 + Vulkan. Expect slower prompt reading than the 14B. If speed is poor, compare N values by editing --n-cpu-moe in EXTRA_ARGS (config.local.env) and running ./30-install-service.sh; lower N is faster but needs more VRAM. Close other RAM users (e.g. stop the Firecrawl stack) if the kernel kills the server for memory.

## Part 18 - Inkling 2 Mini

    ./80-update.sh apply llama            # new architecture: use a current llama.cpp build first
    ./35-switch-model.sh inkling2-mini

26.4B total / 3.4B active looped MoE (middle layers run three times, each pass has its own KV cache). Uses ggml-org's IQ4_NL (17.6 GB, an older quant type than NVFP4, so a safer bet on Vulkan; its error vs full precision is small). Settings applied: experts of 14 layers in RAM (then 20, then all), one CPU thread per physical core (-t/-tb), batch 2048, prompt cache capped at 4 GB, KV q8_0 (q4_0 only as a last resort), text only (no vision file loaded), reasoning_effort medium via CHAT_TEMPLATE_KWARGS (the model default is high and slow; set "high" or per-request values if you want more).
The vendor says it is less reliable than larger models at detailed tool instructions and may act destructively without asking: keep Hermes approvals on and do not use --yolo with it.
Switching to any non-MoE profile removes the thread/batch flags, the 4 GB cache cap and the reasoning_effort setting. The same thread and batch settings now apply to qwen36-35b-a3b. Untested on MI25 + Vulkan: if the 65K pool does not fit, the script falls back through the settings above and then restores your previous model.

## Part 19 - Big-RAM machine: DeepSeek-V4-Flash and Qwen3.5-397B

    ./35-switch-model.sh deepseek-v4-flash   # 284B / 13B active, UD-Q4_K_XL, 155 GB, needs ~180 GB RAM
    ./35-switch-model.sh qwen35-397b         # 397B / 17B active, UD-Q3_K_XL, ~170 GiB, needs ~200 GB RAM
    ./35-switch-model.sh qwen35-397b-q4      # UD-Q4_K_S, ~217 GiB, needs ~240 GB RAM (tight in a 256 GB container)

These are split downloads: the script lists the folder on Hugging Face, checks disk space for all parts, and 30-install-service.sh fetches every part (re-running resumes). All experts stay in RAM. With a GPU (a /dev/dri/renderD* node), attention and the KV cache go on the card and prompt batches are 4096 so the card does prompt reading; if that fails to load, or there is no GPU, it retries fully on the CPU (-ngl 0). Threads = physical cores the process may use (respects the container's CPU pinning). Prompt cache 16 GB. The script refuses to start if RAM is far too small.
Untested on real hardware; DeepSeek-V4 needs a current llama.cpp (./80-update.sh apply llama). 80-update.sh only compares the first part of a split model.

## Part 20 - Proxmox LXC

On the Proxmox host, as root:

    ./proxmox/create-lxc.sh --id 210 --mem-gb 256 --user youruser --models /tank/models [--gpu] [--dry-run]

Creates an unprivileged Arch container with nesting (for Docker), no swap, 256 GB RAM, CPUs pinned to one socket (the GPU's socket with --gpu), a host folder mounted at /srv/models, and with --gpu the MI25's render node passed through (Proxmox 8.1+; the host must have amdgpu loaded, not vfio). Then follow the printed steps and run ./install-all.sh --container. Fan and power-limit scripts must run on the host.

### deepseek-v4-flash-abliterated

    ./35-switch-model.sh deepseek-v4-flash-abliterated

huihui-ai's refusal-removed build of DeepSeek-V4-Flash-0731 (huihui-ai/Huihui-DeepSeek-V4-Flash-0731-abliterated-GGUF). Its file names are read from the repo when you switch: the first quant matching Q4_K, then Q4, Q2_K, Q2 (draft/DSpark files are skipped); split files are all fetched. Files go to MODEL_DIR/Huihui-DeepSeek-V4-Flash-0731-abliterated-GGUF/ (MODEL_SUBDIR). Same RAM/GPU handling as deepseek-v4-flash.
Caveat: that repo's examples also target the ds4 (DwarfStar) engine. If mainline llama.cpp cannot load the file, the switch fails and your previous model is restored. The model has no safety tuning: keep Hermes approvals on and do not expose it beyond your LAN.

## Part 21 - Proxmox VM (alternative to the LXC)

On the Proxmox host, as root:

    ./proxmox/create-vm.sh --user youruser --ssh-key ~/.ssh/id_ed25519.pub --mem-gb 256 [--gpu] [--dry-run]

Login: give --ssh-key, --password, or both. --password asks for it twice without echoing (or use --password-file FILE, first line). Proxmox stores only a hash of it. With a password and no key, SSH password login is turned on; with a key, SSH stays key-only and the password is for the console and sudo. There is no default password.

Creates a q35 VM from Arch's official cloud image (checksum verified) with cloud-init: your user and SSH key, DHCP, qemu-guest-agent and base tools on first boot. CPU type "host" (keeps AVX-512), one socket's cores with the vCPUs pinned to that NUMA node and memory preferred on it, ballooning off, a 64 GB system disk plus a separate models disk (--models-gb, default 500) mounted at /srv/models. Needs a storage with "snippets" enabled (the script prints the one-line fix) and Proxmox 7.3+.

GPU: without --gpu everything runs on the CPU (install with ./install-all.sh --container). For passthrough, first run `./proxmox/create-vm.sh --bind-vfio` once (reserves the MI25 for vfio-pci; checks IOMMU) and reboot the host, then create the VM with --gpu. In a VM the card belongs to the guest, so ./install-all.sh --power and the fan script run inside the VM.
Caveat: Vega cards have the AMD reset bug. The MI25 may work only on the first VM start after each host boot, and the vendor-reset workaround no longer builds on recent Proxmox kernels. If that happens, use the LXC (create-lxc.sh --gpu), where the host driver keeps the card.
LXC or VM? LXC: less overhead, the GPU stays with the host and can be shared, simpler. VM: own kernel, snapshots and stronger isolation for an agent that runs commands. Both untested on real hardware.

## Part 22 - Two GPUs, both on Vulkan (MI25 + V100)

    ./25-dual-gpu.sh setup --install-driver   # first time: installs the Volta driver (AUR nvidia-580xx-*), then reboot
    ./25-dual-gpu.sh setup                    # detects both cards, splits layers by VRAM, rewrites the service, verifies
    ./25-dual-gpu.sh setup --split 3,2        # give the faster V100 (listed first) more layers when the model has room
    ./25-dual-gpu.sh status | off

llama.cpp's Vulkan backend uses RADV for the MI25 and NVIDIA's Vulkan driver for the V100, and splits the model by layers (--device, --split-mode layer, --tensor-split). The cards take turns on each token, so the gain is VRAM (16 + 16 GB), not double speed. With GPU_VRAM_GB at 28 or more, 35-switch-model.sh first tries mid-size MoE models (qwen36-35b-a3b, inkling2-mini) with nothing offloaded to RAM, then falls back to the offload settings.
V100 driver: NVIDIA's 580 series is the last that supports Volta; Arch's default 590+ packages ignore the card. --install-driver replaces them with nvidia-580xx-dkms and nvidia-580xx-utils via paru or yay, and removes vulkan-nouveau (it would show the V100 a second time). The 580 branch is a dead end long term.
Fan and power scripts only manage the MI25; the V100 is passive too and needs its own airflow. Untested on real hardware.

## Part 23 - qwen36-35b-a3b-abliterated, and tuning for 64 GB of RAM

    ./35-switch-model.sh qwen36-35b-a3b-abliterated

Youssofal's Qwen3.6-35B-A3B Abliterated (Heretic) Q4_K_M, ~21 GB; the exact file name is read from the repo. Same settings as qwen36-35b-a3b. No safety tuning: keep Hermes approvals on, no --yolo, LAN only.
Changes for both Qwen3.6 profiles and Inkling 2 Mini on a 16 GB MI25:
- RAM offload starts lower (Qwen3.6: experts of 18 layers in RAM, then 24, 30, 36, all; Inkling: 8, 12, 16, 20, all). The first setting that loads wins, so more experts stay on the GPU. These are estimates for 16 GB; a failed try just costs a restart.
- Micro-batch 1024 (-ub) for faster prompt reading while experts live in RAM.
- With 56 GB or more of RAM: weights locked in RAM (--load-mode mlock on llama.cpp builds from September 2026 on, which removed --mlock; --mlock on older builds) (weights cannot be pushed out of RAM by Docker or file cache) and a 16 GB prompt cache instead of 4 GB. Below 56 GB the old 4 GB cap stays.
After switching, check speed with ./99-verify.sh and VRAM headroom in the switch output; if lots of VRAM is free, set a lower --n-cpu-moe in EXTRA_ARGS (config.local.env) and run ./30-install-service.sh.
