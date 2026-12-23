# Two (or more) accounts, decided per conversation

Both tools keep one login per **data dir** — Claude Code in `CLAUDE_CONFIG_DIR` (default
`~/.claude`), Codex in `CODEX_HOME` (default `~/.codex`): the OAuth tokens, the logged-in
identity, settings, and every transcript live there. ccr's multi-account mode is built on
exactly that: **one dir per account and tool**, each with the tool's own normal login inside.
A conversation belongs to the account whose dir it lives in, so ccr always resumes it under the
right account with no bookkeeping — and ccr never touches a credential.

## Setup (once) — from inside the picker, or from the command line

Press `Ctrl+A` in the picker. The first time you get the activation page:

```
Multi-account mode

  You are about to turn multi-account mode on. Nothing is moved or logged out:
  the dirs claude and codex use today become the 'default' account, and every
  session you see now belongs to it.
    claude   ~\.claude
    codex    ~\.codex

  Next you choose a tool and a label for the additional account. ccr creates a
  dir for it next to the default one (.claude-<label> / .codex-<label>) and runs that tool's
  own login there, so each account keeps its own credentials and settings.
  Afterwards Ctrl+A lists the accounts, adds more, or turns the mode off again.

  [Enter] continue    Esc: back, nothing changes
```

`Enter` asks which tool (claude or codex — accounts are per tool, so a second Claude account
does not force a second Codex one) and a label (say `work`), then leaves the picker and runs
that tool's own interactive login **in the fresh dir** (`claude auth login` / `codex login` — a
browser opens, you sign in with the work account). The entry lands in `ccr.json` next to
`Resume-CcSessions.ps1`, and the picker reopens with an account column.

From then on `Ctrl+A` shows the account page:

```
Accounts  C:\Users\me\OneDrive\.claude\pwsh\ccr.json
↑↓ move · + add · L log in (again) · Del remove · S copy settings from default (claude: statusline, codex: config.toml) · X turn off · Esc back
  (default)  claude  ~\OneDrive\.claude   me@gmail.com
  (default)  codex   ~\.codex             me@gmail.com
  work       claude  ~\.claude-work       me@company.com
  work       codex   ~\.codex-work        me@company.com

  A session always resumes under the account whose dir it lives in. In the picker, Tab cycles the account a row opens under.
```

Rows are grouped by account, the default one in parentheses; the email comes from the dir's own
files (`.claude.json` / `auth.json`), so the page opens instantly. `Enter` and `Esc` go back.

- `+` adds another account (tool, then label, then that tool's login). A checklist offers to
  **copy the default account's settings**: for Claude the status line (the `statusLine` entry is
  merged into the new dir's `settings.json` and the `statusline*` script files are copied next
  to it; Claude resolves the script through `CLAUDE_CONFIG_DIR`, so it works unchanged there),
  for Codex `config.toml` (model, effort, features, per-project trust).
- `S` does the same copy for an existing account (the highlighted row, its own tool).
- `L` logs **this PC** in to the highlighted account. An account added on another PC through a
  synced `ccr.json` shows `not on this PC` until then: ccr creates the dir here and runs that
  tool's login inside it (`ccr -AddAccount <label>` for a label that already exists does the same).
  Until then ccr starts nothing under that account: a new conversation or a move to it stops
  with `not on this PC - <dir> does not exist` and the fix, `ccr -AddAccount <label> -Tool <tool>`
  (Codex refuses a `CODEX_HOME` that does not exist; Claude would start from an empty dir).
- `L` on an account **already logged in here** - or on the default account, which `-AddAccount`
  does not take - logs it in again (v0.108): ccr runs the tool's logout (`claude auth logout` /
  `codex logout`) and then its login inside the dir, so you can sign in with the same login or
  another one. Its conversations and settings stay. Refused while one of its conversations is
  running on this PC: a running claude or codex refreshes its token and would write the old login
  back. For Codex, ccr first stops the account's background server (`codex app-server daemon stop`,
  v0.114): it outlives the conversations and holds the login it started with, so until v0.113 every
  conversation opened after a new login could answer "you have since logged out or signed in to
  another account". Codex starts it again with the next conversation. A conversation started new
  and never resumed does not show as running: close it first. Until v0.107, `L` on such an account said it would run the login and then skipped it
  ("no login needed").
