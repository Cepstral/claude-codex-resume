# Antigravity CLI (`agy`) in ccr

Plan, findings and progress for adding Google's Antigravity CLI as a third
tool next to Claude Code and Codex. Started 2026-12-02 with agy 1.5.22 on
Windows. Facts below are marked **verified** (seen on a machine), **docs**
(antigravity.google/docs) or **binary** (strings / `--help` of 1.5.22).

## Progress

- [x] Plan, docs and `--help` read; binary scanned (2026-12-02)
- [x] The index schema, from the binary; a fixture with it lists as expected (2026-12-02)
- [ ] Phase 0: probes after a real sign-in (see "Open questions")
- [ ] Check B: does Google sync local conversations across computers by itself?
- [x] Phase 1 (PowerShell): no two-way `claude` / else-`codex` branch left on a path an agy row reaches; `Get-CcrToolColor`, `$script:CcrToolNames`
- [ ] Phase 1 (Python)
- [ ] Phase 2: agy rows in the picker - PowerShell done but for the account table (list, Enter, Ctrl+N, Del, Ctrl+F/X, Shift+Enter, install, guide); Python to do
- [ ] Phase 3: agy agents in a MAP
- [ ] Phase 2b: conversations of the other PCs (only if check B says Google does not)
- [ ] Mac pass of ccr.py on a real Mac

## What agy offers

- **Binary**: Windows `%LOCALAPPDATA%\agy\bin\agy.exe`, macOS/Linux
  `~/.local/bin/agy` (docs). Starts in ~160 ms (verified, `--version`).
  Self-updates in the background, at most every 15 minutes
  (`AGY_CLI_DISABLE_AUTO_UPDATE=true` turns it off; `agy update` forces it).
- **Install**: `irm https://antigravity.google/cli/install.ps1 | iex`
  (Windows), `curl -fsSL https://antigravity.google/cli/install.sh | bash`
  (macOS/Linux). The script downloads a manifest, checks the SHA-512 and
  runs `agy install`, which appends the folder to PATH and purges legacy
  `agy` / `antigravity` aliases from the shell profile unless
  `--skip-aliases` / `--skip-path` (verified: both scripts and `agy help
  install`). The Windows script hands extra words to `agy install`, so ccr
  passes `--skip-aliases` there (the PowerShell profile stays untouched); the
  Unix script stops on any option it does not know, so on a Mac it runs as
  published. Both refuse to run again over an installed binary: updates are
  `agy update` (and agy updates itself in the background).
- **Models**: `agy models` lists them as text (no JSON); ccr reads the first
  word of each line that looks like a model id. Slugs seen in the binary:
  `gemini-4-hydrogen-low`, `gemini-4-argon-medium`, `gemini-3.8-flash-high`,
  `claude-sonnet-5-5-max`... (Google also serves Claude models).
- **Data**: `~/.gemini/antigravity-cli/` - `settings.json` (camelCase keys,
  e.g. `pickerGrouping`), `conversations/` (one SQLite database per
  conversation, `<id>.db` plus `-wal`/`-shm`; all kept since ~1.5, before only
  the 500 newest), `conversation_summaries.db` (the index, below),
  `cache/last_conversations.json` (workspace path -> last conversation id),
  `cache/projects.json` (binary, changelog, docs). The sign-in lives in the OS
  keyring (Windows Credential Manager, macOS Keychain).
