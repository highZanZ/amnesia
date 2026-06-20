<p align="center">
  <img src="https://em-content.zobj.net/source/apple/391/brain_1f9e0.png" width="120" />
</p>

<h1 align="center">amnesia</h1>

<p align="center">
  <strong><em>Every session you forgot you had — now in one window.</em></strong>
</p>

<p align="center">
  <a href="https://github.com/highZanZ/amnesia/stargazers"><img src="https://img.shields.io/github/stars/highZanZ/amnesia?style=flat&color=8b5cf6" alt="Stars"></a>
  <a href="https://github.com/highZanZ/amnesia/commits/main"><img src="https://img.shields.io/github/last-commit/highZanZ/amnesia?style=flat" alt="Last Commit"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/highZanZ/amnesia?style=flat" alt="License"></a>
  <img src="https://img.shields.io/badge/platform-Windows-blue?style=flat" alt="Windows">
  <img src="https://img.shields.io/badge/runtime-PowerShell-5391FE?style=flat" alt="PowerShell">
</p>

<p align="center">
  <a href="#the-problem">Problem</a> •
  <a href="#install">Install</a> •
  <a href="#what-you-get">What you get</a> •
  <a href="#how-it-works">How it works</a> •
  <a href="#faq">FAQ</a>
</p>

---

A [Claude Code](https://docs.anthropic.com/en/docs/claude-code) skill/plugin that turns
your conversation history into a **live, searchable HTML dashboard** — every prompt,
reply, tool call, and result from every session, in one self-refreshing page.

> You have amnesia. Every session gets saved to `~/.claude/projects` and never opened
> again. This is the cure.

<p align="center">
  <img src="assets/screen.png" width="820" alt="amnesia dashboard" />
</p>

## The problem

Claude Code quietly writes a full transcript of **every** session to disk:

```
~/.claude/projects/<project>/<session-id>.jsonl
```

Dozens of projects. Hundreds of files. A complete record of everything you and the agent
ever did together — and you have never, not once, opened a single one of them. That work
is gone the moment you close the terminal.

`amnesia` reads all of it and renders one page you'll actually use.

<table>
<tr>
<td width="50%">

### 😶 Without amnesia

> `128` transcript files rotting in a folder you forgot exists. No search. No overview.
> "What was that command I ran last month?" — gone.

</td>
<td width="50%">

### 🧠 With amnesia

> One dark, modern dashboard. **Full-text search** across every message and tool call.
> Auto-refreshes every 5 min. Stops itself when you close the terminal.

</td>
</tr>
</table>

## Install

> **Windows only** (for now). Pure PowerShell, no dependencies, no install step beyond the plugin.

**Claude Code:**

```bash
claude plugin marketplace add highZanZ/amnesia
claude plugin install amnesia@amnesia
```

Then just say **`/amnesia`** (or *"show my Claude Code history"*). It asks whether you want
all projects or just the current one, opens the dashboard, and keeps it fresh in the
background until you close the terminal.

<details>
<summary><strong>Without the plugin — clone &amp; run</strong></summary>

```powershell
git clone https://github.com/highZanZ/amnesia
# one-time snapshot of every project:
pwsh -NoProfile -File amnesia\skills\amnesia\scripts\dashboard.ps1 -Mode build -Scope All
# the page is written to %USERPROFILE%\.claude\amnesia\index.html
```

Background, self-refreshing mode:

```powershell
pwsh -NoProfile -File amnesia\skills\amnesia\scripts\dashboard.ps1 -Mode watch -Scope All
```

</details>

## What you get

Everything in the transcript, rendered distinctly on a conversation timeline:

| Block | Shown as |
|-------|----------|
| 👤 **You** | full prompt text |
| 🤖 **Claude** | full reply + model badge |
| 🔧 **Tool call** | tool name + complete input JSON (collapsible) |
| 📤 **Tool result** | full output; errors flagged red (collapsible) |
| 💭 **Thinking** | marked where it happened (text isn't saved to disk — see [FAQ](#faq)) |

Plus:

- 🔍 **Full-text search** — across prompts, replies, tool calls *and* results. Auto-opens matches, shows a count.
- 📊 **Activity overview** — sessions / projects / messages / tool-calls + date range.
- 🗂️ **Sidebar jump-nav** — to any project (all-scope) or session (current-scope).
- 🔄 **Self-refreshing** — overwrites one `index.html` every 5 min; the page reloads itself.
- 🪟 **Self-contained** — no CDN, no web fonts, no telemetry. Works offline over `file://`.
- ⛔ **Self-stopping** — the background loop exits when your Claude Code terminal closes.

## How it works

1. Reads every `*.jsonl` transcript under `~/.claude/projects` (or just the current project).
2. Parses each line, classifies every content block, renders a self-contained dark HTML page.
3. In `watch` mode, regenerates the **same** `index.html` every 5 minutes — the `<meta refresh>`
   tag makes your open tab pick it up automatically.
4. The loop is tied to the Claude Code process ID, so it shuts down cleanly when you close
   the terminal. No daemons left running.

100% local. Your history never leaves your machine.

## FAQ

**Where's the file?**
`%USERPROFILE%\.claude\amnesia\index.html`. Open it in any browser; leave the tab open.

**Why can't I see Claude's thinking text?**
Claude Code strips the model's thinking from on-disk transcripts (it keeps only a
signature). `amnesia` marks *where* reasoning happened, but the verbatim words aren't
saved anywhere by Claude Code, so nothing can recover them. Everything else is captured
verbatim.

**Does it phone home?**
No. It reads local files and writes one local HTML file. No network, no telemetry, no
external assets in the page.

**How do I stop the background loop?**
Close the terminal (it stops on its own), or:
```powershell
Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" |
  Where-Object CommandLine -like '*dashboard.ps1*' |
  ForEach-Object { Stop-Process -Id $_.ProcessId }
```

**Mac / Linux?**
Not yet. The generator is PowerShell; a cross-platform port is on the roadmap. PRs welcome.

## Star this repo

If `amnesia` made your history worth opening, leave a ⭐.

## License

MIT — your history, your machine, your call.