- `Del` removes the highlighted account: every session it holds **moves to the `default`
  account** of that tool and keeps working there; the dir and its login stay on disk, ccr just
  forgets them. Refused while one of its sessions is running.
- `X` turns multi-account mode off: the same for every account at once, and `ccr.json` goes back
  to no accounts, so both tools are on their single default dir again.

The same from the command line:

```powershell
ccr -AddAccount work              # both tools;  -Tool claude / -Tool codex for one; -CopySettings copies the default's settings
ccr -Accounts                     # what is configured, and who is logged in where
ccr -RemoveAccount work           # sessions move to 'default', entry forgotten
ccr -DisableAccounts              # everything back to the single default dirs
```

`ccr -Accounts` on a two-account setup:

```
accounts in C:\Users\me\OneDrive\.claude\pwsh\ccr.json  (default: default)
  claude default      ~\OneDrive\.claude          me@gmail.com (max)
  claude work         ~\.claude-work              me@company.com (max)
  codex  default      ~\.codex                    Logged in using ChatGPT
  codex  work         ~\.codex-work               Logged in using ChatGPT
```

Identity comes from `claude auth status` / `codex login status` run with that dir selected, so
this is also the quickest way to see that a login went through.

### By hand instead

The same result is a `ccr.json` (`$env:CCR_CONFIG` can point elsewhere) plus one login per dir:

```json
{
  "claudeRoots": { "default": "~/.claude", "work": "~/.claude-work" },
  "codexRoots":  { "default": "~/.codex",  "work": "~/.codex-work"  },
  "defaultRoot": "default"
}
```

```powershell
$env:CLAUDE_CONFIG_DIR = "$HOME\.claude-work"; claude auth login; Remove-Item Env:CLAUDE_CONFIG_DIR
$env:CODEX_HOME        = "$HOME\.codex-work";  codex login;      Remove-Item Env:CODEX_HOME
```

`~` and `%VAR%` expand, and ccr itself writes dirs under the home folder as `~\...`, so a `ccr.json`
in a synced script dir works on every PC where the dirs sit at the same place under the home folder
(a dir that does not exist on a PC is kept: it lists no sessions there until the tool is logged in
inside it). `defaultRoot` is what `Ctrl+N` preselects. A tool with no entry keeps
its single default dir (you can split only Claude, or only Codex). Copy `settings.json`, your
global `CLAUDE.md`, or `config.toml` into the new dirs if you want the same behavior there —
each dir is independent (see the table at the end); project trust is asked again per dir.

Without a `ccr.json`, nothing changes: ccr uses the default dirs as before.

`ccr.json` also holds keys unrelated to accounts: `"usageColumn": true` starts the picker with
the token-usage column on (what `Ctrl+K` toggles), `"usageHours": 24` sets its window (default 5),
and `"limits": false` stops the picker asking the accounts for their usage limits.
A `ccr.json` with only those keys does not turn multi-account mode on.

## What the picker shows