- **The index** (`conversation_summaries.db`, binary): the summary store
  (table `conversation_summaries`: `conversation_id, title, preview,
  step_count, parent_conversation_id, raw_summary, group_id`, made by gorm)
  and the search index agy's `/resume` reads:

  ```sql
  CREATE VIRTUAL TABLE conversations_fts USING fts5(
    conversation_id UNINDEXED, chunk_index UNINDEXED, chunk_first_step UNINDEXED,
    chunk_last_step UNINDEXED, last_modified_time UNINDEXED, step_count UNINDEXED,
    last_step_created_at UNINDEXED, archived UNINDEXED, user_step_byte_offsets UNINDEXED,
    agent_step_byte_offsets UNINDEXED, title, workspace, project, user_body, agent_body,
    tokenize = 'unicode61 remove_diacritics 2', prefix = '1 2 3');
  CREATE TABLE conversation_parents (conversation_id TEXT PRIMARY KEY, parent_id TEXT NOT NULL) WITHOUT ROWID;
  CREATE TABLE search_schema_version (version INTEGER PRIMARY KEY);
  ```

  One header row per conversation has `chunk_index = -1` (title, workspace,
  last change, archived); the body chunks are `0, 1, ...`. agy's own list:
  `SELECT c.conversation_id, c.title, c.workspace, c.last_modified_time,
  c.archived, COALESCE(p.parent_id, '') FROM conversations_fts c LEFT JOIN
  conversation_parents p ON ... WHERE c.chunk_index = -1`. Windows'
  winsqlite3 (3.53) and Python's sqlite3 both have FTS5 (verified).
  Still to see on real data: the unit of `last_modified_time` and whether
  `workspace` is a path or a `file://` URI (ccr reads both), what a fork
  looks like (a row of its own, or a child in `conversation_parents`).
- **One account per OS user**: no variable or flag moves the data dir (no
  CLAUDE_CONFIG_DIR / CODEX_HOME counterpart; `AGY_ACCOUNT` picks a *plugin*
  account, `ANTIGRAVITY_EXECUTABLE_DATA_DIR` is for sidecars - binary).
  Switching account = `/logout` and sign in again.
- **Resume**: `agy --conversation <id>` (`-r`, `--resume`), `-c` for the last
  one of the folder. Conversations are scoped to the working directory.
  An unknown id fails with `conversation "<id>" not found` (changelog).
- **Print mode**: `-p` with `--output-format json|stream-json`;
  `--input-format stream-json` reads `{"event":"user","message":{"content":"..."}}`
  lines on stdin (one process, one conversation, stdin closed = end). Events:
  `init` (`conversation_id`, `init.cwd`, `init.tools`, `init.permission_mode`,
  `init.model`), `step_update` (`step_index`, `state`, `step_type` =
  user_input / agent_response / tool / checkpoint, `tool_name`, `text_delta`,
  `tool_info{name, parameters, output, error}`, `usage`, `subagent_info`),
  `result` (`conversation_id`, `status` SUCCESS / ERROR / CANCELED /
  INTERRUPTED / ..., `response`, `error`, `finished_reason`, `num_turns`,
  `duration_seconds`, `usage{input_tokens, output_tokens, thinking_tokens,
  cache_read_tokens, total_tokens}`). Exit 3 when `--print-timeout` cuts a
  turn. Print mode generates no conversation title (docs, changelog).
- **Model / effort**: `--model <slug>` (slugs carry the level, e.g.
  `gemini-4-hydrogen-high`), `--effort low|medium|high|xhigh|max`. Model list
  as JSON: `agy -p "/model" --output-format json` (changelog).
- **Permissions**: `--mode accept-edits|auto|plan` (default Auto where
  available, headless runs included); Auto needs the terminal sandbox
  (Windows 11 24H2 with the August 2026 update or later). Session-only
  settings: `--settings '<json>'` (or a file), e.g. `permissions.allow` /
  `deny` rules `action(target)`: `command(git)`, `write_file(path)`,
  `read_url(domain)`, `execute_url(domain)`. Headless runs soft-deny anything
  that would ask, web reads included. `--dangerously-skip-permissions` approves
  everything: never used by ccr.
- **Conversations**: `agy conversations list [--limit 0] [--sort age]` (text
  table: ID, SIZE, MODIFIED, STATUS active/idle, TITLE), `agy conversations
  clean <id>... --yes` (deletes with subagents and backups), `compact`.
  `/rename` (works before the first message), `/fork`, both TUI commands;
  slash commands expand in print mode unless `--disable-slash-commands`.
