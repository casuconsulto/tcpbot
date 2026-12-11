# [0] AI & Cloud Inference Subsystem Reference

This document details the AI inference architecture in **[0]**, implemented in [plugins/Ollama.rb](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/plugins/Ollama.rb), [classes/CloudInference.rb](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/classes/CloudInference.rb), and [classes/TokenLedger.rb](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/classes/TokenLedger.rb).

It covers the multi-provider cloud and local inference engine, API key management, the distilled **Markus** persona, token usage auditing, cycle quota management, and automatic rotation.

---

## 1. Subsystem Architecture

```
  +------------------+         IRC Message (:ai <prompt> or :ai! <prompt>)
  |    IRC Channel   | -------------------------------------> [0] Ollama Plugin
  +------------------+                                            |
                                                                  | 1. Attribute user (<nick>: <prompt>)
                                                                  | 2. Check token & turn limits
                                                                  | 3. Check TokenLedger quota & rotation health
                                                                  | 4. Auto-rotate if provider quota reached
                                                                  v
                                                        +-------------------+
                                                        |  CloudInference   |
                                                        |    Dispatcher     |
                                                        +-------------------+
                                                          |        |        |
                         +--------------------------------+        |        +--------------------------------+
                         |                                         |                                         |
                         v                                         v                                         v
              +--------------------+                     +--------------------+                    +--------------------+
              |   Local Ollama     |                     |    OpenRouter      |                    |     GroqCloud      |
              | (127.0.0.1:11434)  |                     |  (Free / Paid)     |                    | (negotiated)        |
              +--------------------+                     +--------------------+                    +--------------------+
                         |                                         |                                         |
                         +-----------------------------------------+-----------------------------------------+
                                                                   |
                                                                   +--> [ TokenLedger: Record Tokens & Status ]
                                                                   |
                                                                   v Model Output
                                                         clean_answer.downcase
                                                                   |
                                             +---------------------+---------------------+
                                             | (<= 4 lines)                              | (> 4 lines)
                                             v                                           v
                                       m.reply(line)                              reply_or_paste
                                       Direct to IRC                              Pastebin Fallback
```

---

## 2. Supported Inference Providers

`[0]` connects to both local Ollama and major cloud providers through 343-harness, which negotiates each provider's current model list live. No model name is hardcoded anywhere in tcpbot: the default is `auto` (cheapest capable model the provider currently advertises), and an explicit `:ai.setmodel` pin is validated against the live negotiated list.