An **account column** appears between the tool and the age (magenta), for both tools: every row
names its account, the default one in parentheses (`(default)`); above the rows, the account table lists the accounts (see
[Tab](#opening-a-conversation-under-another-account--tab) below) with each one's usage limits:

```
filter>                                                 88/121 · 2 marked
  claude  1 (default)  ~\.claude       me@gmail.com    5h 9% → 00:19 · week 50% → Wed 7 09:59 · Fable 40%
          2 work       ~\.claude-work  me@company.com  no limits reported
  codex   3 (default)  ~\.codex        me@gmail.com    5h 0% · week 2%  → Wed 7 07:57
          4 work       ~\.codex-work   me@company.com  week 27% → Sun 4 21:02
↑↓ move · Tab mark/account · Enter open · Ctrl+N new · Ctrl+G/F1 guide: all the keys · Esc cancel · type to filter
● claude work       1h  Billing API pagination          D:\repos\api-server
  claude (default)  3h  Home automation bridge          D:\repos\home
  codex  work       5h  migrate build to vite           D:\repos\web-app
● claude            1d  Physics simulation viral videos D:\repos\sim-shorts
  codex             2d  sono affidabili i nebulizzatori ~
```

The table is there with a single account per tool too (one line per tool, without the
numbers and labels). Its last column is how far each account is into its usage limits, as the
tool itself reports them, asked live in the background when the picker opens: Claude Code's
`/usage` (`claude -p "/usage"` under the account's dir — a local command, no model call, no
cost) and Codex's app-server (`codex app-server`, `account/rateLimits/read`, under the
account's `CODEX_HOME`). ccr reads no credential for it. The answers are kept for 5 minutes in
`limits.json` next to ccr's state file, so a picker opened again soon asks nothing; `Ctrl+L`
asks every account again. `…` marks an account still being asked, `(as of HH:mm)` figures a
later ask could not refresh; an account with no subscription limits (an API key, or access
turned off by its organisation) shows *no limits reported*. When the lines would not fit, the
dirs go first, then the emails. `CCR_LIMITS=0` or `"limits": false` in `ccr.json` turns the
asking off.

The label is part of the filter text, so typing `work` narrows to that account, exactly like
typing a title or a folder.

## Resuming

Mark any mix of accounts and press Enter. Every session starts under **its own** dir; the
first selection takes over the current tab, the others open as tabs. `-WhatIf` shows what that
means concretely — the config dir is set for each launched process, never globally:

```
PS> ccr -WhatIf
this tab: $env:CLAUDE_CONFIG_DIR='C:\Users\me\.claude-work'; claude --resume 7faabc0d-…   (cd D:\repos\api-server)
wt.exe -w 0 new-tab -d D:\repos\web-app --title codex · migrate build to vite pwsh.exe -NoExit -Command $env:CODEX_HOME='C:\Users\me\.codex-work'; codex resume 01a09b9c-…
```

On macOS/Linux inside tmux the same lands as `CLAUDE_CONFIG_DIR='…' claude --resume …` /
`CODEX_HOME='…' codex resume …` per window. The value is a path, not a secret, so it is fine
on a command line.

In the current tab the variable is set only for the duration of the tool process and restored
afterwards: typing `claude` or `codex` by hand later still uses your default account.

## Only one account

```powershell
ccr -Root work          # list (and act on) the work account only
ccr -Root work -n       # new work conversation: folder → name, no account question
ccr work                # same listing via the filter word; other accounts stay one Backspace away
```

`-Root` with an unknown label errors out and prints the configured names.

## New conversation

`Ctrl+N` (or `ccr -n`) → pick the folder → choose the **tool** (`claude` / `codex`) → for
Claude, type the name → **choose the account**:

```
account for the new conversation
↑↓ move · Enter choose · Esc back
  (default)      ~\.claude       me@gmail.com
  work           ~\.claude-work  me@company.com
```

The login next to each dir comes from the dir's own files; an account added on another PC reads
`not on this PC` there until you press `L` on the account page.

Enter starts `claude --name "<name>"` (or `codex`) in the chosen dir; Esc steps back one level.
The account question only appears for a tool that has several accounts configured.

## Opening a conversation under another account — Tab

While multi-account mode is on, the picker shows a fixed legend under the filter line, one
line per **tool and account**, numbered straight through (claude first, then codex) with the
number in the tool's colour. `Tab` cycles the account the highlighted row will open under:
its own account first (a green dot — a plain open), then the other accounts **of its tool**
(the entry's number, in the tool's colour), then none — a claude row only ever shows claude
numbers, a codex row only codex numbers.

```
filter>                                                              198/198 · 1 marked · 1 re-homed
  claude  1 (default)  ~\OneDrive\.claude           me@company.com
          2 personal   ~\OneDrive\.claude-personal  me@gmail.com
  codex   3 (default)  ~\.codex                     me@company.com
          4 personal   ~\.codex-personal            me@gmail.com
↑↓ move · Tab mark/account · Enter open · Ctrl+N new · Ctrl+G/F1 guide: all the keys · Esc cancel · type to filter
2 claude            1h  Billing API pagination          D:\repos\api-server
● claude personal   3h  Home automation bridge          D:\repos\home
4 codex             5h  migrate build to vite           D:\repos\web-app
```

The email is read per dir from that dir's own files, so the same account can show different
logins for the two tools. The `Ctrl+A` page uses the same one-row-per-tool grouping.

`Enter` opens every marked row under the chosen account. When the digit differs from the account
the conversation currently belongs to, ccr first **moves** the conversation into that account's
dir (Claude: the transcript and its sidecar folder into the same project slug; Codex: the
rollout file, every page of it, into the same `sessions/YYYY/MM/DD` path — the new home indexes it on first
resume — plus a line in the new dir's `session_index.jsonl` carrying the `/rename` name, if the
thread had one), then resumes it there. From then on it lives in that account. The header counts the
rows to be re-homed, `-WhatIf` lists the moves, and a running session is refused (close its tab
first). Only accounts that have a dir for the row's tool are offered. The identity next to each
account appears once the account page (`Ctrl+A`) has looked it up.

This is not a mode you switch on per run: it is simply how the picker works while accounts are
configured. `X` on the account page turns it off and moves every conversation back to `default`.

## Moving a conversation to the other account

Claude transcripts are not tied to an account. Move the session's `.jsonl` — and its sidecar
folder of the same name, if present — from `<dirA>/projects/<slug>/` to
`<dirB>/projects/<slug>/` (same `<slug>`; it is derived from the project folder, not the
account). ccr lists it under the new account on the next run and resumes it there. Remote
Control links do not move: they are cloud objects owned by the account that created them.
Codex keeps a catalog beside its rollout files, so moving a Codex rollout by hand is not
supported — start the thread again under the other account instead.

## macOS / Linux (`ccr.py`)

Everything above exists in the Python version with the same `ccr.json` keys (file: `$CCR_CONFIG` or
`~/.config/ccr/ccr.json`) and the same flags spelled the fzf way:

| PowerShell                              | Python                                          |
|-----------------------------------------|-------------------------------------------------|
| `-Root work` · `-Accounts` · `-AddAccount work -CopySettings` · `-RemoveAccount work` · `-DisableAccounts` | `--root work` · `--accounts` · `--add-account work --copy-settings` · `--remove-account work` · `--disable-accounts` |
| `Ctrl+A` account page: `+` add, `L` log in here or again (v0.108), `Del` remove, `S` copy settings, `X` off | `Ctrl-A` account page: `+` and `X` are rows you pick with Enter, `Ctrl-L` logs in here or again, `Del` removes, `Ctrl-S` copies settings |
| `Tab` cycles the account a row opens under (per row; `Space` until v0.85) | the same with fzf 0.39 or later (v0.85: fzf reloads the list on Tab); an older fzf: `Tab` marks rows, `Ctrl-O` opens the marked rows under an entry chosen from a menu with the legend's numbering (one target for the whole selection) |
| account column and legend in the picker | the same; the label is part of the fuzzy-searchable text |
| `-WhatIf` lists the moves and the `$env:` prefixes | `--dry-run` lists the moves and the `CLAUDE_CONFIG_DIR='…'` / `CODEX_HOME='…'` prefixes |
| `-AddAccount local -Local`: a local account (Ollama only); `-AddAccount albus -Ollama http://192.168.0.40:11434`: one on another computer's Ollama; `Ctrl+A` → add → tick **Local** → the Ollama address (Enter = this PC); `L` on its row sets it up on this PC, and since 0.103 a start under it (`Ctrl+N`, a resume, `Shift+Enter`) does it by itself when its dir is missing or no longer points at Ollama | `--add-account local --local` / `--ollama <address>`; `Ctrl-A` → add → `y` to "Local" → the address; `Ctrl-L` on its row sets it up here; a start under it does it by itself the same way |
| `Tab` on a local row: its own account, then the other local accounts of its tool; a move that widens the reach (this PC → LAN → internet) asks y/N before opening | `Tab` / `Ctrl-O` the same way: local rows to local accounts only; the same y/N |
| `Shift+Enter` on a local row: a model from Ollama, no effort | `Ctrl-E`: a menu of Ollama's models per local account, no effort |
| `Ctrl+Y` a copy: the name in a box above the list, `Esc` back | `Ctrl-Y` a copy: the name on a line after fzf closes, `Ctrl-C` back |
| The loading line (v0.101): drawn on the console by a background runspace; `-Verbose` turns it off; Windows Terminal's tab progress (OSC 9;4) when `WT_SESSION` is set | the same line on stderr, drawn by a thread; `CCR_DEBUG` turns it off; OSC 9;4 the same way, only with `WT_SESSION` (iTerm2 reads OSC 9 as a notification) |
| Codex running map (v0.101): `Get-Process -Name codex` first (none: nothing to read), then on Windows the command lines read from the processes (`NtQueryInformationProcess`), CIM as the fallback; once per listing | one `ps` call per listing: it is the process check itself, so there is no cheaper one to make first |
| The Codex catalog: `winsqlite3.dll` / `libsqlite3` declared with Reflection.Emit (v0.101; Add-Type, compiling C#, cost 0.7 s per new tab), Add-Type only as the fallback | **not applicable** — Python's own `sqlite3` |
| Searches in a transcript's head and tail: an ordinal `IndexOf` plus `-cmatch` on the piece (v0.101), since a .NET method that takes the 128 KB text as an argument goes through AMSI | **not applicable** — Python's `re` is not scanned |

## What is shared and what is per account

| Per dir (= per account)                                        | Shared                                              |
|----------------------------------------------------------------|-----------------------------------------------------|
| Claude: login, `.claude.json` (identity, project trust, MCP)   | the projects themselves and their `CLAUDE.md` files |
| Claude: `settings.json`, global `CLAUDE.md`, skills, plugins   | ccr and its `ccr.json`                              |
| Claude: transcripts, auto-memory, prompt history               |                                                     |
| Codex: `auth.json`, `config.toml`, sessions, thread catalog    |                                                     |
| Remote Control sessions and rate limits                        |                                                     |

## Why not one dir with a token per conversation?

Claude Code honors `CLAUDE_CODE_OAUTH_TOKEN` per process, which would allow one shared dir
with per-session accounts. It also makes ccr a credential handler (secure storage on three
OSes, token expiry, keeping secrets off command lines), and Remote Control under a token session
is unverified. The per-dir design keeps ccr out of the auth business entirely.

## Claude ↔ Codex parity

Every account feature exists for both tools. Where a concept has no counterpart, this table says so.

**agy (the Antigravity CLI, v0.103)** has no accounts: one signed-in account per OS user, kept in
the OS keychain, and no variable that moves its data dir (`~/.gemini/antigravity-cli`). So every
row below about accounts (data dir per account, login inside the dir, identity, settings copied,
moving a conversation, per-launch account selection, local accounts, `@host`, `bg`) is **not
applicable** to agy; `ccr -AddAccount x -Tool agy` says so. Its own rows - list, delete, install,
model / effort, copy, MAP - are in [agy.md](agy.md)'s design table.

| Concept                                   | Claude Code                                              | Codex CLI                                                        |
|-------------------------------------------|----------------------------------------------------------|------------------------------------------------------------------|
| Data dir per account                      | `CLAUDE_CONFIG_DIR`, created next to the default dir     | `CODEX_HOME`, created next to the default dir                    |
| Login inside the dir                      | `claude auth login`                                      | `codex login`                                                    |
| Reuse of an existing dir with a login     | `.credentials.json` present → no new login               | `auth.json` present → no new login                               |
| Identity shown in the picker              | `.claude.json` → `oauthAccount.emailAddress`             | `auth.json` → email claim of the OpenID token                    |
| Settings copied from the default account  | status line (`statusLine` + `statusline*` files)         | `config.toml`                                                    |
| First-start wizard skipped in a new dir   | `.claude.json` seeded with `hasCompletedOnboarding`      | **not applicable** — Codex has no wizard to skip                 |
| Moving a conversation between accounts    | transcript + sidecar folder, same project slug           | rollout file (every page), same `sessions/YYYY/MM/DD` path       |
| Names on several PCs (`sessions` synced) | **not applicable** — the name is in the transcript, which syncs | `<synced folder>.names.jsonl` next to the linked `sessions` folder: each PC adds the names its catalog and `session_index.jsonl` know; the newest wins, and a newer one also goes into the local `session_index.jsonl` |
| Title after a move                        | travels with the transcript                              | the `/rename` name is appended to the new dir's `session_index.jsonl` (the legacy index Codex still honours; ccr never writes its sqlite catalog) — best effort |
| Per-launch account selection              | `CLAUDE_CONFIG_DIR` set on the process                   | `CODEX_HOME` set on the process; the desktop app cannot be given one, it always runs as the default account |
| Archived conversations                    | **not applicable** — Claude Code has no archive | `codex archive` moves the rollout to `archived_sessions/`: listed with `(archived)`, unarchived (`codex unarchive`, under its account) before ccr opens or moves it, since codex refuses to resume an archived one |
| Delete a conversation                     | transcript + sidecar removed                             | `codex delete --force <id>` after ccr's own confirmation (codex 0.159 asks, and refuses without a terminal); the plain command for a codex without `--force`; without codex, every rollout page is removed |
| One conversation in several files         | **not applicable** — one transcript per session; an edit or `/rewind` branches inside the same file | paginated history (desktop app): an edited message starts a new page `rollout-<ts>-<id>_<page>.jsonl` and the thread goes on there; ccr joins the pages into one row (title from the first, last activity from the newest) and reads, moves, unarchives and deletes every page |
| Install / update (`Ctrl+I`, `-Install`)   | `claude.ai/install.ps1` / `install.sh`, run as published; installed: `claude update`. On Windows the installer puts `claude.exe` in `~\.local\bin` without adding that folder to the PATH: ccr adds it to the User PATH | `chatgpt.com/codex/install.ps1` / `install.sh`, run as published; installed: the installer again (no update command). It keeps its package in `CODEX_HOME`, so ccr always runs it with the default account's dir |
| Model / effort at resume (`Shift+Enter`, `Ctrl-E` on macOS) | `--model` / `--effort`; models: the `claude --model` aliases, `.claude.json` `additionalModelOptionsCache`, the `settings.json` model (Claude keeps no model list on disk); levels `low` … `max` | `-m` / `-c model_reasoning_effort=`; models and the levels each supports from `models_cache.json` (visibility `list`); Codex **app** threads: **not applicable** — the app takes no model from outside, `--terminal` resumes them with the flags |
| Running flag                              | registry `<dir>/sessions/<pid>.json`, pid alive on this host | process scan for `codex resume <id>` command lines, made once per listing for every codex account (v0.101) |
| The loading line's steps (v0.101)        | one per transcript (`projects/*/*.jsonl`)                | one per rollout page (`sessions/` and `archived_sessions/`)      |
| Fallback title / folder: `history.jsonl`  | `sessionId`: `display`, `project`; read at the first row that needs it, and only the lines of that id are parsed (v0.101) | `session_id`: `text`; the same way |
| Open on another PC (`@host`)              | the registry's `pidDomain` host, when the dir is synced  | **not applicable** — Codex writes no per-process registry, and `~/.codex` is normally not synced |
| Background session (`bg`)                 | registry `kind=bg` (`claude --bg`)                       | **not applicable** — Codex has no background kind                |
| Close a running conversation (`Ctrl+X`)   | `claude stop <jobId>` for a background session, else the process | the process (Codex has no `stop` command); only sessions started as `codex resume <id>` expose a pid |
| A copy under a new name (`Ctrl+Y`, v0.100) | `claude --resume <id> --fork-session --name <name>` under the row's account: Claude copies the transcript (new id) at the copy's first message | `codex fork` takes no name and prints no id, so `codex app-server` with `CODEX_HOME` set: `initialize`, `thread/fork` (`excludeTurns`, `threadSource: user`), `thread/name/set`; then `codex resume <copy id>`. A Codex app thread's copy opens in the terminal |
| Usage limits (the table above the picker) | `claude -p "/usage" --no-session-persistence --output-format json` with `CLAUDE_CONFIG_DIR` set: a local command, no model call; the text lines `Current session` / `Current week (all models)` / `Current week (<model>)` | `codex app-server` with `CODEX_HOME` set: `initialize`, then `account/rateLimits/read` (JSON); each window named by its length (300 min = 5h, 10080 = week), not by its slot — on prolite the week is `primary` |
| MAP: every agent ([docs/panel.md](panel.md)) | like the CLI in auto mode: `claude -p --permission-mode auto` when settings.json's default mode is `auto` (else `acceptEdits` for the master, `default` for a reviewer) `--permission-prompts none --allowedTools WebSearch,WebFetch`; settings, hooks, MCP servers and `CLAUDE.md` load as usual; stream-json, so ccr checks the mode and tools it really got | `codex exec` with the account's config, plugins, apps, rules and `AGENTS.md`, plus `-c web_search=live` (`exec` takes no `--search`) unless `config.toml` sets `web_search` |
| MAP: reviewer (no file changes)           | `--disallowedTools Edit,Write,MultiEdit,NotebookEdit`; it may still run commands, judged by auto mode's classifier; a reviewer that reports an edit tool fails | `-s read-only`: commands run sandboxed, writes refused |
| MAP: master                               | the edit tools too; a model without auto mode runs in `default`, so ccr switches it to `acceptEdits` (a reviewer to `default`) after its first turn | `-s workspace-write`                                             |
| MAP: one session per agent                | `--session-id <uuid chosen by ccr>`, then `--resume <uuid>`  | the `thread.started` id, then `exec … resume <id>`; the name is appended to `session_index.jsonl` |
| MAP: going on (`-Panel -Continue`)        | `--resume <uuid>` from the next round; a session whose turn was killed mid-command resumes | `exec … resume <id>` from the next round; a thread whose turn was killed mid-command resumes |
| MAP: the agents' tabs                     | the stream-json events: `system/init` (model, mode, tools), `assistant` text / `tool_use` / `thinking`, failed `tool_result` | the exec JSONL events: `item.started` / `item.completed` for `command_execution`, `reasoning`, `agent_message`, `file_change`, `mcp_tool_call`, `web_search`; `turn.failed` / `error` |
| MAP: the agent's shell on Windows         | **not applicable** — Claude does not run its commands under a restricted token | the sandbox cannot start the Store PowerShell, so ccr drops the `WindowsApps` entries from the agent's `PATH` |
| Local account (Ollama on this PC or another computer; README "Local accounts") | `claudeLocalRoots`, or `claudeOllamaRoots` (`dir` + `url`) for another computer's Ollama, checked the same way against that address; `settings.json` env `ANTHROPIC_BASE_URL` = Ollama, non-essential traffic and the auto-updater off, `skipWebFetchPreflight` (WebFetch fetches from this PC, no site name sent to Anthropic), `WebSearch` denied (a server-side tool), stream waits of 30 minutes (`API_FORCE_IDLE_TIMEOUT=0`, `CLAUDE_STREAM_IDLE_TIMEOUT_MS`, `API_TIMEOUT_MS`; added where missing before every start), no auto mode (`permissions.defaultMode: acceptEdits`, `permissions.disableAutoMode: disable`, added the same way); started with `--settings <that file>` (above a project's settings) `--model <m>` and every model tier (`ANTHROPIC_DEFAULT_*_MODEL`, `CLAUDE_CODE_SUBAGENT_MODEL`) set to it | `codexLocalRoots` / `codexOllamaRoots`; `config.toml` with Ollama as `model_provider`, plugins, apps, web search, update check, `[analytics]`, `[otel]` metrics and `[tui]` tips off, `stream_idle_timeout_ms` of 30 minutes in the provider table (added where missing before every start); started with `-m <m>`, the provider again as `-c` (above a project's config.toml) and `-c approvals_reviewer=user` (no auto review on the local model). `ollama launch codex` is not used: it writes `~/.codex` whatever `CODEX_HOME` says |
| Auto mode in a local account (v0.105, `Ctrl+S`; [local-auto-mode.md](local-auto-mode.md)) | `claudeLocalJudges` `{label: model}`: before a start ccr makes `<model>-ccr-judge` (`num_ctx` 65536, `num_gpu` = layer count, the no-thinking parser where Ollama has one), loads the conversation's model then the judge, checks `/api/ps`; then `CLAUDE_CODE_AUTO_MODE_MODEL=<judge>` and `permissions.disableAutoMode` taken out (put back at the next start without a judge) | **not done yet** — whether codex's auto review (`approvals_reviewer = "auto_review"`) can run on a model of its own is not researched; until then a local codex account keeps `-c approvals_reviewer=user` (you approve its commands) |