- **Quota**: `agy usage [--json]` (5-hour and weekly limits per model group).
- **Telemetry**: an account toggle in `/config` ("interactions ... for
  improving Antigravity and models"). agy is never offered for local accounts.

## Design

| ccr | with agy | status |
|---|---|---|
| list: title, folder, age | the header rows of `conversations_fts`, from a copy of the index (db + wal + shm, as for codex's catalog); subagents and archived ones left out; untitled: the first line of the first prompt | done, to check on real data |
| Enter | `agy --conversation <id>` in its folder (skipped when the folder is gone, like claude); others as tabs | done |
| `run`, Ctrl+F, Ctrl+X | the agy process whose command line carries the id (`--conversation`/`--resume`/`-r`), like codex; one started fresh is not seen | done; better: phase 0 |
| Ctrl+N | a row `agy` (key `a`), no name (`/rename` inside), no account step | done |
| Del | `agy conversations clean <id> --yes` (never the files by hand: agy recreated a deleted `.db`, changelog) | done |
| Shift+Enter | `--model` / `--effort`; models from `agy models`, efforts low..max | done |
| Ctrl+Y | a notice: `/fork` inside agy | not applicable |
| account table | who is signed in + `agy usage --json` | phase 0 |
| Ctrl+I, `-Install agy` | the official installer in a child process (`--skip-aliases` on Windows); installed: `agy update`; `-Install all` stays claude + codex | done |
| Ctrl+K / Ctrl+J | per-step usage in the SQLite files; until then an empty cell / a notice | later |
| Tab between accounts, local accounts, `@host`, (cleared), (archived) | - | not applicable |

**MAP**: one turn = `agy -p --output-format stream-json --input-format
stream-json [--conversation <id>] [--model m] [--effort e] --mode <m>
--settings <file>`, the prompt as one stdin message. The id comes from `init`
(like codex's `thread.started`). Master: `--mode auto` where the sandbox
exists, else `accept-edits`. Reviewers: deny rules for the writing tools.
Everyone: an allow rule for `read_url` (the web), as claude gets
`--allowedTools WebSearch,WebFetch`. Tabs render `step_update` events with the
same wording as claude / codex events, identical in both scripts.

**Other PCs**: the live SQLite store must never sit in OneDrive (`.db`,
`-wal`, `-shm` are uploaded at different times; `-shm` is shared memory).
First check whether Google syncs conversations itself (check B). What the
changelog says (2026-12-02, agy 1.5.22) points to **no**: the `/resume`
picker's `Other` tab imports conversations of the Antigravity desktop app
on the same machine ("importing SQLite conversation from Antigravity 2.0 to
CLI"); only `--remote-agent` sessions keep "cloud conversations", in a
remote project, with the agent running in Google's cloud on uploaded files,
not on this PC's folders; Remote Control follows a live session from
another device and ends with it. Nothing syncs local conversations. Still
to confirm on two PCs signed in to the same account. If not:
consistent single-file snapshots (`VACUUM INTO` / the backup API) written to a
shared folder when ccr runs and when an agy session ccr opened ends, one small
index per PC, imported into the local store when opened on another PC
(paths are the same on all of the owner's PCs); a conversation changed on two
PCs asks which one to keep. Opt-in through `ccr.json`.

## Open questions (phase 0)

1. The index schema is known (above, from the binary); still to see: the
   unit of `last_modified_time`, the form of `workspace`, forks, and the
   schema of `conversations/<id>.db` (model, steps) for Ctrl+K / Ctrl+J.
2. Reading the live index: ccr copies db + wal + shm first, as for codex's
   catalog (done); check that agy never minds.
3. `-p` with the prompt on stdin (text) vs `--input-format stream-json`;
   `--conversation <id>` from another folder.
4. `agy -p "/rename X"`, `agy -p "/fork" --conversation <id>`, `agy -p "/model"
   --output-format json`, `agy usage --json`: shapes and side effects.
5. Headless permissions: what default / auto / accept-edits allow; rule syntax
   for denying writes and allowing `read_url` for every domain; the sandbox on
   this Windows build.
6. Which process holds a running conversation (lock file? the `.db`?), so
   `run`, Ctrl+F and Ctrl+X work for sessions started without an id.
7. A second `USERPROFILE` / `HOME`: new sign-in or the same keyring entry?
   (decides whether several accounts could ever work).
8. Check B: a conversation made on one PC, `/resume` on another.
9. macOS: Keychain prompts when ccr.py (Python) starts agy headless.