| Provider ID | Provider Name | Default Model | Free Tier / Key Link | Description |
|---|---|---|---|---|
| `openrouter` | **OpenRouter** | `auto` (negotiated) | [OpenRouter Free Router](https://openrouter.ai/openrouter/free) | Aggregated free & paid models; advertised pricing carried through negotiation |
| `gemini` | **Google AI Studio** | `auto` (negotiated) | [Google AI Studio API Keys](https://aistudio.google.com/apikey) | Model list negotiated from the provider; no advertised pricing, recorded as unknown |
| `groq` | **GroqCloud** | `auto` (negotiated) | [GroqCloud Console](https://console.groq.com/keys) | LPUs delivering ultra-fast token output |
| `cerebras` | **Cerebras** | `auto` (negotiated) | [Cerebras Inference](https://inference-docs.cerebras.ai/quickstart) | Wafer-scale engine with high speed |
| `mistral` | **Mistral AI** | `auto` (negotiated) | [Mistral Studio](https://docs.mistral.ai) | Model list negotiated from the provider |
| `nvidia` | **NVIDIA NIM** | `auto` (negotiated) | [NVIDIA NIM](https://build.nvidia.com/settings/api-keys) | NVIDIA-optimized microservices |
| `cohere` | **Cohere** | `auto` (negotiated) | [Cohere Portal](https://docs.cohere.com) | Model list negotiated from the provider |
| `cloudflare` | **Cloudflare Workers AI** | `auto` (negotiated) | [Cloudflare Workers AI](https://developers.cloudflare.com/workers-ai/) | 10k free daily neurons |
| `ollama` | **Local Ollama** | `auto` (negotiated) | Local daemon | Zero-cost private local inference; models from `/api/tags` |

---

## 3. Token Usage Ledger & Quota Management

`[0]` features a built-in token accounting ledger backed by SQLite table `ai_usage_ledger`.

### How It Works
1. **Per-Turn Audit:** Every query records prompt tokens, completion tokens, total tokens, user nickname, channel, server, model, and timestamp.
2. **Quota Tracking:** Per-provider daily token and request ceilings are tracked in table `ai_quotas`.
3. **Auto-Rotation:** When an API approaches or hits its cycle quota limit, or receives an HTTP 429 rate limit, it is automatically rotated out, and traffic is routed to the next available ready provider.
4. **Rate Limit Cooldowns:** Providers that hit HTTP 429 are automatically placed in a 1-hour cooldown before rejoining rotation.

### Viewing Token Usage
- **Daily Usage:**
  ```irc
  :ai.usage
  # or alias
  :ai.ledger
  ```
  *Output:*
  ```irc
  [0]: [Daily Token Ledger] Total: 45,820 tokens (34 requests)
    groq: 32,100 tokens (18 reqs) [6.4% of 500000 quota] (0.1% of 14400 reqs)
    openrouter: 8,400 tokens (10 reqs) [unlimited] (5.0% of 200 reqs)
    ollama: 5,320 tokens (6 reqs) [unlimited]
  ```
- **Monthly Usage:**
  ```irc
  :ai.usage month
  ```
- **Top User Consumers:**
  ```irc
  :ai.usage users
  ```
  *Output:* `Top AI consumers today: oz: 34,200 tokens (22 reqs) | alice: 11,620 tokens (12 reqs)`

### Managing Quotas & Rotation
- **Check Quota & Rotation Health:**
  ```irc
  :ai.quota
  ```
  Displays each provider's status: `[IN ROTATION]`, `[PAUSED]`, `[COOLDOWN 42m]`, `[EXHAUSTED]`, or `[NO KEY]`.
- **Set Provider Quotas (ACL >= 50):**
  ```irc
  :ai.quota set groq tokens 500000       # 500k tokens per day
  :ai.quota set openrouter requests 200   # 200 free requests per day
  :ai.quota set gemini tokens 0           # 0 = unlimited
  ```
- **Drain / Pause a Provider (ACL >= 50):**
  Manually take a provider out of automatic rotation (e.g. during maintenance or billing checks):
  ```irc
  :ai.drain groq
  # or alias
  :ai.pause groq
  ```
- **Resume a Provider (ACL >= 50):**
  Restore a paused or cooling-down provider back to rotation:
  ```irc
  :ai.resume groq
  ```
- **Reset Cooldown (ACL >= 50):**
  ```irc
  :ai.resetquota groq
  ```

---

## 4. API Key & Credential Storage

### Method A: `.env` File (Recommended)
Copy [.env.example](file:///g:/My%20Drive/RAG/The%20Living%20Wiki/agent-projects/NEWPC/extendobot/.env.example) to `.env`:
```bash
cp .env.example .env
```
Fill in your API keys:
```env
OPENROUTER_API_KEY=sk-or-v1-...
GROQ_API_KEY=gsk_...
GEMINI_API_KEY=AIzaSy...
```
Reload live in IRC:
```irc
:ai.key env
```

### Method B: Live In-Database Key Configuration
Admins (ACL >= 50) can configure keys via private message:
```irc
/msg [0] :ai.key set openrouter sk-or-v1-abcdef123456...
/msg [0] :ai.key delete openrouter
```
View masked keys (ACL >= 10):
```irc
:ai.keys
```

---

## 5. Runtime Hotswapping & Power Boost

### Switching Providers & Models
- Switch active provider:
  ```irc
  :ai.provider openrouter
  :ai.provider groq
  :ai.provider ollama
  ```
- Switch model (with optional provider prefix):
  ```irc
  :ai.setmodel auto
  :ai.setmodel <provider>:<model-id-from-:ai.models>
  :ai.setmodel <model-id-from-:ai.models>
  ```

### Power-Boost Mode (`:ai!` or `:ai.boost`)
Route a specific turn through a larger cloud model without permanently changing your default settings:
```irc
:ai! write a lock-free ring buffer in C
:ai.boost explain relativistic frame dragging
```
Configure your preferred boost model:
```irc
:ai.boost.set <provider>:<model-id-from-:ai.models>
```

---

## 6. Full IRC Command Reference

| Command | ACL | Description |
|---|---|---|
| `:ai <prompt>` | 0 | Ask the active AI provider/model (maintains context). |
| `:ai! <prompt>` / `:ai.boost` | 0 | Hotswap into high-power cloud inference for this turn. |
| `:ai.boost.set <prov:model>` | 50 | Configure preferred power-boost provider and model. |
| `:ai.provider [<name>]` | 0 / 50 | View or switch active provider (`ollama`, `openrouter`, `groq`, etc.). |
| `:ai.providers` | 0 | List all supported providers, ready state, and documentation. |
| `:ai.models [<prov>]` | 10 | List models for provider or query local Ollama tags. |
| `:ai.setmodel [<prov>:]<mod>` | 50 | Switch active model (and optional provider). |
| `:ai.usage` / `:ai.ledger` | 0 | View today's token consumption ledger and quota percentages. |
| `:ai.usage month` | 0 | View month-to-date token usage summary. |
| `:ai.usage users` | 0 | View top user nicknames by token consumption today. |
| `:ai.quota` | 0 | View provider quota limits, cycle usage %, and rotation status. |
| `:ai.quota set <p> <type> <n>`| 50 | Set daily quota limit for provider (`tokens` or `requests`). |
| `:ai.drain <prov>` / `:ai.pause`| 50 | Remove a provider from automatic rotation. |
| `:ai.resume <prov>` | 50 | Restore a provider to automatic rotation and clear cooldown. |
| `:ai.resetquota <prov>` | 50 | Clear cooldown status for a provider. |
| `:ai.keys` / `:ai.key list` | 10 | View masked key status across all providers. |
| `:ai.key set <prov> <key>` | 50 | Save API key in SQLite database. |
| `:ai.key delete <prov>` | 50 | Remove API key from SQLite database. |
| `:ai.key cf <account_id>` | 50 | Configure Cloudflare Account ID. |
| `:ai.key env` | 50 | Reload keys from `.env` file on disk. |
| `:ai.context` | 0 | View active message count, token estimate, and participants. |
| `:ai.context.summarize` | 0 | Compress and summarize active context on demand. |
| `:ai.clear` / `:ai.reset` | 0 | Clear context history for current channel/PM. |
| `:ai.pull <model>` | 50 | Trigger background local Ollama model download. |
| `:ai.pull.status [<model>]` | 0 | Check background model download progress percentage. |
| `:ai.system <text>` | 50 | Customize system prompt (or `:ai.system reset`). |
