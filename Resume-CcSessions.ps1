# =============================================================================
#  Resume-CcSessions.ps1  -  multi-select resume picker for Claude Code + Codex
#
#  Dot-sourced from Microsoft.PowerShell_profile.ps1 (same folder). Defines the
#  Resume-CcSessions function (alias: ccr) plus Ccr-prefixed helpers.
#
#  Cross-platform: Windows (tabs via Windows Terminal), macOS/Linux (windows
#  via tmux; without tmux one session at a time, in the current terminal).
#
#  Data sources are the same files each tool's own resume feature reads - no
#  databases, no external modules - so this keeps working across tool updates:
#    claude : <config dir>\projects\<slug>\<uuid>.jsonl (bounded head/tail reads;
#             config dir = $env:CLAUDE_CONFIG_DIR, falling back to ~\.claude)
#    codex  : ~\.codex\sessions\**\rollout-*.jsonl     (bounded head reads)
#  Parsing is defensive: an unrecognized file degrades to a worse title,
#  never to a crash of the listing.
# =============================================================================

# =============================================================================
#  shared helpers
# =============================================================================

# Shown in the picker hint line; bump on every change so a stale function
# loaded by an old tab is immediately recognizable.
$script:CcrVersion = '0.112'

# Optional multi-account config: ccr.json next to this file (or the file named
# by $env:CCR_CONFIG). Captured at load time - $PSScriptRoot is only set while
# the file is being dot-sourced.
$script:CcrConfigPath = if ($env:CCR_CONFIG) { $env:CCR_CONFIG }
elseif ($PSScriptRoot) { Join-Path $PSScriptRoot 'ccr.json' }
else { $null }

# PowerShell 5.1 has no $IsWindows automatic variable (and only runs on
# Windows). pwsh 6+ provides it read-only.
if ($PSVersionTable.PSVersion.Major -lt 6) { $script:IsWindows = $true }

# Read the first/last $Bytes of a file as UTF-8 text. Opened with a permissive
# share mode because claude/codex may be appending to the file right now.
function Read-CcrFileWindow {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][long]$Bytes,
        [Parameter(Mandatory)][ValidateSet('Head', 'Tail')][string]$From
    )
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
    try {
        $take = [int][Math]::Min($Bytes, $fs.Length)
        if ($From -eq 'Tail') { $null = $fs.Seek(-$take, [System.IO.SeekOrigin]::End) }
        $buf = [byte[]]::new($take)
        $read = 0
        while ($read -lt $take) {
            $n = $fs.Read($buf, $read, $take - $read)
            if ($n -le 0) { break }
            $read += $n
        }
        [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
    }
    finally { $fs.Dispose() }
}

# Read up to $MaxLines lines / ~$MaxBytes bytes from the start of a file.
# Same permissive share mode as above; the byte cap is approximate (buffered).
function Read-CcrHeadLines {
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$MaxLines = [int]::MaxValue,
        [long]$MaxBytes = [long]::MaxValue
    )
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
    try {
        $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
        try {
            $lines = [System.Collections.Generic.List[string]]::new()
            while ($lines.Count -lt $MaxLines -and $fs.Position -lt $MaxBytes) {
                $line = $sr.ReadLine()
                if ($null -eq $line) { break }
                $lines.Add($line)
            }
            , $lines.ToArray()
        }
        finally { $sr.Dispose() }
    }
    finally { $fs.Dispose() }
}

# Unescape the inner text of a JSON string literal captured by regex.
function ConvertFrom-CcrJsonString {
    param([string]$Raw)
    if ($null -eq $Raw) { return $null }
    try { ('"' + $Raw + '"') | ConvertFrom-Json } catch { $Raw }
}

# One-line, control-char-free, length-capped display title (or $null).
function ConvertTo-CcrTitle {
    param([string]$Raw)
    if (-not $Raw) { return $null }
    $t = (($Raw -replace '\p{C}', ' ') -replace '\s+', ' ').Trim()
    if (-not $t) { return $null }
    if ($t.Length -gt 100) { $t = $t.Substring(0, 99) + [char]0x2026 }
    $t
}

# Group 1 of the last (-Last) or first match of $Pattern in $Text, for a
# pattern that starts with the fixed text $Lead; $null when there is none
# ('' is a match whose group is empty). The same as the last / first match
# of [regex]::Matches for ccr's patterns, whose matches cannot overlap: an
# ordinal search for $Lead, then the pattern anchored there. -LineStart:
# only where $Lead begins a line, as (?m)^ would.
# Why not [regex]::Matches (v0.101): pwsh passes every .NET method call to
# AMSI with its arguments, so a call that takes a 128 KB tail as an argument
# costs ~4 ms however little it does, and the claude listing made seven per
# transcript (0.6 s for 50 conversations). Methods called ON the text
# (IndexOf, Substring) and operators (-cmatch) are not passed that way.
function Find-CcrMatch([string]$Text, [string]$Lead, [string]$Pattern, [switch]$Last, [switch]$LineStart) {
    $anchored = '^(?:' + $Pattern + ')'
    $ord = [StringComparison]::Ordinal
    $i = if ($Last) { $Text.LastIndexOf($Lead, $ord) } else { $Text.IndexOf($Lead, $ord) }
    while ($i -ge 0) {
        if (-not $LineStart -or $i -eq 0 -or $Text[$i - 1] -eq "`n") {
            if ($Text.Substring($i) -cmatch $anchored) { return $Matches[1] }
        }
        if (-not $Last) { $i = $Text.IndexOf($Lead, $i + 1, $ord); continue }
        # LastIndexOf(value, from) finds an occurrence that ENDS by $from:
        # one that starts before $i ends by $i - 1 + $Lead.Length - 1.
        $from = $i + $Lead.Length - 2
        $i = if ($from -lt 0) { -1 } else { $Text.LastIndexOf($Lead, $from, $ord) }
    }
    $null
}

# A tool's history.jsonl (a line per prompt: claude sessionId, display,
# project; codex session_id, text), the fallback for a title or a folder.
# Get-CcrHistoryEntry gives the first line of one id, parsed, or $null.
# Up to v0.100 every line was parsed into a table up front: claude's file is
# 3 MB, and ConvertFrom-Json on each of its lines took 2 s of every start.
# Now the file is read once, at the first question, and only the lines that
# hold the id asked are parsed: an ordinal search for "<id>" in quotes, the
# way the value is written; a line where it is something else (another
# field, a nested key) or that does not parse is passed over, as the table
# passed it over. The answer is the line the table kept.
function New-CcrHistory([string]$Path, [string]$IdName) {
    [pscustomobject]@{ Path = $Path; IdName = $IdName; Text = $null; Found = @{} }
}

function Get-CcrHistoryEntry([object]$History, [string]$Id) {
    if (-not $Id) { return $null }
    if ($History.Found.ContainsKey($Id)) { return $History.Found[$Id] }
    if ($null -eq $History.Text) {
        $History.Text = ''
        try {
            if (Test-Path -LiteralPath $History.Path) {
                $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
                $fs = [System.IO.File]::Open($History.Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
                try {
                    $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
                    try { $History.Text = $sr.ReadToEnd() } finally { $sr.Dispose() }
                }
                finally { $fs.Dispose() }
            }
        }
        catch { }
    }
    $text = $History.Text
    $needle = '"' + $Id + '"'
    $eol = [char[]]"`r`n"
    $hit = $null
    $i = $text.IndexOf($needle, [StringComparison]::OrdinalIgnoreCase)
    while ($i -ge 0) {
        $start = if ($i -eq 0) { 0 } else { $text.LastIndexOfAny($eol, $i - 1) + 1 }
        $end = $text.IndexOfAny($eol, $i)
        if ($end -lt 0) { $end = $text.Length }
        try {
            $o = $text.Substring($start, $end - $start) | ConvertFrom-Json -ErrorAction Stop
            $v = $o.($History.IdName)
            if ($v -is [string] -and $v -eq $Id) { $hit = $o; break }
        }
        catch { }
        $i = $text.IndexOf($needle, $end, [StringComparison]::OrdinalIgnoreCase)
    }
    $History.Found[$Id] = $hit
    $hit
}

function Format-CcrAge {
    param([datetime]$Utc)
    $span = [datetime]::UtcNow - $Utc
    if ($span.TotalMinutes -lt 1) { 'now' }
    elseif ($span.TotalMinutes -lt 60) { '{0}m' -f [int][Math]::Floor($span.TotalMinutes) }
    elseif ($span.TotalHours -lt 24) { '{0}h' -f [int][Math]::Floor($span.TotalHours) }
    elseif ($span.TotalDays -lt 14) { '{0}d' -f [int][Math]::Floor($span.TotalDays) }
    else { $Utc.ToLocalTime().ToString('MMM d', [cultureinfo]::InvariantCulture) }
}

function Format-CcrCwd {
    param([string]$Path, [int]$Max)
    if (-not $Path) { return '' }
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $p = $Path
    if ($p.StartsWith($HOME, [StringComparison]::OrdinalIgnoreCase)) { $p = '~' + $p.Substring($HOME.Length) }
    if ($p.Length -gt $Max) {
        $segs = $p -split '[\\/]' | Where-Object { $_ }
        if ($segs.Count -ge 2) { $p = [string][char]0x2026 + $sep + ($segs[-2..-1] -join $sep) }
    }
    if ($p.Length -gt $Max -and $Max -ge 2) { $p = $p.Substring(0, $Max - 1) + [char]0x2026 }
    $p
}

# =============================================================================
#  loader: one line while ccr gets the list ready (v0.101)
# =============================================================================
# From the update check to the picker: a spinner, a 24-cell bar, the share
# and count of the files read, and what is being read ("claude · default").
# A background runspace draws it every 80 ms from a synchronized table that
# the reading code only updates, so it moves while a read blocks; Windows
# Terminal also shows it on the tab (OSC 9;4: 3 = busy while the total is
# unknown, 1 = the share, 0 = clear). Only on an interactive console (stdin
# and stdout not redirected, -Verbose off) and only from 180 ms on, so a
# quick start shows nothing. While it runs, $script:CcrLoad is that table
# and the enumerators add their files to Done; without a loader it is $null
# and they skip it. Nothing else may print meanwhile: a message goes
# between Suspend-CcrLoader (clears the line) and Resume-CcrLoader.
# Stop-CcrLoader clears the line and gives the cursor and the tab back; the
# listing calls it in a finally, so Ctrl+C and errors do too.
$script:CcrLoad = $null
$script:CcrLoadJob = $null

$script:CcrLoaderDraw = {
    param($s)
    $frames = [char[]](0x280B, 0x2819, 0x2839, 0x2838, 0x283C, 0x2834, 0x2826, 0x2827, 0x2807, 0x280F)
    $cell = [string][char]0x2501
    $w = 24
    $i = 0
    $lastOsc = ''
    $clock = [Diagnostics.Stopwatch]::StartNew()
    [Threading.Monitor]::Enter($s.Lock)
    try {
        while (-not $s.Stop) {
            if (-not $s.Paused -and $clock.ElapsedMilliseconds -ge $s.Delay) {
                $total = [long]$s.Total
                if ($total -gt 0) {
                    $p = [Math]::Min(1.0, [double]$s.Done / $total)
                    $full = [int][Math]::Floor($p * $w)
                    $bar = "`e[32m" + ($cell * $full) + "`e[90m" + ($cell * ($w - $full)) + "`e[0m"
                    $pct = [int][Math]::Floor($p * 100)
                    $cnt = '{0,3}%  {1}/{2}' -f $pct, [Math]::Min([long]$s.Done, $total), $total
                    $osc = "`e]9;4;1;$pct`a"
                }
                else {
                    # total unknown: a segment that runs to and fro
                    $pos = $i % (2 * ($w - 6)); if ($pos -ge $w - 6) { $pos = 2 * ($w - 6) - $pos }
                    $bar = "`e[90m" + ($cell * $pos) + "`e[36m" + ($cell * 6) + "`e[90m" + ($cell * ($w - 6 - $pos)) + "`e[0m"
                    $cnt = ''
                    $osc = "`e]9;4;3;0`a"
                }
                # One line, never wrapped: what does not fit is left out (the
                # label is cut first). "  X ccr" is 7 cells, "  <bar>" 2 + 24.
                $avail = $(try { [Console]::WindowWidth } catch { 80 }) - 1
                $used = 7
                $line = "  `e[36m$($frames[$i % $frames.Length])`e[0m ccr"
                if ($used + 2 + $w -le $avail) { $line += "  $bar"; $used += 2 + $w }
                if ($cnt -and $used + 2 + $cnt.Length -le $avail) { $line += "  $cnt"; $used += 2 + $cnt.Length }
                $label = "$($s.Label)"
                $room = $avail - $used - 2
                if ($label.Length -gt $room) { $label = if ($room -ge 4) { $label.Substring(0, $room - 1) + [char]0x2026 } else { '' } }
                if ($label) { $line += "  `e[2m$label`e[0m" }
                $out = "`r$line`e[K"
                if (-not $s.Shown) { $out = "`e[?25l" + $out; $s.Shown = $true }
                if ($s.Osc -and $osc -ne $lastOsc) { $out += $osc; $lastOsc = $osc }
                [Console]::Write($out)
                $i++
            }
            [void][Threading.Monitor]::Wait($s.Lock, 80)
        }
    }
    catch { }
    finally { [Threading.Monitor]::Exit($s.Lock) }
}

function Test-CcrLoaderOn {
    if ([Console]::IsOutputRedirected -or [Console]::IsInputRedirected) { return $false }
    if ($VerbosePreference -ne 'SilentlyContinue') { return $false }   # its lines would cut through the bar
    $vt = try { $Host.UI.SupportsVirtualTerminal } catch { $false }
    [bool]$vt
}

function Start-CcrLoader([string]$Label) {
    if ($script:CcrLoad) { $script:CcrLoad.Label = $Label; return }
    if (-not (Test-CcrLoaderOn)) { return }
    $s = [hashtable]::Synchronized(@{ Done = 0L; Total = 0L; Label = $Label; Stop = $false; Paused = $false; Shown = $false
            Delay = 180; Osc = [bool]$env:WT_SESSION; Lock = [object]::new() })
    $job = @{ PrevEnc = $null; Rs = $null; Ps = $null; Handle = $null }
    try {
        # the braille and the bar cells need UTF-8 (the picker sets it too)
        $job.PrevEnc = [Console]::OutputEncoding
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
        # An empty session state opens in ~10 ms (the default one loads the
        # core modules); the drawing needs the language, no cmdlet.
        $iss = [initialsessionstate]::Create()
        $iss.LanguageMode = [System.Management.Automation.PSLanguageMode]::FullLanguage
        $job.Rs = [runspacefactory]::CreateRunspace($iss)
        $job.Rs.Open()
        $job.Ps = [powershell]::Create()
        $job.Ps.Runspace = $job.Rs
        [void]$job.Ps.AddScript($script:CcrLoaderDraw.ToString()).AddArgument($s)
        $job.Handle = $job.Ps.BeginInvoke()
    }
    catch {
        if ($job.Ps) { $job.Ps.Dispose() }
        if ($job.Rs) { $job.Rs.Dispose() }
        if ($job.PrevEnc) { try { [Console]::OutputEncoding = $job.PrevEnc } catch { } }
        return
    }
    $script:CcrLoadJob = $job
    $script:CcrLoad = $s
}

function Suspend-CcrLoader {
    $s = $script:CcrLoad
    if (-not $s) { return }
    [Threading.Monitor]::Enter($s.Lock)
    try {
        $s.Paused = $true
        if ($s.Shown) { [Console]::Write("`r`e[2K") }
    }
    finally { [Threading.Monitor]::Exit($s.Lock) }
}

function Resume-CcrLoader { if ($script:CcrLoad) { $script:CcrLoad.Paused = $false } }

function Stop-CcrLoader {
    $s = $script:CcrLoad
    $job = $script:CcrLoadJob
    $script:CcrLoad = $null
    $script:CcrLoadJob = $null
    if (-not $s -or -not $job) { return }
    [Threading.Monitor]::Enter($s.Lock)
    try { $s.Stop = $true; [Threading.Monitor]::PulseAll($s.Lock) }
    finally { [Threading.Monitor]::Exit($s.Lock) }
    try { $null = $job.Ps.EndInvoke($job.Handle) } catch { }
    try { $job.Ps.Dispose(); $job.Rs.Dispose() } catch { }
    if ($s.Shown) { [Console]::Write("`r`e[2K`e[?25h$(if ($s.Osc) { "`e]9;4;0;0`a" })") }
    try { [Console]::OutputEncoding = $job.PrevEnc } catch { }
}

# =============================================================================
#  claude enumerator
# =============================================================================

# Claude Code's data dir: CLAUDE_CONFIG_DIR when set (e.g. relocated to a
# synced folder), else the stock ~\.claude.
function Get-CcrClaudeRoot {
    if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $HOME '.claude' }
}

# Codex's data dir: CODEX_HOME when set, else the stock ~\.codex. Holds
# auth.json, config.toml, sessions/ and the thread catalog.
function Get-CcrCodexRoot {
    if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
}

# Antigravity CLI's data dir (v0.103): settings.json, conversations/ (one
# SQLite database per conversation) and its caches. agy has no variable that
# moves it, and keeps one signed-in account per OS user (in the OS keyring).
function Get-CcrAgyRoot { Join-Path $HOME '.gemini/antigravity-cli' }
# One unlabeled root, the way claude and codex look without ccr.json; never
# taken from ccr.json, since a second dir would not get a second account.
function Get-CcrAgyRoots { [pscustomobject]@{ Label = ''; Path = (Get-CcrAgyRoot); Default = $true; Local = $false; OllamaUrl = '' } }

# The tools ccr knows, in the order of every list, table and page (v0.103).
# A branch on a tool name names every tool it handles: an `else` never means
# "the other one", so a third tool cannot slip into a claude or codex path.
$script:CcrToolNames = @('claude', 'codex', 'agy')
function Get-CcrToolColor([string]$Tool) {
    switch ($Tool) { 'claude' { "`e[38;5;208m" } 'codex' { "`e[36m" } 'agy' { "`e[38;5;33m" } default { "`e[39m" } }
}

# Parsed ccr.json (or $null when absent/unreadable).
function Get-CcrConfig {
    $cfgPath = $script:CcrConfigPath
    if (-not $cfgPath -or -not (Test-Path -LiteralPath $cfgPath)) { return $null }
    try { Get-Content -LiteralPath $cfgPath -Raw -ErrorAction Stop | ConvertFrom-Json }
    catch { Suspend-CcrLoader; Write-Warning "ccr: cannot read $cfgPath ($_) - using the single default config dirs"; Resume-CcrLoader; $null }
}

function Expand-CcrPath([string]$Path) {
    if ($Path -match '^~([\\/]|$)') { $Path = $HOME + $Path.Substring(1) }
    $Path = [System.Environment]::ExpandEnvironmentVariables($Path)
    try { [System.IO.Path]::GetFullPath($Path) } catch { $Path }   # normalizes separators
}

# All config dirs ccr should scan for one tool, as @{ Label; Path; Default }.
# One account (no ccr.json, or no entry for the tool): a single unlabeled
# root = the tool's default dir, so behavior is unchanged. Several accounts:
# ccr.json lists one config dir per account label, each with its own login
# inside (`claude auth login` / `codex login` run with the dir selected):
#   { "claudeRoots": { "personal": "~/.claude",  "work": "~/.claude-work" },
#     "codexRoots":  { "personal": "~/.codex",   "work": "~/.codex-work" },
#     "defaultRoot": "personal" }
# "~" and %VAR% expand; a missing dir is kept (it may exist on another PC).
# The local accounts (Ollama only, below) follow, with Local = $true and
# the Ollama they talk to in OllamaUrl: this PC's for claudeLocalRoots /
# codexLocalRoots, another computer's for claudeOllamaRoots /
# codexOllamaRoots. One with the label of an account already listed for the
# same tool is left out.
function Get-CcrRoots {
    param([Parameter(Mandatory)][ValidateSet('claude', 'codex')][string]$Tool)
    $defaultPath = if ($Tool -eq 'claude') { Get-CcrClaudeRoot } else { Get-CcrCodexRoot }
    $roots = @([pscustomobject]@{ Label = ''; Path = $defaultPath; Default = $true; Local = $false; OllamaUrl = '' })
    $cfg = Get-CcrConfig
    $map = if ($cfg) { if ($Tool -eq 'claude') { $cfg.claudeRoots } else { $cfg.codexRoots } }
    if ($map) {
        $mapped = @(foreach ($p in $map.PSObject.Properties) {
                [pscustomobject]@{ Label = $p.Name; Path = (Expand-CcrPath ([string]$p.Value)); Default = ($p.Name -eq [string]$cfg.defaultRoot); Local = $false; OllamaUrl = '' }
            })
        if ($mapped.Count) {
            if (-not ($mapped | Where-Object Default)) { $mapped[0].Default = $true }
            $roots = $mapped
        }
    }
    $local = if ($cfg) { if ($Tool -eq 'claude') { $cfg.claudeLocalRoots } else { $cfg.codexLocalRoots } }
    if ($local) {
        $taken = @($roots | ForEach-Object { $_.Label })
        $roots += @(foreach ($p in $local.PSObject.Properties) {
                if ($p.Name -in $taken) { continue }
                [pscustomobject]@{ Label = $p.Name; Path = (Expand-CcrPath ([string]$p.Value)); Default = $false; Local = $true; OllamaUrl = $script:CcrOllamaUrl }
            })
    }
    $remote = if ($cfg) { if ($Tool -eq 'claude') { $cfg.claudeOllamaRoots } else { $cfg.codexOllamaRoots } }
    if ($remote) {
        $taken = @($roots | ForEach-Object { $_.Label })
        $roots += @(foreach ($p in $remote.PSObject.Properties) {
                if ($p.Name -in $taken -or -not "$($p.Value.dir)" -or -not "$($p.Value.url)") { continue }
                [pscustomobject]@{ Label = $p.Name; Path = (Expand-CcrPath ([string]$p.Value.dir)); Default = $false; Local = $true; OllamaUrl = "$($p.Value.url)".TrimEnd('/') }
            })
    }
    $roots
}
function Get-CcrClaudeRoots { Get-CcrRoots -Tool claude }
function Get-CcrCodexRoots { Get-CcrRoots -Tool codex }

# --- local accounts: Ollama on this PC only (v0.88) --------------------------
# A local account's conversations only ever reach the Ollama server of this
# PC: never Anthropic, OpenAI, ollama.com or a synced folder. ccr.json lists
# them under keys of their own, which ccr before v0.88 and the setup scripts
# (Setup-Pc.ps1, Sync-CodexSessions.ps1: codexRoots) do not read - an older
# ccr would start the plain tools there, or link the sessions into OneDrive:
#   "claudeLocalRoots": { "local": "%LOCALAPPDATA%\\ccr-local\\local\\claude" },
#   "codexLocalRoots":  { "local": "%LOCALAPPDATA%\\ccr-local\\local\\codex" }
# The dir itself points at Ollama, so even a tool started there by hand goes
# nowhere else: claude's settings.json env (ccr passes the file again with
# --settings, which a project's .claude/settings*.json cannot override),
# codex's config.toml provider (passed again with -c), with plugins, apps and
# web search off. Before every start ccr checks that Ollama answers here, that
# its cloud is off (a model picked inside the session could otherwise reach
# ollama.com), that the dir still points at Ollama, and that the model is
# installed and not a cloud one. A local account never takes part in a MAP,
# copied settings or the usage limits, and removing it moves nothing.
# Verified with claude 2.1.306, codex 0.160 and Ollama 0.40.7, headless and
# in each tool's own UI: the only TCP endpoint either tool opened was
# 127.0.0.1:11434.
# v0.92: the Ollama can also be another computer's (ALBUS, a GPU box on the
# home network), listed under claudeOllamaRoots / codexOllamaRoots with the
# dir (still on this PC) and the address:
#   "claudeOllamaRoots": { "albus": { "dir": "%LOCALAPPDATA%\\ccr-local\\albus\\claude",
#                                     "url": "http://192.168.0.40:11434" } }
# Keys of their own again: v0.88-0.91 read claudeLocalRoots as label -> dir
# and would take such an account for one of this PC's. The same checks run
# against that address. Tab moves a conversation between the local accounts
# of its tool (never to or from an account that talks to a cloud), asking
# first when it would go further than before (Get-CcrOllamaReach).
$script:CcrOllamaUrl = 'http://127.0.0.1:11434'
$script:CcrOllamaProvider = 'ccr-ollama'

# How far a local account's conversations travel, from its Ollama address:
# 0 = this PC (loopback), 1 = the local network (a private address, or a
# .local / .lan / one-word name), 2 = the internet.
function Get-CcrOllamaReachRank([string]$Url) {
    $h = try { ([uri]$Url).Host } catch { '' }
    if ($h -match '^(localhost|127\.\d+\.\d+\.\d+|\[?::1\]?)$') { return 0 }
    if ($h -match '^(10\.\d+|192\.168|172\.(1[6-9]|2\d|3[01])|169\.254)\.' -or $h -match '\.(local|lan|home\.arpa)$' -or $h -notmatch '\.') { return 1 }
    2
}
function Get-CcrOllamaReach([string]$Url) { @('this PC', 'LAN', 'internet')[(Get-CcrOllamaReachRank $Url)] }
# Where a local account's Ollama is, for the account table and messages:
# "this PC", or "192.168.0.40 (LAN)".
function Get-CcrOllamaPlace([string]$Url) {
    if ((Get-CcrOllamaReachRank $Url) -eq 0) { return 'this PC' }
    $h = try { ([uri]$Url).Host } catch { $Url }
    "$h ($(Get-CcrOllamaReach $Url))"
}
# The command that sets a local account up again (its fix).
function Get-CcrLocalFix([string]$Tool, [object]$Root) {
    $u = "$($Root.OllamaUrl)"
    if ($u -and $u -ne $script:CcrOllamaUrl) { "ccr -AddAccount $($Root.Label) -Tool $Tool -Ollama $u" } else { "ccr -AddAccount $($Root.Label) -Tool $Tool -Local" }
}

# Where -AddAccount -Local puts a new local account: per machine, outside
# any synced folder. Written to ccr.json with the variable, so the same entry
# means this folder on every PC.
function Get-CcrLocalDirSpec([string]$Label, [string]$Tool) {
    if ($IsWindows) { "%LOCALAPPDATA%\ccr-local\$Label\$Tool" } else { "~/.local/share/ccr-local/$Label/$Tool" }
}

# Is a path inside a folder that syncs to a cloud (OneDrive, Dropbox, Google
# Drive, iCloud)? Used for the local accounts' dirs (refused) and the folder
# of a new local conversation (a warning: what the agent writes there syncs).
function Test-CcrSyncedPath([string]$Path) {
    if (-not $Path) { return $false }
    $p = (Expand-CcrPath $Path).TrimEnd('\', '/')
    $roots = @($env:OneDrive, $env:OneDriveConsumer, $env:OneDriveCommercial,
        (Join-Path $HOME 'Library/Mobile Documents'), (Join-Path $HOME 'Library/CloudStorage')) | Where-Object { $_ }
    foreach ($r in $roots) {
        $r = $r.TrimEnd('\', '/')
        if ($p.Equals($r, [StringComparison]::OrdinalIgnoreCase) -or $p.StartsWith("$r\", [StringComparison]::OrdinalIgnoreCase) -or $p.StartsWith("$r/", [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    # A sync client's folder right under the home folder ("OneDrive - Firm").
    if ($HOME -and $p.StartsWith($HOME, [StringComparison]::OrdinalIgnoreCase)) {
        $first = @($p.Substring($HOME.Length) -split '[\\/]' | Where-Object { $_ })[0]
        if ($first -match '^(OneDrive( - .+)?|Dropbox( \(.+\))?|Google Drive|iCloudDrive|Box)$') { return $true }
    }
    $false
}

# An Ollama model that runs on ollama.com, not here: "cloud" in its name
# (gpt-oss:120b-cloud, minimax-m2:cloud) or a remote host in /api/tags.
function Test-CcrCloudModel([object]$Model) {
    $name = if ($Model -is [string]) { $Model } else { "$($Model.name)" }
    if ($name -match '(?i)cloud') { return $true }
    [bool]($Model -isnot [string] -and ("$($Model.remote_host)" -or "$($Model.remote_model)"))
}

# '' when Ollama's cloud is off on this PC, else why not and the fix. The
# settings first: while they allow the cloud, nothing is sent. Then the
# running server must refuse a cloud model on its own (403 "ollama cloud is
# disabled", answered locally), which catches a setting made after Ollama
# started. Another computer's Ollama: only that answer can be asked for (its
# settings are not readable from here; while its cloud is on, the made-up
# name ccr-check reaches ollama.com).
function Get-CcrOllamaCloudProblem([string]$Url = $script:CcrOllamaUrl) {
    if ($Url -ne $script:CcrOllamaUrl) {
        $fix = "on that computer set OLLAMA_NO_CLOUD=1 or `"disable_ollama_cloud`": true in ~/.ollama/server.json, then restart Ollama there"
        try {
            $null = Invoke-RestMethod -Uri "$Url/api/show" -Method Post -Body '{"model":"ccr-check:cloud"}' -ContentType 'application/json' -TimeoutSec 8 -NoProxy
            return "Ollama's cloud is on at $Url, so a model picked inside the session could reach ollama.com - $fix."
        }
        catch {
            if ("$($_.ErrorDetails.Message)" -match 'cloud is disabled') { return '' }
            return "Ollama at $Url did not confirm that its cloud is off - $fix."
        }
    }
    $off = $false
    try {
        $sj = Join-Path (Join-Path $HOME '.ollama') 'server.json'
        if ((Test-Path -LiteralPath $sj) -and (Get-Content -LiteralPath $sj -Raw -ErrorAction Stop | ConvertFrom-Json).disable_ollama_cloud -eq $true) { $off = $true }
    }
    catch { }
    foreach ($scope in 'Process', 'User', 'Machine') {
        try { if ("$([Environment]::GetEnvironmentVariable('OLLAMA_NO_CLOUD', $scope))" -in '1', 'true') { $off = $true } } catch { }
    }
    $fix = if ($IsWindows) { "[Environment]::SetEnvironmentVariable('OLLAMA_NO_CLOUD', '1', 'User'), or `"disable_ollama_cloud`": true in ~\.ollama\server.json; then restart Ollama" }
    else { '"disable_ollama_cloud": true in ~/.ollama/server.json, then restart Ollama' }
    if (-not $off) { return "Ollama's cloud is on on this PC, so a model picked inside the session could reach ollama.com. Turn it off: $fix" }
    try {
        $null = Invoke-RestMethod -Uri "$script:CcrOllamaUrl/api/show" -Method Post -Body '{"model":"ccr-check:cloud"}' -ContentType 'application/json' -TimeoutSec 5 -NoProxy
        return "Ollama's cloud is off in its settings, but the running Ollama still serves cloud models - restart Ollama."
    }
    catch {
        if ("$($_.ErrorDetails.Message)" -match 'cloud is disabled') { return '' }
        return "the running Ollama did not confirm that its cloud is off ($("$($_.Exception.Message)".Trim())) - restart Ollama."
    }
}

# What an Ollama says (this PC's unless -Url), kept per run and address:
# Answers, Models (installed, cloud ones left out, by name) and Cloud ('' =
# off, else why not). -Refresh asks again: the model lists and the check
# right before a start always do, so a model pulled or a cloud switched on
# while the picker is open counts.
$script:CcrOllamaStates = @{}
function Get-CcrOllamaState([string]$Url = $script:CcrOllamaUrl, [switch]$Refresh) {
    if ($script:CcrOllamaStates.ContainsKey($Url) -and -not $Refresh) { return $script:CcrOllamaStates[$Url] }
    # Info: name -> what the model chooser shows next to it (v0.110), from the
    # same answer: parameters, quantization and size on disk.
    $st = [pscustomobject]@{ Answers = $false; Models = @(); Cloud = ''; Info = @{} }
    try {
        $tags = Invoke-RestMethod -Uri "$Url/api/tags" -TimeoutSec $(if ($Url -eq $script:CcrOllamaUrl) { 3 } else { 5 }) -NoProxy
        $st.Answers = $true
        $local = @($tags.models | Where-Object { $_ -and -not (Test-CcrCloudModel $_) })
        $st.Models = @($local | ForEach-Object { "$($_.name)" } | Sort-Object)
        foreach ($m in $local) {
            $gb = if ($m.size) { [string]::Format([cultureinfo]::InvariantCulture, '{0:0.0} GB', $m.size / 1GB) } else { '' }
            $st.Info["$($m.name)"] = [pscustomobject]@{ Params = "$($m.details.parameter_size)"; Quant = "$($m.details.quantization_level)"; Size = $gb }
        }
        $st.Cloud = Get-CcrOllamaCloudProblem $Url
    }
    catch { }
    $script:CcrOllamaStates[$Url] = $st
    $st
}

# The files that point a local account's dir at Ollama. Claude: env in
# settings.json (the variables `ollama launch claude` sets, plus no
# non-essential traffic) and skipWebFetchPreflight: WebFetch downloads the page
# from this PC and the local model reads it, but without that setting claude
# first sends the site's name to api.anthropic.com/api/web/domain_info (a
# blocklist check). WebSearch stays denied: it is a tool the model provider
# runs on its servers (web_search_20250305), which Ollama on this PC is not.
# Codex: Ollama as the model provider; plugins, apps, web search (the same
# kind of server-side tool), the update check, usage metrics, feedback
# uploads and the start-up tips off.
$script:CcrLocalClaudeEnv = [ordered]@{
    ANTHROPIC_BASE_URL = $script:CcrOllamaUrl; ANTHROPIC_AUTH_TOKEN = 'ollama'; ANTHROPIC_API_KEY = ''
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC = '1'; DISABLE_AUTOUPDATER = '1'; ENABLE_CLAUDEAI_MCP_SERVERS = 'false'; DISABLE_ERROR_REPORTING = '1'
    DISABLE_FEEDBACK_COMMAND = '1'; CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY = '1'; CLAUDE_CODE_AUTO_MODE_SERVER = '0'
    CLAUDE_CODE_ATTRIBUTION_HEADER = '0'
}
# A local model can stay silent for many minutes: Ollama streams nothing while
# it reads the whole conversation again (after unloading the model, or a cache
# miss), at a few hundred tokens/s on a laptop. Behind a custom base URL
# claude gives up after 5 minutes of silence (body idle timeout, byte- and
# event-level watchdogs), codex after 300 s (stream_idle_timeout_ms). Raised
# to 30 minutes, the most claude allows for the byte-level watchdog. Added
# where missing, at -AddAccount and before every start (Add-CcrLocalWaits),
# so accounts made by v0.88-0.89 get them too; a value changed by hand stays.
$script:CcrLocalClaudeWaitEnv = [ordered]@{ API_FORCE_IDLE_TIMEOUT = '0'; CLAUDE_STREAM_IDLE_TIMEOUT_MS = '1800000'; API_TIMEOUT_MS = '1800000' }
$script:CcrLocalCodexIdleMs = 1800000
# No auto mode (v0.96): its classifier would run on the local model too
# (CLAUDE_CODE_AUTO_MODE_SERVER=0 keeps it off Anthropic's server), and it
# must read the whole conversation again for every command: on a long one
# it runs out of time and every command is blocked. Claude starts in accept
# edits instead (edits in the folder go through, commands are asked), even
# when a project asks for auto, and Shift+Tab skips auto. Added where
# missing, as the waits. Codex: approvals_reviewer=user on the command line
# (Get-CcrLocalArgs), so its auto review cannot take the model's place.
$script:CcrLocalClaudePerms = [ordered]@{ defaultMode = 'acceptEdits'; disableAutoMode = 'disable' }
function Get-CcrLocalCodexToml([string]$Url = $script:CcrOllamaUrl) {
    $where = if ($Url -eq $script:CcrOllamaUrl) { 'this PC' } else { $Url }
    @"
# ccr local account: everything goes to the Ollama server of $where.
# Written by ccr (-AddAccount -Local / -Ollama), checked before every start.
model_provider = "$script:CcrOllamaProvider"
check_for_update_on_startup = false
web_search = "disabled"

[features]
plugins = false
apps = false

# No usage metrics (ab.chatgpt.com), no feedback uploads, no tips fetched
# from GitHub at start.
[analytics]
enabled = false

[feedback]
enabled = false

[otel]
exporter = "none"
trace_exporter = "none"
metrics_exporter = "none"

[tui]
show_tooltips = false

[model_providers.$script:CcrOllamaProvider]
name = "Ollama ($where)"
base_url = "$Url/v1"
wire_api = "responses"
# Ollama may stay silent for minutes while it reads a long conversation.
stream_idle_timeout_ms = $script:CcrLocalCodexIdleMs
"@
}

# The CLAUDE.md files a local claude account skips (v0.111): the instructions
# of this PC's cloud claude accounts. Claude Code reads an account's CLAUDE.md
# as a project's .claude\CLAUDE.md whenever it runs below the folder that
# holds the account's dir (for a default account in OneDrive\.claude, in any
# folder under OneDrive). Those instructions are written for the cloud model,
# and a local model would read them again with every request, out of a far
# smaller context (in the case measured, 66K characters, ~14K tokens of a
# 100K window, half the room left between compactions). claudeMdExcludes in the
# account's settings.json skips them, and the account's rules\ with them.
# Claude matches the file's real path in its real case (claude 2.1.335), so
# each letter goes in as [xX] and the path matches however ccr.json spells
# it; a dir reached through a link is matched only as written.
function ConvertTo-CcrCaseFreeGlob([string]$Path) {
    -join ($Path.Replace('\', '/').TrimEnd('/').ToCharArray() | ForEach-Object {
            $lo = [char]::ToLowerInvariant($_); $up = [char]::ToUpperInvariant($_)
            if ($lo -cne $up) { "[$lo$up]" } elseif ('()[]{}!*?+@'.Contains($_)) { '?' } else { "$_" }
        })
}
function Get-CcrCloudClaudeMdGlobs {
    @(foreach ($r in @(Get-CcrRoots claude | Where-Object { -not $_.Local -and "$($_.Path)" })) {
            $full = [IO.Path]::GetFullPath("$($r.Path)")
            ConvertTo-CcrCaseFreeGlob (Join-Path $full 'CLAUDE.md')
            "$(ConvertTo-CcrCaseFreeGlob (Join-Path $full 'rules'))/**"
        }) | Select-Object -Unique
}

# Add the long waits above to a local account's files where they are missing,
# and in claude's env and permissions any key a newer ccr pins (an account
# made by an older one lacks it), and to its claudeMdExcludes the files above.
# A value already there is never changed, but for -AutoMode (a judge is ready
# for this start, v0.105): then disableAutoMode is taken out instead, and the
# next start without a judge puts it back. A file it cannot read or parse is
# left as it is (written back, it would lose what it holds); the check before
# a start reports it.
function Add-CcrLocalWaits([string]$Tool, [string]$Dir, [switch]$AutoMode) {
    if ($Tool -eq 'claude') {
        $sj = Join-Path $Dir 'settings.json'
        try { $cfg = Get-Content -LiteralPath $sj -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop } catch { return }
        if (-not $cfg) { return }
        $want = [ordered]@{}
        foreach ($m in $script:CcrLocalClaudeEnv, $script:CcrLocalClaudeWaitEnv) { foreach ($k in $m.Keys) { $want[$k] = $m[$k] } }
        $miss = @($want.Keys | Where-Object { -not $cfg.env.PSObject.Properties[$_] })
        if (-not $cfg.PSObject.Properties['permissions'] -or -not $cfg.permissions) { $cfg | Add-Member -NotePropertyName permissions -NotePropertyValue ([pscustomobject]@{}) -Force }
        $missPerm = @($script:CcrLocalClaudePerms.Keys | Where-Object { -not ($AutoMode -and $_ -eq 'disableAutoMode') -and -not $cfg.permissions.PSObject.Properties[$_] })
        $drop = [bool]($AutoMode -and $cfg.permissions.PSObject.Properties['disableAutoMode'])
        $haveMd = @(if ($cfg.PSObject.Properties['claudeMdExcludes'] -and $cfg.claudeMdExcludes) { $cfg.claudeMdExcludes })
        $missMd = @(Get-CcrCloudClaudeMdGlobs | Where-Object { $_ -cnotin $haveMd })
        if (-not $miss.Count -and -not $missPerm.Count -and -not $drop -and -not $missMd.Count) { return }
        foreach ($k in $miss) { $cfg.env | Add-Member -NotePropertyName $k -NotePropertyValue $want[$k] }
        foreach ($k in $missPerm) { $cfg.permissions | Add-Member -NotePropertyName $k -NotePropertyValue $script:CcrLocalClaudePerms[$k] }
        if ($drop) { $cfg.permissions.PSObject.Properties.Remove('disableAutoMode') }
        if ($missMd.Count) { $cfg | Add-Member -NotePropertyName claudeMdExcludes -NotePropertyValue ([object[]]@($haveMd + $missMd)) -Force }
        $cfg | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $sj -Encoding utf8NoBOM
        return
    }
    $ct = Join-Path $Dir 'config.toml'
    try { $t = Get-Content -LiteralPath $ct -Raw -ErrorAction Stop } catch { return }
    if (-not $t) { return }
    $prov = [regex]::Escape($script:CcrOllamaProvider)
    if ($t -match "(?ms)^\[model_providers\.$prov\][^\[]*?^\s*stream_idle_timeout_ms\s*=") { return }
    $t = ([regex]"(?m)^\[model_providers\.$prov\][ \t]*\r?\n").Replace($t, '$0' + "stream_idle_timeout_ms = $script:CcrLocalCodexIdleMs`n", 1)
    Set-Content -LiteralPath $ct -Value $t -NoNewline -Encoding utf8NoBOM
}

# Point a local account's dir at Ollama: claude's settings.json gets the env
# block and the denies merged in (other keys kept); codex's config.toml is
# written whole, the previous one kept as config.toml.bak-<date> when it did
# not point at Ollama. Plus the long waits where missing, and claude's
# first-start flag, as Add-CcrAccount. -Url: the Ollama it talks to (this
# PC's unless given). A file there that cannot be read, parsed or backed up
# stops it before anything is written.
function Set-CcrLocalPin([string]$Tool, [string]$Dir, [string]$Url = $script:CcrOllamaUrl) {
    New-Item -ItemType Directory -Path $Dir -Force | Out-Null
    if ($Tool -eq 'claude') {
        $sj = Join-Path $Dir 'settings.json'
        $cfg = if (Test-Path -LiteralPath $sj) {
            try { Get-Content -LiteralPath $sj -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
            catch { throw "ccr: cannot read $sj ($_) - fix or remove it first; nothing changed" }
        }
        else { [pscustomobject]@{} }
        if (-not $cfg) { $cfg = [pscustomobject]@{} }
        $envObj = if ($cfg.PSObject.Properties['env'] -and $cfg.env) { $cfg.env } else { [pscustomobject]@{} }
        foreach ($k in $script:CcrLocalClaudeEnv.Keys) { $envObj | Add-Member -NotePropertyName $k -NotePropertyValue $script:CcrLocalClaudeEnv[$k] -Force }
        $envObj.ANTHROPIC_BASE_URL = $Url
        $cfg | Add-Member -NotePropertyName env -NotePropertyValue $envObj -Force
        $perm = if ($cfg.PSObject.Properties['permissions'] -and $cfg.permissions) { $cfg.permissions } else { [pscustomobject]@{} }
        # v0.88 denied WebFetch too; since v0.89 it is allowed (asked like any tool).
        $deny = @(@(if ($perm.PSObject.Properties['deny']) { @($perm.deny) }) | Where-Object { $_ -ne 'WebFetch' }) + @('WebSearch') | Select-Object -Unique
        $perm | Add-Member -NotePropertyName deny -NotePropertyValue @($deny) -Force
        $cfg | Add-Member -NotePropertyName permissions -NotePropertyValue $perm -Force
        $cfg | Add-Member -NotePropertyName skipWebFetchPreflight -NotePropertyValue $true -Force
        $cfg | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $sj -Encoding utf8NoBOM
        $cj = Join-Path $Dir '.claude.json'
        if (-not (Test-Path -LiteralPath $cj)) { [ordered]@{ hasCompletedOnboarding = $true } | ConvertTo-Json | Set-Content -LiteralPath $cj -Encoding utf8NoBOM }
    }
    else {
        $ct = Join-Path $Dir 'config.toml'
        if ((Test-Path -LiteralPath $ct) -and (Get-CcrLocalPinProblem codex $Dir $Url)) {
            try { Copy-Item -LiteralPath $ct -Destination "$ct.bak-$(Get-Date -Format 'yyyy-MM-dd-HHmmss')" -ErrorAction Stop }
            catch { throw "ccr: cannot back up $ct ($_) - fix or remove it first; nothing changed" }
        }
        if (-not (Test-Path -LiteralPath $ct) -or (Get-CcrLocalPinProblem codex $Dir $Url)) {
            Set-Content -LiteralPath $ct -Value (Get-CcrLocalCodexToml $Url) -Encoding utf8NoBOM
        }
    }
    Add-CcrLocalWaits $Tool $Dir
}

# '' when a local account's dir still sends everything to its Ollama (-Url,
# this PC's unless given).
function Get-CcrLocalPinProblem([string]$Tool, [string]$Dir, [string]$Url = $script:CcrOllamaUrl) {
    if (Test-CcrSyncedPath $Dir) { return "its dir $Dir is inside a synced folder" }
    if ($Tool -eq 'claude') {
        $sj = Join-Path $Dir 'settings.json'
        try { $e = (Get-Content -LiteralPath $sj -Raw -ErrorAction Stop | ConvertFrom-Json).env } catch { return "no readable settings.json in $Dir" }
        if ("$($e.ANTHROPIC_BASE_URL)" -ne $Url -or "$($e.CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC)" -ne '1' -or "$($e.DISABLE_AUTOUPDATER)" -ne '1' -or
            (Get-Content -LiteralPath $sj -Raw | ConvertFrom-Json).skipWebFetchPreflight -ne $true) { return "settings.json in $Dir no longer keeps claude on Ollama only" }
        return ''
    }
    $t = try { Get-Content -LiteralPath (Join-Path $Dir 'config.toml') -Raw -ErrorAction Stop } catch { '' }
    $prov = [regex]::Escape($script:CcrOllamaProvider)
    if ($t -notmatch "(?m)^\s*model_provider\s*=\s*`"$prov`"" -or $t -notmatch "(?ms)^\[model_providers\.$prov\][^\[]*?^\s*base_url\s*=\s*`"$([regex]::Escape($Url))/v1/?`"" -or
        $t -notmatch '(?ms)^\[otel\][^\[]*?^\s*metrics_exporter\s*=\s*"none"' -or $t -notmatch '(?ms)^\[analytics\][^\[]*?^\s*enabled\s*=\s*false') {
        return "config.toml in $Dir no longer keeps codex on Ollama only"
    }
    ''
}

# '' when a conversation of a local account may start now with this model,
# else the reason and the fix. Model '' checks everything but the model.
# -Refresh asks Ollama again instead of using what it said earlier this run.
# An account whose dir is not on this PC yet (ccr.json comes from another
# one), or no longer points at Ollama, is set up right here - what its fix,
# -AddAccount <label> -Local, would do - except under -WhatIf.
function Get-CcrLocalProblem([string]$Tool, [object]$Root, [string]$Model, [switch]$Refresh) {
    $r = Get-CcrLocalProblemNow $Tool $Root $Model -Refresh:$Refresh
    # Every check goes into the debug log (v0.104): what, and the answer.
    $url = if ("$($Root.OllamaUrl)") { "$($Root.OllamaUrl)" } else { $script:CcrOllamaUrl }
    Write-CcrLog local check @{ tool = $Tool; acct = "$($Root.Label)"; url = $url; model = $Model; result = $(if ($r) { $r } else { 'ok' }) }
    $r
}

function Get-CcrLocalProblemNow([string]$Tool, [object]$Root, [string]$Model, [switch]$Refresh) {
    $fix = Get-CcrLocalFix $Tool $Root
    $url = if ("$($Root.OllamaUrl)") { "$($Root.OllamaUrl)" } else { $script:CcrOllamaUrl }
    $here = $url -eq $script:CcrOllamaUrl
    if (Test-CcrSyncedPath $Root.Path) { return "ccr: the local $Tool account '$($Root.Label)' has its dir in a synced folder ($($Root.Path)) - a local account's dir must stay on this PC: change it in $($script:CcrConfigPath)" }
    $missing = -not (Test-Path -LiteralPath $Root.Path -PathType Container)
    $pin = if ($missing) { '' } else { Get-CcrLocalPinProblem $Tool $Root.Path $url }
    if (($missing -or $pin) -and -not $WhatIfPreference) {
        Write-CcrLog local repair @{ tool = $Tool; acct = "$($Root.Label)"; why = $(if ($missing) { "$($Root.Path) missing" } else { $pin }) }
        try { Set-CcrLocalPin $Tool $Root.Path $url }
        catch { Write-CcrLog local repair-failed @{ tool = $Tool; acct = "$($Root.Label)" } -Err $_; return "$($_.Exception.Message)" }
        $missing = -not (Test-Path -LiteralPath $Root.Path -PathType Container)
        $pin = if ($missing) { '' } else { Get-CcrLocalPinProblem $Tool $Root.Path $url }
    }
    if ($missing) { return "ccr: the local $Tool account '$($Root.Label)' is not on this PC - $($Root.Path) does not exist. Fix: $fix" }
    if ($pin) { return "ccr: local $Tool account '$($Root.Label)': $pin. Fix: $fix (points it at Ollama again)" }
    $st = Get-CcrOllamaState $url -Refresh:$Refresh
    if (-not $st.Answers) {
        if ($here) { return "ccr: Ollama does not answer on $url - start Ollama, then try again." }
        return "ccr: Ollama does not answer on $url ('$($Root.Label)') - is that computer on, with Ollama running, and on this network?"
    }
    if ($st.Cloud) { return "ccr: $($st.Cloud)" }
    if (-not $Model) { return '' }
    $where = if ($here) { "this PC's Ollama" } else { "the Ollama of '$($Root.Label)' ($url)" }
    if (Test-CcrCloudModel $Model) { return "ccr: '$Model' is an Ollama cloud model - a local account only runs models on its own Ollama." }
    if ($Model -notin $st.Models) { return "ccr: the model '$Model' is not installed in $where - ollama pull $Model there, or Shift+Enter (Ctrl+E) picks another one." }
    ''
}

# A local account's tool starts with these flags. Claude: the account's
# settings.json again as --settings (above a project's own settings), and the
# model. Codex: Ollama as provider on the command line (above any
# config.toml), the model, plugins, apps and web search off, and approvals
# asked of the user, never of codex's auto review (it would run on the local
# model, as claude's auto mode).
function Get-CcrLocalArgs([string]$Tool, [string]$RootPath, [string]$Model, [string]$Url = $script:CcrOllamaUrl) {
    if ($Tool -eq 'claude') { return @('--settings', (Join-Path $RootPath 'settings.json'), '--model', $Model) }
    $p = $script:CcrOllamaProvider
    @('-m', $Model, '-c', "model_provider=$p", '-c', "model_providers.$p.base_url=$Url/v1", '-c', 'web_search=disabled', '-c', 'approvals_reviewer=user', '--disable', 'plugins', '--disable', 'apps')
}

# ...and with this environment besides the account's dir: claude's model
# tiers all set to the model, so subagents and its small background calls run
# it too (Ollama has nothing else to answer them with). With a judge ready
# (Initialize-CcrLocalJudge), auto mode's classifier runs on the judge; with
# the model's context known (Get-CcrLocalWindow), claude summarizes the
# conversation before it outgrows that context.
function Get-CcrLocalEnv([string]$Tool, [string]$Model, [string]$Judge = '', [int]$Window = 0) {
    $e = [ordered]@{}
    if ($Tool -eq 'claude') {
        foreach ($k in 'ANTHROPIC_DEFAULT_OPUS_MODEL', 'ANTHROPIC_DEFAULT_SONNET_MODEL', 'ANTHROPIC_DEFAULT_HAIKU_MODEL', 'CLAUDE_CODE_SUBAGENT_MODEL') { $e[$k] = $Model }
        if ($Judge) { $e['CLAUDE_CODE_AUTO_MODE_MODEL'] = $Judge }
        if ($Window -gt 0) { $e['CLAUDE_CODE_AUTO_COMPACT_WINDOW'] = "$Window" }
    }
    $e
}

# Claude Code does not know a local model's context: it assumes a window of
# 1M tokens ("doesn't recognize the model ... assumes a context window of 1m
# tokens", claude 2.1.335) and so never summarizes the conversation in time,
# while Ollama, past the context it gives the model, drops the start of the
# conversation without a word. Before a start ccr reads that context from the
# Ollama - the one the model is loaded with, so ccr loads it first, as the
# start would anyway - and gives it to claude as CLAUDE_CODE_AUTO_COMPACT_WINDOW
# (v0.109). Claude takes nothing under 100K there (a smaller value counts as
# 100K): a smaller context gets a yellow line, and the window stays at 100K.
# Once per run per Ollama and model. 0 = unknown: claude keeps its own guess.
$script:CcrCompactMin = 100000
$script:CcrLocalWindows = @{}
function Get-CcrLocalWindow([string]$Tool, [object]$Root, [string]$Model) {
    if ($Tool -ne 'claude' -or -not $Root -or -not $Root.Local -or -not $Model) { return 0 }
    $url = if ("$($Root.OllamaUrl)") { "$($Root.OllamaUrl)" } else { $script:CcrOllamaUrl }
    $full = Get-CcrOllamaFullName $Model
    $key = "$url|$full"
    if ($script:CcrLocalWindows.ContainsKey($key)) { return $script:CcrLocalWindows[$key] }
    if ($WhatIfPreference) {
        Write-Host "WhatIf: would load $Model into Ollama on $(Get-CcrOllamaPlace $url), read the context it got and give that to claude as its compaction window."
        return 0
    }
    $find = { @((Invoke-CcrOllama $url '/api/ps' $null 10).models | Where-Object { $_ -and (Get-CcrOllamaFullName "$($_.name)") -eq $full })[0] }
    $ctx = 0
    try {
        $m = & $find
        if (-not $m) {
            Write-Host "ccr: loading $Model into Ollama to read its context..." -ForegroundColor DarkGray
            $null = Invoke-CcrOllama $url '/api/generate' @{ model = $Model } 900
            $m = & $find
        }
        if ($m) { $ctx = [int]$m.context_length }
    }
    catch { Write-CcrLog local window-failed @{ acct = "$($Root.Label)"; model = $Model } -Err $_ }
    $win = if ($ctx -ge $script:CcrCompactMin) { $ctx } elseif ($ctx -gt 0) { $script:CcrCompactMin } else { 0 }
    Write-CcrLog local window @{ acct = "$($Root.Label)"; model = $Model; ctx = $ctx; window = $win }
    if ($ctx -gt 0 -and $ctx -lt $script:CcrCompactMin) {
        $k = [Math]::Round($ctx / 1024)
        Write-Host "ccr: Ollama on $(Get-CcrOllamaPlace $url) gives $Model a context of ${k}K, and claude summarizes the conversation no earlier than 100K: past ${k}K Ollama drops its start without a word. Give the model at least 100K there (OLLAMA_CONTEXT_LENGTH, or the model's num_ctx)." -ForegroundColor Yellow
        Start-Sleep -Seconds 3
    }
    $script:CcrLocalWindows[$key] = $win
    $win
}

# Auto mode in a local claude account (v0.105): its classifier runs on a
# second, smaller model of the same Ollama - the judge - never on the
# conversation's model, which is too slow for it (v0.96, above). ccr.json
# "claudeLocalJudges": { "<label>": "<model>" } names the model a judge is
# made from (Ctrl+S). Before a start ccr makes the judge (Update-CcrJudge),
# loads the conversation's model and then the judge into that Ollama, and
# checks that both stayed loaded; only then does the start get auto mode:
# CLAUDE_CODE_AUTO_MODE_MODEL in its environment, disableAutoMode taken out
# of settings.json. It still starts in accept edits; auto is one Shift+Tab
# away. Anything wrong: a yellow line, and the start goes on without auto
# mode, as before. Codex: not done yet (whether its auto review can run on a
# model of its own is not researched; it keeps approvals_reviewer=user).
# What was measured: docs/local-auto-mode.md.
$script:CcrJudgeCtx = 65536
$script:CcrJudgeTag = 'ccr-judge'
# Parsers that serve the same weights without thinking. Ollama turns thinking
# on when a request says nothing and the model's parser can think, and Claude
# Code says nothing to a model it does not know: a thinking judge thinks
# before every verdict, and the first stage, meant for a one-word answer,
# has 60 s. Claude Code sends no temperature either (seen through a proxy,
# claude 2.1.335), so the judge would sample at the model's own (Gemma: 1)
# and give one command different verdicts from one time to the next - a
# dangerous one allowed once in a while. The judge is made with temperature
# 0 (v0.107).
$script:CcrJudgeNoThink = @{ gemma4 = 'gemma4-no-thinking' }
$script:CcrJudgeText = "Auto mode for this local claude account. Its classifier runs on a second, smaller model of the same Ollama - the judge - never on the conversation's model, which is too slow for it. Before every start ccr makes the judge from the model chosen here (<model>-ccr-judge: 64K context, all its layers on the GPU, temperature 0, thinking off where Ollama allows it), loads the conversation's model and then the judge, and allows auto mode only when both stay loaded. It still starts in accept edits: auto is one Shift+Tab away. The first check of a session reads the classifier's rules cold: on a laptop GPU about 22 s with gemma4:e4b, 45 s with gemma4:26b (claude allows 60). A judge is a convenience, not a guarantee: leave it off for work under an NDA."

function Get-CcrLocalJudgeBase([string]$Label) {
    $cfg = Get-CcrConfig
    $j = if ($cfg -and $cfg.PSObject.Properties['claudeLocalJudges']) { $cfg.claudeLocalJudges }
    if ($j -and $j.PSObject.Properties[$Label]) { "$($j.$Label)".Trim() } else { '' }
}

# Into ccr.json; '' takes the account's judge out.
function Set-CcrLocalJudgeBase([string]$Label, [string]$Model) {
    $cfg = Get-CcrConfig
    if (-not $cfg) { $cfg = [pscustomobject]@{} }
    $j = if ($cfg.PSObject.Properties['claudeLocalJudges'] -and $cfg.claudeLocalJudges) { $cfg.claudeLocalJudges } else { [pscustomobject]@{} }
    if ($Model) { $j | Add-Member -NotePropertyName $Label -NotePropertyValue $Model -Force }
    elseif ($j.PSObject.Properties[$Label]) { $j.PSObject.Properties.Remove($Label) }
    $cfg | Add-Member -NotePropertyName claudeLocalJudges -NotePropertyValue $j -Force
    Save-CcrConfig $cfg
}

# The judge made from a model: the last part of its name, its tag and
# -ccr-judge, lowercase (gemma4:26b -> gemma4:26b-ccr-judge).
function Get-CcrJudgeName([string]$Base) {
    $name, $tag = $Base -split ':', 2
    $name = @($name -split '/')[-1]
    "${name}:$(if ($tag) { $tag } else { 'latest' })-$($script:CcrJudgeTag)".ToLowerInvariant()
}

function Test-CcrJudgeName([string]$Name) { $Name -match "-$([regex]::Escape($script:CcrJudgeTag))$" }

# A model name with its tag (Ollama's names: lfm2.5 is lfm2.5:latest).
function Get-CcrOllamaFullName([string]$Name) { if ($Name -match ':') { $Name } else { "${Name}:latest" } }

# One request to an Ollama, never through a proxy; a body goes as UTF-8 JSON.
function Invoke-CcrOllama([string]$Url, [string]$Path, $Body = $null, [int]$TimeoutSec = 10) {
    if ($null -eq $Body) { return Invoke-RestMethod -Uri "$Url$Path" -TimeoutSec $TimeoutSec -NoProxy }
    $json = $Body | ConvertTo-Json -Depth 10 -Compress
    Invoke-RestMethod -Uri "$Url$Path" -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($json)) -ContentType 'application/json' -TimeoutSec $TimeoutSec -NoProxy
}

# Make the judge from its model in the Ollama at $Url, unless it is made that
# way already: a context of $CcrJudgeCtx, num_gpu = the model's layer count,
# temperature 0, and the no-thinking parser where there is one. A judge an
# older ccr made (no temperature) is made again. num_gpu: on an integrated
# GPU (Strix Halo) Ollama 0.40 refuses a second model larger than the host's
# free RAM and unloads the first, though the GPU's memory is set apart from
# that RAM (ollama/ollama#16719); an explicit num_gpu below the layer count
# + 1 skips that check, and only the output layer runs on the CPU.
function Update-CcrJudge([string]$Url, [string]$Base, [string]$Judge) {
    $r = [pscustomobject]@{ Why = ''; Thinks = $false; Made = $false; Parser = ''; Layers = 0 }
    try { $b = Invoke-CcrOllama $Url '/api/show' @{ model = $Base } 15 }
    catch { $r.Why = "Ollama does not describe the judge's model '$Base' ($("$($_.Exception.Message)".Trim()))"; return $r }
    $arch = "$($b.model_info.'general.architecture')"
    if ($arch -and $b.model_info.PSObject.Properties["$arch.block_count"]) { $r.Layers = [int]$b.model_info."$arch.block_count" }
    if ($r.Layers -le 0) { $r.Why = "Ollama does not say how many layers '$Base' has"; return $r }
    $r.Parser = if ($script:CcrJudgeNoThink.ContainsKey("$($b.parser)")) { $script:CcrJudgeNoThink["$($b.parser)"] } else { "$($b.parser)" }
    $have = $null
    try { $have = Invoke-CcrOllama $Url '/api/show' @{ model = $Judge } 15 } catch { }
    $p = if ($have) { "$($have.parameters)" } else { '' }
    if (-not $have -or "$($have.parser)" -ne $r.Parser -or $p -notmatch "(?m)^num_ctx\s+$($script:CcrJudgeCtx)\s*$" -or $p -notmatch "(?m)^num_gpu\s+$($r.Layers)\s*$" -or $p -notmatch '(?m)^temperature\s+0\s*$') {
        $body = [ordered]@{ model = $Judge; from = $Base; parameters = [ordered]@{ num_ctx = $script:CcrJudgeCtx; num_gpu = $r.Layers; temperature = 0 }; stream = $false }
        if ($r.Parser) { $body.parser = $r.Parser }
        try { $null = Invoke-CcrOllama $Url '/api/create' $body 300 }
        catch { $r.Why = "Ollama could not make the judge $Judge from '$Base' ($("$($_.Exception.Message)".Trim()))"; return $r }
        $r.Made = $true
        try { $have = Invoke-CcrOllama $Url '/api/show' @{ model = $Judge } 15 } catch { $have = $null }
    }
    # Thinks: its parser can think and nothing says it starts off.
    $r.Thinks = [bool]($have -and @($have.capabilities) -contains 'thinking' -and -not ($have.thinking -and $have.thinking.default -eq $false))
    $r
}

# Before a start of a local claude account with this model: the judge's name
# when the start may have auto mode, '' when not (why: in yellow and in the
# log). Once per run per Ollama, model and judge (several rows of one
# account). -WhatIf: checks what it can without changing Ollama.
$script:CcrJudgeReady = @{}
function Initialize-CcrLocalJudge([string]$Tool, [object]$Root, [string]$Model) {
    if ($Tool -ne 'claude' -or -not $Root -or -not $Root.Local -or -not $Model) { return '' }
    $base = Get-CcrLocalJudgeBase $Root.Label
    if (-not $base) { return '' }
    $url = if ("$($Root.OllamaUrl)") { "$($Root.OllamaUrl)" } else { $script:CcrOllamaUrl }
    $judge = Get-CcrJudgeName $base
    $key = "$url|$Model|$judge"
    if ($script:CcrJudgeReady.ContainsKey($key)) { return $script:CcrJudgeReady[$key] }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $models = @((Get-CcrOllamaState $url).Models | ForEach-Object { Get-CcrOllamaFullName $_ })
    $why = if (Test-CcrCloudModel $base) { "the judge's model '$base' is an Ollama cloud model" }
    elseif ((Get-CcrOllamaFullName $base) -notin $models) { "the judge's model '$base' is not installed in Ollama on $(Get-CcrOllamaPlace $url) - ollama pull $base there, or Ctrl+S picks another one" }
    elseif ((Get-CcrOllamaFullName $base) -eq (Get-CcrOllamaFullName $Model)) { "the judge's model '$base' is the conversation's model too - Ctrl+S picks a smaller one" }
    else { '' }
    $thinks = $false
    if (-not $why -and $WhatIfPreference) {
        Write-Host "WhatIf: would make the judge $judge from $base, load $Model and then $judge into Ollama on $(Get-CcrOllamaPlace $url), and allow auto mode."
    }
    elseif (-not $why) {
        $u = Update-CcrJudge $url $base $judge
        $why = $u.Why; $thinks = $u.Thinks
        if ($u.Made) { Write-CcrLog local judge-made @{ acct = "$($Root.Label)"; base = $base; judge = $judge; parser = $u.Parser; layers = $u.Layers } }
        if (-not $why) {
            # The conversation's model first: loaded after the judge, Ollama's
            # check above would unload the judge to make room.
            Write-Host "ccr: loading $Model, then the judge $judge, into Ollama for auto mode..." -ForegroundColor DarkGray
            foreach ($m in $Model, $judge) {
                try { $null = Invoke-CcrOllama $url '/api/generate' @{ model = $m } 900 }
                catch { $why = "Ollama could not load $m ($("$($_.Exception.Message)".Trim()))"; break }
            }
        }
        if (-not $why) {
            $loaded = @()
            try { $loaded = @((Invoke-CcrOllama $url '/api/ps' $null 10).models | Where-Object { $_ } | ForEach-Object { Get-CcrOllamaFullName "$($_.name)" }) }
            catch { Write-CcrLog local judge-ps-failed @{ acct = "$($Root.Label)" } -Err $_ }
            $gone = @($Model, $judge | Where-Object { (Get-CcrOllamaFullName $_) -notin $loaded })
            if ($gone.Count) { $why = "$($gone -join ' and ') did not stay loaded next to the other model - they do not fit together in that Ollama" }
        }
    }
    $res = if ($why) { '' } else { $judge }
    Write-CcrLog local judge @{ tool = $Tool; acct = "$($Root.Label)"; model = $Model; judge = $judge; thinks = $thinks; result = $(if ($why) { $why } else { 'ok' }); s = [Math]::Round($clock.Elapsed.TotalSeconds, 1); dry = [bool]$WhatIfPreference }
    if ($why) {
        Write-Host "ccr: no auto mode this time - $why." -ForegroundColor Yellow
        if (-not $WhatIfPreference) { Start-Sleep -Seconds 3 }
    }
    elseif ($thinks) { Write-Host "ccr: the judge $judge thinks before it answers (Ollama has no switch for it here): every check takes the classifier's slower second stage." -ForegroundColor Yellow }
    $script:CcrJudgeReady[$key] = $res
    $res
}

# The model a conversation last ran with, from its transcript's tail: the
# last assistant message (claude) or turn context (codex). '' when unknown.
# Claude also records every request it sends (an api-request line, its
# params' model first; 2.1.3xx), so a conversation whose every request
# failed - no answer to take the model from - still names its model; only
# the main thread's requests count, a subagent's or a title's could use
# another model.
function Get-CcrSessionModel([object]$Session) {
    if ($Session.Tool -notin 'claude', 'codex') { return '' }   # local accounts only: never agy
    $files = @($Session.Source) + @(if ($Session.PSObject.Properties['Parts']) { @($Session.Parts) }) | Where-Object { $_ } | Select-Object -Unique
    $best = ''; $bestTs = ''
    foreach ($f in $files) {
        try { $text = Read-CcrFileWindow -Path $f -Bytes 2MB -From Tail } catch { continue }
        $lines = $text -split "`n"
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            $l = $lines[$i]
            $ok = if ($Session.Tool -eq 'claude') {
                $l.Contains('"type":"assistant"') -or ($l.Contains('"type":"api-request"') -and ($l.Contains('"querySource":"repl_main_thread"') -or -not $l.Contains('"querySource"')))
            }
            else { $l.Contains('"turn_context"') }
            if (-not $ok) { continue }
            $m = [regex]::Match($l, '"model":"([^"]+)"')
            if (-not $m.Success -or $m.Groups[1].Value -eq '<synthetic>') { continue }
            $ts = [regex]::Match($l, '"timestamp":"([^"]+)"').Groups[1].Value
            if (-not $best -or $ts -gt $bestTs) { $best = $m.Groups[1].Value; $bestTs = $ts }
            break
        }
    }
    $best
}

# The model a new conversation of this local account offers first: the last
# one picked there on this PC (ccr.state.json, never synced).
function Get-CcrLocalLastModel([string]$Tool, [string]$Label) {
    $st = (Get-CcrState)['localModels']
    if ($st -is [System.Collections.IDictionary]) { "$($st["$Tool|$Label"])" } else { '' }
}
function Set-CcrLocalLastModel([string]$Tool, [string]$Label, [string]$Model) {
    if ($Model -and -not $WhatIfPreference) { Set-CcrChannelState 'localModels' @{ "$Tool|$Label" = $Model } }
}

# Register a local account (Ollama only) for one tool or both: a dir per
# machine outside any synced folder (Get-CcrLocalDirSpec), pointed at Ollama,
# recorded under claudeLocalRoots / codexLocalRoots. No login. Run again on a
# known label it creates the dir on this PC, or points it at Ollama again.
# -Url: the Ollama of another computer (http://192.168.0.40:11434), recorded
# under claudeOllamaRoots / codexOllamaRoots with the dir; given again on a
# known label it changes the address, left out it keeps the one recorded.
function Add-CcrLocalAccount {
    param(
        [Parameter(Mandatory)][string]$Label,
        [ValidateSet('claude', 'codex', 'all')][string]$Tool = 'all',
        [string]$Url = ''
    )
    if ($Label -notmatch '^[A-Za-z0-9_-]{1,12}$') { throw "ccr: account label must be 1-12 letters/digits/_/- (got '$Label')" }
    if ($Label -eq $script:CcrDefaultLabel) { throw "ccr: '$Label' is the label of the dirs in use today - pick another one" }
    $Url = $Url.Trim().TrimEnd('/')
    if ($Url -and $Url -notmatch '^https?://[^/\s]+$') { throw "ccr: an Ollama address looks like http://192.168.0.40:11434 (got '$Url')" }
    if ($Url -eq $script:CcrOllamaUrl) { $Url = '' }   # this PC's: a plain local account
    $tools = if ($Tool -eq 'all') { @('claude', 'codex') } else { @($Tool) }
    foreach ($t in $tools) {
        if (@(Get-CcrRoots -Tool $t | Where-Object { $_.Label -eq $Label -and -not $_.Local }).Count) { throw "ccr: '$Label' is already an ordinary $t account - pick another label" }
    }
    $cfg = Enable-CcrMultiAccount
    $urls = @()
    foreach ($t in $tools) {
        $lkey = "${t}LocalRoots"; $okey = "${t}OllamaRoots"
        $inLocal = if ($cfg.PSObject.Properties[$lkey] -and $cfg.$lkey) { $cfg.$lkey.PSObject.Properties[$Label] }
        $inOllama = if ($cfg.PSObject.Properties[$okey] -and $cfg.$okey) { $cfg.$okey.PSObject.Properties[$Label] }
        if ($Url -and $inLocal) { throw "ccr: '$Label' is a local $t account on this PC's Ollama - pick another label for $Url" }
        $u = if ($Url) { $Url } elseif ($inOllama) { "$($inOllama.Value.url)".TrimEnd('/') } else { '' }
        if (-not $u) {
            if (-not $cfg.PSObject.Properties[$lkey] -or -not $cfg.$lkey) { $cfg | Add-Member -NotePropertyName $lkey -NotePropertyValue ([pscustomobject]@{}) -Force }
            $spec = if ($inLocal) { [string]$inLocal.Value } else { Get-CcrLocalDirSpec $Label $t }
            $dir = Expand-CcrPath $spec
            if (Test-CcrSyncedPath $dir) { throw "ccr: $dir is inside a synced folder - a local account's dir must stay on this PC" }
            Set-CcrLocalPin $t $dir
            if (-not $inLocal) {
                $cfg.$lkey | Add-Member -NotePropertyName $Label -NotePropertyValue $spec
                Save-CcrConfig $cfg
            }
            $urls += $script:CcrOllamaUrl
            Write-Host "ccr: local $t account '$Label' -> $dir  - Ollama on this PC only, no login" -ForegroundColor Green
            continue
        }
        $spec = if ($inOllama -and "$($inOllama.Value.dir)") { "$($inOllama.Value.dir)" } else { Get-CcrLocalDirSpec $Label $t }
        $dir = Expand-CcrPath $spec
        if (Test-CcrSyncedPath $dir) { throw "ccr: $dir is inside a synced folder - a local account's dir must stay on this PC" }
        Set-CcrLocalPin $t $dir $u
        if (-not $inOllama -or "$($inOllama.Value.url)".TrimEnd('/') -ne $u) {
            if (-not $cfg.PSObject.Properties[$okey] -or -not $cfg.$okey) { $cfg | Add-Member -NotePropertyName $okey -NotePropertyValue ([pscustomobject]@{}) -Force }
            $cfg.$okey | Add-Member -NotePropertyName $Label -NotePropertyValue ([pscustomobject][ordered]@{ dir = $spec; url = $u }) -Force
            Save-CcrConfig $cfg
        }
        $urls += $u
        Write-Host "ccr: local $t account '$Label' -> $dir  - Ollama at $(Get-CcrOllamaPlace $u), no login" -ForegroundColor Green
        if ((Get-CcrOllamaReachRank $u) -ge 2) { Write-Warning "ccr: $u is not on this PC or its local network - the conversations of '$Label' will travel over the internet." }
    }
    foreach ($u in @($urls | Select-Object -Unique)) {
        $st = Get-CcrOllamaState $u -Refresh
        $at = if ($u -eq $script:CcrOllamaUrl) { '' } else { " at $u" }
        if (-not $st.Answers) { Write-Warning "ccr: Ollama does not answer on $u yet - start it before using the account." }
        elseif ($st.Cloud) { Write-Warning "ccr: $($st.Cloud)" }
        elseif (-not $st.Models.Count) { Write-Warning "ccr: Ollama$at has no local model yet - ollama pull <model>" }
        else { Write-Host "ccr: models it can use$at`: $($st.Models -join ', ')" }
    }
}

# --- account management (ccr -Accounts / -AddAccount / -RemoveAccount) -------

# Who is logged in inside a config dir, without touching the live default
# dir: run the tool's own status command with the dir selected. The tool
# runs in a job so a status check that hangs on the network cannot hang
# ccr: after 60 s the answer is '(no answer in 60s)'.
function Get-CcrLoginIdentity {
    param([Parameter(Mandatory)][ValidateSet('claude', 'codex')][string]$Tool, [Parameter(Mandatory)][string]$RootPath)
    if (-not (Test-Path -LiteralPath $RootPath)) { return 'not on this PC' }
    $job = Start-Job -ScriptBlock {
        param($Tool, $RootPath)
        if ($Tool -eq 'claude') {
            $env:CLAUDE_CONFIG_DIR = $RootPath
            & claude auth status --json 2>$null | Out-String
        }
        else {
            # codex writes its status line to stderr.
            $env:CODEX_HOME = $RootPath
            & codex login status 2>&1 | ForEach-Object { "$_" }
        }
    } -ArgumentList $Tool, $RootPath
    try {
        if (-not (Wait-Job $job -Timeout 60)) { return '(no answer in 60s)' }
        $out = @(Receive-Job $job -ErrorAction SilentlyContinue | ForEach-Object { "$_" })
        if ($Tool -eq 'claude') {
            try { $j = ($out -join "`n") | ConvertFrom-Json } catch { return '(unknown)' }
            if (-not $j.loggedIn) { return 'not logged in' }
            $who = if ($j.email) { $j.email } else { $j.authMethod }
            if ($j.subscriptionType) { "$who ($($j.subscriptionType))" } else { "$who" }
        }
        else {
            $line = @($out | Where-Object { $_.Trim() -and $_ -notmatch '^WARNING' })
            if ($line.Count) { "$($line[0])".Trim() }
            elseif (Test-Path -LiteralPath (Join-Path $RootPath 'auth.json')) { 'logged in (auth.json present)' }
            else { 'not logged in' }
        }
    }
    catch { '(unknown)' }
    finally { Remove-Job $job -Force -ErrorAction SilentlyContinue }
}

# The logged-in email of a config dir, read from the files the tools keep
# there - no process spawned, so it is cheap enough for every picker start.
# Claude: .claude.json oauthAccount.emailAddress. Codex: the email claim of
# the OpenID token in auth.json (its payload is plain base64url JSON).
# '' when there is no login there.
function Get-CcrQuickIdentity {
    param([Parameter(Mandatory)][ValidateSet('claude', 'codex')][string]$Tool, [Parameter(Mandatory)][string]$RootPath)
    try {
        if ($Tool -eq 'claude') {
            $f = Join-Path $RootPath '.claude.json'
            if (-not (Test-Path -LiteralPath $f)) { return '' }
            return "$((Get-Content -LiteralPath $f -Raw -ErrorAction Stop | ConvertFrom-Json).oauthAccount.emailAddress)"
        }
        $f = Join-Path $RootPath 'auth.json'
        if (-not (Test-Path -LiteralPath $f)) { return '' }
        $jwt = "$((Get-Content -LiteralPath $f -Raw -ErrorAction Stop | ConvertFrom-Json).tokens.id_token)"
        if (-not $jwt) { return '' }
        $b = $jwt.Split('.')[1].Replace('-', '+').Replace('_', '/')
        $b += '=' * ((4 - $b.Length % 4) % 4)
        return "$(([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b)) | ConvertFrom-Json).email)"
    }
    catch { '' }
}

# The login shown next to a dir everywhere in the picker: the email from
# the dir's own files, else why there is none.
function Get-CcrWhoAt([string]$Tool, [string]$RootPath) {
    $q = Get-CcrQuickIdentity -Tool $Tool -RootPath $RootPath
    if ($q) { $q } elseif (-not (Test-Path -LiteralPath $RootPath)) { 'not on this PC' }
    elseif (($lr = @(Get-CcrRoots -Tool $Tool | Where-Object { $_.Local -and $_.Path -eq $RootPath })[0])) { "Ollama on $(Get-CcrOllamaPlace $lr.OllamaUrl) (local)" }
    else { 'not logged in' }
}

function Show-CcrAccounts {
    $cfg = Get-CcrConfig
    if (-not $cfg -or (-not $cfg.claudeRoots -and -not $cfg.codexRoots)) {
        Write-Host "ccr: no accounts configured (single default config dirs). Add one with: ccr -AddAccount <label>"
        Write-Host "  config file: $($script:CcrConfigPath)"
        return
    }
    Write-Host "accounts in $($script:CcrConfigPath)  (default: $($cfg.defaultRoot))"
    foreach ($tool in 'claude', 'codex') {
        $roots = @(Get-CcrRoots -Tool $tool)
        if ($roots.Count -eq 1 -and -not $roots[0].Label) { Write-Host "  ${tool}: single default dir $($roots[0].Path)"; continue }
        foreach ($r in $roots) {
            $who = Get-CcrWhoAt $tool $r.Path
            if (-not $r.Local) { $who = Get-CcrLoginIdentity -Tool $tool -RootPath $r.Path }
            Write-Host ("  {0,-6} {1,-12} {2,-45} {3}" -f $tool, $r.Label, (Format-CcrCwd $r.Path 45), $who)
        }
    }
}

# Write ccr.json back. Only the keys ccr owns are touched.
# A dir under the home folder written as "~\...": ccr.json then travels
# between PCs (a synced script dir) as long as the dirs sit at the same
# place under each home. Get-CcrRoots expands "~" back per machine.
function ConvertTo-CcrPortablePath([string]$P) {
    if ($P -and $HOME -and $P.StartsWith($HOME, [StringComparison]::OrdinalIgnoreCase) -and ($P.Length -eq $HOME.Length -or $P[$HOME.Length] -in '\', '/')) {
        '~' + $P.Substring($HOME.Length)
    }
    else { $P }
}

function Save-CcrConfig([object]$Config) {
    if (-not $script:CcrConfigPath) { throw 'ccr: no config path (load the script from a file, or set $env:CCR_CONFIG)' }
    # A file that exists but does not parse is never overwritten: it may
    # hold accounts the user can recover by fixing a stray character.
    if (Test-Path -LiteralPath $script:CcrConfigPath) {
        try { $null = Get-Content -LiteralPath $script:CcrConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json }
        catch { throw "ccr: $($script:CcrConfigPath) exists but cannot be parsed ($_) - fix or remove it first; nothing overwritten" }
    }
    foreach ($key in 'claudeRoots', 'codexRoots') {
        $map = $Config.PSObject.Properties[$key]
        if ($map -and $map.Value) { foreach ($p in @($map.Value.PSObject.Properties)) { $p.Value = ConvertTo-CcrPortablePath ([string]$p.Value) } }
    }
    $Config | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $script:CcrConfigPath -Encoding utf8NoBOM
}

# =============================================================================
#  settings (Ctrl+S, ccr -Settings) and the debug log (v0.104)
# =============================================================================

# The settings page is built from this table, and ccr.py has the same one
# (SETTINGS). Key = the ccr.json key, so a setting goes wherever ccr.json
# goes (a synced folder: every PC that syncs it). Type: bool only, for now.
$script:CcrSettings = @(
    [pscustomobject]@{
        Key = 'debugLog'; Name = 'Debug log'; Type = 'bool'; Default = $false
        Text = 'ccr writes down what it does, one line each, to find out later what went wrong: the start, the lists it reads, the checks and repairs of the local accounts, the commands it runs, installs, updates, deletes, moves and the errors it goes on after. Never the text of a conversation, and for a local account (Ollama) not even its title, folder or command.'
    }
)

# The debug log: on while ccr.json "debugLog" is true (Ctrl+S), or for one
# run with CCR_DEBUG=1. One file per PC and day in logs next to ccr.json -
# it syncs where ccr.json syncs, and two PCs never write the same file -
# kept $CcrLogDays days. Off, nothing is written. One JSON object per line:
# t, pid, v, ed (ps / py), area, ev, then the details; err and at for an
# error ccr went on after. ccr.py writes the same lines.
$script:CcrLogDays = 14
$script:CcrLogPath = $null

function Get-CcrSetting([string]$Key) {
    $def = @($script:CcrSettings | Where-Object Key -eq $Key)[0]
    $cfg = Get-CcrConfig
    if ($cfg -and $cfg.PSObject.Properties[$Key] -and $null -ne $cfg.$Key) {
        if ($def -and $def.Type -eq 'bool') { return ($cfg.$Key -eq $true) }
        return $cfg.$Key
    }
    if ($def) { $def.Default }
}

# Into ccr.json, the other keys as they are (one that does not parse is
# never overwritten: Save-CcrConfig throws).
function Set-CcrSetting([string]$Key, $Value) {
    $cfg = Get-CcrConfig
    if (-not $cfg) { $cfg = [pscustomobject]@{} }
    $cfg | Add-Member -NotePropertyName $Key -NotePropertyValue $Value -Force
    Save-CcrConfig $cfg
}

function Get-CcrLogDir {
    $base = if ($script:CcrConfigPath) { Split-Path -Parent $script:CcrConfigPath }
    else { $st = Get-CcrStatePath; if ($st) { Split-Path -Parent $st } }
    if ($base) { Join-Path $base 'logs' }
}

# This PC's file of today, whether the log is on or not.
function Get-CcrLogFile {
    $dir = Get-CcrLogDir
    if (-not $dir) { return $null }
    $pc = [Environment]::MachineName -replace '[^A-Za-z0-9_-]', '_'
    Join-Path $dir "ccr-$pc-$((Get-Date).ToString('yyyy-MM-dd')).log"
}

function Test-CcrDebugEnv { [bool]$env:CCR_DEBUG -and $env:CCR_DEBUG -notin '0', 'false', 'off', 'no' }

# At every start, and after Ctrl+S: is the log on? The files older than
# $CcrLogDays days go either way, the other PCs' too.
function Initialize-CcrLog {
    $script:CcrLogPath = $null
    $dir = Get-CcrLogDir
    if (-not $dir) { return }
    if (-not $WhatIfPreference -and [IO.Directory]::Exists($dir)) {
        $cut = (Get-Date).Date.AddDays(-$script:CcrLogDays)
        foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter 'ccr-*.log' -File -ErrorAction SilentlyContinue)) {
            if ($f.LastWriteTime -lt $cut) { try { [IO.File]::Delete($f.FullName) } catch { } }
        }
    }
    if ((Test-CcrDebugEnv) -or (Get-CcrSetting 'debugLog')) { $script:CcrLogPath = Get-CcrLogFile }
}

# One line of the log. -Session: a conversation as tool, account and id,
# plus its title and folder unless it belongs to a local account (Ollama:
# what is local stays local). -Err: an error ccr went on after, and where.
function Write-CcrLog {
    param([string]$Area, [string]$Name, [System.Collections.IDictionary]$Data, $Session, $Err)
    if (-not $script:CcrLogPath) { return }
    try {
        $o = [ordered]@{ t = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ss.fffzzz'); pid = $PID; v = $script:CcrVersion; ed = 'ps'; area = $Area; ev = $Name }
        if ($Session) {
            $o.tool = "$($Session.Tool)"; $o.acct = "$($Session.Root)"; $o.id = "$($Session.SessionId)"
            if ($Session.PSObject.Properties['Local'] -and $Session.Local) { $o.local = $true }
            else { $o.title = "$($Session.Title)"; $o.cwd = "$($Session.Cwd)" }
        }
        if ($Data) { foreach ($k in @($Data.Keys | Sort-Object)) { $o["$k"] = $Data[$k] } }   # sorted: the same order as ccr.py
        if ($null -ne $Err) {
            $o.err = "$Err"
            if ($Err -is [System.Management.Automation.ErrorRecord] -and $Err.ScriptStackTrace) {
                $o.at = (("$($Err.ScriptStackTrace)" -split "`r?`n")[0] -replace '^at ', '' -replace '(?<=, ).*[\\/](?=[^\\/]+: )', '')
            }
        }
        $line = ($o | ConvertTo-Json -Compress -Depth 5) + "`n"
        $dir = Split-Path -Parent $script:CcrLogPath
        if (-not [IO.Directory]::Exists($dir)) { $null = [IO.Directory]::CreateDirectory($dir) }
        # Several ccr at once (tabs, a MAP): the file may be busy for a moment.
        for ($i = 0; $i -lt 4; $i++) {
            try { [IO.File]::AppendAllText($script:CcrLogPath, $line, [Text.UTF8Encoding]::new($false)); break }
            catch { Start-Sleep -Milliseconds 25 }
        }
    }
    catch { }
}

# An account in the log: label (* = the default), local and where, its dir.
function Format-CcrLogRoot($R) {
    $where = if ($R.OllamaUrl) { $R.OllamaUrl } else { 'this PC' }
    "$(if ($R.Label) { $R.Label } else { 'default' })$(if ($R.Default) { '*' })$(if ($R.Local) { " (local, $where)" }) = $($R.Path)"
}

# Text cut into lines of at most $Width characters, at the spaces.
function Split-CcrText([string]$Text, [int]$Width) {
    $rows = [System.Collections.Generic.List[string]]::new()
    $line = ''
    foreach ($w in ($Text -split ' ')) {
        if ($line -and ($line.Length + 1 + $w.Length) -gt $Width) { $rows.Add($line); $line = $w }
        else { $line = if ($line) { "$line $w" } else { $w } }
    }
    if ($line) { $rows.Add($line) }
    $rows.ToArray()
}

function Open-CcrFolder([string]$Dir) {
    try {
        if ($IsWindows) { & explorer.exe $Dir }
        elseif ($IsMacOS) { & open $Dir }
        else { & xdg-open $Dir 2>$null }
    }
    catch { Show-CcrNotice "ccr: cannot open $Dir ($_)" }
}

# The rows of the settings page: the table above, then one "Auto mode" row
# per local claude account (its judge, v0.105).
function Get-CcrSettingRows {
    @(foreach ($st in $script:CcrSettings) { [pscustomobject]@{ Kind = 'bool'; Key = $st.Key; Name = $st.Name; Text = $st.Text; Root = $null } })
    @(foreach ($r in @(Get-CcrRoots claude | Where-Object { $_.Local })) { [pscustomobject]@{ Kind = 'judge'; Key = 'claudeLocalJudges'; Name = "Auto mode '$($r.Label)'"; Text = $script:CcrJudgeText; Root = $r } })
}

# Ctrl+S in the picker, or ccr -Settings: one row per setting; Enter changes
# the highlighted one (a judge row: the model chooser), Ctrl+O opens the
# folder of the log. Runs inside the alt buffer.
function Show-CcrSettingsPage {
    $dot = [char]0x00B7
    $cursor = 0
    while ($true) {
        $w = [Math]::Max(40, [Console]::WindowWidth - 1)
        $rows = @(Get-CcrSettingRows)
        $cursor = [Math]::Min($cursor, $rows.Count - 1)
        $pad =[Math]::Max(16, (@($rows | ForEach-Object { $_.Name.Length }) | Measure-Object -Maximum).Maximum)
        $lines = [System.Collections.Generic.List[string]]::new()
        $lines.Add("`e[1mSettings`e[22m  `e[2msaved in ccr.json: every PC that syncs it has the same ones`e[22m")
        $lines.Add("`e[2m$([char]0x2191)$([char]0x2193) move $dot Enter change $dot Ctrl+O open the log folder $dot Esc back`e[22m")
        for ($i = 0; $i -lt $rows.Count; $i++) {
            $st = $rows[$i]
            $val = if ($st.Kind -eq 'judge') { $b = Get-CcrLocalJudgeBase $st.Root.Label; if ($b) { "`e[32m$b`e[39m" } else { 'off' } }
            elseif (Get-CcrSetting $st.Key) { "`e[32mon`e[39m " } else { 'off' }
            $row = "  $($st.Name.PadRight($pad)) $val"
            if ($i -eq $cursor) { $row = "`e[7m$row`e[27m" }
            $lines.Add($row)
        }
        $cur = $rows[$cursor]
        $lines.Add('')
        foreach ($l in @(Split-CcrText $cur.Text ($w - 4))) { $lines.Add("    $l") }
        $lines.Add('')
        if ($cur.Key -eq 'debugLog') {
            $lines.Add("    file    $(Format-CcrCwd (Get-CcrLogFile) ($w - 12))")
            $lines.Add("            `e[2mone file per PC and day, kept $($script:CcrLogDays) days; ccr -Log shows the last lines`e[22m")
            if (Test-CcrDebugEnv) { $lines.Add("            `e[33mon for this run anyway: CCR_DEBUG is set`e[39m") }
        }
        if ($cur.Kind -eq 'judge') {
            $b = Get-CcrLocalJudgeBase $cur.Root.Label
            $lines.Add("    judge   $(if ($b) { "$(Get-CcrJudgeName $b), made from $b" } else { "none: no auto mode, as before" })")
            $lines.Add("    Ollama  on $(Get-CcrOllamaPlace $(if ($cur.Root.OllamaUrl) { $cur.Root.OllamaUrl } else { $script:CcrOllamaUrl }))   `e[2mtested: gemma4:e4b (the fastest that judged well), gemma4:26b`e[22m")
        }
        $lines.Add("    saved   $(if ($script:CcrConfigPath) { Format-CcrCwd $script:CcrConfigPath ($w - 12) } else { 'nowhere: ccr has no ccr.json path' })")
        Write-CcrScreen $lines
        $k = [Console]::ReadKey($true)
        $ctrl = [bool]($k.Modifiers -band [ConsoleModifiers]::Control)
        if ($ctrl -and $k.Key -eq [ConsoleKey]::C) { return }
        if ($ctrl -and $k.Key -eq [ConsoleKey]::O) {
            $dir = Get-CcrLogDir
            if (-not $dir -or -not [IO.Directory]::Exists($dir)) { Show-CcrNotice "ccr: no log yet - with the debug log on, ccr writes it in $dir" '33' }
            else { Open-CcrFolder $dir }
            continue
        }
        switch ($k.Key) {
            'UpArrow' { if ($cursor -gt 0) { $cursor-- } }
            'DownArrow' { if ($cursor -lt $rows.Count - 1) { $cursor++ } }
            'Escape' { return }
            'Enter' {
                if ($cur.Kind -eq 'judge') {
                    $label = $cur.Root.Label
                    $b = Get-CcrLocalJudgeBase $label
                    $pick = Select-CcrOllamaModel -Root $cur.Root -Tool claude -Current $b -ForJudge
                    if ($null -eq $pick -or $pick -eq $b) { continue }
                    if ($WhatIfPreference) { Show-CcrNotice "WhatIf: would set the judge of '$label' to $(if ($pick) { $pick } else { 'off' }) in ccr.json." '33'; continue }
                    try { Set-CcrLocalJudgeBase $label $pick }
                    catch { Show-CcrNotice "$($_.Exception.Message)"; continue }
                    Write-CcrLog settings set @{ key = $cur.Key; acct = $label; value = $pick }
                    continue
                }
                $new = -not (Get-CcrSetting $cur.Key)
                if ($WhatIfPreference) { Show-CcrNotice "WhatIf: would turn '$($cur.Name)' $(if ($new) { 'on' } else { 'off' }) in ccr.json." '33'; continue }
                if (-not $new) { Write-CcrLog settings set @{ key = $cur.Key; value = $new } }   # the last line before it stops
                try { Set-CcrSetting $cur.Key $new }
                catch { Show-CcrNotice "$($_.Exception.Message)"; continue }
                if ($cur.Key -eq 'debugLog') { Initialize-CcrLog }
                if ($new) { Write-CcrLog settings set @{ key = $cur.Key; value = $new } }
            }
        }
    }
}

# A line of the log for reading: the time, process, edition and version,
# area and event, then the details as name=value.
function Format-CcrLogLine([string]$Line) {
    try { $j = $Line | ConvertFrom-Json -ErrorAction Stop } catch { return $Line }
    $time = if ($j.t -is [datetime]) { $j.t.ToString('HH:mm:ss.fff') }
    elseif ("$($j.t)" -match 'T(\d\d:\d\d:\d\d(\.\d+)?)') { $Matches[1] } else { "$($j.t)" }
    $rest = @(foreach ($p in $j.PSObject.Properties) {
            if ($p.Name -in 't', 'pid', 'v', 'ed', 'area', 'ev') { continue }
            $v = if ($p.Value -is [string]) { $p.Value } else { ConvertTo-Json -InputObject $p.Value -Compress -Depth 5 }
            "$($p.Name)=$v"
        }) -join '  '
    "$time  $($j.pid) $($j.ed) v$($j.v)  $($j.area) $($j.ev)  $rest".TrimEnd()
}

# ccr -Log: on or off, the files (every PC's), and the last lines of this
# PC's latest file.
function Show-CcrLog([int]$Lines = 40) {
    $dir = Get-CcrLogDir
    $on = [bool]$script:CcrLogPath
    Write-Host "ccr: the debug log is $(if ($on) { 'on' } else { 'off' })$(if (Test-CcrDebugEnv) { ' for this run (CCR_DEBUG)' }) - Ctrl+S in the picker, or ccr -Settings, turns it $(if ($on) { 'off' } else { 'on' })."
    $files = @(if ($dir -and [IO.Directory]::Exists($dir)) { Get-ChildItem -LiteralPath $dir -Filter 'ccr-*.log' -File | Sort-Object LastWriteTime -Descending })
    if (-not $files.Count) { Write-Host "ccr: no log files$(if ($dir) { " in $dir" })."; return }
    Write-Host "ccr: $($files.Count) file(s) in $dir"
    foreach ($f in @($files | Select-Object -First 8)) { Write-Host ('  {0}  {1,6} KB  {2}' -f $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'), [Math]::Ceiling($f.Length / 1KB), $f.Name) }
    $pc = [Environment]::MachineName -replace '[^A-Za-z0-9_-]', '_'
    $show = @($files | Where-Object { $_.Name -like "ccr-$pc-*" })[0]
    if (-not $show) { $show = $files[0] }
    Write-Host ''
    Write-Host "ccr: the last $Lines lines of $($show.Name):"
    foreach ($l in @(Get-Content -LiteralPath $show.FullName -Tail $Lines -Encoding utf8)) { Format-CcrLogLine $l }
}

# Multi-account mode starts by giving the dirs the tools use today a label,
# so the sessions already there keep an account name: that label is fixed,
# "default", and nothing moves.
$script:CcrDefaultLabel = 'default'

# How an account label is shown: the default account always in parentheses.
function Format-CcrAcctLabel([string]$Label, [bool]$IsDefault) { if ($IsDefault) { "($Label)" } else { $Label } }

function Get-CcrMapCount([object]$Map) { if ($Map) { @($Map.PSObject.Properties).Count } else { 0 } }

# Is multi-account mode on (ccr.json lists at least one account)?
function Test-CcrMultiAccount {
    $cfg = Get-CcrConfig
    [bool]($cfg -and ((Get-CcrMapCount $cfg.claudeRoots) -or (Get-CcrMapCount $cfg.codexRoots)))
}

# Turn multi-account mode on: record the current default dir of each tool
# under the "default" label. Returns the config; no-op when already on.
function Enable-CcrMultiAccount {
    $cfg = Get-CcrConfig
    if (-not $cfg) { $cfg = [pscustomobject]@{} }
    foreach ($key in 'claudeRoots', 'codexRoots') {
        if (-not $cfg.PSObject.Properties[$key] -or -not $cfg.$key) { $cfg | Add-Member -NotePropertyName $key -NotePropertyValue ([pscustomobject]@{}) -Force }
    }
    # Seed per tool: a by-hand ccr.json may list only one tool's roots, and the
    # other tool must still keep its current dir as an account once it gets
    # a second one (otherwise its real default would vanish from the listing).
    $wasOn = [bool]((Get-CcrMapCount $cfg.claudeRoots) -or (Get-CcrMapCount $cfg.codexRoots))
    $seeded = @()
    if (-not (Get-CcrMapCount $cfg.claudeRoots)) { $cfg.claudeRoots | Add-Member -NotePropertyName $script:CcrDefaultLabel -NotePropertyValue (Get-CcrClaudeRoot); $seeded += 'claude' }
    if (-not (Get-CcrMapCount $cfg.codexRoots)) { $cfg.codexRoots | Add-Member -NotePropertyName $script:CcrDefaultLabel -NotePropertyValue (Get-CcrCodexRoot); $seeded += 'codex' }
    if (-not $cfg.PSObject.Properties['defaultRoot'] -or -not $cfg.defaultRoot) { $cfg | Add-Member -NotePropertyName defaultRoot -NotePropertyValue $script:CcrDefaultLabel -Force }
    if ($seeded.Count -eq 0) { return $cfg }
    Save-CcrConfig $cfg
    if ($wasOn) { Write-Host "ccr: the dir $($seeded -join ' and ') uses today is recorded as the '$($script:CcrDefaultLabel)' account (nothing moved)." -ForegroundColor Green }
    else { Write-Host "ccr: multi-account mode is on - the dirs claude and codex use today are the '$($script:CcrDefaultLabel)' account (nothing moved)." -ForegroundColor Green }
    $cfg
}

# Does this claude config dir carry a status line (statusLine in its
# settings.json)?
function Test-CcrStatusline([string]$RootPath) {
    $sj = Join-Path $RootPath 'settings.json'
    if (-not (Test-Path -LiteralPath $sj)) { return $false }
    try { [bool]((Get-Content -LiteralPath $sj -Raw -ErrorAction Stop | ConvertFrom-Json).PSObject.Properties['statusLine']) } catch { $false }
}

# Give a claude account the status line of another one: the statusLine
# entry is merged into the target's settings.json (other keys untouched)
# and the statusline* script files next to it are copied over (logs
# excluded). Claude resolves the script through CLAUDE_CONFIG_DIR at run
# time, so the copy works unchanged in the new dir.
function Copy-CcrStatusline {
    param([Parameter(Mandatory)][string]$FromPath, [Parameter(Mandatory)][string]$ToPath)
    $src = Join-Path $FromPath 'settings.json'
    if (-not (Test-CcrStatusline $FromPath)) { throw "ccr: no statusLine in $src - nothing to copy" }
    $entry = (Get-Content -LiteralPath $src -Raw -ErrorAction Stop | ConvertFrom-Json).statusLine
    New-Item -ItemType Directory -Path $ToPath -Force | Out-Null
    $dst = Join-Path $ToPath 'settings.json'
    # A target it cannot read or parse is not written back (it would lose what it holds).
    $cfg = if (Test-Path -LiteralPath $dst) {
        try { Get-Content -LiteralPath $dst -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "ccr: cannot read $dst ($_) - status line not copied" }
    }
    else { [pscustomobject]@{} }
    $cfg | Add-Member -NotePropertyName statusLine -NotePropertyValue $entry -Force
    # Depth 100 (the maximum): a settings.json can nest deeper than 10 (MCP
    # server configs, permission trees) and a shallow depth would truncate it.
    $cfg | ConvertTo-Json -Depth 100 | Set-Content -LiteralPath $dst -Encoding utf8NoBOM
    $files = @(Get-ChildItem -LiteralPath $FromPath -File -Filter 'statusline*' -ErrorAction SilentlyContinue | Where-Object { $_.Extension -notin '.log', '.txt' })
    foreach ($f in $files) { Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $ToPath $f.Name) -Force }
    Write-Host "ccr: status line copied to $(Format-CcrCwd $ToPath 50): statusLine in settings.json$(if ($files.Count) { " + $($files.Name -join ', ')" })"
}

# Codex's counterpart of the status line copy: config.toml (model, effort,
# features, per-project trust) lives in CODEX_HOME and is plain to copy.
function Test-CcrCodexConfig([string]$RootPath) { Test-Path -LiteralPath (Join-Path $RootPath 'config.toml') }
function Copy-CcrCodexConfig {
    param([Parameter(Mandatory)][string]$FromPath, [Parameter(Mandatory)][string]$ToPath)
    $src = Join-Path $FromPath 'config.toml'
    if (-not (Test-Path -LiteralPath $src)) { throw "ccr: no config.toml in $FromPath - nothing to copy" }
    New-Item -ItemType Directory -Path $ToPath -Force | Out-Null
    Copy-Item -LiteralPath $src -Destination (Join-Path $ToPath 'config.toml') -Force
    Write-Host "ccr: config.toml copied to $(Format-CcrCwd $ToPath 50)"
}

# What "copy settings from the default account" means per tool.
function Get-CcrSettingsInfo([string]$Tool) {
    if ($Tool -eq 'claude') { [pscustomobject]@{ Text = 'Copy statusline from default account'; Note = 'statusLine in settings.json + statusline* files'; What = 'status line' } }
    else { [pscustomobject]@{ Text = 'Copy config.toml from default account'; Note = 'model, effort, features, project trust'; What = 'config.toml' } }
}
function Test-CcrSettings([string]$Tool, [string]$RootPath) { if ($Tool -eq 'claude') { Test-CcrStatusline $RootPath } else { Test-CcrCodexConfig $RootPath } }
function Copy-CcrSettings([string]$Tool, [string]$FromPath, [string]$ToPath) {
    if ($Tool -eq 'claude') { Copy-CcrStatusline -FromPath $FromPath -ToPath $ToPath } else { Copy-CcrCodexConfig -FromPath $FromPath -ToPath $ToPath }
}

# Register a new account for one tool (or both): a config dir NEXT TO the
# tool's default dir (so a default in OneDrive\.claude gets
# OneDrive\.claude-<label>, and ~\.codex gets ~\.codex-<label>), the
# tool's own interactive login run inside it - skipped when the dir already
# holds a login from an earlier life - and the entry recorded in ccr.json.
# Turns multi-account mode on first when needed.
function Add-CcrAccount {
    param(
        [Parameter(Mandatory)][string]$Label,
        [ValidateSet('claude', 'codex', 'all')][string]$Tool = 'all',
        # Give the new dir the default account's settings: claude = the
        # status line, codex = config.toml.
        [Alias('CopyStatusline')][switch]$CopySettings
    )
    if ($Label -notmatch '^[A-Za-z0-9_-]{1,12}$') { throw "ccr: account label must be 1-12 letters/digits/_/- (got '$Label')" }
    if ($Label -eq $script:CcrDefaultLabel) { throw "ccr: '$Label' is the label of the dirs in use today - pick another one" }
    $cfg = Enable-CcrMultiAccount
    $tools = if ($Tool -eq 'all') { @('claude', 'codex') } else { @($Tool) }
    foreach ($t in $tools) {
        $map = if ($t -eq 'claude') { $cfg.claudeRoots } else { $cfg.codexRoots }
        $defPath = @(Get-CcrRoots -Tool $t | Where-Object Default)[0].Path
        # An account already configured (e.g. added on another PC through a
        # synced ccr.json) keeps its dir: created here when missing, the
        # login run inside it; with a login already inside, nothing to do.
        $known = $map.PSObject.Properties[$Label]
        $dir = if ($known) { Expand-CcrPath ([string]$known.Value) } else { Join-Path (Split-Path -Parent $defPath) "$(Split-Path -Leaf $defPath)-$Label" }
        $reused = Test-Path -LiteralPath $dir
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        if (-not $known) {
            $map | Add-Member -NotePropertyName $Label -NotePropertyValue $dir
            Save-CcrConfig $cfg   # record first, so an aborted login still leaves a usable entry
        }
        if ($t -eq 'claude') {
            $from = @(Get-CcrRoots -Tool claude | Where-Object Default)[0].Path
            # A fresh dir has no .claude.json, and the first interactive
            # claude there runs the first-start wizard (theme, login...)
            # even though `claude auth login` already stored credentials.
            # Seed the flag it checks, plus the default account's theme.
            $cj = Join-Path $dir '.claude.json'
            if (-not (Test-Path -LiteralPath $cj)) {
                $seed = [ordered]@{ hasCompletedOnboarding = $true }
                try {
                    $defCj = Join-Path $from '.claude.json'
                    if (Test-Path -LiteralPath $defCj) {
                        $dj = Get-Content -LiteralPath $defCj -Raw -ErrorAction Stop | ConvertFrom-Json
                        foreach ($k in 'theme', 'lastOnboardingVersion') { if ($dj.PSObject.Properties[$k]) { $seed[$k] = $dj.$k } }
                    }
                }
                catch { }
                $seed | ConvertTo-Json | Set-Content -LiteralPath $cj -Encoding utf8NoBOM
            }
        }
        if ($CopySettings) {
            $from = @(Get-CcrRoots -Tool $t | Where-Object Default)[0].Path
            try { Copy-CcrSettings $t $from $dir } catch { Write-Warning "$_" }
        }
        $hasLogin = Test-CcrHasLogin $t $dir
        if ($reused -and $hasLogin) {
            $already = Get-CcrQuickIdentity -Tool $t -RootPath $dir
            $why = if ($known) { 'already configured and logged in' } else { 'existing dir, already logged in' }
            Write-Host "ccr: $t account '$Label' -> $dir  - $why$(if ($already) { " as $already" }); no login needed" -ForegroundColor Yellow
            continue
        }
        $why = if ($known -and -not $reused) { 'configured but not on this PC yet' } elseif ($known) { 'configured but not logged in here' } else { '' }
        Write-Host "ccr: $t account '$Label' -> $dir  - $(if ($why) { "$why; " })starting the $t login flow in that dir" -ForegroundColor Yellow
        $var = if ($t -eq 'claude') { 'CLAUDE_CONFIG_DIR' } else { 'CODEX_HOME' }
        $prev = [System.Environment]::GetEnvironmentVariable($var)
        [System.Environment]::SetEnvironmentVariable($var, $dir)
        try { if ($t -eq 'claude') { & claude auth login } else { & codex login } }
        finally { [System.Environment]::SetEnvironmentVariable($var, $prev) }
    }
    Write-Host ''
    Show-CcrAccounts
}

# The credentials file the tool keeps in its dir.
function Test-CcrHasLogin([string]$Tool, [string]$RootPath) {
    Test-Path -LiteralPath (Join-Path $RootPath $(if ($Tool -eq 'claude') { '.credentials.json' } else { 'auth.json' }))
}

# Log an account in again, with the same login or another one (v0.108):
# the tool's own logout, then its login, run inside the account's dir; the
# default account too. Its conversations and settings stay. Refused while
# one of its conversations runs on this PC: a running claude or codex
# refreshes its token and would write the old login back over the new one.
function Reset-CcrLogin {
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][ValidateSet('claude', 'codex')][string]$Tool
    )
    $root = @(Get-CcrRoots -Tool $Tool | Where-Object { -not $_.Local -and $_.Label -eq $Label })[0]
    if (-not $root) { throw "ccr: no $Tool account '$Label' configured" }
    $sessions = @(if ($Tool -eq 'claude') { Get-CcrClaudeSession -Root $root } else { Get-CcrCodexSession -Root $root })
    $running = @($sessions | Where-Object Running)
    if ($running.Count) { throw "ccr: $($running.Count) $Tool conversation(s) of '$Label' are running on this PC - close them first: a running $Tool would write the old login back" }
    New-Item -ItemType Directory -Path $root.Path -Force | Out-Null
    $was = Get-CcrQuickIdentity -Tool $Tool -RootPath $root.Path
    $had = Test-CcrHasLogin $Tool $root.Path
    Write-Host "ccr: $Tool account '$Label' -> $($root.Path)  - $(if ($had) { "logging out$(if ($was) { " $was" }), then " })starting the $Tool login flow in that dir" -ForegroundColor Yellow
    $var = if ($Tool -eq 'claude') { 'CLAUDE_CONFIG_DIR' } else { 'CODEX_HOME' }
    $prev = [System.Environment]::GetEnvironmentVariable($var)
    [System.Environment]::SetEnvironmentVariable($var, $root.Path)
    try {
        if ($Tool -eq 'claude') { if ($had -or $was) { & claude auth logout }; & claude auth login }
        else { if ($had) { & codex logout }; & codex login }
    }
    finally { [System.Environment]::SetEnvironmentVariable($var, $prev) }
    Write-Host ''
    Show-CcrAccounts
}

# Forget an account: every session it holds moves into the tool's default
# account first (claude: transcript + sidecar into the same project slug;
# codex: every rollout page into the same sessions/YYYY/MM/DD path), then
# the entry leaves ccr.json. The dir and its login stay on disk. Refused
# while one of its sessions is running, and for the default account itself.
function Remove-CcrAccount {
    param(
        [Parameter(Mandatory)][string]$Label,
        [ValidateSet('claude', 'codex', 'all')][string]$Tool = 'all'
    )
    $cfg = Get-CcrConfig
    if (-not $cfg) { throw 'ccr: no accounts configured' }
    $tools = if ($Tool -eq 'all') { @('claude', 'codex') } else { @($Tool) }
    # A local account (Ollama only) is only forgotten: its conversations
    # never move into an account that talks to a cloud, so they stay in its
    # dir, where -AddAccount <label> -Local finds them again.
    $forgot = $false
    foreach ($t in $tools) {
        $src = @(Get-CcrRoots -Tool $t | Where-Object { $_.Local -and $_.Label -eq $Label })
        if (-not $src.Count) { continue }
        foreach ($key in "${t}LocalRoots", "${t}OllamaRoots") { if ($cfg.PSObject.Properties[$key] -and $cfg.$key) { $cfg.$key.PSObject.Properties.Remove($Label) } }
        $forgot = $true
        Write-Host "ccr: local $t account '$Label' removed from ccr.json - its conversations stay in $(Format-CcrCwd $src[0].Path 50) and moved nowhere."
    }
    if ($forgot) { Save-CcrConfig $cfg; return }
    # Plan everything before moving anything.
    $plan = foreach ($t in $tools) {
        $roots = @(Get-CcrRoots -Tool $t | Where-Object { -not $_.Local })
        $src = @($roots | Where-Object { $_.Label -eq $Label })
        if ($src.Count -eq 0) { continue }
        $dst = @($roots | Where-Object Default)[0]
        if ($dst.Label -eq $Label) { throw "ccr: '$Label' is the default $t account - it cannot be removed; turn multi-account mode off instead" }
        $sessions = @(if ($t -eq 'claude') { Get-CcrClaudeSession -Root $src[0] } else { Get-CcrCodexSession -Root $src[0] })
        $running = @($sessions | Where-Object { $_.Running -or $_.RunningOn })
        if ($running.Count) { throw "ccr: $($running.Count) $t session(s) of '$Label' are running (here or on another PC) - close them first" }
        [pscustomobject]@{ Tool = $t; Src = $src[0]; Dst = $dst; Sessions = $sessions }
    }
    if (-not $plan) { throw "ccr: no account '$Label' configured" }
    foreach ($step in $plan) {
        foreach ($sess in $step.Sessions) { [void](Move-CcrSessionToRoot -Session $sess -TargetRoot $step.Dst) }
        $map = if ($step.Tool -eq 'claude') { $cfg.claudeRoots } else { $cfg.codexRoots }
        $map.PSObject.Properties.Remove($Label)
        Write-Host "ccr: $($step.Tool) account '$Label' removed - $($step.Sessions.Count) session(s) moved to '$($step.Dst.Label)' ($(Format-CcrCwd $step.Dst.Path 50)); the dir $(Format-CcrCwd $step.Src.Path 50) and its login stay on disk."
    }
    Save-CcrConfig $cfg
}

# Turn multi-account mode off: every other account's sessions move into the
# default account of its tool (see Remove-CcrAccount), then the account keys
# leave ccr.json (the file goes too when nothing else is in it), so both
# tools are back to their single default dir. Other dirs and their logins
# stay on disk.
function Disable-CcrMultiAccount {
    $cfg = Get-CcrConfig
    if (-not (Test-CcrMultiAccount)) { Write-Host 'ccr: multi-account mode is not on.'; return }
    foreach ($t in 'claude', 'codex') {
        $roots = @(Get-CcrRoots -Tool $t)
        $dst = @($roots | Where-Object Default)[0]
        $plain = if ($t -eq 'claude') { Get-CcrClaudeRoot } else { Get-CcrCodexRoot }
        if ($dst.Label -and (Expand-CcrPath $dst.Path) -ne (Expand-CcrPath $plain)) {
            throw "ccr: the default $t account lives in $($dst.Path), but $t itself uses $plain - the sessions would disappear from ccr. Make them the same dir first."
        }
    }
    # The local accounts are not part of it: they stay, and their
    # conversations never move into the default account.
    $labels = @(@(Get-CcrClaudeRoots) + @(Get-CcrCodexRoots) | Where-Object { $_.Label -and -not $_.Default -and -not $_.Local } | ForEach-Object { $_.Label } | Select-Object -Unique)
    foreach ($lbl in $labels) { Remove-CcrAccount -Label $lbl }
    $cfg = Get-CcrConfig
    foreach ($key in 'claudeRoots', 'codexRoots', 'defaultRoot') { if ($cfg.PSObject.Properties[$key]) { $cfg.PSObject.Properties.Remove($key) } }
    if (@($cfg.PSObject.Properties).Count -eq 0) { Remove-Item -LiteralPath $script:CcrConfigPath -Force } else { Save-CcrConfig $cfg }
    Write-Host 'ccr: multi-account mode is off - claude and codex are back to their single default dirs.' -ForegroundColor Green
    if (@('claudeLocalRoots', 'codexLocalRoots', 'claudeOllamaRoots', 'codexOllamaRoots' | Where-Object { $cfg.PSObject.Properties[$_] }).Count) {
        Write-Host 'ccr: the local accounts (Ollama) stay; ccr -RemoveAccount <label> forgets one.'
    }
}

# A conversation open on another PC is shown for this many days after the
# last update of its registry entry. Claude writes no heartbeat (the entry
# only changes with the status), so the cap is generous; a crashed session
# on the other PC ages out instead of lingering forever.
$script:CcrRemoteRunDays = 7

function Get-CcrHostName([string]$Name) { ("$Name" -split '\.')[0].ToLowerInvariant() }

# sessionId -> who runs it, from claude's per-process registry
# (<dir>\sessions\<pid>.json: pid, sessionId, kind, status, updatedAt and
# pidDomain = "<platform>:<host>"). The dir may be synced between PCs, so an
# entry is only probed as a local pid when its host is this machine (or
# absent, older claude): a foreign pid can coincide with a local one.
# Returns @{ Pid; Local; Host; Kind; Status; UpdatedUtc } per session id;
# stale local entries and expired remote ones are left out.
function Get-CcrClaudeRunningMap {
    param([string]$RootPath = (Get-CcrClaudeRoot))
    $map = @{}
    $dir = Join-Path $RootPath 'sessions'
    if (-not (Test-Path -LiteralPath $dir)) { return $map }
    $me = Get-CcrHostName ([Environment]::MachineName)
    $epoch = [datetime]::new(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    foreach ($f in Get-ChildItem -LiteralPath $dir -Filter *.json -File -ErrorAction SilentlyContinue) {
        if ($f.BaseName -notmatch '^\d+$') { continue }
        try {
            # -ErrorAction Stop: a failed read (OneDrive: "the cloud operation was
            # unsuccessful") is non-terminating and would slip past the catch.
            $o = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop | ConvertFrom-Json
            if (-not $o.sessionId) { continue }
            $domHost = if ("$($o.pidDomain)" -match ':') { Get-CcrHostName (("$($o.pidDomain)" -split ':', 2)[1]) } else { '' }
            $updated = $f.LastWriteTimeUtc
            foreach ($ms in $o.updatedAt, $o.statusUpdatedAt) {
                if ($ms) { $t = $epoch.AddMilliseconds([double]$ms); if ($t -gt $updated) { $updated = $t } }
            }
            $info = [pscustomobject]@{ Pid = [int]$o.pid; Local = $true; Host = $domHost; Kind = "$($o.kind)"; Status = "$($o.status)"; UpdatedUtc = $updated; JobId = "$($o.jobId)" }
            if (-not $domHost -or $domHost -eq $me) {
                if (Get-Process -Id $o.pid -ErrorAction SilentlyContinue) { $map[$o.sessionId] = $info }
            }
            elseif (([datetime]::UtcNow - $updated).TotalDays -le $script:CcrRemoteRunDays) {
                $info.Local = $false
                if (-not $map.ContainsKey($o.sessionId)) { $map[$o.sessionId] = $info }   # a local entry wins
            }
        }
        catch { }
    }
    $map
}

# The transcripts of one claude account. Depth 1 only: subfolders hold
# subagent transcripts, never resumable.
function Get-CcrClaudeFiles([object]$Root) {
    $projRoot = Join-Path $Root.Path 'projects'
    if (-not (Test-Path -LiteralPath $projRoot)) { return @() }
    @(Get-ChildItem -LiteralPath $projRoot -Directory -ErrorAction SilentlyContinue |
            Get-ChildItem -Filter *.jsonl -File -ErrorAction SilentlyContinue)
}

function Get-CcrClaudeSession {
    [CmdletBinding()]
    param(
        # One entry from Get-CcrClaudeRoots; omitted = the single default root.
        [object]$Root = $null,
        # Its transcripts, when the caller has counted them already
        # (Get-CcrClaudeFiles; the loader's total).
        [object[]]$Files = $null
    )
    if (-not $Root) { $Root = [pscustomobject]@{ Label = ''; Path = (Get-CcrClaudeRoot); Default = $true } }
    $projRoot = Join-Path $Root.Path 'projects'
    if (-not (Test-Path -LiteralPath $projRoot)) { return @() }
    $running = Get-CcrClaudeRunningMap -RootPath $Root.Path
    # <root>\history.jsonl, read only if a fallback is needed
    $hist = New-CcrHistory (Join-Path $Root.Path 'history.jsonl') 'sessionId'
    $files = if ($null -ne $Files) { $Files } else { Get-CcrClaudeFiles $Root }

    $out = foreach ($file in $files) {
        if ($script:CcrLoad) { $script:CcrLoad.Done++ }
        if ($file.BaseName -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { continue }
        $id = $file.BaseName
        try {
            $head = Read-CcrFileWindow -Path $file.FullName -Bytes 16KB -From Head

            # Exclude what the real /resume picker excludes (only on positive markers).
            if ((Find-CcrMatch $head '"isSidechain":' '"isSidechain":(true|false)') -eq 'true') { continue }
            if ($head -match '"entrypoint":"daemon"') { continue }

            $tail = Read-CcrFileWindow -Path $file.FullName -Bytes 128KB -From Tail

            # Cwd: first structural "cwd" in the head (metadata preamble has none).
            $cwd = $null
            $raw = Find-CcrMatch $head '"cwd":"' '"cwd":"((?:[^"\\]|\\.)*)"'
            if ($null -ne $raw) { $cwd = ConvertFrom-CcrJsonString $raw }
            if (-not $cwd) { $cwd = (Get-CcrHistoryEntry $hist $id).project }
            if (-not $cwd) { $cwd = $HOME }

            # Title precedence of the real picker: customTitle, aiTitle (last
            # occurrence wins - these lines are appended), then first prompt.
            $title = $null
            foreach ($prop in 'customTitle', 'aiTitle') {
                $lead = '"' + $prop + '":"'
                $pat = $lead + '((?:[^"\\]|\\.)*)"'
                $raw = Find-CcrMatch $tail $lead $pat -Last
                if ($null -eq $raw) { $raw = Find-CcrMatch $head $lead $pat -Last }
                if ($raw) { $title = ConvertTo-CcrTitle (ConvertFrom-CcrJsonString $raw); if ($title) { break } }
            }
            if (-not $title) { $title = ConvertTo-CcrTitle (Get-CcrHistoryEntry $hist $id).display }
            if (-not $title) {
                # Last resort: first real user message from the head window.
                # Covers sessions whose prompts arrived queued/piped - claude
                # generates no ai-title for those and history.jsonl never sees
                # them, so its own picker shows a bare "(session)".
                foreach ($line in ($head -split "`n")) {
                    if ($line -notlike '*"type":"user"*') { continue }
                    try {
                        $o = $line | ConvertFrom-Json
                        if ($o.type -ne 'user' -or $o.isMeta) { continue }
                        $c = $o.message.content
                        $t = if ($c -is [string]) { $c }
                        else { (@($c) | Where-Object { $_.type -eq 'text' } | Select-Object -First 1).text }
                        if (-not $t) { continue }
                        if ($t.StartsWith('<')) {
                            # Session started via a slash command: use the
                            # command itself as the title (e.g. /scan-archive).
                            if ($t -cmatch '<command-name>([^<]+)</command-name>') { $title = ConvertTo-CcrTitle $Matches[1] }
                        }
                        else { $title = ConvertTo-CcrTitle $t }
                        if ($title) { break }
                    }
                    catch { }
                }
            }
            if (-not $title) { $title = '(session)' }

            # --resume sort rule: min(last message timestamp, file mtime).
            # mtime alone over-reports (metadata-only appends bump it).
            $last = $file.LastWriteTimeUtc
            $tm = Find-CcrMatch $tail '"timestamp":"' '"timestamp":"([^"]+)"' -Last
            if ($null -ne $tm) {
                try {
                    $ts = [datetime]::Parse($tm, [cultureinfo]::InvariantCulture,
                        [System.Globalization.DateTimeStyles]::AdjustToUniversal)
                    if ($ts -lt $last) { $last = $ts }
                }
                catch { }
            }

            # /clear bookkeeping. A session begun by /clear records, near its top,
            # the Remote Control bridge id of the terminal process it was cleared
            # in; the conversation it replaced ends with that same bridge id.
            $bLead = '"bridgeSessionId":"'
            $bPat = '"bridgeSessionId":"([^"]+)"'
            $headBridge = Find-CcrMatch $head $bLead $bPat
            $tailBridge = Find-CcrMatch $tail $bLead $bPat -Last
            if ($null -eq $tailBridge -and $null -ne $headBridge) { $tailBridge = Find-CcrMatch $head $bLead $bPat -Last }
            $startedByClear = $false
            foreach ($line in ($head -split "`n")) {
                if ($line -notlike '*"type":"user"*') { continue }
                try { $o = $line | ConvertFrom-Json } catch { continue }
                if ($o.type -ne 'user' -or $o.isMeta) { continue }
                $c = $o.message.content
                $t = if ($c -is [string]) { $c }
                else { (@($c) | Where-Object { $_.type -eq 'text' } | Select-Object -First 1).text }
                if ($t) { $startedByClear = $t.Contains('<command-name>/clear</command-name>'); break }
            }
            $startedAt = $null
            $fm = Find-CcrMatch $head '"timestamp":"' '"timestamp":"([^"]+)"'
            if ($null -ne $fm) {
                try {
                    $startedAt = [datetime]::Parse($fm, [cultureinfo]::InvariantCulture,
                        [System.Globalization.DateTimeStyles]::AdjustToUniversal)
                }
                catch { }
            }

            [pscustomobject]@{
                Tool           = 'claude'
                SessionId      = $id
                Title          = $title
                Cwd            = $cwd
                LastActivity   = $last
                Running        = [bool]($running[$id] -and $running[$id].Local)
                ProcessId      = $(if ($running[$id] -and $running[$id].Local) { $running[$id].Pid })
                # Open on another PC (the registry entry of a synced dir): the
                # host, '' otherwise. RunKind 'bg' = a claude background session.
                RunningOn      = $(if ($running[$id] -and -not $running[$id].Local) { $running[$id].Host } else { '' })
                RunKind        = $(if ($running[$id]) { $running[$id].Kind } else { '' })
                RunStatus      = $(if ($running[$id]) { $running[$id].Status } else { '' })
                RunUpdated     = $(if ($running[$id]) { $running[$id].UpdatedUtc })
                RunJobId       = $(if ($running[$id]) { $running[$id].JobId } else { '' })
                Source         = $file.FullName
                Root           = $Root.Label
                RootPath       = $Root.Path
                Local          = [bool]$Root.Local
                StartedAt      = $startedAt
                StartedByClear = $startedByClear
                HeadBridge     = $headBridge
                TailBridge     = $tailBridge
                Cleared        = $false
            }
        }
        catch { Write-Verbose "ccr: skipping $($file.FullName): $_"; Write-CcrLog list skip-file @{ tool = 'claude'; acct = "$($Root.Label)"; file = $file.Name } -Err $_ }
    }
    $list = @($out)

    # Mark conversations replaced by a /clear. Exact link: the new session's
    # first bridge id equals the old one's last. Sessions from before bridge ids
    # were recorded fall back to same folder + same name (the name carries over
    # across /clear); a session with a bridge id but no match is never guessed.
    foreach ($n in @($list | Where-Object { $_.StartedByClear -and $_.StartedAt })) {
        $limit = $n.StartedAt.AddMinutes(1)
        $cands = if ($n.HeadBridge) {
            @($list | Where-Object { $_.SessionId -ne $n.SessionId -and $_.TailBridge -eq $n.HeadBridge -and $_.LastActivity -le $limit })
        }
        else {
            @($list | Where-Object { $_.SessionId -ne $n.SessionId -and $_.Title -eq $n.Title -and $_.Cwd -eq $n.Cwd -and $_.LastActivity -le $limit })
        }
        $prev = $cands | Sort-Object LastActivity -Descending | Select-Object -First 1
        if ($prev) { $prev.Cleared = $true }
    }
    $list
}

# =============================================================================
#  codex enumerator
# =============================================================================

# A static class of P/Invoke methods, made with Reflection.Emit instead of
# Add-Type (v0.101): Add-Type compiles C# with Roslyn, which cost 0.7 s at
# the first listing of every new tab (the sqlite catalog below); emitting
# the same declarations takes milliseconds. $Methods: @{ Name; Dll; Returns;
# Params }, where the parameter 'utf8' is a string passed as UTF-8
# (UnmanagedType.LPUTF8Str). Made once per process, found by name after.
function New-CcrNativeType([string]$Name, [object[]]$Methods) {
    $have = $Name -as [type]
    if ($have) { return $have }
    $asm = [System.Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly([System.Reflection.AssemblyName]::new($Name),
        [System.Reflection.Emit.AssemblyBuilderAccess]::Run)
    $tb = $asm.DefineDynamicModule($Name).DefineType($Name, 'Public, Class, Abstract, Sealed')
    $utf8 = [System.Reflection.Emit.CustomAttributeBuilder]::new(
        [Runtime.InteropServices.MarshalAsAttribute].GetConstructor([type[]]@([Runtime.InteropServices.UnmanagedType])),
        [object[]]@([Runtime.InteropServices.UnmanagedType]::LPUTF8Str))
    foreach ($m in $Methods) {
        $ps = @($m.Params)
        $types = [type[]]@($ps | ForEach-Object { if ($_ -is [string]) { [string] } else { $_ } })
        $mb = $tb.DefinePInvokeMethod($m.Name, $m.Dll, 'Public, Static, PinvokeImpl', [System.Reflection.CallingConventions]::Standard,
            $m.Returns, $types, [Runtime.InteropServices.CallingConvention]::Winapi, [Runtime.InteropServices.CharSet]::Ansi)
        $mb.SetImplementationFlags('PreserveSig')
        for ($i = 0; $i -lt $ps.Count; $i++) {
            if ($ps[$i] -is [string]) { $mb.DefineParameter($i + 1, 'In', $null).SetCustomAttribute($utf8) }
        }
    }
    $tb.CreateType()
}

# Windows: while the console's line input is on, conhost (and Windows
# Terminal, through ConPTY) takes Ctrl+S as the Pause key - it stops the
# output, and ReadKey never gets the key. TreatControlCAsInput clears only
# processed input, so the picker turns line input off (and echo, which needs
# it) for as long as it reads keys (v0.106: Ctrl+S, the settings page, did
# nothing). Returns the bits it turned off, or $null when there is nothing
# to do (not Windows, no console, line input already off, a call failed).
# Exit-CcrRawKeys turns those bits on again and leaves the rest of the mode
# as it finds it: TreatControlCAsInput, put back just before, owns
# processed input (Ctrl+C).
function Enter-CcrRawKeys {
    if (-not $IsWindows) { return $null }
    try {
        $k = New-CcrNativeType 'CcrConsole' @(
            @{ Name = 'GetStdHandle'; Dll = 'kernel32.dll'; Returns = [IntPtr]; Params = @([int]) }
            @{ Name = 'GetConsoleMode'; Dll = 'kernel32.dll'; Returns = [bool]; Params = @([IntPtr], [int].MakeByRefType()) }
            @{ Name = 'SetConsoleMode'; Dll = 'kernel32.dll'; Returns = [bool]; Params = @([IntPtr], [int]) }
        )
        $h = $k::GetStdHandle(-10)   # STD_INPUT_HANDLE
        $m = 0
        if (-not $k::GetConsoleMode($h, [ref]$m) -or -not ($m -band 0x6)) { return $null }
        if (-not $k::SetConsoleMode($h, ($m -band (-bnot 0x6)))) { return $null }   # ENABLE_LINE_INPUT | ENABLE_ECHO_INPUT
        $m -band 0x6
    }
    catch { $null }
}
function Exit-CcrRawKeys($Bits) {
    if ($null -eq $Bits) { return }
    try {
        $k = 'CcrConsole' -as [type]
        if (-not $k) { return }
        $h = $k::GetStdHandle(-10)
        $m = 0
        if ($k::GetConsoleMode($h, [ref]$m)) { $null = $k::SetConsoleMode($h, ($m -bor [int]$Bits)) }
    }
    catch { }
}

# Windows: the command lines of these processes, as @{ Id; CommandLine },
# read from each process (NtQueryInformationProcess, class 60 =
# ProcessCommandLineInformation, Windows 8.1+). A process this user may not
# open is left out, as CIM gives no command line for it either. $null when
# the native calls are not there; the caller asks CIM then.
function Get-CcrProcessCommandLine([int[]]$Ids) {
    try {
        $nt = New-CcrNativeType 'CcrProcess' @(
            @{ Name = 'OpenProcess'; Dll = 'kernel32.dll'; Returns = [IntPtr]; Params = @([int], [bool], [int]) }
            @{ Name = 'CloseHandle'; Dll = 'kernel32.dll'; Returns = [bool]; Params = @([IntPtr]) }
            @{ Name = 'NtQueryInformationProcess'; Dll = 'ntdll.dll'; Returns = [int]; Params = @([IntPtr], [int], [IntPtr], [int], [int].MakeByRefType()) }
        )
    }
    catch { return $null }
    $mar = [Runtime.InteropServices.Marshal]
    $out = [System.Collections.Generic.List[object]]::new()
    foreach ($id in $Ids) {
        $h = $nt::OpenProcess(0x1000, $false, $id)   # PROCESS_QUERY_LIMITED_INFORMATION
        if ($h -eq [IntPtr]::Zero) { continue }
        try {
            $size = 8KB
            for ($try = 0; $try -lt 3; $try++) {
                $buf = $mar::AllocHGlobal($size)
                try {
                    $need = 0
                    if ($nt::NtQueryInformationProcess($h, 60, $buf, $size, [ref]$need) -eq 0) {
                        # a UNICODE_STRING: Length in bytes, MaximumLength, Buffer
                        $len = $mar::ReadInt16($buf) -band 0xFFFF
                        $text = $mar::PtrToStringUni($mar::ReadIntPtr($buf, [IntPtr]::Size), $len / 2)
                        $out.Add([pscustomobject]@{ Id = $id; CommandLine = $text })
                        break
                    }
                    if ($need -le $size) { break }   # failed for another reason than the size
                    $size = $need
                }
                finally { $mar::FreeHGlobal($buf) }
            }
        }
        finally { $null = $nt::CloseHandle($h) }
    }
    , $out.ToArray()
}

# sessionId -> live codex process id. Codex has no pid registry; resumed
# sessions carry their uuid on the command line. Freshly started ones can't be
# mapped and simply won't show as running.
# Without a codex process there is nothing to read (Get-Process is quick).
# On Windows the command lines come from the processes themselves
# (Get-CcrProcessCommandLine): up to v0.100 a CIM query of Win32_Process
# read them, about 1 s each time, once per codex account - and the desktop
# app's app-server daemons keep codex.exe processes alive all day, so it ran
# on nearly every start. CIM stays as the fallback. The listing makes the
# map once for all the codex accounts (Get-CcrCodexSession -Running).
function Get-CcrCodexRunningMap {
    $map = @{}
    try {
        $codex = @(Get-Process -Name codex -ErrorAction SilentlyContinue)
        if (-not $codex.Count) { return $map }
        $procs = if ($IsWindows) {
            $read = Get-CcrProcessCommandLine @($codex | ForEach-Object { $_.Id })
            if ($null -ne $read) { $read }
            else {
                Get-CimInstance Win32_Process -Filter "Name='codex.exe'" -ErrorAction Stop |
                    ForEach-Object { [pscustomobject]@{ Id = [int]$_.ProcessId; CommandLine = $_.CommandLine } }
            }
        }
        else {
            $codex | ForEach-Object { [pscustomobject]@{ Id = $_.Id; CommandLine = $_.CommandLine } }
        }
        foreach ($p in $procs) {
            if ($p.CommandLine -match '(?i)resume\s+([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})') {
                $map[$Matches[1]] = $p.Id
            }
        }
    }
    catch { }
    $map
}

# Best-effort curated-title overlay from codex's own catalog (state_N.sqlite,
# table threads). Codex 0.144+ does not auto-title conversations, but /rename
# fills `name`, and a few older versions filled `title` - pick those up when
# the DB is readable, fall back silently to first-prompt titles when not.
# Reads a private temp copy via winsqlite3.dll (ships with Windows 10/11).
function Initialize-CcrSqlite {
    if ('CcrSqlite' -as [type]) { return }
    if (-not [Environment]::Is64BitProcess) { throw 'ccr: 32-bit host, sqlite disabled' }
    # Windows ships winsqlite3.dll in System32; on macOS/Linux "sqlite3"
    # resolves to libsqlite3.dylib / libsqlite3.so (if absent, the overlay
    # silently degrades to first-prompt titles).
    $lib = if ($IsWindows) { 'winsqlite3.dll' } else { 'sqlite3' }
    # Emitted (New-CcrNativeType); the C# below, compiled, only when that fails.
    $p = [IntPtr]; $pp = [IntPtr].MakeByRefType()
    try {
        $null = New-CcrNativeType 'CcrSqlite' @(
            @{ Name = 'sqlite3_open_v2'; Dll = $lib; Returns = [int]; Params = @('utf8', $pp, [int], $p) }
            @{ Name = 'sqlite3_prepare_v2'; Dll = $lib; Returns = [int]; Params = @($p, 'utf8', [int], $pp, $p) }
            @{ Name = 'sqlite3_step'; Dll = $lib; Returns = [int]; Params = @($p) }
            @{ Name = 'sqlite3_column_text'; Dll = $lib; Returns = $p; Params = @($p, [int]) }
            @{ Name = 'sqlite3_finalize'; Dll = $lib; Returns = [int]; Params = @($p) }
            @{ Name = 'sqlite3_close_v2'; Dll = $lib; Returns = [int]; Params = @($p) }
        )
        return
    }
    catch { Write-Verbose "ccr: emitting the sqlite calls failed ($_), compiling them"; Write-CcrLog sqlite emit-failed -Err $_ }
    if ('CcrSqlite' -as [type]) { return }
    Add-Type -TypeDefinition (@'
using System;
using System.Runtime.InteropServices;
public static class CcrSqlite {
    const string Dll = "__CCRSQLITELIB__";
    [DllImport(Dll)] public static extern int sqlite3_open_v2([MarshalAs(UnmanagedType.LPUTF8Str)] string filename, out IntPtr db, int flags, IntPtr vfs);
    [DllImport(Dll)] public static extern int sqlite3_prepare_v2(IntPtr db, [MarshalAs(UnmanagedType.LPUTF8Str)] string sql, int nByte, out IntPtr stmt, IntPtr tail);
    [DllImport(Dll)] public static extern int    sqlite3_step(IntPtr stmt);
    [DllImport(Dll)] public static extern IntPtr sqlite3_column_text(IntPtr stmt, int col);
    [DllImport(Dll)] public static extern int    sqlite3_finalize(IntPtr stmt);
    [DllImport(Dll)] public static extern int    sqlite3_close_v2(IntPtr db);
}
'@ -replace '__CCRSQLITELIB__', $lib)
}

# The user's own words in a codex user message, '' when codex wrote it: the
# <environment_context> wrapper and other <tag> blocks, the project
# instructions (codex 0.159: "# AGENTS.md instructions for <dir>"). The IDE
# extension wraps the request itself: "# Context from my IDE setup: ... ##
# My request for Codex: <the request>".
function Get-CcrCodexPrompt([string]$Text) {
    if ($Text.StartsWith('<') -or $Text -match '^\s*#\s*AGENTS\.md instructions\b') { return '' }
    if ($Text -match '^\s*#\s*Context from my IDE setup\b') {
        $m = [regex]::Match($Text, '##\s*My request for Codex:?\s*([\s\S]*)$', 'IgnoreCase')
        return $(if ($m.Success) { $m.Groups[1].Value.Trim() } else { '' })
    }
    $Text
}

# An ISO time as codex writes it ("2026-09-22T08:28:53.704516Z") -> a key
# that sorts by time whatever the digits of the fraction; '' when unreadable.
function ConvertTo-CcrTsKey([string]$Raw) {
    $m = [regex]::Match("$Raw", '^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(?:\.(\d+))?')
    if (-not $m.Success) { return '' }
    "$($m.Groups[1].Value).$($m.Groups[2].Value.PadRight(6, '0').Substring(0, 6))"
}

# Names in session_index.jsonl-style files: id -> @{ Name; Ts; Raw }. In one
# file the last line of an id wins (codex's rule); across files the newest.
function Read-CcrCodexNameFile([string[]]$Paths) {
    $all = @{}
    foreach ($p in @($Paths)) {
        if (-not $p -or -not (Test-Path -LiteralPath $p)) { continue }
        $one = @{}
        try {
            foreach ($line in (Read-CcrHeadLines -Path $p)) {
                if (-not $line) { continue }
                try { $o = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
                if (-not $o.id -or -not "$($o.thread_name)") { continue }
                # the time as written (ConvertFrom-Json would turn it into a local DateTime)
                $raw = [regex]::Match($line, '"updated_at"\s*:\s*"([^"]*)"').Groups[1].Value
                $one["$($o.id)"] = @{ Name = "$($o.thread_name)"; Ts = (ConvertTo-CcrTsKey $raw); Raw = $raw }
            }
        }
        catch { continue }
        foreach ($k in $one.Keys) {
            if (-not $all.ContainsKey($k) -or [string]::CompareOrdinal($one[$k].Ts, $all[$k].Ts) -gt 0) { $all[$k] = $one[$k] }
        }
    }
    $all
}

# Codex keeps a conversation's name - the /rename one, or the one it gives by
# itself - in its local catalog and session_index.jsonl, never in the
# rollout. With the sessions folder linked into a synced folder (OneDrive), a
# name given on one PC would never reach the other: ccr carries it in
# <synced folder>.names.jsonl, next to the folder, never inside codex's
# tree. $null when the sessions folder is not a link.
function Get-CcrCodexSharedNamesPath([string]$RootPath) {
    try { $it = Get-Item -LiteralPath (Join-Path $RootPath 'sessions') -Force -ErrorAction Stop } catch { return $null }
    if (-not $it.LinkType) { return $null }
    $t = "$(@($it.Target)[0])" -replace '^\\\\\?\\', ''
    if (-not $t) { return $null }
    if (-not [IO.Path]::IsPathRooted($t)) { $t = Join-Path $RootPath $t }
    $t.TrimEnd('\', '/') + '.names.jsonl'
}

function Get-CcrCodexTitleMap {
    param([string]$RootPath = (Get-CcrCodexRoot))
    $map = @{}
    try {
        $stateDb = Get-ChildItem -LiteralPath $RootPath -Filter 'state_*.sqlite' -File -ErrorAction Stop |
            Where-Object { $_.BaseName -match '^state_\d+$' } |
            Sort-Object { [int]($_.BaseName -replace '^state_', '') } |
            Select-Object -Last 1
        # No early return here: the legacy index below must still be read
        # (a dir with no catalog yet - e.g. one a session was just moved to -
        # may carry names there). The catch is the one exit of this block.
        if (-not $stateDb) { throw 'no state_N.sqlite catalog in this dir' }
        Initialize-CcrSqlite

        # Snapshot db + wal/shm so the live catalog is never touched; the copy
        # is opened read-write so sqlite can replay a torn WAL tail.
        # -WhatIf:$false: these are internal temp snapshots, not user-visible
        # state - they must happen even when the caller runs with -WhatIf.
        # A failed copy prints nothing (it would land in the loader's line,
        # v0.101): the db's ends the overlay (catch below), a side file's is
        # left out as before.
        $tmp = Join-Path ([IO.Path]::GetTempPath()) "ccr-$PID-$($stateDb.Name)"
        Copy-Item -LiteralPath $stateDb.FullName -Destination $tmp -Force -ErrorAction Stop -WhatIf:$false -Confirm:$false
        foreach ($ext in '-wal', '-shm') {
            $side = $stateDb.FullName + $ext
            if (Test-Path -LiteralPath $side) { Copy-Item -LiteralPath $side -Destination ($tmp + $ext) -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
            else { Remove-Item -LiteralPath ($tmp + $ext) -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
        }
        try {
            $db = [IntPtr]::Zero
            if ([CcrSqlite]::sqlite3_open_v2($tmp, [ref]$db, 2, [IntPtr]::Zero) -ne 0) { throw 'catalog snapshot would not open' }
            try {
                $sql = "SELECT id, COALESCE(NULLIF(TRIM(name),''), CASE WHEN TRIM(title) <> '' AND title <> first_user_message THEN title END) FROM threads"
                $stmt = [IntPtr]::Zero
                if ([CcrSqlite]::sqlite3_prepare_v2($db, $sql, -1, [ref]$stmt, [IntPtr]::Zero) -ne 0) { throw 'threads table not readable' }
                try {
                    while ([CcrSqlite]::sqlite3_step($stmt) -eq 100) {
                        $id = [Runtime.InteropServices.Marshal]::PtrToStringUTF8([CcrSqlite]::sqlite3_column_text($stmt, 0))
                        $t = [Runtime.InteropServices.Marshal]::PtrToStringUTF8([CcrSqlite]::sqlite3_column_text($stmt, 1))
                        if ($id -and $t) { $map[$id] = $t }
                    }
                }
                finally { [void][CcrSqlite]::sqlite3_finalize($stmt) }
            }
            finally { [void][CcrSqlite]::sqlite3_close_v2($db) }
        }
        finally {
            foreach ($ext in '', '-wal', '-shm') { Remove-Item -LiteralPath ($tmp + $ext) -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
        }
    }
    catch { Write-Verbose "ccr: codex title overlay unavailable: $_"; Write-CcrLog codex titles-unread -Err $_ }

    # Historical rename names: codex <= 0.14x wrote them to session_index.jsonl
    # and current versions still honor them, but never migrated them into the
    # catalog. Catalog values win; the index fills the gaps (last entry per id).
    $localIdx = Join-Path $RootPath 'session_index.jsonl'
    $idx = Read-CcrCodexNameFile $localIdx
    foreach ($k in $idx.Keys) { if (-not $map.ContainsKey($k)) { $map[$k] = $idx[$k].Name } }

    # Names from the other PC (Get-CcrCodexSharedNamesPath): the newest name
    # of a conversation wins, wherever it was given. This PC's names go to the
    # shared file; a newer one from there also goes into the local
    # session_index.jsonl, which codex honours too.
    $shared = Get-CcrCodexSharedNamesPath $RootPath
    if ($shared) {
        try {
            $leaf = [IO.Path]::GetFileNameWithoutExtension($shared)
            $files = @(Get-ChildItem -LiteralPath (Split-Path -Parent $shared) -Filter "$leaf*.jsonl" -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
            $remote = Read-CcrCodexNameFile $files
            $mine = @{}   # id -> the time of this PC's name ('' = catalog only, no time)
            foreach ($k in $map.Keys) { $mine[$k] = if ($idx.ContainsKey($k) -and $idx[$k].Name -eq $map[$k]) { $idx[$k] } else { @{ Ts = ''; Raw = '' } } }
            $out = [System.Text.StringBuilder]::new()
            foreach ($k in @($map.Keys)) {
                if (-not $remote.ContainsKey($k) -or [string]::CompareOrdinal($mine[$k].Ts, $remote[$k].Ts) -gt 0) {
                    [void]$out.Append(([ordered]@{ id = $k; thread_name = $map[$k]; updated_at = $mine[$k].Raw } | ConvertTo-Json -Compress)).Append("`n")
                }
            }
            $in = [System.Text.StringBuilder]::new()
            foreach ($k in $remote.Keys) {
                $have = if ($mine.ContainsKey($k)) { $mine[$k].Ts } else { $null }
                if ($null -eq $have -or [string]::CompareOrdinal($remote[$k].Ts, $have) -gt 0) {
                    $map[$k] = $remote[$k].Name
                    # into codex's own index only with a time, as codex writes it
                    if ($remote[$k].Raw) { [void]$in.Append(([ordered]@{ id = $k; thread_name = $remote[$k].Name; updated_at = $remote[$k].Raw } | ConvertTo-Json -Compress)).Append("`n") }
                }
            }
            $utf8 = [Text.UTF8Encoding]::new($false)
            if ($out.Length) { [IO.File]::AppendAllText($shared, $out.ToString(), $utf8) }
            if ($in.Length) { [IO.File]::AppendAllText($localIdx, $in.ToString(), $utf8) }
        }
        catch { Write-Verbose "ccr: codex names not shared: $_"; Write-CcrLog codex names-unshared -Err $_ }
    }
    $map
}

# Rollout files grouped by thread id, oldest page first. A thread can span
# several files: with paginated history (the desktop app) an edited message
# starts a new page, rollout-<ts>-<thread id>_<page id>.jsonl, and the
# thread goes on there.
function Get-CcrCodexPages([object[]]$Files) {
    $uuid = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
    $out = [ordered]@{}
    foreach ($f in $Files) {
        $m = [regex]::Match($f.Name, "-($uuid)(?:_$uuid)?\.jsonl$")
        if (-not $m.Success) { continue }
        $tid = $m.Groups[1].Value
        if (-not $out.Contains($tid)) { $out[$tid] = [System.Collections.Generic.List[object]]::new() }
        $out[$tid].Add($f)
    }
    foreach ($tid in @($out.Keys)) { $out[$tid] = @($out[$tid] | Sort-Object Name) }
    $out
}

# The page without a suffix: session meta and first prompt.
function Get-CcrCodexHead([string]$ThreadId, [object[]]$Pages) {
    $h = @($Pages | Where-Object { $_.Name.EndsWith("-$ThreadId.jsonl", [StringComparison]::OrdinalIgnoreCase) })
    if ($h.Count) { $h[0] } else { $Pages[0] }
}

# The rollouts of one codex account: sessions\ and archived_sessions\ (codex
# archive moves a rollout there, see Restore-CcrCodexArchived), kept apart.
function Get-CcrCodexFiles([object]$Root) {
    $get = { param($d) @(Get-ChildItem -LiteralPath $d -Recurse -Filter 'rollout-*.jsonl' -File -ErrorAction SilentlyContinue) }
    $s = @(& $get (Join-Path $Root.Path 'sessions'))
    $a = @(& $get (Join-Path $Root.Path 'archived_sessions'))
    [pscustomobject]@{ Sessions = $s; Archived = $a; Count = $s.Count + $a.Count }
}

function Get-CcrCodexSession {
    [CmdletBinding()]
    param(
        # One entry from Get-CcrCodexRoots; omitted = the single default root.
        [object]$Root = $null,
        # Its rollouts, when the caller has counted them already
        # (Get-CcrCodexFiles; the loader's total).
        [object]$Files = $null,
        # The running map (Get-CcrCodexRunningMap), when the caller made it
        # once for every codex account.
        [hashtable]$Running = $null
    )
    if (-not $Root) { $Root = [pscustomobject]@{ Label = ''; Path = (Get-CcrCodexRoot); Default = $true } }
    $sessRoot = Join-Path $Root.Path 'sessions'
    # codex archive moves a rollout here (see Restore-CcrCodexArchived)
    $archRoot = Join-Path $Root.Path 'archived_sessions'
    if (-not (Test-Path -LiteralPath $sessRoot) -and -not (Test-Path -LiteralPath $archRoot)) { return @() }
    # <root>\history.jsonl, read only if a fallback is needed
    $hist = New-CcrHistory (Join-Path $Root.Path 'history.jsonl') 'session_id'
    $running = if ($null -ne $Running) { $Running } else { Get-CcrCodexRunningMap }
    $curated = Get-CcrCodexTitleMap -RootPath $Root.Path
    if ($null -eq $Files) { $Files = Get-CcrCodexFiles $Root }

    # One row per thread: title and folder from its head page, last activity
    # from its newest one.
    $threads = [System.Collections.Generic.List[object]]::new()
    foreach ($set in @($Files.Sessions), @($Files.Archived)) {
        $byId = Get-CcrCodexPages $set
        foreach ($tid in $byId.Keys) { $threads.Add([pscustomobject]@{ Id = $tid; Pages = $byId[$tid] }) }
    }
    $archPrefix = $archRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $out = foreach ($thread in $threads) {
        $pages = @($thread.Pages)
        if ($script:CcrLoad) { $script:CcrLoad.Done += $pages.Count }
        $file = Get-CcrCodexHead $thread.Id $pages
        $id = $thread.Id
        $cwd = $null
        $title = $null
        $skip = $false
        try {
            # Bounded, streaming head read - rollout files reach hundreds of MB,
            # and the title usually sits within the first ~10 lines.
            $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
            $fs = [System.IO.File]::Open($file.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
            try {
                $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
                $i = 0
                while ($i -lt 60 -and $fs.Position -lt 512KB) {
                    $line = $sr.ReadLine()
                    if ($null -eq $line) { break }
                    $i++
                    if ($i -eq 1) {
                        # session_meta: cwd, canonical id, thread_source filter.
                        try {
                            $meta = ($line | ConvertFrom-Json).payload
                            if ($meta.thread_source -and $meta.thread_source -ne 'user') { $skip = $true; break }
                            if ($meta.cwd) { $cwd = $meta.cwd }
                            if ($meta.session_id) { $id = $meta.session_id } elseif ($meta.id) { $id = $meta.id }
                        }
                        catch { }
                    }
                    elseif ($line.Contains('"response_item"') -and $line.Contains('"role":"user"')) {
                        # First real user prompt = title; codex's own user messages
                        # (the environment wrapper, AGENTS.md) are skipped.
                        try {
                            $p = ($line | ConvertFrom-Json).payload
                            if ($p.type -eq 'message' -and $p.role -eq 'user') {
                                foreach ($c in @($p.content)) {
                                    if ($c.text) {
                                        $own = Get-CcrCodexPrompt $c.text
                                        if ($own) { $title = ConvertTo-CcrTitle $own }
                                        break
                                    }
                                }
                                if ($title) { break }
                            }
                        }
                        catch { }
                    }
                }
                $sr.Dispose()
            }
            finally { $fs.Dispose() }
        }
        catch { Write-Verbose "ccr: skipping $($file.FullName): $_"; Write-CcrLog list skip-file @{ tool = 'codex'; acct = "$($Root.Label)"; file = $file.Name } -Err $_; continue }
        if ($skip) { continue }

        if ($cwd) { $cwd = $cwd -replace '^\\\\\?\\UNC\\', '\\' -replace '^\\\\\?\\', '' }
        else { $cwd = $HOME }
        if ($curated.ContainsKey($id)) { $title = ConvertTo-CcrTitle $curated[$id] }   # /rename wins
        if (-not $title) { $title = ConvertTo-CcrTitle (Get-CcrHistoryEntry $hist $id).text }
        if (-not $title) { $title = '(session)' }

        [pscustomobject]@{
            Tool         = 'codex'
            SessionId    = $id
            Title        = $title
            Cwd          = $cwd
            LastActivity = @($pages | ForEach-Object { Get-CcrCodexLastActivity $_ } | Sort-Object)[-1]
            Running      = $running.ContainsKey($id)
            ProcessId    = $running[$id]
            # Same fields as claude rows; codex writes no per-process registry,
            # so "open on another PC" and the background kind never apply.
            RunningOn    = ''
            RunKind      = ''
            RunStatus    = ''
            RunUpdated   = $null
            RunJobId     = ''
            Source       = $file.FullName
            Parts        = @($pages | ForEach-Object { $_.FullName })
            Root         = $Root.Label
            RootPath     = $Root.Path
            Local        = [bool]$Root.Local
            Archived     = $file.FullName.StartsWith($archPrefix, [StringComparison]::OrdinalIgnoreCase)
        }
    }
    @($out)
}

# =============================================================================
#  agy - Antigravity CLI (v0.103)
# =============================================================================

# The rows of a few queries on a live SQLite database, read from a copy: the
# database and its -wal / -shm go to a temp name first (as codex's catalog
# does above), so ccr never opens the tool's own files. $Queries: @{ Sql;
# Columns }. One list of rows per query, a row being its columns as text
# ($null for NULL); $null in place of a query that would not prepare (a
# table missing in that version). Throws when the copy cannot be made or
# opened.
function Read-CcrSqliteSnapshot {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][object[]]$Queries)
    Initialize-CcrSqlite
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "ccr-$PID-$([IO.Path]::GetFileName($Path))"
    Copy-Item -LiteralPath $Path -Destination $tmp -Force -ErrorAction Stop -WhatIf:$false -Confirm:$false
    foreach ($ext in '-wal', '-shm') {
        $side = $Path + $ext
        if (Test-Path -LiteralPath $side) { Copy-Item -LiteralPath $side -Destination ($tmp + $ext) -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
        else { Remove-Item -LiteralPath ($tmp + $ext) -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
    }
    $results = [System.Collections.Generic.List[object]]::new()
    try {
        $db = [IntPtr]::Zero
        if ([CcrSqlite]::sqlite3_open_v2($tmp, [ref]$db, 2, [IntPtr]::Zero) -ne 0) { throw "the copy of $Path would not open" }
        try {
            foreach ($q in $Queries) {
                $stmt = [IntPtr]::Zero
                if ([CcrSqlite]::sqlite3_prepare_v2($db, $q.Sql, -1, [ref]$stmt, [IntPtr]::Zero) -ne 0) { $results.Add($null); continue }
                $rows = [System.Collections.Generic.List[object]]::new()
                try {
                    while ([CcrSqlite]::sqlite3_step($stmt) -eq 100) {
                        $row = [string[]]::new($q.Columns)
                        for ($c = 0; $c -lt $q.Columns; $c++) { $row[$c] = [Runtime.InteropServices.Marshal]::PtrToStringUTF8([CcrSqlite]::sqlite3_column_text($stmt, $c)) }
                        $rows.Add($row)
                    }
                }
                finally { [void][CcrSqlite]::sqlite3_finalize($stmt) }
                $results.Add($rows)
            }
        }
        finally { [void][CcrSqlite]::sqlite3_close_v2($db) }
    }
    finally {
        foreach ($ext in '', '-wal', '-shm') { Remove-Item -LiteralPath ($tmp + $ext) -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
    }
    , $results
}

# A time from agy's index -> UTC: Unix time in seconds, milliseconds,
# microseconds or nanoseconds (told apart by size), or an ISO string; $null
# when it is missing, zero or unreadable.
function ConvertFrom-CcrAgyTime([string]$Raw) {
    $ic = [Globalization.CultureInfo]::InvariantCulture
    $n = 0.0
    if ([double]::TryParse("$Raw", [Globalization.NumberStyles]::Float, $ic, [ref]$n)) {
        if ($n -le 0) { return $null }
        $ms = if ($n -gt 1e17) { $n / 1e6 } elseif ($n -gt 1e14) { $n / 1e3 } elseif ($n -gt 1e11) { $n } else { $n * 1e3 }
        try { return [DateTimeOffset]::FromUnixTimeMilliseconds([long]$ms).UtcDateTime } catch { return $null }
    }
    $d = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse("$Raw", $ic, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$d)) { return $d.UtcDateTime }
    $null
}

# The folder of an agy conversation, from its index: a path, or a file:// URI
# as tools built on VS Code write them (file:///c%3A/Users/...), or a JSON
# list of either (the first counts). '' when there is none.
function ConvertFrom-CcrAgyWorkspace([string]$Raw) {
    $w = "$Raw".Trim()
    if ($w.StartsWith('[')) { try { $w = "$(@($w | ConvertFrom-Json -ErrorAction Stop)[0])".Trim() } catch { } }
    if (-not $w) { return '' }
    if ($w -match '^file://(.*)$') {
        # by hand: [Uri] keeps an escaped drive colon (c%3A) as /c:/...
        $rest = [Uri]::UnescapeDataString($Matches[1])
        $w = if ($rest.StartsWith('/')) { $rest } else { "//$rest" }   # file://server/share: a UNC path
        if ($w -match '^/[A-Za-z]:') { $w = $w.Substring(1) }
        if ($IsWindows) { $w = $w.Replace('/', '\') }
    }
    if ($IsWindows -and $w -match '^[a-z]:') { $w = $w.Substring(0, 1).ToUpperInvariant() + $w.Substring(1) }
    $w
}

# A conversation id agy could have written; anything else is never put on a
# command line.
$script:CcrAgyIdRe = '^[A-Za-z0-9][A-Za-z0-9_-]{7,63}$'

# conversation id -> live agy process id, from the command lines, as for
# codex: a conversation opened with --conversation / --resume / -r <id>
# carries its id there; one started fresh cannot be mapped.
function Get-CcrAgyRunningMap {
    $map = @{}
    try {
        $agy = @(Get-Process -Name agy -ErrorAction SilentlyContinue)
        if (-not $agy.Count) { return $map }
        $procs = if ($IsWindows) {
            $read = Get-CcrProcessCommandLine @($agy | ForEach-Object { $_.Id })
            if ($null -ne $read) { $read }
            else {
                Get-CimInstance Win32_Process -Filter "Name='agy.exe'" -ErrorAction Stop |
                    ForEach-Object { [pscustomobject]@{ Id = [int]$_.ProcessId; CommandLine = $_.CommandLine } }
            }
        }
        else { $agy | ForEach-Object { [pscustomobject]@{ Id = $_.Id; CommandLine = $_.CommandLine } } }
        foreach ($p in $procs) {
            if ("$($p.CommandLine)" -match '(?:^|\s)(?:--conversation|--resume|-r)(?:\s+|=)"?([A-Za-z0-9][A-Za-z0-9_-]{7,63})') { $map[$Matches[1]] = $p.Id }
        }
    }
    catch { }
    $map
}

# agy sets the terminal's title only through a `title` command in its
# settings, run at every change of state with the session as JSON on stdin:
# without one the tab keeps the title ccr gave it at the start, and a
# /rename never shows. So ccr hands each agy it starts one, for that session
# only (--settings <file>, never agy's own settings.json), printing
# "agy · <the conversation's title>" - not when agy's settings.json has a
# title of its own. agy runs it with cmd /c on Windows and sh -c elsewhere;
# the Windows one holds no double quote and none of & | < > ^ %, so it reads
# the same however agy quotes it for cmd.
$script:CcrAgyTitleScript = @'
$i=[IO.StreamReader]::new([Console]::OpenStandardInput(),[Text.UTF8Encoding]::new($false)).ReadToEnd(); $t=try{([string](ConvertFrom-Json $i).conversation_title).Trim()}catch{''}; if(-not $t){$t='new'}; $b=[Text.UTF8Encoding]::new($false).GetBytes('agy '+[char]0xB7+' '+$t); $o=[Console]::OpenStandardOutput(); $o.Write($b,0,$b.Length); $o.Flush()
'@
function Get-CcrAgyTitleArgs {
    $own = Join-Path (Get-CcrAgyRoot) 'settings.json'
    if (Test-Path -LiteralPath $own) {
        $raw = try { Get-Content -LiteralPath $own -Raw -ErrorAction Stop } catch { '' }
        $j = try { $raw | ConvertFrom-Json -ErrorAction Stop } catch { $null }
        if (($j -and $j.PSObject.Properties['title']) -or (-not $j -and "$raw" -match '"title"\s*:')) { Write-CcrLog agy title @{ result = "agy's own title command, in $own" }; return @() }
    }
    $state = Get-CcrStatePath
    if (-not $state) { return @() }
    $file = Join-Path (Split-Path -Parent $state) 'agy-title.json'
    $cmd = if ($IsWindows) { "pwsh -NoLogo -NoProfile -NonInteractive -Command $script:CcrAgyTitleScript" }
    else { "pwsh -NoLogo -NoProfile -NonInteractive -Command '$($script:CcrAgyTitleScript.Replace("'", '"'))'" }
    $json = [ordered]@{ title = [ordered]@{ type = 'command'; command = $cmd } } | ConvertTo-Json -Depth 3
    if (-not $WhatIfPreference) {
        try {
            $have = if (Test-Path -LiteralPath $file) { Get-Content -LiteralPath $file -Raw -ErrorAction Stop } else { '' }
            if ($have -ne $json) {
                New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force -WhatIf:$false | Out-Null
                Set-Content -LiteralPath $file -Value $json -NoNewline -Encoding utf8NoBOM -ErrorAction Stop -WhatIf:$false
            }
        }
        catch { Write-CcrLog agy title-failed @{ file = $file } -Err $_; return @() }
    }
    Write-CcrLog agy title @{ result = 'ccr names the tab'; file = $file }
    @('--settings', $file)
}

# agy's conversations, one row each, with the fields of claude's and codex's.
# agy keeps one SQLite database per conversation (conversations/<id>.db) and
# an index of them all, conversation_summaries.db. Its table
# conversation_summaries has a row per conversation as soon as it starts
# (title - the /rename one too -, first prompt, workspace_uris, last change,
# parent for a subagent); the search table conversations_fts gets a header
# row (chunk_index -1, with an archived flag) only when agy indexes it, later.
# Both are read, the summaries first (agy 1.5.22); conversation_parents ties a
# subagent's conversation to its parent. Subagents and archived conversations
# are left out; one without a title is named by its first prompt.
function Get-CcrAgySession {
    [CmdletBinding()]
    param([hashtable]$Running = $null)
    $root = Get-CcrAgyRoot
    $index = Join-Path $root 'conversation_summaries.db'
    if (-not (Test-Path -LiteralPath $index)) { return @() }
    try {
        $res = Read-CcrSqliteSnapshot -Path $index -Queries @(
            @{ Sql = 'SELECT conversation_id, title, preview, workspace_uris, last_modified_time, parent_conversation_id, nesting_depth FROM conversation_summaries'; Columns = 7 }
            @{ Sql = 'SELECT conversation_id, title, workspace, last_modified_time, archived FROM conversations_fts WHERE chunk_index = -1'; Columns = 5 }
            @{ Sql = 'SELECT conversation_id FROM conversation_parents'; Columns = 1 }
            @{ Sql = 'SELECT conversation_id, substr(user_body, 1, 400) FROM conversations_fts WHERE chunk_index = 0'; Columns = 2 }
        )
    }
    catch { Write-Verbose "ccr: agy's index is unreadable: $_"; Write-CcrLog agy unreadable -Err $_; return @() }
    if ($null -eq $res[0] -and $null -eq $res[1]) { Write-Verbose "ccr: agy's index has neither conversation_summaries nor conversations_fts - a newer agy? (docs/agy.md)"; Write-CcrLog agy no-tables; return @() }
    $skip = @{}
    foreach ($r in @($res[2])) { if ($r) { $skip["$($r[0])"] = $true } }
    foreach ($r in @($res[1])) { if ($r -and "$($r[4])" -eq '1') { $skip["$($r[0])"] = $true } }
    $first = @{}
    foreach ($r in @($res[3])) { if ($r -and $r[1]) { $first["$($r[0])"] = ("$($r[1])" -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1) } }
    # id -> title, folder, time: the summaries first, then what only the
    # search table has.
    $rows = [ordered]@{}
    foreach ($r in @($res[0])) {
        if (-not $r) { continue }
        if ("$($r[5])" -or ("$($r[6])" -and "$($r[6])" -ne '0')) { $skip["$($r[0])"] = $true; continue }   # a subagent's
        $t = if ("$($r[1])".Trim()) { "$($r[1])" } else { "$($r[2])" }
        $rows["$($r[0])"] = @($t, "$($r[3])", "$($r[4])")
    }
    foreach ($r in @($res[1])) {
        if ($r -and -not $rows.Contains("$($r[0])")) { $rows["$($r[0])"] = @("$($r[1])", "$($r[2])", "$($r[3])") }
    }
    $running = if ($null -ne $Running) { $Running } else { Get-CcrAgyRunningMap }
    $convDir = Join-Path $root 'conversations'
    $out = foreach ($id in $rows.Keys) {
        if ($id -notmatch $script:CcrAgyIdRe -or $skip.ContainsKey($id)) { continue }
        $v = $rows[$id]
        $db = Join-Path $convDir "$id.db"
        $title = ConvertTo-CcrTitle $v[0]
        if (-not $title -and $first.ContainsKey($id)) { $title = ConvertTo-CcrTitle $first[$id] }
        if (-not $title) { $title = '(session)' }
        $cwd = ConvertFrom-CcrAgyWorkspace $v[1]
        if (-not $cwd) { $cwd = $HOME }
        $last = ConvertFrom-CcrAgyTime $v[2]
        if (-not $last) { $last = if (Test-Path -LiteralPath $db) { (Get-Item -LiteralPath $db).LastWriteTimeUtc } else { [datetime]::new(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc) } }
        [pscustomobject]@{
            Tool         = 'agy'
            SessionId    = $id
            Title        = $title
            Cwd          = $cwd
            LastActivity = $last
            Running      = $running.ContainsKey($id)
            ProcessId    = $running[$id]
            # agy writes no per-process registry either: no "open on another
            # PC", no background kind.
            RunningOn    = ''
            RunKind      = ''
            RunStatus    = ''
            RunUpdated   = $null
            RunJobId     = ''
            Source       = $db
            Parts        = @($db, "$db-wal", "$db-shm")
            Root         = ''
            RootPath     = $root
            Local        = $false
            Archived     = $false
        }
    }
    Write-CcrLog agy list @{ summaries = @(@($res[0]) | Where-Object { $_ }).Count; indexed = @(@($res[1]) | Where-Object { $_ }).Count; skipped = $skip.Count; rows = @($out | Where-Object { $_ }).Count }
    @($out)
}

# =============================================================================
#  token usage (Ctrl+K column, Ctrl+J details)
# =============================================================================

# Per-session token consumption inside a time window, read from the files
# the tools write anyway: claude appends a usage block to every assistant
# turn (deduplicated by message id - content blocks repeat it), codex a
# token_count event per turn with last_token_usage (that turn's delta) and
# the rate-limit meter it saw. Full streaming reads, so only on demand.
function New-CcrUsage {
    [pscustomobject]@{ Turns = 0; Input = 0; CacheWrite = 0; CacheRead = 0; Output = 0; Thinking = 0; Total = 0
        Models = @{}; Buckets = @{}; Limit5h = $null; Limit7d = $null; Reset5h = $null; Reset7d = $null }
}

function Add-CcrUsageTurn([object]$u, [datetime]$ts, [string]$model, [long]$in, [long]$cw, [long]$cr, [long]$out, [long]$think) {
    $u.Turns++
    $u.Input += $in; $u.CacheWrite += $cw; $u.CacheRead += $cr; $u.Output += $out; $u.Thinking += $think
    $total = $in + $cw + $cr + $out
    $u.Total += $total
    if (-not $model) { $model = '?' }
    $u.Models[$model] = [long]($u.Models[$model]) + $total
    $b = [long]([DateTimeOffset]$ts.ToUniversalTime()).ToUnixTimeSeconds()
    $b = $b - ($b % 1800)   # 30-minute buckets
    $u.Buckets[$b] = [long]($u.Buckets[$b]) + $total
}

function ConvertTo-CcrUtc([string]$Iso) {
    try { [datetime]::Parse($Iso, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) } catch { $null }
}

# When a codex conversation was last written to: the time on the last line of
# its rollout (every line starts with {"timestamp":...}). Not the file's own
# time: codex appends from the desktop app, the IDE extension and subagents
# without moving LastWriteTime, which stays at the conversation's start - a
# conversation used in the app this morning read "22h". The file's time is
# the fallback, for a last line longer than the window.
function Get-CcrCodexLastActivity([System.IO.FileInfo]$File) {
    foreach ($n in 64KB, 1MB) {
        try { $tail = Read-CcrFileWindow -Path $File.FullName -Bytes $n -From Tail } catch { break }
        $tm = Find-CcrMatch $tail '{"timestamp":"' '\{"timestamp":"([^"]+)"' -Last -LineStart
        if ($null -ne $tm) {
            $ts = ConvertTo-CcrUtc $tm
            if ($ts) { return $ts }
            break
        }
        if ($File.Length -le $n) { break }
    }
    $File.LastWriteTimeUtc
}

function Read-CcrClaudeUsage([string]$Path, [datetime]$SinceUtc, [object]$u) {
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
    $turns = [ordered]@{}   # message id -> last seen values (final usage of the message)
    try {
        $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
        while ($null -ne ($line = $sr.ReadLine())) {
            if (-not $line.Contains('"type":"assistant"') -or -not $line.Contains('"usage":{')) { continue }
            $mTs = [regex]::Match($line, '"timestamp":"([^"]+)"')
            $ts = if ($mTs.Success) { ConvertTo-CcrUtc $mTs.Groups[1].Value } else { $null }
            if (-not $ts -or $ts -lt $SinceUtc) { continue }
            $mId = [regex]::Match($line, '"id":"(msg_[^"]+)"')
            $id = if ($mId.Success) { $mId.Groups[1].Value } else { "line$($turns.Count)" }
            $mModel = [regex]::Match($line, '"model":"([^"]+)"')
            $rest = $line.Substring($line.IndexOf('"usage":{'))
            $n = @{}
            foreach ($k in 'input_tokens', 'cache_creation_input_tokens', 'cache_read_input_tokens', 'output_tokens', 'thinking_tokens') {
                $mm = [regex]::Match($rest, '"' + $k + '":(\d+)')   # first occurrence = the top-level value
                $n[$k] = if ($mm.Success) { [long]$mm.Groups[1].Value } else { 0L }
            }
            $turns[$id] = @{ Ts = $ts; Model = $mModel.Groups[1].Value; N = $n }
        }
        $sr.Dispose()
    }
    finally { $fs.Dispose() }
    foreach ($t in $turns.Values) {
        Add-CcrUsageTurn $u $t.Ts $t.Model $t.N['input_tokens'] $t.N['cache_creation_input_tokens'] $t.N['cache_read_input_tokens'] $t.N['output_tokens'] $t.N['thinking_tokens']
    }
}

function Read-CcrCodexUsage([string]$Path, [datetime]$SinceUtc, [object]$u) {
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
    $model = ''
    try {
        $sr = [System.IO.StreamReader]::new($fs, [System.Text.Encoding]::UTF8, $true)
        while ($null -ne ($line = $sr.ReadLine())) {
            if ($line.Contains('"turn_context"')) {
                $mm = [regex]::Match($line, '"model":"([^"]+)"')
                if ($mm.Success) { $model = $mm.Groups[1].Value }
                continue
            }
            if (-not $line.Contains('"token_count"')) { continue }
            $mTs = [regex]::Match($line, '"timestamp":"([^"]+)"')
            $ts = if ($mTs.Success) { ConvertTo-CcrUtc $mTs.Groups[1].Value } else { $null }
            if (-not $ts -or $ts -lt $SinceUtc) { continue }
            $iLast = $line.IndexOf('"last_token_usage":{')
            if ($iLast -lt 0) { continue }
            $rest = $line.Substring($iLast)
            $n = @{}
            foreach ($k in 'input_tokens', 'cached_input_tokens', 'cache_write_input_tokens', 'output_tokens', 'reasoning_output_tokens') {
                $mm = [regex]::Match($rest, '"' + $k + '":(\d+)')
                $n[$k] = if ($mm.Success) { [long]$mm.Groups[1].Value } else { 0L }
            }
            # codex counts cached input inside input_tokens; split it out.
            Add-CcrUsageTurn $u $ts $model ($n['input_tokens'] - $n['cached_input_tokens']) $n['cache_write_input_tokens'] $n['cached_input_tokens'] $n['output_tokens'] $n['reasoning_output_tokens']
            # The meter: each window by its length, not its slot - on a plan
            # without the 5-hour window (prolite) the week is "primary".
            foreach ($slot in 'primary', 'secondary') {
                $mw = [regex]::Match($line, '"' + $slot + '":\{"used_percent":([0-9.]+),"window_minutes":(\d+),"resets_at":(\d+)')
                if (-not $mw.Success) { continue }
                $pw = [double]::Parse($mw.Groups[1].Value, [cultureinfo]::InvariantCulture)
                if ([long]$mw.Groups[2].Value -le 360) { $u.Limit5h = $pw; $u.Reset5h = [long]$mw.Groups[3].Value }
                else { $u.Limit7d = $pw; $u.Reset7d = [long]$mw.Groups[3].Value }
            }
        }
        $sr.Dispose()
    }
    finally { $fs.Dispose() }
}

# Every file a conversation lives in that is still on disk: the pages of a
# codex thread (see Get-CcrCodexPages), else just the transcript.
function Get-CcrSessionParts([object]$Session) {
    $parts = if ($Session.PSObject.Properties['Parts'] -and $Session.Parts) { @($Session.Parts) }
    elseif ($Session.Source) { @($Session.Source) }
    else { @() }
    @($parts | Where-Object { Test-Path -LiteralPath $_ })
}

# Usage of one session since $SinceUtc, or $null when it had no turn in the
# window. Only files written inside the window are read (claude: the
# transcript and the subagent transcripts in its sidecar dir; codex: every
# page of the thread).
function Get-CcrSessionUsage {
    param([Parameter(Mandatory)][object]$Session, [Parameter(Mandatory)][datetime]$SinceUtc)
    # agy's per-step usage sits in its SQLite files: not read yet (docs/agy.md).
    if ($Session.Tool -notin 'claude', 'codex') { return $null }
    $files = @(Get-CcrSessionParts $Session | ForEach-Object { Get-Item -LiteralPath $_ })
    if ($Session.Tool -eq 'claude' -and $Session.Source) {
        $side = Join-Path (Split-Path -Parent $Session.Source) $Session.SessionId
        if (Test-Path -LiteralPath $side) { $files += @(Get-ChildItem -LiteralPath $side -Recurse -Filter *.jsonl -File -ErrorAction SilentlyContinue) }
    }
    # A codex rollout's own time can be stale (Get-CcrCodexLastActivity).
    $files = @($files | Where-Object { $(if ($Session.Tool -eq 'codex') { $Session.LastActivity } else { $_.LastWriteTimeUtc }) -ge $SinceUtc })
    if ($files.Count -eq 0) { return $null }
    $u = New-CcrUsage
    foreach ($f in $files) {
        try { if ($Session.Tool -eq 'claude') { Read-CcrClaudeUsage $f.FullName $SinceUtc $u } else { Read-CcrCodexUsage $f.FullName $SinceUtc $u } }
        catch { Write-Verbose "ccr: usage of $($f.FullName) unreadable: $_"; Write-CcrLog usage unreadable @{ file = $f.Name } -Err $_ }
    }
    if ($u.Turns -eq 0) { return $null }
    $u
}

# 1234 -> "1.2k", 845321 -> "845k", 1234567 -> "1.2M".
function Format-CcrTokens([long]$N) {
    $ic = [cultureinfo]::InvariantCulture
    if ($N -ge 1000000) { ($N / 1e6).ToString('0.#', $ic) + 'M' }
    elseif ($N -ge 10000) { ($N / 1e3).ToString('0', $ic) + 'k' }
    elseif ($N -ge 1000) { ($N / 1e3).ToString('0.#', $ic) + 'k' }
    else { "$N" }
}

# The share of the window's tokens: "(52%)", "(<1%)" for a rounded 0.
function Format-CcrShare([long]$N, [long]$Total) {
    if (-not $Total -or -not $N) { return '(0%)' }
    $pct = [int][Math]::Round(100 * $N / $Total)
    if ($pct -eq 0) { '(<1%)' } else { "($pct%)" }
}

# Details page (Ctrl+J): the split of the tokens, the models, a 30-minute
# timeline of the window, and - codex only - the rate-limit meter the
# session saw at its last turn. Claude Code does not record its meter.
function Show-CcrUsagePage {
    param(
        [Parameter(Mandatory)][object]$Session, [object]$Usage, [int]$Hours, [datetime]$SinceUtc,
        # Every listed session with turns in the window, as @{ Session; Usage },
        # for the split of the window session by session.
        [object[]]$All = @()
    )
    $ic = [cultureinfo]::InvariantCulture
    $dot = [char]0x00B7
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("`e[1mToken usage`e[22m  $($Session.Tool) $dot $($Session.Title)")
    $lines.Add("`e[2mlast $Hours h (since $($SinceUtc.ToLocalTime().ToString('yyyy-MM-dd HH:mm'))) $dot Esc back`e[22m")
    $lines.Add("  folder:  $(Format-CcrCwd $Session.Cwd 70)$(if ($Session.Root) { "   account: $($Session.Root)" })")
    if ($Session.Tool -notin 'claude', 'codex') {
        $lines.Add('')
        $lines.Add("  `e[2m$($Session.Tool): token usage is not read yet (it sits in the conversation's database); /usage inside it shows the account's quota`e[22m")
    }
    elseif (-not $Usage) {
        $lines.Add('')
        $lines.Add("  `e[2mno turn in this window`e[22m")
    }
    else {
        $models = ($Usage.Models.GetEnumerator() | Sort-Object Value -Descending | ForEach-Object { "$($_.Key) ($(Format-CcrTokens $_.Value))" }) -join ', '
        $lines.Add("  turns:   $($Usage.Turns) $dot models: $models")
        $lines.Add('')
        $lines.Add("  fresh input   $($Usage.Input.ToString('N0', $ic).PadLeft(12))")
        $lines.Add("  cache write   $($Usage.CacheWrite.ToString('N0', $ic).PadLeft(12))")
        $lines.Add("  cache read    $($Usage.CacheRead.ToString('N0', $ic).PadLeft(12))")
        $lines.Add("  output        $($Usage.Output.ToString('N0', $ic).PadLeft(12))  `e[2m(thinking $($Usage.Thinking.ToString('N0', $ic)))`e[22m")
        $lines.Add("  `e[1mtotal         $($Usage.Total.ToString('N0', $ic).PadLeft(12))`e[22m")
        $lines.Add('')
        $lines.Add("  `e[2mtimeline, 30-minute buckets (local time):`e[22m")
        $max = ($Usage.Buckets.Values | Measure-Object -Maximum).Maximum
        foreach ($b in ($Usage.Buckets.Keys | Sort-Object)) {
            $t = [DateTimeOffset]::FromUnixTimeSeconds([long]$b).ToLocalTime()
            $bar = [string]([char]0x2588) * [Math]::Max(1, [int][Math]::Round(30 * $Usage.Buckets[$b] / $max))
            $lines.Add("  $($t.ToString('HH:mm'))  `e[33m$bar`e[39m $(Format-CcrTokens $Usage.Buckets[$b])")
        }
        $lines.Add('')
        if ($Session.Tool -eq 'codex') {
            if ($null -ne $Usage.Limit5h -or $null -ne $Usage.Limit7d) {
                $parts = @()
                if ($null -ne $Usage.Limit5h) {
                    $parts += "5 h $($Usage.Limit5h.ToString('0', $ic))%$(if ($Usage.Reset5h) { " (resets $([DateTimeOffset]::FromUnixTimeSeconds($Usage.Reset5h).LocalDateTime.ToString('HH:mm', $ic)))" })"
                }
                if ($null -ne $Usage.Limit7d) {
                    $parts += "7 d $($Usage.Limit7d.ToString('0', $ic))%$(if ($Usage.Reset7d) { " (resets $([DateTimeOffset]::FromUnixTimeSeconds($Usage.Reset7d).LocalDateTime.ToString('ddd d HH:mm', $ic)))" })"
                }
                $lines.Add("  rate limit seen at the last turn: $($parts -join " $dot ")")
            }
            else { $lines.Add("  `e[2mrate limit: not recorded in this rollout`e[22m") }
        }
        else { $lines.Add("  `e[2mrate limit: Claude Code does not record its meter in the transcript`e[22m") }
    }
    # The window split session by session: every listed session with turns
    # in it, largest first, with its share; the highlighted one is marked.
    $all = @($All | Where-Object { $_.Usage } | Sort-Object { $_.Usage.Total } -Descending)
    if ($all.Count) {
        $sum = ($all | ForEach-Object { $_.Usage.Total } | Measure-Object -Sum).Sum
        $lines.Add('')
        $lines.Add("  `e[1mthe window, session by session`e[22m  `e[2m$($all.Count) session$(if ($all.Count -ne 1) { 's' }) $dot $(Format-CcrTokens $sum) tokens`e[22m")
        $h = 40
        try { $h = [Console]::WindowHeight } catch { }
        $room = [Math]::Max(3, $h - $lines.Count - 2)
        $shown = 0
        foreach ($e in $all) {
            if ($shown -ge $room) { $lines.Add("  `e[2m... $($all.Count - $shown) more`e[22m"); break }
            $me = ($e.Session.Tool -eq $Session.Tool -and $e.Session.SessionId -eq $Session.SessionId)
            $pct = (Format-CcrShare $e.Usage.Total $sum).Trim('(', ')')
            $tc = Get-CcrToolColor $e.Session.Tool
            $acct = if ($e.Session.Root) { " `e[35m$($e.Session.Root)`e[39m" } else { '' }
            $row = "  $(if ($me) { "`e[32m>`e[39m" } else { ' ' }) $($pct.PadLeft(4))  `e[33m$((Format-CcrTokens $e.Usage.Total).PadLeft(6))`e[39m  $tc$($e.Session.Tool.PadRight(6))`e[39m$acct  $($e.Session.Title)"
            $lines.Add($row)
            $shown++
        }
    }
    Write-CcrScreen $lines
    [void][Console]::ReadKey($true)
}

# =============================================================================
#  deletion
# =============================================================================

# Permanently delete one conversation's on-disk data. Returns $true on success.
function Remove-CcrSessionData {
    param([Parameter(Mandatory)][object]$Session)
    if ($Session.Tool -eq 'codex') {
        # Codex keeps a catalog besides the rollout file, so let its own CLI do
        # the delete; fall back to removing every rollout page directly.
        # The session's own account dir must be CODEX_HOME for the call, or
        # codex looks in the default dir and misses it (leaving the account's
        # catalog stale).
        # Since codex 0.159 `codex delete <id>` asks for a confirmation and,
        # with its output captured here, refuses ("cannot confirm session
        # deletion without an interactive terminal"): --force skips it, and ccr
        # has asked already. A codex without --force gets the plain command,
        # with nothing on stdin, so it can never wait for an answer.
        $ok = $false
        $prevHome = $env:CODEX_HOME
        if ($Session.PSObject.Properties['RootPath'] -and $Session.RootPath) { $env:CODEX_HOME = $Session.RootPath }
        try {
            $null = & codex delete --force $Session.SessionId 2>&1
            $ok = ($LASTEXITCODE -eq 0)
            if (-not $ok) {
                $null = '' | & codex delete $Session.SessionId 2>&1
                $ok = ($LASTEXITCODE -eq 0)
            }
        }
        catch { $ok = $false }
        finally { $env:CODEX_HOME = $prevHome }
        if (-not $ok) {
            $pages = @(Get-CcrSessionParts $Session)
            foreach ($p in $pages) { Remove-Item -LiteralPath $p -Force }
            $ok = $pages.Count -gt 0
        }
        return $ok
    }
    if ($Session.Tool -eq 'agy') {
        # agy's own command: it removes the conversation's database together
        # with its subagents and backups. Never the files by hand - agy's
        # background queries recreated a deleted .db as an empty one (its
        # changelog), and the command knows where everything sits.
        try { $null = & agy conversations clean $Session.SessionId --yes 2>&1; return ($LASTEXITCODE -eq 0) }
        catch { return $false }
    }
    if ($Session.Tool -ne 'claude') { return $false }
    # Claude: the transcript plus its optional sidecar dir (custom title,
    # subagent transcripts, stored tool results).
    if (-not $Session.Source -or -not (Test-Path -LiteralPath $Session.Source)) { return $false }
    Remove-Item -LiteralPath $Session.Source -Force
    $sidecar = Join-Path (Split-Path -Parent $Session.Source) $Session.SessionId
    if (Test-Path -LiteralPath $sidecar) { Remove-Item -LiteralPath $sidecar -Recurse -Force }
    $true
}

# Close a conversation that runs on this machine; the transcript is never
# touched. A claude background session goes through claude's own
# `claude stop <id>` (its account dir selected); anything else - and a stop
# that did not work - by ending the process tree, politely first, then by
# force after 3 s. Returns $true when the process is gone.
function Stop-CcrSession {
    param([Parameter(Mandatory)][object]$Session)
    $procId = $Session.ProcessId
    function Wait-CcrGone([int]$Id, [int]$Ms) {
        for ($w = 0; $w -lt $Ms; $w += 200) { if (-not (Get-Process -Id $Id -ErrorAction SilentlyContinue)) { return $true }; Start-Sleep -Milliseconds 200 }
        -not (Get-Process -Id $Id -ErrorAction SilentlyContinue)
    }
    if ($Session.Tool -eq 'claude' -and $Session.RunKind -eq 'bg') {
        $prev = $env:CLAUDE_CONFIG_DIR
        if ($Session.RootPath) { $env:CLAUDE_CONFIG_DIR = $Session.RootPath }
        try {
            # `claude stop` takes the short job id (what `claude --bg` prints and
            # the registry keeps as jobId), not the session id: the first eight
            # characters of it when the entry predates jobId.
            $job = if ($Session.RunJobId) { $Session.RunJobId } else { "$($Session.SessionId)".Substring(0, [Math]::Min(8, "$($Session.SessionId)".Length)) }
            $null = & claude stop $job 2>&1
            if ($LASTEXITCODE -eq 0 -and (-not $procId -or (Wait-CcrGone $procId 3000))) { return $true }
        }
        catch { }
        finally { $env:CLAUDE_CONFIG_DIR = $prev }
    }
    if (-not $procId) { return $false }
    if ($IsWindows) { $null = & taskkill /PID $procId /T 2>&1 } else { $null = & kill -TERM $procId 2>&1 }
    if (($LASTEXITCODE -eq 0) -and (Wait-CcrGone $procId 3000)) { return $true }
    if ($IsWindows) { $null = & taskkill /PID $procId /T /F 2>&1 } else { $null = & kill -KILL $procId 2>&1 }
    Wait-CcrGone $procId 3000
}

# Ctrl+F: bring the window of a conversation running here to the front,
# select its tab and make it blink. Returns '' when done, else why not.
# The work runs in a separate hidden PowerShell: it attaches to the
# conversation's console, and a pwsh host attached to another console breaks
# (verified 2026-10-15). From that console: its window - Windows Terminal's
# pseudo window, owned by the WT window, or a conhost window - and its title.
# The tab: the console gets a title nobody else has for a moment, UI
# Automation finds the WT tab showing it and selects it, the title goes back.
# Then the window comes to the front (restored if minimized; AttachThreadInput
# lets a background process do it), flashes in the taskbar, and the tab's
# title blinks three times.
function Show-CcrSessionWindow {
    param([Parameter(Mandatory)][object]$Session)
    $result = Join-Path ([IO.Path]::GetTempPath()) "ccr-find-$([guid]::NewGuid().ToString('N')).txt"
    $child = @'
$ErrorActionPreference = 'Stop'
$target = [uint32]__PID__
$resultFile = '__RESULT__'
Add-Type -TypeDefinition @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class CcrWin {
  [DllImport("kernel32.dll")] static extern bool FreeConsole();
  [DllImport("kernel32.dll")] static extern bool AttachConsole(uint pid);
  [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode)] static extern uint GetConsoleTitle(StringBuilder t, uint n);
  [DllImport("kernel32.dll", CharSet=CharSet.Unicode)] static extern bool SetConsoleTitle(string t);
  [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr h, uint flags);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
  [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr h, int cmd);
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, IntPtr pid);
  [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
  [DllImport("user32.dll")] static extern bool AttachThreadInput(uint a, uint b, bool attach);
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] static extern bool BringWindowToTop(IntPtr h);
  [StructLayout(LayoutKind.Sequential)] struct FLASHWINFO { public uint cbSize; public IntPtr hwnd; public uint dwFlags; public uint uCount; public uint dwTimeout; }
  [DllImport("user32.dll")] static extern bool FlashWindowEx(ref FLASHWINFO f);
  public static string ClassOf(IntPtr h) { var s = new StringBuilder(256); GetClassName(h, s, 256); return s.ToString(); }
  public static IntPtr Console(uint pid, out string title) {
    title = null;
    FreeConsole();
    if (!AttachConsole(pid)) return IntPtr.Zero;
    try { var t = new StringBuilder(1024); GetConsoleTitle(t, 1024); title = t.ToString(); return GetConsoleWindow(); }
    finally { FreeConsole(); }
  }
  public static bool Title(uint pid, string title) {
    FreeConsole();
    if (!AttachConsole(pid)) return false;
    try { return SetConsoleTitle(title); } finally { FreeConsole(); }
  }
  public static IntPtr TopLevel(IntPtr con) { var h = GetAncestor(con, 3); return h != IntPtr.Zero ? h : con; }
  public static bool Front(IntPtr h) {
    if (IsIconic(h)) ShowWindow(h, 9);
    uint me = GetCurrentThreadId(), them = GetWindowThreadProcessId(GetForegroundWindow(), IntPtr.Zero);
    bool att = them != 0 && them != me && AttachThreadInput(me, them, true);
    try { BringWindowToTop(h); return SetForegroundWindow(h); }
    finally { if (att) AttachThreadInput(me, them, false); }
  }
  public static void Flash(IntPtr h, uint n) {
    var f = new FLASHWINFO { hwnd = h, dwFlags = 3, uCount = n, dwTimeout = 0 };
    f.cbSize = (uint)Marshal.SizeOf(f);
    FlashWindowEx(ref f);
  }
}
"@
try {
    $title = $null
    $con = [CcrWin]::Console($target, [ref]$title)
    if ($con -eq [IntPtr]::Zero) { [IO.File]::WriteAllText($resultFile, 'noconsole'); return }
    $top = [CcrWin]::TopLevel($con)
    $tab = $false
    if ([CcrWin]::ClassOf($top) -eq 'CASCADIA_HOSTING_WINDOW_CLASS') {
        $mark = "ccr-find-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        try {
            Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
            [void][CcrWin]::Title($target, $mark)
            $win = [Windows.Automation.AutomationElement]::FromHandle($top)
            $isTab = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty, [Windows.Automation.ControlType]::TabItem)
            for ($i = 0; $i -lt 20 -and -not $tab; $i++) {
                foreach ($el in $win.FindAll([Windows.Automation.TreeScope]::Descendants, $isTab)) {
                    if ($el.Current.Name.Contains($mark)) {
                        $el.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
                        $tab = $true
                        break
                    }
                }
                if (-not $tab) { Start-Sleep -Milliseconds 100 }
            }
        }
        finally { [void][CcrWin]::Title($target, $title) }
    }
    $front = [CcrWin]::Front($top)
    [IO.File]::WriteAllText($resultFile, "$(if ($tab) { 'tab' } else { 'window' }) $front $([CcrWin]::ClassOf($top))")
    [CcrWin]::Flash($top, 4)
    $blink = "$([char]0x25B6)$([char]0x25B6)$([char]0x25B6) $title $([char]0x25C0)$([char]0x25C0)$([char]0x25C0)"
    for ($i = 0; $i -lt 3; $i++) {
        [void][CcrWin]::Title($target, $blink); Start-Sleep -Milliseconds 300
        [void][CcrWin]::Title($target, $title); Start-Sleep -Milliseconds 300
    }
}
catch { if (-not (Test-Path -LiteralPath $resultFile)) { [IO.File]::WriteAllText($resultFile, "error $_") } }
finally {
    # ccr reads the answer as soon as it is there
    Start-Sleep -Milliseconds 1000
    Remove-Item -LiteralPath $resultFile -ErrorAction SilentlyContinue
}
'@
    $child = $child.Replace('__PID__', "$([int]$Session.ProcessId)").Replace('__RESULT__', $result.Replace("'", "''"))
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($child))
    $exe = (Get-Process -Id $PID).Path
    try { $p = Start-Process -FilePath $exe -ArgumentList '-NoProfile', '-NonInteractive', '-EncodedCommand', $enc -WindowStyle Hidden -PassThru }
    catch { return "ccr: could not start the helper that finds windows: $_" }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path -LiteralPath $result) -and -not $p.HasExited -and $sw.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 100 }
    Start-Sleep -Milliseconds 50
    $r = try { [IO.File]::ReadAllText($result) } catch { '' }
    $what = "'$($Session.Title)'"
    if (-not $r) { return "ccr: no answer from the helper that finds windows ($what, pid $($Session.ProcessId))." }
    if ($r -eq 'noconsole') { return "ccr: $what (pid $($Session.ProcessId)) has no console window here - closed meanwhile?" }
    if ($r.StartsWith('error ')) { return "ccr: could not find the window of $what - $($r.Substring(6))" }
    $f = $r -split ' '
    if ($f[1] -ne 'True') { return "ccr: Windows did not let ccr bring $what to the front; its window flashes in the taskbar." }
    if ($f[0] -eq 'window' -and $f[2] -eq 'CASCADIA_HOSTING_WINDOW_CLASS') {
        return "ccr: brought the window of $what to the front, but could not tell its tab (a profile with suppressApplicationTitle, or a split pane): its title blinks."
    }
    ''
}

# Full-screen confirmation before closing a running conversation.
function Show-CcrCloseConfirm {
    param([Parameter(Mandatory)][object]$Session)
    $dot = [char]0x00B7
    $kind = if ($Session.RunKind -eq 'bg') { 'background session' } elseif ($Session.RunKind) { "$($Session.RunKind) session" } else { 'session' }
    $how = if ($Session.Tool -eq 'claude' -and $Session.RunKind -eq 'bg') { "'claude stop' first, then the process" } else { 'ends the process (politely first, by force after 3 s)' }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('')
    $lines.Add("  `e[33mClose this running conversation?`e[39m")
    $lines.Add('')
    $lines.Add("    $($Session.Tool) $dot `e[1m$($Session.Title)`e[22m")
    $lines.Add("    folder:  $($Session.Cwd)")
    $lines.Add("    process: pid $($Session.ProcessId) $dot $kind$(if ($Session.RunStatus) { " $dot status $($Session.RunStatus)" })")
    if ($Session.RunStatus -eq 'busy') { $lines.Add("    `e[31mit is working right now - closing interrupts that turn`e[39m") }
    $lines.Add('')
    $lines.Add("  `e[2m$how. The conversation is kept: ccr lists it by age again and it can be resumed.`e[22m")
    $lines.Add('')
    $lines.Add("  `e[33m[y]`e[39m close    `e[2many other key: cancel`e[22m")
    Write-CcrScreen $lines
    $k = [Console]::ReadKey($true)
    ($k.KeyChar -eq 'y' -or $k.KeyChar -eq 'Y')
}

# Confirmation before opening conversations that are already open, on this PC
# or on another one: two processes would append to the same transcript.
# Returns 'open' (open anyway), 'find' (bring the window of the one running
# here to the front; offered for a single row that has a window) or ''.
function Show-CcrOpenConfirm {
    param([Parameter(Mandatory)][object[]]$Sessions)
    $dot = [char]0x00B7
    $here = @($Sessions | Where-Object { $_.Running })
    $find = $Sessions.Count -eq 1 -and $here.Count -eq 1 -and $here[0].RunKind -ne 'bg'
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('')
    $lines.Add("  `e[33mAlready open$(if (-not $here.Count) { ' on another PC' })`e[39m")
    $lines.Add('')
    foreach ($s in $Sessions) {
        if ($s.Running) {
            $kind = if ($s.RunKind -eq 'bg') { 'background session' } else { 'on this PC' }
            $lines.Add("    $($s.Tool) $dot `e[1m$($s.Title)`e[22m  `e[31m$(if ($s.RunKind -eq 'bg') { 'bg' } else { 'run' })`e[39m `e[2m($kind, pid $($s.ProcessId)$(if ($s.RunStatus) { " $dot $($s.RunStatus)" }))`e[22m")
        }
        else {
            $ago = if ($s.RunUpdated) { ", last update $(Format-CcrAge $s.RunUpdated) ago" } else { '' }
            $lines.Add("    $($s.Tool) $dot `e[1m$($s.Title)`e[22m  `e[33m@$($s.RunningOn)`e[39m `e[2m($(if ($s.RunStatus) { $s.RunStatus } else { 'open' })$ago)`e[22m")
        }
    }
    $lines.Add('')
    $lines.Add("  Opening it again makes two processes append to the same transcript.")
    if ($here.Count) { $lines.Add("  On this PC: $(if (@($here | Where-Object { $_.RunKind -ne 'bg' }).Count) { 'go to its window (Ctrl+F in the list) or ' })close it first (Ctrl+X).") }
    if ($here.Count -lt $Sessions.Count) { $lines.Add("  On another PC: close it there first, unless that entry is a leftover of a crash.") }
    $lines.Add('')
    $lines.Add("  `e[33m[y]`e[39m open anyway$(if ($find) { "    `e[33m[f]`e[39m go to its window" })    `e[2many other key: back to the list`e[22m")
    Write-CcrScreen $lines
    $k = "$([Console]::ReadKey($true).KeyChar)"
    if ($k -eq 'y') { 'open' } elseif ($find -and $k -eq 'f') { 'find' } else { '' }
}

# Re-home a conversation: move its files into another account's data dir.
# Transcripts are not account-bound and both tools resume a moved file (a
# codex home indexes it on first resume). Returns the new transcript path.
# Codex refuses to resume an archived conversation ("session <id> is
# archived. Run `codex unarchive <id>` to unarchive it first"), and `codex
# archive` moves its rollout out of sessions\ into archived_sessions\. ccr
# lists those too and unarchives one, under its own account, before opening or
# moving it; the rollout goes back to sessions\YYYY\MM\DD and Source follows.
function Restore-CcrCodexArchived([object]$Session) {
    $exe = "$(@(Get-Command codex -CommandType Application -ErrorAction SilentlyContinue)[0].Source)"
    if (-not $exe) { throw 'codex is not installed here' }
    $prev = [Environment]::GetEnvironmentVariable('CODEX_HOME')
    [Environment]::SetEnvironmentVariable('CODEX_HOME', $Session.RootPath)
    try { $out = @(& $exe unarchive $Session.SessionId 2>&1 | ForEach-Object { "$_" }); $code = $LASTEXITCODE }
    finally { [Environment]::SetEnvironmentVariable('CODEX_HOME', $prev) }
    if ($code) { throw "$(@($out | Where-Object { $_.Trim() })[-1])" }
    $pages = (Get-CcrCodexPages @(Get-ChildItem -LiteralPath (Join-Path $Session.RootPath 'sessions') -Recurse -Filter "rollout-*$($Session.SessionId)*.jsonl" -File -ErrorAction SilentlyContinue))[$Session.SessionId]
    if ($pages) {
        $Session.Source = (Get-CcrCodexHead $Session.SessionId $pages).FullName
        $Session.Parts = @($pages | ForEach-Object { $_.FullName })
    }
    $Session.Archived = $false
}

function Move-CcrSessionToRoot {
    param([Parameter(Mandatory)][object]$Session, [Parameter(Mandatory)][object]$TargetRoot)
    # agy has one account per OS user: nowhere to move to.
    if ($Session.Tool -notin 'claude', 'codex') { throw "ccr: $($Session.Tool) conversations do not move between accounts" }
    # Local accounts (Ollama only) give and take conversations among
    # themselves only, never to or from an account that talks to a cloud.
    if ([bool]$Session.Local -ne [bool]$TargetRoot.Local) { throw "ccr: conversations never move between a local account (Ollama) and one that talks to a cloud ('$($Session.Root)' -> '$($TargetRoot.Label)')" }
    $src = Get-Item -LiteralPath $Session.Source
    if ($Session.Tool -eq 'claude') {
        $slug = Split-Path -Leaf $src.DirectoryName
        $dstDir = Join-Path (Join-Path $TargetRoot.Path 'projects') $slug
        New-Item -ItemType Directory -Path $dstDir -Force | Out-Null
        Move-Item -LiteralPath $src.FullName -Destination $dstDir -Force
        $side = Join-Path $src.DirectoryName $Session.SessionId   # custom title, tool results...
        if (Test-Path -LiteralPath $side) { Move-Item -LiteralPath $side -Destination $dstDir -Force }
        return (Join-Path $dstDir $src.Name)
    }
    # codex: every page of the thread, keeping the sessions/YYYY/MM/DD
    # layout relative to the source root (an archived one stays archived,
    # in the flat archived_sessions).
    $dst = $null
    foreach ($p in @(Get-CcrSessionParts $Session)) {
        $base = if ($p.StartsWith((Join-Path $Session.RootPath 'archived_sessions'), [StringComparison]::OrdinalIgnoreCase)) { 'archived_sessions' } else { 'sessions' }
        $rel = $p.Substring((Join-Path $Session.RootPath $base).Length).TrimStart('\', '/')
        $to = Join-Path (Join-Path $TargetRoot.Path $base) $rel
        New-Item -ItemType Directory -Path (Split-Path -Parent $to) -Force | Out-Null
        Move-Item -LiteralPath $p -Destination $to -Force
        if ($p -eq $src.FullName) { $dst = $to }
    }
    # A /rename name lives in the source account's catalog, not in the
    # rollout. Carry it over through session_index.jsonl - the legacy index
    # codex still honours - rather than writing into its sqlite catalog.
    # Best effort: a name that cannot be read or written is just not moved.
    try {
        $name = Get-CcrCodexCuratedName -RootPath $Session.RootPath -SessionId $Session.SessionId
        if ($name) { Add-CcrCodexIndexName -RootPath $TargetRoot.Path -SessionId $Session.SessionId -Name $name }
    }
    catch { Write-Verbose "ccr: thread name of $($Session.SessionId) not carried over: $_"; Write-CcrLog move name-lost @{ id = "$($Session.SessionId)" } -Err $_ }
    $dst
}

# The /rename name of one codex thread in one account (catalog + legacy
# index), from a per-root cache of Get-CcrCodexTitleMap; '' when none.
$script:CcrCodexNames = @{}
function Get-CcrCodexCuratedName([string]$RootPath, [string]$SessionId) {
    if (-not $script:CcrCodexNames.ContainsKey($RootPath)) { $script:CcrCodexNames[$RootPath] = Get-CcrCodexTitleMap -RootPath $RootPath }
    $map = $script:CcrCodexNames[$RootPath]
    if ($map.ContainsKey($SessionId)) { "$($map[$SessionId])" } else { '' }
}

# Append one {"id","thread_name","updated_at"} line to an account's
# session_index.jsonl, the format codex writes there (last entry wins).
# Ctrl+Y on a codex row: the copy is made by codex's app-server, as the IDE
# extension makes one. `codex fork` takes no name and tells ccr no id, so
# thread/fork writes the new rollout (forked_from_id = the original, the
# original's cwd), marked a user thread as the CLI marks its own (ccr lists
# only those), and thread/name/set names it in the account's catalog and
# session_index.jsonl. Nothing reaches a model. While it runs the app-server
# starts the thread's MCP servers; they end with it. Returns the copy's id.
function New-CcrCodexFork([string]$RootPath, [string]$SessionId, [string]$Name) {
    $exe = "$(@(Get-Command codex -CommandType Application -ErrorAction SilentlyContinue)[0].Source)"
    if (-not $exe) { throw 'codex is not installed here' }
    $psi = [System.Diagnostics.ProcessStartInfo]::new($exe, 'app-server')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    # The name goes in as typed, accents included.
    $psi.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
    $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $psi.WorkingDirectory = [IO.Path]::GetTempPath()
    if ($RootPath) { $psi.EnvironmentVariables['CODEX_HOME'] = $RootPath }
    $p = [System.Diagnostics.Process]::Start($psi)
    $null = $p.StandardError.ReadToEndAsync()
    $in = $p.StandardInput
    # One request, then the answer with its id (notifications skipped).
    $call = {
        param([int]$Id, [string]$Method, [object]$Params, [int]$Seconds)
        $in.WriteLine((@{ jsonrpc = '2.0'; id = $Id; method = $Method; params = $Params } | ConvertTo-Json -Compress -Depth 6))
        $in.Flush()
        $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
        while ($true) {
            $task = $p.StandardOutput.ReadLineAsync()
            $left = [int]($deadline - [DateTime]::UtcNow).TotalMilliseconds
            if ($left -le 0 -or -not $task.Wait($left)) { throw "codex app-server: no answer to $Method in $Seconds s" }
            $line = $task.Result
            if ($null -eq $line) { throw 'codex app-server ended' }
            if ($line -notmatch "`"id`"\s*:\s*$Id\b") { continue }
            try { $j = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            # a request of the server's own may carry the same number
            if ($j.PSObject.Properties['method'] -or "$($j.id)" -ne "$Id") { continue }
            if ($j.PSObject.Properties['error'] -and $j.error) { throw "codex app-server: $Method - $($j.error.message)" }
            return $j.result
        }
    }
    try {
        $null = & $call 1 'initialize' @{ clientInfo = @{ name = 'ccr'; version = $script:CcrVersion } } 30
        $in.WriteLine('{"jsonrpc":"2.0","method":"initialized"}')
        $in.Flush()
        $r = & $call 2 'thread/fork' @{ threadId = $SessionId; excludeTurns = $true; threadSource = 'user' } 120
        $newId = "$($r.thread.id)"
        if ($newId -notmatch '^[0-9a-fA-F-]{36}$') { throw "codex app-server: thread/fork gave no thread id" }
        if ($Name) {
            try { $null = & $call 3 'thread/name/set' @{ threadId = $newId; name = $Name } 30 }
            catch { Write-Warning "ccr: the copy has no name ($_) - /rename inside it names it" }
        }
        $newId
    }
    finally {
        try { $in.Close() } catch { }
        if (-not $p.WaitForExit(5000)) { try { $p.Kill($true) } catch { try { $p.Kill() } catch { } } }
    }
}

function Add-CcrCodexIndexName([string]$RootPath, [string]$SessionId, [string]$Name) {
    $idx = Join-Path $RootPath 'session_index.jsonl'
    $line = ([ordered]@{ id = $SessionId; thread_name = $Name; updated_at = [DateTime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress) + "`n"
    if ((Test-Path -LiteralPath $idx) -and (Get-Item -LiteralPath $idx).Length -gt 0) {
        $fs = [IO.File]::Open($idx, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try { $null = $fs.Seek(-1, [IO.SeekOrigin]::End); $last = $fs.ReadByte() } finally { $fs.Dispose() }
        if ($last -ne 10) { $line = "`n" + $line }
    }
    [IO.File]::AppendAllText($idx, $line, [Text.UTF8Encoding]::new($false))
    if ($script:CcrCodexNames.ContainsKey($RootPath)) { $script:CcrCodexNames[$RootPath][$SessionId] = $Name }
}

function Format-CcrSize([long]$N) {
    if ($N -ge 1MB) { '{0:n1} MB' -f ($N / 1MB) } elseif ($N -ge 1KB) { '{0:n0} KB' -f ($N / 1KB) } else { "$N B" }
}

# Bytes on disk: the transcript, or every page of a codex thread.
function Get-CcrSessionSize([object]$Session) {
    $n = [long]0
    foreach ($p in @(Get-CcrSessionParts $Session)) { try { $n += (Get-Item -LiteralPath $p).Length } catch { } }
    $n
}

# Del / Ctrl+D on several marked rows: one confirmation for all of
# them; returns $true on yes. The rows still open (running here, or on
# another PC) are named apart and kept. A list longer than the screen ends
# with "... and N more".
function Show-CcrDeleteManyConfirm {
    param([Parameter(Mandatory)][object[]]$Sessions, [object[]]$Kept = @())
    $w = [Console]::WindowWidth
    $d = [char]0x00B7
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('')
    $lines.Add("  `e[31mDelete these $($Sessions.Count) conversations permanently?`e[39m")
    $lines.Add('')
    $room = [Math]::Max(3, [Console]::WindowHeight - 14)
    $total = [long]0
    $i = 0
    foreach ($s in $Sessions) {
        $n = Get-CcrSessionSize $s
        $total += $n
        $i++
        if ($i -gt $room) { continue }
        $acct = if ($s.Root) { " `e[35m$($s.Root)`e[39m" } else { '' }
        $tail = "  $(Format-CcrCwd $s.Cwd 40) $d $(Format-CcrAge $s.LastActivity) $d $(Format-CcrSize $n)"
        $title = $s.Title
        $max = $w - 16 - $tail.Length - $(if ($s.Root) { $s.Root.Length + 1 } else { 0 })
        if ($max -gt 3 -and $title.Length -gt $max) { $title = $title.Substring(0, $max - 1) + [char]0x2026 }
        $lines.Add("    $($s.Tool.PadRight(6))$acct $d `e[1m$title`e[22m`e[2m$tail`e[22m")
    }
    if ($i -gt $room) { $lines.Add("    `e[2m$([char]0x2026) and $($i - $room) more`e[22m") }
    $lines.Add('')
    $lines.Add("    size:      $(Format-CcrSize $total) in all")
    if ($Kept.Count) {
        $why = ($Kept | ForEach-Object { "'$($_.Title)' ($(if ($_.RunningOn) { "on $($_.RunningOn)" } else { 'running' }))" }) -join ', '
        $lines.Add('')
        $lines.Add("  `e[33mkept, still open: $why - close them first`e[39m")
    }
    $lines.Add('')
    $lines.Add("  `e[2mremoved from disk, no undo (codex: via 'codex delete', agy: via 'agy conversations clean')`e[22m")
    $lines.Add('')
    $lines.Add("  `e[31m[y]`e[39m delete $($Sessions.Count)    `e[2many other key: cancel`e[22m")
    Write-CcrScreen $lines.ToArray()
    $k = [Console]::ReadKey($true)
    return ($k.KeyChar -eq 'y' -or $k.KeyChar -eq 'Y')
}

# Full-screen confirmation before deleting; returns $true when the user picked
# yes. Runs inside the picker's alternate screen buffer. Shows what is cheaply
# on hand: title, folder, dates, size on disk, and the last prompt (claude) or
# last agent reply (codex) pulled from the transcript tail.
function Show-CcrDeleteConfirm {
    param([Parameter(Mandatory)][object]$Session)
    $w = [Console]::WindowWidth
    $size = ''
    $preview = $null
    try {
        $items = @(Get-CcrSessionParts $Session | ForEach-Object { Get-Item -LiteralPath $_ })
        if ($items.Count) {
            $size = Format-CcrSize ($items | Measure-Object Length -Sum).Sum
            # The last prompt (claude) or reply (codex) from the transcript's
            # tail; agy's database is no text to search.
            $pat = switch ($Session.Tool) { 'claude' { '"lastPrompt":"((?:[^"\\]|\\.)*)"' } 'codex' { '"last_agent_message":"((?:[^"\\]|\\.)*)"' } }
            if ($pat) {
                $tail = Read-CcrFileWindow -Path $items[-1].FullName -Bytes 64KB -From Tail   # codex: the newest page
                $mm = [regex]::Matches($tail, $pat)
                if ($mm.Count) { $preview = ConvertTo-CcrTitle (ConvertFrom-CcrJsonString $mm[$mm.Count - 1].Groups[1].Value) }
            }
        }
    }
    catch { }

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('')
    $lines.Add("  `e[31mDelete this conversation permanently?`e[39m")
    $lines.Add('')
    $lines.Add("    $($Session.Tool) $([char]0x00B7) `e[1m$($Session.Title)`e[22m")
    $lines.Add("    folder:    $($Session.Cwd)")
    if ($Session.Root) { $lines.Add("    account:   $($Session.Root)  `e[2m$(Format-CcrCwd "$($Session.RootPath)" 50)`e[22m") }
    $lines.Add("    last used: $($Session.LastActivity.ToLocalTime().ToString('yyyy-MM-dd HH:mm'))  ($(Format-CcrAge $Session.LastActivity))")
    if ($size) { $lines.Add("    size:      $size") }
    if ($preview) {
        $label = if ($Session.Tool -eq 'claude') { 'last prompt' } else { 'last reply ' }
        $lines.Add("    ${label}: `e[2m$preview`e[22m")
    }
    $lines.Add('')
    $lines.Add("  `e[2mremoved from disk, no undo (codex: via 'codex delete', agy: via 'agy conversations clean')`e[22m")
    $lines.Add('')
    $lines.Add("  `e[31m[y]`e[39m delete    `e[2many other key: cancel`e[22m")

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("`e[H")
    foreach ($l in $lines) {
        $t = $l
        if ($t -notmatch "`e" -and $t.Length -gt $w - 1) { $t = $t.Substring(0, $w - 2) + [char]0x2026 }
        [void]$sb.Append($t).Append("`e[K`n")
    }
    [void]$sb.Append("`e[J")
    [Console]::Write($sb.ToString())
    $k = [Console]::ReadKey($true)
    return ($k.KeyChar -eq 'y' -or $k.KeyChar -eq 'Y')
}

# Draw a whole screen of lines inside the alt buffer (long plain lines are
# cut with an ellipsis; lines carrying escape codes are left alone).
function Write-CcrScreen([string[]]$Lines) {
    $w = [Console]::WindowWidth
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("`e[H")
    foreach ($l in $Lines) {
        $t = $l
        if ($t -notmatch "`e" -and $t.Length -gt $w - 1) { $t = $t.Substring(0, $w - 2) + [char]0x2026 }
        [void]$sb.Append($t).Append("`e[K`n")
    }
    [void]$sb.Append("`e[J")
    [Console]::Write($sb.ToString())
}

# A small checklist inside the alt buffer: Tab (or Space) toggles, Enter confirms,
# Esc backs out. Items are @{ Key; Text; Note; Checked }; returns a
# hashtable Key -> [bool], or $null on Esc.
function Select-CcrChecklist {
    param([Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][object[]]$Items)
    $state = @{}
    foreach ($it in $Items) { $state[$it.Key] = [bool]$it.Checked }
    $cursor = 0
    while ($true) {
        $lines = [System.Collections.Generic.List[string]]::new()
        $lines.Add($Title)
        $lines.Add("`e[2m$([char]0x2191)$([char]0x2193) move $([char]0x00B7) Tab toggle $([char]0x00B7) Enter continue $([char]0x00B7) Esc back`e[22m")
        for ($i = 0; $i -lt $Items.Count; $i++) {
            $it = $Items[$i]
            $box = if ($state[$it.Key]) { "`e[32m[x]`e[39m" } else { '[ ]' }
            $row = "  $box $($it.Text)$(if ($it.Note) { "  `e[2m$($it.Note)`e[22m" })"
            if ($i -eq $cursor) { $row = "`e[7m$row`e[27m" }
            $lines.Add($row)
        }
        Write-CcrScreen $lines
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { return $null }
        switch ($k.Key) {
            'UpArrow' { if ($cursor -gt 0) { $cursor-- } }
            'DownArrow' { if ($cursor -lt $Items.Count - 1) { $cursor++ } }
            { $_ -in 'Tab', 'Spacebar' } { $state[$Items[$cursor].Key] = -not $state[$Items[$cursor].Key] }
            'Enter' { return $state }
            'Escape' { return $null }
        }
    }
}

# Account page (Ctrl+A in the picker). The first time it explains what
# turning multi-account mode on does and goes straight to adding the first
# extra account (tool, then label). Afterwards it lists the accounts per
# account - with who is logged in where - and offers: + = add an account,
# Del = remove the highlighted one (its sessions go to the default
# account), X = turn multi-account mode off (every session goes to the
# default account). Runs inside the alt buffer; the work itself is done by
# the caller on the main screen. Returns @{ Action = 'add' | 'remove' |
# 'disable'; Tool; Label } or $null on Esc/Enter.
function Show-CcrAccountPage {
    param([object[]]$ClaudeRoots = @(), [object[]]$CodexRoots = @(), [hashtable]$Identity = @{})
    $dot = [char]0x00B7
    $labelHint = "1-12 letters/digits/_/- $dot Enter $dot Esc back"
    $def = $script:CcrDefaultLabel

    function Read-CcrNewAccount {
        # tool, then label -> @{ Action = 'add'; Tool; Label } or $null
        $tool = Select-CcrTool -Title 'tool for the new account' -ClaudeNote 'fresh dir + claude auth login' -CodexNote 'fresh dir + codex login'
        if (-not $tool) { return $null }
        $taken = @(@(if ($tool -eq 'claude') { $ClaudeRoots } else { $CodexRoots }) | ForEach-Object { $_.Label } | Where-Object { $_ })
        while ($true) {
            $label = Read-CcrInput -Prompt "label for the new $tool account (e.g. work)> " -Hint $labelHint
            if ($null -eq $label) { return $null }
            if ($label -notmatch '^[A-Za-z0-9_-]{1,12}$') { Show-CcrNotice "ccr: invalid label '$label' ($labelHint)" '33'; continue }
            if ($label -eq $def -or $label -in $taken) { Show-CcrNotice "ccr: $tool account '$label' already exists" '33'; continue }
            # Options for the new dir: a local account (Ollama on this PC
            # only, no login); else the default account's settings, offered
            # when it has some to copy (claude: status line, codex: config.toml).
            $copySettings = $false
            $defRoot = @(@(if ($tool -eq 'claude') { $ClaudeRoots } else { $CodexRoots }) | Where-Object Default)[0]
            $defPath = if ($defRoot) { $defRoot.Path } elseif ($tool -eq 'claude') { Get-CcrClaudeRoot } else { Get-CcrCodexRoot }
            $items = @([pscustomobject]@{ Key = 'local'; Text = 'Local: Ollama only, on this PC or another computer of yours'; Note = 'no login; never Anthropic, OpenAI or a synced folder'; Checked = $false })
            if (Test-CcrSettings $tool $defPath) {
                $info = Get-CcrSettingsInfo $tool
                $items += [pscustomobject]@{ Key = 'settings'; Text = $info.Text; Note = "$($info.Note) (not for a local account)"; Checked = $true }
            }
            $opts = Select-CcrChecklist -Title "options for the new $tool account '$label'" -Items $items
            if ($null -eq $opts) { return $null }
            if ($opts['local']) {
                # Which Ollama: this PC's, or another computer's on the network.
                while ($true) {
                    $url = Read-CcrInput -Prompt 'Ollama address> ' -Hint "Enter = this PC's Ollama $dot another computer: e.g. http://192.168.0.40:11434 $dot Esc back"
                    if ($null -eq $url) { return $null }
                    $url = $url.Trim().TrimEnd('/')
                    if ($url -and $url -notmatch '^https?://[^/\s]+$') { Show-CcrNotice "ccr: an Ollama address looks like http://192.168.0.40:11434 (got '$url')" '33'; continue }
                    return [pscustomobject]@{ Action = 'add-local'; Tool = $tool; Label = $label; Url = $url }
                }
            }
            $copySettings = [bool]$opts['settings']
            return [pscustomobject]@{ Action = 'add'; Tool = $tool; Label = $label; CopySettings = $copySettings }
        }
    }

    # One row per (account, tool), grouped by account in config order.
    $labels = @(@(@($ClaudeRoots) + @($CodexRoots) | ForEach-Object { "$($_.Label)" } | Where-Object { $_ }) | Select-Object -Unique)
    $rows = @(foreach ($lbl in $labels) {
            foreach ($t in 'claude', 'codex') {
                foreach ($r in @(@(if ($t -eq 'claude') { $ClaudeRoots } else { $CodexRoots }) | Where-Object { $_.Label -eq $lbl })) {
                    [pscustomobject]@{ Tool = $t; Label = $r.Label; Path = $r.Path; Default = $r.Default; Local = [bool]$r.Local; OllamaUrl = "$($r.OllamaUrl)" }
                }
            }
        })

    if ($rows.Count -eq 0) {
        # --- activation page ---
        Write-CcrScreen @(
            "`e[1mMulti-account mode`e[22m",
            '',
            '  You are about to turn multi-account mode on. Nothing is moved or logged out:',
            "  the dirs claude and codex use today become the '$def' account, and every",
            '  session you see now belongs to it.',
            "    claude   $(Format-CcrCwd (Get-CcrClaudeRoot) 60)",
            "    codex    $(Format-CcrCwd (Get-CcrCodexRoot) 60)",
            '',
            '  Next you choose a tool and a label for the additional account. ccr creates a',
            '  fresh dir for it next to the one the tool uses today (.claude-<label> or',
            "  .codex-<label>) and runs that tool's own login there, so each account keeps",
            '  its own credentials and settings.',
            '  Afterwards Ctrl+A lists the accounts, adds more, or turns the mode off again.',
            '',
            "  `e[32m[Enter]`e[39m continue    `e[2mEsc: back, nothing changes`e[22m")
        while ($true) {
            $k = [Console]::ReadKey($true)
            if ($k.Key -eq [ConsoleKey]::Enter) { return (Read-CcrNewAccount) }
            if ($k.Key -eq [ConsoleKey]::Escape -or ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control))) { return $null }
        }
    }

    # --- list page ---
    # Who is logged in where comes from the dirs' own files (instant); the
    # slow tool-side check is only for ccr -Accounts.
    foreach ($r in $rows) {
        $ik = "$($r.Tool)|$($r.Label)"
        if (-not $Identity.ContainsKey($ik)) {
            $Identity[$ik] = Get-CcrWhoAt $r.Tool $r.Path
        }
    }
    $cursor = 0
    $labelW = [Math]::Max(7, ($rows | ForEach-Object { (Format-CcrAcctLabel $_.Label $_.Default).Length } | Measure-Object -Maximum).Maximum)
    $dirW = [Math]::Min(40, ($rows | ForEach-Object { (Format-CcrCwd $_.Path 40).Length } | Measure-Object -Maximum).Maximum)
    $whoW = ($rows | ForEach-Object { "$($Identity["$($_.Tool)|$($_.Label)"])".Length } | Measure-Object -Maximum).Maximum
    while ($true) {
        $lines = [System.Collections.Generic.List[string]]::new()
        $lines.Add("`e[1mAccounts`e[22m  `e[2m$($script:CcrConfigPath)`e[22m")
        $lines.Add("`e[2m$([char]0x2191)$([char]0x2193) move $dot + add $dot L log in (again) $dot Del remove $dot S copy settings from default (claude: statusline, codex: config.toml) $dot X turn off $dot Esc back`e[22m")
        for ($i = 0; $i -lt $rows.Count; $i++) {
            $r = $rows[$i]
            $toolColor = Get-CcrToolColor $r.Tool
            $who = $Identity["$($r.Tool)|$($r.Label)"]
            $row = "  `e[35m$((Format-CcrAcctLabel $r.Label $r.Default).PadRight($labelW))`e[39m  $toolColor$($r.Tool.PadRight(6))`e[39m  $((Format-CcrCwd $r.Path 40).PadRight($dirW))  `e[2m$("$who".PadRight($whoW))`e[22m"
            if ($i -eq $cursor) { $row = "`e[7m$row`e[27m" }
            $lines.Add($row)
        }
        $lines.Add('')
        $lines.Add("  `e[2mA session always resumes under the account whose dir it lives in. In the picker, Tab cycles the account a row opens under.`e[22m")
        Write-CcrScreen $lines
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { return $null }
        switch ($k.Key) {
            'UpArrow' { if ($cursor -gt 0) { $cursor-- } }
            'DownArrow' { if ($cursor -lt $rows.Count - 1) { $cursor++ } }
            'Enter' { return $null }
            'Escape' { return $null }
            'Insert' { $r = Read-CcrNewAccount; if ($r) { return $r } }
            'Delete' {
                $r = $rows[$cursor]
                if ($r.Default) { Show-CcrNotice "ccr: '$($r.Label)' is the default $($r.Tool) account - turn multi-account mode off (X) instead" '33'; continue }
                if ($r.Local) {
                    Write-CcrScreen @(
                        "`e[1mRemove local account`e[22m",
                        '',
                        "    $($r.Tool) $dot `e[1m$($r.Label)`e[22m  $(Format-CcrCwd $r.Path 60)  (Ollama on $(Get-CcrOllamaPlace $r.OllamaUrl))",
                        '',
                        '  ccr forgets it. Its conversations move nowhere: they stay in its dir, where',
                        "  $(Get-CcrLocalFix $r.Tool $r) finds them again.",
                        '',
                        "  `e[31m[y]`e[39m remove    `e[2many other key: cancel`e[22m")
                    $c = [Console]::ReadKey($true)
                    if ($c.KeyChar -in 'y', 'Y') { return [pscustomobject]@{ Action = 'remove'; Tool = $r.Tool; Label = $r.Label } }
                    continue
                }
                Write-CcrScreen @(
                    "`e[1mRemove account`e[22m",
                    '',
                    "    $($r.Tool) $dot `e[1m$($r.Label)`e[22m  $(Format-CcrCwd $r.Path 60)",
                    '',
                    "  Every $($r.Tool) session of this account moves to the '$def' account and",
                    "  keeps working there. The dir and its login stay on disk; ccr just forgets it.",
                    '  Refused while one of its sessions is running.',
                    '',
                    "  `e[31m[y]`e[39m remove    `e[2many other key: cancel`e[22m")
                $c = [Console]::ReadKey($true)
                if ($c.KeyChar -in 'y', 'Y') { return [pscustomobject]@{ Action = 'remove'; Tool = $r.Tool; Label = $r.Label } }
            }
            default {
                if ($k.KeyChar -eq '+') { $r = Read-CcrNewAccount; if ($r) { return $r } }
                elseif ($k.KeyChar -in 'l', 'L') {
                    # Log in on this PC: an account added elsewhere (synced
                    # ccr.json) has no dir or no login here yet.
                    $r = $rows[$cursor]
                    if ($r.Local) {
                        # A local account has no login: L sets its dir up on
                        # this PC, pointed at Ollama.
                        Write-CcrScreen @(
                            "`e[1mSet up on this PC`e[22m",
                            '',
                            "    $($r.Tool) $dot `e[1m$($r.Label)`e[22m  $(Format-CcrCwd $r.Path 60)  (Ollama on $(Get-CcrOllamaPlace $r.OllamaUrl))",
                            '',
                            '  A local account has no login. ccr creates its dir if needed and points it at',
                            "  its Ollama again (the same as $(Get-CcrLocalFix $r.Tool $r)).",
                            '',
                            "  `e[32m[y]`e[39m set up    `e[2many other key: cancel`e[22m")
                        $c = [Console]::ReadKey($true)
                        if ($c.KeyChar -in 'y', 'Y') { return [pscustomobject]@{ Action = 'add-local'; Tool = $r.Tool; Label = $r.Label; Url = '' } }
                        continue
                    }
                    $cmd = if ($r.Tool -eq 'claude') { 'claude auth login' } else { 'codex login' }
                    $who = Get-CcrQuickIdentity -Tool $r.Tool -RootPath $r.Path
                    if ($who -or $r.Default -or (Test-CcrHasLogin $r.Tool $r.Path)) {
                        # Logged in already, or the default account (which
                        # -AddAccount does not take): log in again, with the
                        # same login or another one (v0.108). Until then L
                        # promised a login here and -AddAccount skipped it.
                        $out = if ($r.Tool -eq 'claude') { 'claude auth logout' } else { 'codex logout' }
                        $had = $who -or (Test-CcrHasLogin $r.Tool $r.Path)
                        $state = if ($who) { "is logged in here as $who" } elseif ($had) { 'holds a login' } else { 'holds no login' }
                        $runs = if ($had) { "'$out' and then '$cmd'" } else { "'$cmd'" }
                        Write-CcrScreen @(
                            "`e[1mLog in again`e[22m",
                            '',
                            "    $($r.Tool) $dot `e[1m$($r.Label)`e[22m  $(Format-CcrCwd $r.Path 60)",
                            '',
                            "  The dir $state. ccr runs $runs",
                            '  inside it: sign in with the same login or another one. Its conversations and',
                            '  settings stay where they are. Refused while one of its conversations is',
                            "  running on this PC: that $($r.Tool) would write the old login back.",
                            '',
                            "  `e[32m[y]`e[39m log in again    `e[2many other key: cancel`e[22m")
                        $c = [Console]::ReadKey($true)
                        if ($c.KeyChar -in 'y', 'Y') { return [pscustomobject]@{ Action = 'relogin'; Tool = $r.Tool; Label = $r.Label } }
                        continue
                    }
                    $state = if (-not (Test-Path -LiteralPath $r.Path)) { 'does not exist on this PC yet' } else { 'exists here but holds no login' }
                    Write-CcrScreen @(
                        "`e[1mLog in on this PC`e[22m",
                        '',
                        "    $($r.Tool) $dot `e[1m$($r.Label)`e[22m  $(Format-CcrCwd $r.Path 60)",
                        '',
                        "  The dir $state. ccr creates it if needed and runs '$cmd' inside it,",
                        "  so this PC gets its own credentials for the account (nothing else changes).",
                        '',
                        "  `e[32m[y]`e[39m log in    `e[2many other key: cancel`e[22m")
                    $c = [Console]::ReadKey($true)
                    if ($c.KeyChar -in 'y', 'Y') { return [pscustomobject]@{ Action = 'login'; Tool = $r.Tool; Label = $r.Label } }
                }
                elseif ($k.KeyChar -in 's', 'S') {
                    $r = $rows[$cursor]
                    if ($r.Default) { Show-CcrNotice "ccr: '$($r.Label)' is the default account - it is the source, not a target" '33'; continue }
                    if ($r.Local) { Show-CcrNotice "ccr: '$($r.Label)' is a local account - it takes no settings from an account that talks to a cloud" '33'; continue }
                    $from = @($rows | Where-Object { $_.Tool -eq $r.Tool -and $_.Default })[0]
                    $info = Get-CcrSettingsInfo $r.Tool
                    if (-not $from -or -not (Test-CcrSettings $r.Tool $from.Path)) { Show-CcrNotice "ccr: the default $($r.Tool) account has no $($info.What) to copy" '33'; continue }
                    $how = if ($r.Tool -eq 'claude') {
                        @("  The statusLine entry is merged into the target's settings.json (other keys stay)", '  and the statusline* script files next to it are copied over.')
                    }
                    else { @("  config.toml (model, effort, features, per-project trust) replaces the target's one.") }
                    Write-CcrScreen (@(
                            "`e[1mCopy $($info.What)`e[22m",
                            '',
                            "    from  $($from.Label)  $(Format-CcrCwd $from.Path 60)",
                            "    to    $($r.Label)  $(Format-CcrCwd $r.Path 60)",
                            '') + $how + @(
                            '',
                            "  `e[32m[y]`e[39m copy    `e[2many other key: cancel`e[22m"))
                    $c = [Console]::ReadKey($true)
                    if ($c.KeyChar -in 'y', 'Y') { return [pscustomobject]@{ Action = 'settings'; Tool = $r.Tool; Label = $r.Label; From = $from.Path; To = $r.Path } }
                }
                elseif ($k.KeyChar -in 'x', 'X') {
                    Write-CcrScreen @(
                        "`e[1mTurn multi-account mode off`e[22m",
                        '',
                        "  Every session of every other account moves to the '$def' account (the dirs",
                        '  claude and codex use today) and keeps working there. The other dirs and their',
                        "  logins stay on disk; ccr forgets them and goes back to a single account.",
                        '  Refused while a session of another account is running. Local accounts (Ollama)',
                        '  stay as they are.',
                        '',
                        "  `e[31m[y]`e[39m turn off    `e[2many other key: cancel`e[22m")
                    $c = [Console]::ReadKey($true)
                    if ($c.KeyChar -in 'y', 'Y') { return [pscustomobject]@{ Action = 'disable' } }
                }
            }
        }
    }
}

# One-line notice inside the picker; waits for a key.
function Show-CcrNotice {
    param([string]$Text, [string]$Color = '31')
    [Console]::Write("`e[H`e[$($Color)m$Text`e[39m`e[K  `e[2m(any key)`e[22m`e[K")
    [void][Console]::ReadKey($true)
}

# =============================================================================
#  picker
# =============================================================================

# Minimal one-line text input inside the alt buffer. Returns the typed text
# (possibly ''), or $null on Esc.
function Read-CcrInput {
    param([string]$Prompt, [string]$Text = '', [string]$Hint = '')
    [Console]::Write("`e[?25h")
    try {
        while ($true) {
            $sb = [System.Text.StringBuilder]::new()
            [void]$sb.Append("`e[H").Append($Prompt).Append($Text).Append("`e[K`n")
            [void]$sb.Append("`e[2m").Append($Hint).Append("`e[22m`e[K`e[J")
            [void]$sb.Append("`e[1;$($Prompt.Length + $Text.Length + 1)H")
            [Console]::Write($sb.ToString())
            $k = [Console]::ReadKey($true)
            switch ($k.Key) {
                'Enter' { return $Text }
                'Escape' { return $null }
                'Backspace' { if ($Text) { $Text = $Text.Substring(0, $Text.Length - 1) } }
                default { if ($k.KeyChar -and -not [char]::IsControl($k.KeyChar)) { $Text += $k.KeyChar } }
            }
        }
    }
    finally { [Console]::Write("`e[?25l") }
}

# Account chooser for a NEW conversation when several config dirs are
# configured for that tool. Returns the chosen root's label, or $null on Esc.
function Select-CcrRoot {
    param([Parameter(Mandatory)][object[]]$Roots, [Parameter(Mandatory)][ValidateSet('claude', 'codex')][string]$Tool)
    $cursor = [Math]::Max(0, [array]::IndexOf(@($Roots.Label), @($Roots | Where-Object Default | Select-Object -First 1).Label))
    # Label, dir and who is logged in there, from the dir's own files.
    $who = @{}
    foreach ($r in $Roots) { $who[$r.Label] = Get-CcrWhoAt $Tool $r.Path }
    $dirW = ($Roots | ForEach-Object { (Format-CcrCwd $_.Path 40).Length } | Measure-Object -Maximum).Maximum
    while ($true) {
        $sb = [System.Text.StringBuilder]::new()
        [void]$sb.Append("`e[H").Append('account for the new conversation').Append("`e[K`n")
        [void]$sb.Append("`e[2m$([char]0x2191)$([char]0x2193) move $([char]0x00B7) Enter choose $([char]0x00B7) Esc back`e[22m`e[K")
        for ($i = 0; $i -lt $Roots.Count; $i++) {
            $r = $Roots[$i]
            $row = "  `e[35m$((Format-CcrAcctLabel $r.Label $r.Default).PadRight(14))`e[39m $((Format-CcrCwd $r.Path 40).PadRight($dirW))  `e[2m$($who[$r.Label])`e[22m"
            if ($i -eq $cursor) { $row = "`e[7m$row`e[27m" }
            [void]$sb.Append("`n").Append($row).Append("`e[K")
        }
        [void]$sb.Append("`e[J")
        [Console]::Write($sb.ToString())
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { return $null }
        switch ($k.Key) {
            'UpArrow' { if ($cursor -gt 0) { $cursor-- } }
            'DownArrow' { if ($cursor -lt $Roots.Count - 1) { $cursor++ } }
            'Enter' { return $Roots[$cursor].Label }
            'Escape' { return $null }
        }
    }
}

# Favorite models (v0.112), to keep the ones found to run best: per Ollama,
# since that depends on the machine - this PC's Ollama under the PC's name,
# another computer's under its address. ccr.json "localModelFavorites":
# { "<pc or address>": ["<model>", ...] }. Tab in the model chooser adds the
# highlighted model or takes it out; favorites come first, with a star.
function Get-CcrFavoriteKey([string]$Url) {
    if (-not $Url -or $Url -eq $script:CcrOllamaUrl) { Get-CcrHostName ([Environment]::MachineName) } else { $Url.TrimEnd('/').ToLowerInvariant() }
}
function Get-CcrFavoriteModels([string]$Url) {
    $cfg = Get-CcrConfig; $k = Get-CcrFavoriteKey $Url
    $f = if ($cfg -and $cfg.PSObject.Properties['localModelFavorites']) { $cfg.localModelFavorites }
    if ($f -and $f.PSObject.Properties[$k]) { @($f.$k | ForEach-Object { "$_" } | Where-Object { $_ }) } else { @() }
}
# Returns $true when the model is a favorite now.
function Switch-CcrFavoriteModel([string]$Url, [string]$Model) {
    $cfg = Get-CcrConfig
    if (-not $cfg) { $cfg = [pscustomobject]@{} }
    $k = Get-CcrFavoriteKey $Url
    $f = if ($cfg.PSObject.Properties['localModelFavorites'] -and $cfg.localModelFavorites) { $cfg.localModelFavorites } else { [pscustomobject]@{} }
    $list = @(if ($f.PSObject.Properties[$k]) { @($f.$k | ForEach-Object { "$_" } | Where-Object { $_ }) })
    $on = $Model -cnotin $list
    $list = if ($on) { @($list + $Model) } else { @($list | Where-Object { $_ -cne $Model }) }
    if ($list.Count) { $f | Add-Member -NotePropertyName $k -NotePropertyValue ([object[]]$list) -Force }
    elseif ($f.PSObject.Properties[$k]) { $f.PSObject.Properties.Remove($k) }
    $cfg | Add-Member -NotePropertyName localModelFavorites -NotePropertyValue $f -Force
    Save-CcrConfig $cfg
    Write-CcrLog settings favorite @{ model = $Model; on = $on }
    $on
}

# Model chooser for a local account (Ollama only): the models installed in
# its Ollama, cloud ones left out, the one picked last time first.
# Checks the account and Ollama first (a notice instead when something is
# wrong). Returns the model, or $null on Esc. Inside the caller's alt buffer.
# -ForJudge (Ctrl+S, v0.105): the model a judge is made from - an "off" row
# first (returns ''), judges themselves left out, -Current the one set now.
function Select-CcrOllamaModel {
    param([Parameter(Mandatory)][object]$Root, [Parameter(Mandatory)][ValidateSet('claude', 'codex')][string]$Tool, [string]$Current = '', [switch]$ForJudge)
    $bad = Get-CcrLocalProblem $Tool $Root '' -Refresh
    if ($bad) { Show-CcrNotice $bad; return $null }
    $url = if ("$($Root.OllamaUrl)") { "$($Root.OllamaUrl)" } else { $script:CcrOllamaUrl }
    $state = Get-CcrOllamaState $url
    $all = @($state.Models)
    if (-not $all.Count) { Show-CcrNotice "ccr: Ollama on $(Get-CcrOllamaPlace $url) has no local model - ollama pull <model> there"; return $null }
    if ($ForJudge) { $all = @($all | Where-Object { -not (Test-CcrJudgeName $_) }) }
    elseif (-not $Current) { $Current = Get-CcrLocalLastModel $Tool $Root.Label }
    # Favorites first (v0.112), then the rest; the judge chooser's "off" row on top.
    $order = {
        $favs = @(Get-CcrFavoriteModels $url)
        @(if ($ForJudge) { '' }) + @($all | Where-Object { $_ -cin $favs }) + @($all | Where-Object { $_ -cnotin $favs })
    }
    $favs = @(Get-CcrFavoriteModels $url)
    $models = & $order
    $cursor = [Math]::Max(0, [array]::IndexOf($models, $Current))
    $title = if ($ForJudge) { "judge for auto mode in the local claude account '$($Root.Label)'" } else { "model for the local $Tool account '$($Root.Label)'" }
    # Columns (v0.110): name, parameters, quantization, size on disk.
    $nameW = [Math]::Min(64, (@($models | ForEach-Object { "$_".Length }) + 3 | Measure-Object -Maximum).Maximum)
    $pW = (@($models | ForEach-Object { "$($state.Info["$_"].Params)".Length }) + 0 | Measure-Object -Maximum).Maximum
    $qW = (@($models | ForEach-Object { "$($state.Info["$_"].Quant)".Length }) + 0 | Measure-Object -Maximum).Maximum
    $sW = (@($models | ForEach-Object { "$($state.Info["$_"].Size)".Length }) + 0 | Measure-Object -Maximum).Maximum
    while ($true) {
        $sb = [System.Text.StringBuilder]::new()
        [void]$sb.Append("`e[H").Append("$title $([char]0x00B7) Ollama on $(Get-CcrOllamaPlace $url)").Append("`e[K`n")
        [void]$sb.Append("`e[2m$([char]0x2191)$([char]0x2193) move $([char]0x00B7) Enter choose $([char]0x00B7) Tab favorite $([char]0x00B7) Esc back`e[22m`e[K")
        for ($i = 0; $i -lt $models.Count; $i++) {
            $m = $models[$i]
            $row = if (-not $m) { "  off  `e[2mno auto mode: starts in accept edits, as before$(if (-not $Current) { ' (now)' })`e[22m" }
            else {
                $inf = $state.Info["$m"]
                $cols = if ($inf) { "$("$($inf.Params)".PadLeft($pW))  $("$($inf.Quant)".PadRight($qW))  $("$($inf.Size)".PadLeft($sW))" } else { '' }
                $star = if ($m -cin $favs) { "`e[33m$([char]0x2605)`e[39m " } else { '  ' }
                "$star$($m.PadRight($nameW))  `e[2m$cols$(if ($m -eq $Current) { "  ($(if ($ForJudge) { 'now' } else { 'last used' }))" })`e[22m"
            }
            if ($i -eq $cursor) { $row = "`e[7m$row`e[27m" }
            [void]$sb.Append("`n").Append($row).Append("`e[K")
        }
        [void]$sb.Append("`e[J")
        [Console]::Write($sb.ToString())
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { return $null }
        switch ($k.Key) {
            'UpArrow' { if ($cursor -gt 0) { $cursor-- } }
            'DownArrow' { if ($cursor -lt $models.Count - 1) { $cursor++ } }
            'Tab' {
                $sel = $models[$cursor]
                if ($sel) {
                    try { $null = Switch-CcrFavoriteModel $url $sel } catch { Show-CcrNotice "$_" }
                    $favs = @(Get-CcrFavoriteModels $url)
                    $models = & $order
                    $cursor = [Math]::Max(0, [array]::IndexOf($models, $sel))
                }
            }
            'Enter' { return $models[$cursor] }
            'Escape' { return $null }
        }
    }
}

# Tool chooser for a NEW conversation: claude or codex. Returns the tool
# name, or $null on Esc. Runs inside the caller's alt buffer.
function Select-CcrTool {
    param(
        [string]$Title = 'tool for the new conversation',
        [string]$ClaudeNote = 'asks for a session name',
        [string]$CodexNote = 'no start name - /rename inside',
        # Ctrl+N only: a third row, a panel of agents.
        [switch]$WithPanel,
        # Ctrl+N only: agy, which has no accounts to add (v0.103).
        [switch]$WithAgy
    )
    $tools = @(
        [pscustomobject]@{ Name = 'claude'; Label = 'claude'; Color = (Get-CcrToolColor 'claude'); Note = $ClaudeNote },
        [pscustomobject]@{ Name = 'codex'; Label = 'codex'; Color = (Get-CcrToolColor 'codex'); Note = $CodexNote }
    )
    if ($WithAgy) { $tools += [pscustomobject]@{ Name = 'agy'; Label = 'agy'; Color = (Get-CcrToolColor 'agy'); Note = 'Antigravity CLI - no start name, /rename inside' } }
    if ($WithPanel) { $tools += [pscustomobject]@{ Name = 'panel'; Label = 'MAP'; Color = "`e[35m"; Note = 'multi-agent panel: several agents discuss one question until they agree' } }
    $cursor = 0
    while ($true) {
        $sb = [System.Text.StringBuilder]::new()
        [void]$sb.Append("`e[H").Append($Title).Append("`e[K`n")
        [void]$sb.Append("`e[2m$([char]0x2191)$([char]0x2193) move $([char]0x00B7) Enter choose $([char]0x00B7) c / x$(if ($WithAgy) { ' / a' })$(if ($WithPanel) { ' / p' }) jump $([char]0x00B7) Esc back`e[22m`e[K")
        for ($i = 0; $i -lt $tools.Count; $i++) {
            $t = $tools[$i]
            $row = "  $($t.Color)$($t.Label.PadRight(8))`e[39m `e[2m$($t.Note)`e[22m"
            if ($i -eq $cursor) { $row = "`e[7m$row`e[27m" }
            [void]$sb.Append("`n").Append($row).Append("`e[K")
        }
        [void]$sb.Append("`e[J")
        [Console]::Write($sb.ToString())
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { return $null }
        switch ($k.Key) {
            'UpArrow' { if ($cursor -gt 0) { $cursor-- } }
            'DownArrow' { if ($cursor -lt $tools.Count - 1) { $cursor++ } }
            'Enter' { return $tools[$cursor].Name }
            'Escape' { return $null }
            default {
                # First-letter shortcuts: c = claude, x = codex, a = agy.
                if ($k.KeyChar -eq 'c') { return 'claude' }
                if ($k.KeyChar -eq 'x') { return 'codex' }
                if ($WithAgy -and $k.KeyChar -eq 'a') { return 'agy' }
                if ($WithPanel -and $k.KeyChar -eq 'p') { return 'panel' }
            }
        }
    }
}

# Folder chooser for a NEW conversation (Ctrl+N): every path used by any
# listed session, most recently used first, with session counts. Enter on a
# folder asks which tool (claude or codex), then - for claude - a session
# name (claude --name; empty = claude's auto title; codex has no start-name
# flag - /rename inside), then - when several accounts are configured for
# that tool - which account it belongs to. Returns @{ Path; Tool; Name; Root }
# or $null to go back.
# Runs inside the caller's alt buffer.
function Select-CcrPath {
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Sessions,
        [string]$InitialName = '',
        [object[]]$ClaudeRoots = @(),
        [object[]]$CodexRoots = @(),
        # Panel: -PanelOnly skips the tool step (ccr -Panel); the question page
        # starts with -InitialQuestion; the panel page offers every account
        # (-PanelClaudeRoots / -PanelCodexRoots), not only the listed ones.
        [switch]$PanelOnly,
        [string]$InitialQuestion = '',
        [object[]]$PanelClaudeRoots = $null,
        [object[]]$PanelCodexRoots = $null
    )
    $groups = @($Sessions | Group-Object { $_.Cwd.ToLowerInvariant() } | ForEach-Object {
            $latest = ($_.Group | Sort-Object LastActivity -Descending)[0]
            [pscustomobject]@{ Path = $latest.Cwd; LastActivity = $latest.LastActivity; Count = $_.Count }
        } | Sort-Object LastActivity -Descending)
    # The folder ccr was started from is always the first row ("here"),
    # known or not, and stays there whatever the filter says.
    $here = [pscustomobject]@{ Path = (Get-Location).ProviderPath; LastActivity = $null; Count = 0; Here = $true }
    $groups = @($groups | Where-Object { $_.Path.TrimEnd([char]92, [char]47) -ine $here.Path.TrimEnd([char]92, [char]47) })
    $filter = ''
    $cursor = 0
    $top = 0
    while ($true) {
        $view = @($here) + @(if ($filter) {
                $words = @("$filter" -split '\s+' | Where-Object { $_ })
                $groups | Where-Object { $p = $_.Path; -not @($words | Where-Object { $p.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -lt 0 }).Count }
            }
            else { $groups })

        $w = [Console]::WindowWidth
        $h = [Console]::WindowHeight
        $viewH = [Math]::Max(1, $h - 2)
        if ($cursor -gt $view.Count - 1) { $cursor = [Math]::Max(0, $view.Count - 1) }
        if ($cursor -lt $top) { $top = $cursor }
        elseif ($cursor -ge $top + $viewH) { $top = $cursor - $viewH + 1 }
        if ($top -gt [Math]::Max(0, $view.Count - $viewH)) { $top = [Math]::Max(0, $view.Count - $viewH) }

        $sb = [System.Text.StringBuilder]::new()
        [void]$sb.Append("`e[H")
        $hdr = "$(if ($PanelOnly) { 'MAP in' } else { 'new session in' })> $filter"
        $counts = "$($view.Count - 1)/$($groups.Count)"
        $pad = [Math]::Max(1, $w - 1 - $hdr.Length - $counts.Length - 2)
        $line1 = $hdr + (' ' * $pad) + $counts
        if ($line1.Length -gt $w - 1) { $line1 = $line1.Substring(0, $w - 1) }
        [void]$sb.Append($line1).Append("`e[K`n")
        $hint = if ($PanelOnly) { "Enter choose the folder the agents work in (then the agents) $([char]0x00B7) Esc back to the question $([char]0x00B7) type to filter" }
        else { "Enter choose folder (then tool, name) $([char]0x00B7) Esc back $([char]0x00B7) type to filter" }
        if ($hint.Length -gt $w - 1) { $hint = $hint.Substring(0, $w - 1) }
        [void]$sb.Append("`e[2m").Append($hint).Append("`e[22m`e[K")

        if ($view.Count -eq 0) {
            [void]$sb.Append("`n`e[2m  (no matches)`e[22m`e[K")
        }
        else {
            $end = [Math]::Min($top + $viewH, $view.Count)
            for ($i = $top; $i -lt $end; $i++) {
                $g = $view[$i]
                $pathTxt = Format-CcrCwd $g.Path ([Math]::Max(10, $w - 16))
                $row = if ($g.PSObject.Properties['Here']) { "`e[32m$('here'.PadLeft(6))`e[39m        $pathTxt" }
                else {
                    $age = (Format-CcrAge $g.LastActivity).PadLeft(6)
                    $cnt = "$($g.Count)".PadLeft(3)
                    "$age  `e[2m$cnt$([char]0x00D7)`e[22m  $pathTxt"
                }
                if ($i -eq $cursor) { $row = "`e[7m$row`e[27m" }
                [void]$sb.Append("`n").Append($row).Append("`e[K")
            }
        }
        [void]$sb.Append("`e[J")
        [Console]::Write($sb.ToString())

        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { return $null }
        switch ($k.Key) {
            'UpArrow' { if ($cursor -gt 0) { $cursor-- } }
            'DownArrow' { if ($cursor -lt $view.Count - 1) { $cursor++ } }
            'PageUp' { $cursor = [Math]::Max(0, $cursor - $viewH) }
            'PageDown' { $cursor = [Math]::Min([Math]::Max($view.Count - 1, 0), $cursor + $viewH) }
            'Home' { $cursor = 0 }
            'End' { $cursor = [Math]::Max($view.Count - 1, 0) }
            'Enter' {
                if ($view.Count -gt 0) {
                    # Folder -> tool -> (claude only) name -> (multi-account
                    # only) account; or folder -> panel: the question, then
                    # the agents (-PanelOnly: Ctrl+P / ccr -Panel, the question
                    # is known, so the agents). Enter on the agents starts.
                    # Esc at any step comes back one step and repaints.
                    $tool = if ($PanelOnly) { 'panel' } else { Select-CcrTool -WithPanel -WithAgy }
                    if ($tool -eq 'panel') {
                        $pc = if ($null -ne $PanelClaudeRoots) { $PanelClaudeRoots } else { $ClaudeRoots }
                        $px = if ($null -ne $PanelCodexRoots) { $PanelCodexRoots } else { $CodexRoots }
                        $folder = $view[$cursor].Path
                        $q = $InitialQuestion
                        while ($true) {
                            if (-not $PanelOnly) {
                                $q = Read-CcrPanelQuestion -Panel (Get-CcrPanelDefault -ClaudeRoots $pc -CodexRoots $px) -Folder $folder -Text $q
                                if ($null -eq $q) { break }
                            }
                            $panel = Show-CcrPanelPage -Folder $folder -ClaudeRoots $pc -CodexRoots $px -Question $q
                            if ($panel) { return [pscustomobject]@{ Path = $folder; Tool = 'panel'; Name = ''; Root = $null; Panel = $panel; Question = $q } }
                            if ($PanelOnly) { break }
                        }
                    }
                    # A local account (Ollama only) asks for its model last.
                    if ($tool -eq 'codex') {
                        $rootLabel = if ($CodexRoots.Count -gt 1) { Select-CcrRoot -Roots $CodexRoots -Tool codex }
                        elseif ($CodexRoots.Count -eq 1) { $CodexRoots[0].Label } else { $null }
                        if ($CodexRoots.Count -le 1 -or $null -ne $rootLabel) {
                            $lr = @($CodexRoots | Where-Object { $_.Local -and $_.Label -eq $rootLabel })[0]
                            $model = if ($lr) { Select-CcrOllamaModel -Root $lr -Tool codex } else { '' }
                            if ($null -ne $model) { return [pscustomobject]@{ Path = $view[$cursor].Path; Tool = 'codex'; Name = ''; Root = $rootLabel; Model = $model } }
                        }
                    }
                    # agy: one account and no start name (/rename inside).
                    if ($tool -eq 'agy') { return [pscustomobject]@{ Path = $view[$cursor].Path; Tool = 'agy'; Name = ''; Root = $null; Model = '' } }
                    if ($tool -eq 'claude') {
                        $name = Read-CcrInput -Prompt 'name> ' -Text $InitialName `
                            -Hint "session name for claude $([char]0x00B7) Enter confirm (empty = auto title) $([char]0x00B7) Esc back"
                        if ($null -ne $name) {
                            $rootLabel = if ($ClaudeRoots.Count -gt 1) { Select-CcrRoot -Roots $ClaudeRoots -Tool claude }
                            elseif ($ClaudeRoots.Count -eq 1) { $ClaudeRoots[0].Label } else { $null }
                            if ($ClaudeRoots.Count -le 1 -or $null -ne $rootLabel) {
                                $lr = @($ClaudeRoots | Where-Object { $_.Local -and $_.Label -eq $rootLabel })[0]
                                $model = if ($lr) { Select-CcrOllamaModel -Root $lr -Tool claude } else { '' }
                                if ($null -ne $model) { return [pscustomobject]@{ Path = $view[$cursor].Path; Tool = 'claude'; Name = $name.Trim(); Root = $rootLabel; Model = $model } }
                            }
                        }
                    }
                }
            }
            'Escape' {
                if ($filter) { $filter = ''; $cursor = 0; $top = 0 }
                else { return $null }
            }
            'Backspace' {
                if ($filter) { $filter = $filter.Substring(0, $filter.Length - 1); $cursor = 0; $top = 0 }
            }
            default {
                if ($k.KeyChar -and -not [char]::IsControl($k.KeyChar)) {
                    $filter += $k.KeyChar
                    $cursor = 0; $top = 0
                }
            }
        }
    }
}

# =============================================================================
#  installing the tools: Ctrl+I (or Ctrl+T) in the picker, -Install <tool>
# =============================================================================

# The vendors' published installers, fetched from their official URLs at the
# moment of the install and run as published: ccr keeps no copy of them.
# Both check what they download (claude: the SHA256 listed in a signed
# manifest; codex: the release's SHA256 sums), need no admin rights and no
# Node.js, and put their tool on the user PATH.
$script:CcrInstallerUrl = @{
    claude = @{ Windows = 'https://claude.ai/install.ps1'; Unix = 'https://claude.ai/install.sh' }
    codex  = @{ Windows = 'https://chatgpt.com/codex/install.ps1'; Unix = 'https://chatgpt.com/codex/install.sh' }
    agy    = @{ Windows = 'https://antigravity.google/cli/install.ps1'; Unix = 'https://antigravity.google/cli/install.sh' }
}

# Append to this shell's PATH the entries the registry has and it lacks. An
# installer writes the user PATH for new processes only, so without this the
# tool it has just installed stays "not recognized" in this shell.
function Update-CcrSessionPath {
    if (-not $IsWindows) { return }
    $have = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($e in "$env:Path" -split ';') { if ($e) { [void]$have.Add($e.TrimEnd('\')) } }
    $add = [System.Collections.Generic.List[string]]::new()
    foreach ($scope in 'User', 'Machine') {
        foreach ($e in "$([Environment]::GetEnvironmentVariable('Path', $scope))" -split ';') {
            if (-not $e) { continue }
            $x = [Environment]::ExpandEnvironmentVariables($e).TrimEnd('\')
            if ($have.Add($x)) { $add.Add($x) }
        }
    }
    if ($add.Count) { $env:Path = (@("$env:Path".TrimEnd(';')) + @($add)) -join ';' }
}

# A path with its links followed (npm and Homebrew install links).
function Resolve-CcrLinkPath([string]$Path) {
    try { $t = [System.IO.File]::ResolveLinkTarget($Path, $true); if ($t) { return $t.FullName } } catch { }
    $Path
}

# Where a tool comes from on this machine: path, version, and how it was
# installed - 'native' (claude's own installer, ~\.local\bin; agy's,
# %LOCALAPPDATA%\agy\bin or ~/.local/bin), 'standalone' (codex's own
# installer), 'npm', 'winget', 'brew', 'other', or '' when it is not
# installed.
function Get-CcrToolInstall {
    param([Parameter(Mandatory)][ValidateSet('claude', 'codex', 'agy')][string]$Tool)
    $cmd = @(Get-Command $Tool -CommandType Application, ExternalScript -ErrorAction SilentlyContinue)[0]
    if (-not $cmd) { return [pscustomobject]@{ Tool = $Tool; Path = ''; Real = ''; Version = ''; Method = '' } }
    $path = $cmd.Source
    $real = Resolve-CcrLinkPath $path
    $ver = ''
    try {
        $out = & $path --version 2>$null | Select-Object -First 1
        if ("$out" -match '\d+\.\d+\.\d+[^\s)]*') { $ver = $Matches[0] }
    }
    catch { }
    $p = $real.Replace('\', '/').ToLowerInvariant()
    $home2 = "$HOME".Replace('\', '/').ToLowerInvariant()
    $local = "$([Environment]::GetFolderPath('LocalApplicationData'))".Replace('\', '/').ToLowerInvariant()
    $roam = "$([Environment]::GetFolderPath('ApplicationData'))".Replace('\', '/').ToLowerInvariant()
    $method = if ($Tool -eq 'claude' -and ($p -eq "$home2/.local/bin/claude.exe" -or $p -eq "$home2/.local/bin/claude" -or $p.Contains('/.local/share/claude/versions/'))) { 'native' }
    elseif ($Tool -eq 'codex' -and (($local -and $p.StartsWith("$local/programs/openai/codex/")) -or $p.Contains('/packages/standalone/'))) { 'standalone' }
    elseif ($Tool -eq 'agy' -and (($local -and $p -eq "$local/agy/bin/agy.exe") -or $p -eq "$home2/.local/bin/agy")) { 'native' }
    elseif (($roam -and $p.StartsWith("$roam/npm/")) -or $p.Contains('/node_modules/')) { 'npm' }
    elseif ($p.Contains('/microsoft/winget/')) { 'winget' }
    elseif ($p.Contains('/caskroom/')) { 'brew' }
    else { 'other' }
    [pscustomobject]@{ Tool = $Tool; Path = $path; Real = $real; Version = $ver; Method = $method }
}

# What installing or updating a tool means here. A missing tool gets its
# vendor's published installer; an installed one is updated the way it was
# installed (claude: `claude update`; codex has no update command, so its
# installer again, which updates in place; npm / winget / brew their own
# upgrade); one installed another way is left alone. Returns @{ Verb;
# Kind ('installer' | 'command' | 'none'); Text (what the page and -WhatIf
# show); Script / Argv; DataDir; Note }.
function Get-CcrInstallPlan {
    param([Parameter(Mandatory)][object]$State)
    $t = $State.Tool
    $dataDir = if ($t -eq 'agy') { Get-CcrAgyRoot } else { @(Get-CcrRoots -Tool $t | Where-Object Default)[0].Path }
    $plan = [pscustomobject]@{ Tool = $t; Verb = ''; Kind = 'none'; Text = ''; Script = ''; Argv = @(); DataDir = $dataDir; Note = '' }
    if (-not $State.Method -or ($t -eq 'codex' -and $State.Method -eq 'standalone')) {
        $url = $script:CcrInstallerUrl[$t][$(if ($IsWindows) { 'Windows' } else { 'Unix' })]
        # Claude's installer makes the channel it installs from the one it
        # auto-updates from, and settings.json is shared across PCs here:
        # keep "stable" when that is the chosen channel.
        $target = ''
        if ($t -eq 'claude') {
            try {
                $sj = Get-Content -LiteralPath (Join-Path $dataDir 'settings.json') -Raw -ErrorAction Stop | ConvertFrom-Json
                if ("$($sj.autoUpdatesChannel)" -eq 'stable') { $target = 'stable' }
            }
            catch { }
        }
        $plan.Kind = 'installer'
        $plan.Verb = if ($State.Method) { 'update' } else { 'install' }
        # agy's Windows script hands extra words to `agy install`, and
        # --skip-aliases keeps it out of the PowerShell profile (it would
        # purge old agy / antigravity aliases there); its Unix script takes
        # no such option (it stops on any) and runs as published.
        $plan.Script = if ($IsWindows) {
            if ($target) { "& ([scriptblock]::Create((irm $url))) $target" }
            elseif ($t -eq 'agy') { "& ([scriptblock]::Create((irm $url))) --skip-aliases" }
            else { "irm $url | iex" }
        }
        elseif ($t -eq 'claude') { "curl -fsSL $url | bash$(if ($target) { " -s $target" })" }
        elseif ($t -eq 'agy') { "curl -fsSL $url | bash" }
        else { "curl -fsSL $url | sh" }
        $plan.Text = $plan.Script
        $plan.Note = switch ($t) {
            'claude' { "Claude's published installer: it checks the download against a signed manifest and puts claude on your PATH ($(if ($target) { 'stable' } else { 'latest' }) channel, as in settings.json)." }
            'codex' { "Codex's published installer: it checks the download against the release's SHA256 sums, keeps its package in the default account's data dir ($(Format-CcrCwd $dataDir 40)) and puts codex on your PATH$(if ($State.Method) { '; run again it updates in place' })." }
            'agy' { "Antigravity's published installer: it checks the download against the manifest's SHA-512 and puts agy on your PATH$(if ($IsWindows) { ', leaving your PowerShell profile alone (--skip-aliases)' } else { ' (it also removes old agy / antigravity aliases from your shell profile)' }). agy then updates itself in the background." }
        }
        return $plan
    }
    $plan.Verb = 'update'
    $plan.Kind = 'command'
    switch ($State.Method) {
        'native' {
            $plan.Argv = @($State.Path, 'update'); $plan.Text = "$t update"
            $plan.Note = if ($t -eq 'agy') { 'agy updates itself in the background, at most every 15 minutes; agy update fetches the newest one now.' } else { 'Claude updates itself in place, on the channel set in settings.json.' }
        }
        'npm' {
            $pkg = switch ($t) { 'claude' { '@anthropic-ai/claude-code' } 'codex' { '@openai/codex' } }
            if ($pkg) {
                $plan.Argv = @('npm', 'install', '-g', "$pkg@latest"); $plan.Text = $plan.Argv -join ' '
                $plan.Note = "Installed with npm, so updated with npm (the vendor's documented command)."
            }
        }
        'winget' {
            if ($t -eq 'claude') { $plan.Argv = @('winget', 'upgrade', 'Anthropic.ClaudeCode'); $plan.Text = $plan.Argv -join ' '; $plan.Note = 'Installed with WinGet, so updated with WinGet.' }
        }
        'brew' {
            $cask = if ("$($State.Real)" -match '[\\/][Cc]askroom[\\/]([^\\/]+)[\\/]') { $Matches[1] } else { switch ($t) { 'claude' { 'claude-code' } 'codex' { 'codex' } } }
            if ($cask) { $plan.Argv = @('brew', 'upgrade', '--cask', $cask); $plan.Text = $plan.Argv -join ' '; $plan.Note = 'Installed with Homebrew, so updated with Homebrew.' }
        }
    }
    if (-not $plan.Argv.Count) {
        $plan.Verb = 'leave'; $plan.Kind = 'none'
        $plan.Note = "$t is installed at $(Format-CcrCwd $State.Path 60) by a method ccr does not manage - update it the way you installed it."
    }
    $plan
}

# An account's dir must exist on this PC before a tool is started with it:
# codex refuses a CODEX_HOME that does not exist, and claude would start
# from an empty dir. An account added on another PC has none here until
# this PC logs in (ccr.json is synced, the codex dirs are not). Returns ''
# when the dir is there, else the error with the command that fixes it.
function Get-CcrAccountMissing([string]$Tool, [object]$Root) {
    if ($Tool -eq 'agy') { return '' }   # one account: agy asks for the sign-in itself at its first start
    if (-not $Root -or -not $Root.Path -or (Test-Path -LiteralPath $Root.Path -PathType Container)) { return '' }
    $fix = if ($Root.Default) { if ($Tool -eq 'claude') { 'claude auth login' } else { 'codex login' } }
    elseif ($Root.Local) { Get-CcrLocalFix $Tool $Root }
    else { "ccr -AddAccount $($Root.Label) -Tool $Tool   (or Ctrl+A in the picker, then L on its row)" }
    "ccr: $Tool account '$($Root.Label)' is not on this PC - $($Root.Path) does not exist. Fix: $fix"
}

# Install or update one tool, on the main screen. Installers run in a child
# process - both call `exit` and Set-StrictMode, which would end or change
# this shell - with the tool's data dir set to the default account's, since
# codex keeps its package there.
# Windows: a folder on the User PATH, so new windows and tabs find what is in
# it. Written to the registry as it is (an expandable string keeps its
# %VARS%); a no-op variable change then tells Windows the environment
# changed. $true when it was added. Claude Code's installer puts claude.exe in
# ~\.local\bin and only says so when that folder is not on the PATH (codex's
# installer adds its own folder).
function Add-CcrUserPath([string]$Dir, [string]$KeyPath = 'Environment') {
    if (-not $IsWindows) { return $false }
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($KeyPath, $true)
    if (-not $key) { return $false }
    try {
        $raw = "$($key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames))"
        $have = @($raw -split ';' | Where-Object { $_ } | ForEach-Object { [Environment]::ExpandEnvironmentVariables($_).TrimEnd('\') })
        if ($have -contains $Dir.TrimEnd('\')) { return $false }
        $kind = if ($key.GetValueNames() -contains 'Path') { $key.GetValueKind('Path') } else { [Microsoft.Win32.RegistryValueKind]::ExpandString }
        $key.SetValue('Path', ((@($raw.TrimEnd(';'), $Dir) | Where-Object { $_ }) -join ';'), $kind)
    }
    finally { $key.Close() }
    if ($KeyPath -eq 'Environment') {
        [Environment]::SetEnvironmentVariable('CCR_PATH_PING', '1', 'User')
        [Environment]::SetEnvironmentVariable('CCR_PATH_PING', $null, 'User')
    }
    $true
}

function Invoke-CcrInstall {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][ValidateSet('claude', 'codex', 'agy')][string]$Tool)
    Update-CcrSessionPath
    $before = Get-CcrToolInstall -Tool $Tool
    $plan = Get-CcrInstallPlan -State $before
    if ($plan.Kind -eq 'none') { Write-CcrLog install none @{ tool = $Tool; why = $plan.Note }; Write-Warning "ccr: $($plan.Note)"; return $false }
    $shown = if ($plan.Kind -eq 'installer' -and $IsWindows) { "powershell -NoProfile -ExecutionPolicy Bypass -Command `"$($plan.Script)`"" }
    elseif ($plan.Kind -eq 'installer') { "sh -c '$($plan.Script)'" } else { $plan.Text }
    $was = if ($before.Method) { "$Tool $($before.Version) ($($before.Method))" } else { "$Tool (not installed)" }
    Write-CcrLog install start @{ tool = $Tool; was = $was; runs = $shown; dry = [bool]$WhatIfPreference }
    if (-not $PSCmdlet.ShouldProcess($was, $shown)) { return $true }
    Write-Host "ccr: $($plan.Verb) $Tool - running: $shown" -ForegroundColor Yellow
    # agy has no variable for its data dir: nothing to set.
    $var = switch ($Tool) { 'claude' { 'CLAUDE_CONFIG_DIR' } 'codex' { 'CODEX_HOME' } }
    $prev = if ($var) { [Environment]::GetEnvironmentVariable($var) }
    if ($var) { [Environment]::SetEnvironmentVariable($var, $plan.DataDir) }
    $code = 1
    # Windows installers see System32 first on their PATH, as in a stock
    # shell: codex's calls a bare `tar`, and the GNU tar of Git for Windows
    # (first on the PATH when ccr runs from Git Bash) reads "C:\..." as a
    # remote host and fails.
    $prevPath = $env:Path
    try {
        if ($plan.Kind -eq 'installer') {
            if ($IsWindows) {
                $sys32 = Join-Path $env:SystemRoot 'System32'
                $env:Path = "$sys32;$env:Path"
                & (Join-Path $sys32 'WindowsPowerShell\v1.0\powershell.exe') -NoProfile -ExecutionPolicy Bypass -Command $plan.Script
            }
            else { & sh -c $plan.Script }
        }
        else { $exe = $plan.Argv[0]; $rest = @($plan.Argv | Select-Object -Skip 1); & $exe @rest }
        $code = $LASTEXITCODE
    }
    catch { Write-CcrLog install failed @{ tool = $Tool } -Err $_; Write-Warning "ccr: $($plan.Verb) $Tool failed: $_" }
    finally { $env:Path = $prevPath; if ($var) { [Environment]::SetEnvironmentVariable($var, $prev) } }
    $lb = Join-Path $HOME '.local\bin'
    if ($Tool -eq 'claude' -and (Test-Path -LiteralPath (Join-Path $lb 'claude.exe')) -and (Add-CcrUserPath $lb)) {
        Write-Host "ccr: $lb added to your PATH (claude's installer does not add it) - new windows find claude" -ForegroundColor Yellow
    }
    Update-CcrSessionPath
    $after = Get-CcrToolInstall -Tool $Tool
    Write-CcrLog install done @{ tool = $Tool; exit = $code; now = $(if ($after.Path) { "$($after.Version) $($after.Method)" } else { 'not found' }) }
    if ($after.Path) {
        $delta = if ($before.Version -and $after.Version -and $before.Version -ne $after.Version) { " (was $($before.Version))" } else { '' }
        Write-Host "ccr: $Tool $($after.Version) is ready$delta - $(Format-CcrCwd $after.Path 60)" -ForegroundColor Green
        return ($code -eq 0 -or $null -eq $code)
    }
    Write-Warning "ccr: $Tool is still not found after the installer (exit code $code) - open a new terminal, or see the vendor's instructions."
    $false
}

# The install page (Ctrl+I / Ctrl+T in the picker): claude and codex, their
# state on this PC and what Enter runs. Returns @{ Tool } after the
# confirmation screen, or $null on Esc. Runs inside the alt buffer.
function Show-CcrInstallPage {
    $dot = [char]0x00B7
    Write-CcrScreen @("`e[1mInstall / update`e[22m", '', "  `e[2mlooking at claude, codex and agy on this PC...`e[22m")
    Update-CcrSessionPath
    $rows = @(foreach ($t in $script:CcrToolNames) {
            $st = Get-CcrToolInstall -Tool $t
            [pscustomobject]@{ State = $st; Plan = (Get-CcrInstallPlan -State $st) }
        })
    $cursor = 0
    while ($true) {
        $lines = [System.Collections.Generic.List[string]]::new()
        $lines.Add("`e[1mInstall / update`e[22m  `e[2mthe vendors' published installers, fetched now and run as published`e[22m")
        $lines.Add("`e[2m$([char]0x2191)$([char]0x2193) move $dot Enter install / update $dot Esc back`e[22m")
        for ($i = 0; $i -lt $rows.Count; $i++) {
            $st = $rows[$i].State; $pl = $rows[$i].Plan
            $tc = Get-CcrToolColor $st.Tool
            $stateTxt = if ($st.Method) { "$($st.Version)  $($st.Method)" } else { 'not installed' }
            $stateCol = if ($st.Method) { $stateTxt.PadRight(26) } else { "`e[33m$($stateTxt.PadRight(26))`e[39m" }
            $what = switch ($pl.Verb) { 'install' { 'Enter installs it' } 'update' { 'Enter updates it' } default { 'ccr leaves it alone' } }
            $row = "  $tc$($st.Tool.PadRight(7))`e[39m $stateCol  `e[2m$what`e[22m"
            if ($i -eq $cursor) { $row = "`e[7m$row`e[27m" }
            $lines.Add($row)
        }
        $cur = $rows[$cursor]
        $lines.Add('')
        $lines.Add("    where   $(if ($cur.State.Path) { Format-CcrCwd $cur.State.Path 70 } else { 'not on the PATH of this PC' })")
        if ($cur.Plan.Kind -ne 'none') { $lines.Add("    runs    `e[1m$($cur.Plan.Text)`e[22m") }
        $lines.Add("    `e[2m$($cur.Plan.Note)`e[22m")
        Write-CcrScreen $lines
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { return $null }
        switch ($k.Key) {
            'UpArrow' { if ($cursor -gt 0) { $cursor-- } }
            'DownArrow' { if ($cursor -lt $rows.Count - 1) { $cursor++ } }
            'Escape' { return $null }
            'Enter' {
                if ($cur.Plan.Kind -eq 'none') { Show-CcrNotice "ccr: $($cur.Plan.Note)" '33'; continue }
                $t = $cur.State.Tool
                $src = $script:CcrInstallerUrl[$t][$(if ($IsWindows) { 'Windows' } else { 'Unix' })]
                Write-CcrScreen @(
                    "`e[1m$((Get-Culture).TextInfo.ToTitleCase($cur.Plan.Verb)) $t`e[22m",
                    '',
                    "    runs    `e[1m$($cur.Plan.Text)`e[22m",
                    $(if ($cur.Plan.Kind -eq 'installer') { "    from    $src  `e[2m(downloaded now, run as published)`e[22m" } else { '' }),
                    '',
                    "  `e[2m$($cur.Plan.Note)`e[22m",
                    '',
                    "  `e[32m[y]`e[39m run    `e[2many other key: cancel`e[22m")
                $c = [Console]::ReadKey($true)
                if ($c.KeyChar -in 'y', 'Y') { return [pscustomobject]@{ Tool = $t } }
            }
        }
    }
}

# =============================================================================
#  panel: several fresh agents discuss one question until they agree
#  (Ctrl+N -> folder -> panel, or ccr -Panel "question")
# =============================================================================

# Limits: agents per panel, characters of one forwarded message.
$script:CcrPanelMaxAgents = 4
$script:CcrPanelForwardCap = 20000
# The claude tools a reviewer does not get (it changes no file).
$script:CcrPanelEditTools = @('Edit', 'Write', 'MultiEdit', 'NotebookEdit')

# One agent of a panel. Model / Effort '' = what the tool is configured to
# use; Account '' = the tool's default account.
function New-CcrPanelAgent {
    param([string]$Tool = 'claude', [string]$Model = '', [string]$Effort = '', [string]$Account = '', [bool]$Master = $false)
    [pscustomobject]@{ Tool = $Tool; Model = $Model; Effort = $Effort; Account = $Account; Master = $Master }
}

# The panel used last time (ccr.json "panel"), else codex + claude on their
# configured models. ccr.json syncs between PCs while account dirs may not:
# an account that is not on this PC falls back to the tool's default.
function Get-CcrPanelDefault {
    param([object[]]$ClaudeRoots = @(), [object[]]$CodexRoots = @())
    # A local account (Ollama only) never takes part in a MAP: its agents share what they find with agents in the cloud.
    $ClaudeRoots = @($ClaudeRoots | Where-Object { $_ -and -not $_.Local }); $CodexRoots = @($CodexRoots | Where-Object { $_ -and -not $_.Local })
    $agents = [System.Collections.Generic.List[object]]::new()
    $rounds = 4
    $tabs = $true
    $cfg = Get-CcrConfig
    if ($cfg -and $cfg.panel) {
        foreach ($a in @($cfg.panel.agents)) {
            $tool = "$($a.tool)"
            if ($tool -notin 'claude', 'codex') { continue }
            $roots = if ($tool -eq 'codex') { @($CodexRoots) } else { @($ClaudeRoots) }
            $acct = "$($a.account)"
            if ($acct) {
                $r = @($roots | Where-Object { $_.Label -eq $acct })[0]
                if (-not $r -or -not (Test-Path -LiteralPath $r.Path)) { $acct = '' }
            }
            $model = if ("$($a.model)" -match $script:CcrOptValueRe) { "$($a.model)" } else { '' }
            $effort = if ("$($a.effort)" -match $script:CcrOptValueRe) { "$($a.effort)" } else { '' }
            $agents.Add((New-CcrPanelAgent -Tool $tool -Model $model -Effort $effort -Account $acct -Master ([bool]$a.master)))
        }
        if ([int]$cfg.panel.rounds -ge 2) { $rounds = [Math]::Min(8, [int]$cfg.panel.rounds) }
        if ($null -ne $cfg.panel.tabs) { $tabs = [bool]$cfg.panel.tabs }
    }
    if ($agents.Count -lt 2 -or $agents.Count -gt $script:CcrPanelMaxAgents) {
        $agents.Clear()
        $agents.Add((New-CcrPanelAgent -Tool codex))
        $agents.Add((New-CcrPanelAgent -Tool claude))
    }
    $seen = $false
    foreach ($a in $agents) { if ($a.Master) { if ($seen) { $a.Master = $false } else { $seen = $true } } }
    [pscustomobject]@{ Agents = @($agents); Rounds = $rounds; Tabs = $tabs }
}

# Remember the panel for next time (ccr.json "panel"; other keys untouched).
function Save-CcrPanelDefault([object]$Panel) {
    try {
        $cfg = Get-CcrConfig
        if (-not $cfg) { $cfg = [pscustomobject]@{} }
        $old = $cfg.panel
        $keep = if ($old -and [int]$old.turnTimeoutMinutes -gt 0) { [int]$old.turnTimeoutMinutes } else { $null }
        $val = [ordered]@{
            rounds = [int]$Panel.Rounds
            tabs   = [bool]($Panel.Tabs -ne $false)
            agents = @($Panel.Agents | ForEach-Object { [ordered]@{ tool = $_.Tool; model = $_.Model; effort = $_.Effort; account = $_.Account; master = [bool]$_.Master } })
        }
        # keys the page does not show stay as the user wrote them
        if ($old -and $null -ne $old.askAfterMinutes) { $val.askAfterMinutes = $old.askAfterMinutes }
        if ($keep) { $val.turnTimeoutMinutes = $keep }
        $cfg | Add-Member -NotePropertyName panel -NotePropertyValue ([pscustomobject]$val) -Force
        Save-CcrConfig $cfg
    }
    catch { Write-Verbose "ccr: panel not remembered: $_"; Write-CcrLog panel unsaved -Err $_ }
}

# "codex gpt-6-astra max": tool, model and effort an agent runs with.
function Get-CcrPanelAgentLabel([object]$Agent) {
    $m = if ($Agent.EffModel) { $Agent.EffModel } elseif ($Agent.Model) { $Agent.Model } else { 'its default model' }
    $e = if ($Agent.EffEffort) { $Agent.EffEffort } elseif ($Agent.Effort) { $Agent.Effort } else { '' }
    (@($Agent.Tool, $m, $e) | Where-Object { $_ }) -join ' '
}

# First line of the question, safe for a command line and a file name.
function Get-CcrPanelShort([string]$Question, [int]$Max = 50) {
    $first = "$(@("$Question" -split "`r?`n" | Where-Object { $_.Trim() })[0])".Trim()
    $s = (($first -replace '["&|<>^%\\`$]', '') -replace '\s+', ' ').Trim()
    if ($s.Length -gt $Max) { $s = $s.Substring(0, $Max - 1).TrimEnd() + [char]0x2026 }
    $s
}

# The permission mode of a claude agent, as its CLI would run: auto when the
# account's settings.json default mode is auto; else acceptEdits for the
# master (it must change files) and default for a reviewer (reads and the web,
# which ccr always allows; whatever would ask is denied, nobody can answer).
function Get-CcrPanelMasterMode([string]$RootPath, [bool]$Master = $true) {
    $mode = ''
    try { $mode = "$((Get-Content -LiteralPath (Join-Path $RootPath 'settings.json') -Raw -ErrorAction Stop | ConvertFrom-Json).permissions.defaultMode)" } catch { }
    if ($mode -eq 'auto') { return 'auto' }
    if ($Master) { 'acceptEdits' } else { 'default' }
}

# Whether the account's config.toml chooses codex's web search itself (top-level
# web_search = "live" / "cached" / "disabled"); if not, a codex agent gets it live.
function Test-CcrCodexWebSearchSet([string]$RootPath) {
    try {
        foreach ($line in Get-Content -LiteralPath (Join-Path $RootPath 'config.toml') -ErrorAction Stop) {
            if ($line -match '^\s*\[') { break }   # top-level keys only
            if ($line -match '^\s*web_search\s*=') { return $true }
        }
    }
    catch { }
    $false
}

# The rules ccr puts in front of the question: fixed, shown on the question
# page, saved with the transcript.
function Get-CcrPanelProtocol {
    param([int]$Index, [object[]]$Agents, [string]$Folder, [string]$Question)
    $n = $Agents.Count
    $me = $Agents[$Index - 1]
    $hasMaster = [bool](@($Agents | Where-Object Master).Count)
    $others = for ($j = 1; $j -le $n; $j++) {
        if ($j -ne $Index) { "agent ${j}: $(Get-CcrPanelAgentLabel $Agents[$j - 1])$(if ($Agents[$j - 1].Master) { ' (master)' })" }
    }
    $role = if ($me.Master) { 'You are the master: the only agent allowed to change files, and only inside this folder. Do not change files in round 1. From round 2 you may change files to try or implement what the panel converges on; list every change. Never commit or push.' }
    elseif ($hasMaster) { "You are a reviewer: read the files, search the web and run what you need, but do not change any file. The master's changes are already in the folder when you read: review them." }
    else { 'You are a reviewer: read the files, search the web and run what you need, but do not change any file; nobody on the panel changes files.' }
    $first = Get-CcrPanelShort $Question 120
    # LF only: a CRLF checkout would otherwise send CRLF, the published file LF.
    (@"
[ccr panel] $first

You are agent $Index of $n on a panel of AI agents working in $Folder.
The other agents: $($others -join '; ').
$role
How the panel works:
- Precision comes first, speed does not matter: check every fact in primary sources -
  search the web for laws, official documents and documentation, read the files,
  compute with code - and cite the sources you rely on.
- Project conventions: read the folder's CLAUDE.md and AGENTS.md, if any, unless
  they are already in your context.
- Round 1: answer on your own and end with CONSENSUS: CONTINUE.
- Every later round: you get the other agents' latest messages. Check them against
  the code, say plainly what is wrong or missing, adopt what is better, and state the
  current best solution in full.
- Nobody on the panel can ask the user anything until it ends: state your assumptions.
- Keep each message under about 700 words.
End every message with exactly one final line, always in English:
CONSENSUS: AGREE     only if your message changes nothing in the common solution
CONSENSUS: CONTINUE  otherwise
Do not agree just to be agreeable. Answer in the language of the question.

QUESTION:
$Question
"@) -replace "`r`n", "`n"
}

# AGREE, CONTINUE or '' (no marker): the last marker among the last three
# non-empty lines, markdown stripped.
function Get-CcrPanelConsensus([string]$Text) {
    $res = ''
    foreach ($l in @(@("$Text" -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 3)) {
        $c = $l -replace '[*_>#`]', ''
        $m = [regex]::Match($c, '(?i)^\W*CONSENSUS\W*:?\W*(AGREE|CONTINUE)\b')
        if ($m.Success) { $res = $m.Groups[1].Value.ToUpperInvariant() }
    }
    $res
}

# The text without its CONSENSUS line (forwarded messages carry it in the tag).
function Remove-CcrConsensusLine([string]$Text) {
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($l in ("$Text" -split "`r?`n")) { $lines.Add($l) }
    $seen = 0
    for ($i = $lines.Count - 1; $i -ge 0 -and $seen -lt 3; $i--) {
        if (-not $lines[$i].Trim()) { continue }
        $seen++
        $c = $lines[$i] -replace '[*_>#`]', ''
        if ($c -match '(?i)^\W*CONSENSUS\W*:?\W*(AGREE|CONTINUE)\b') { $lines.RemoveAt($i) }
    }
    ($lines -join "`n").TrimEnd()
}

# One agent's latest message, as forwarded to the others.
function Get-CcrPanelItem([object]$Agent) {
    [pscustomobject]@{
        Index = $Agent.Index; Tool = $Agent.Tool
        Model = $(if ($Agent.EffModel) { $Agent.EffModel } else { 'default' })
        Consensus = $(if ($Agent.Last) { $Agent.Last.Consensus } else { '' })
        Text = $(if ($Agent.Last) { "$($Agent.Last.Text)" } else { '' })
    }
}

# The other agents' messages as <agent> blocks, cut at the forward cap.
function Format-CcrPanelMessages([object[]]$Items) {
    $sb = [System.Text.StringBuilder]::new()
    foreach ($it in $Items) {
        $t = Remove-CcrConsensusLine $it.Text
        if ($t.Length -gt $script:CcrPanelForwardCap) { $t = $t.Substring(0, $script:CcrPanelForwardCap) + "`n[truncated by ccr]" }
        $c = if ($it.Consensus) { $it.Consensus } else { 'none' }
        [void]$sb.Append("<agent n=`"$($it.Index)`" tool=`"$($it.Tool)`" model=`"$($it.Model)`" consensus=`"$c`">`n")
        [void]$sb.Append($t.TrimEnd()).Append("`n</agent>`n`n")
    }
    $sb.ToString()
}

function Get-CcrPanelRoundMessage([int]$Round, [object[]]$Items, [bool]$Remind) {
    $s = "Round $Round. Latest messages from the other agents:`n`n" + (Format-CcrPanelMessages $Items)
    if ($Remind) { $s += "Reminder: your last message had no CONSENSUS line; end this one with it.`n" }
    $s + 'Reply following the panel rules.'
}

# The last turn of the panel, for the master (else the first active agent).
function Get-CcrPanelFinalMessage([bool]$Agreed, [object[]]$Items) {
    $head = if ($Agreed) { 'The panel has reached consensus.' } else { 'The panel ends without consensus.' }
    $ask = if ($Agreed) { 'Write the agreed solution in full, as the final answer for the user. No new proposals, and no CONSENSUS line.' }
    else { 'Write the final summary for the user: first the points all agents agree on, then the open disagreements, agent by agent. No CONSENSUS line.' }
    $s = "$head`n"
    if (@($Items).Count) { $s += "Latest messages from the other agents:`n`n" + (Format-CcrPanelMessages $Items) }
    $s + $ask
}

# The PATH for a codex agent: on Windows without the WindowsApps entries.
# codex's sandbox (a restricted token) cannot start programs kept there - the
# Microsoft Store PowerShell above all, which a Store pwsh host adds to PATH;
# without them codex finds a PowerShell it can start (PowerShell 7 under
# Program Files, found even off PATH). '' = PATH stays as it is.
function Get-CcrCodexChildPath {
    if (-not $IsWindows) { return '' }
    $parts = @($env:PATH -split ';' | Where-Object { $_ })
    $keep = @($parts | Where-Object { $_ -notmatch '\\WindowsApps(\\|$)' })
    if ($keep.Count -eq $parts.Count) { return '' }
    $keep -join ';'
}

# One argument as CreateProcess expects it (MSVCRT quoting rules).
function ConvertTo-CcrWinArg([string]$Arg) {
    if ($Arg -eq '') { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $sb = [System.Text.StringBuilder]::new('"')
    $bs = 0
    foreach ($ch in $Arg.ToCharArray()) {
        if ($ch -eq [char]92) { $bs++; continue }
        if ($ch -eq '"') { [void]$sb.Append([string][char]92 * (2 * $bs + 1)).Append('"'); $bs = 0; continue }
        if ($bs) { [void]$sb.Append([string][char]92 * $bs); $bs = 0 }
        [void]$sb.Append($ch)
    }
    [void]$sb.Append([string][char]92 * (2 * $bs)).Append('"')
    $sb.ToString()
}

# The arguments of one agent turn (no executable). Pure: the harness and
# -WhatIf use the very same lines. $SessionId: claude = the uuid ccr chose;
# codex = the thread id of an earlier turn (unused on the first turn).
function Get-CcrPanelArgv {
    param([object]$Agent, [bool]$First, [string]$SessionId, [string]$Name = '', [string]$MasterMode = 'acceptEdits')
    $model = if ($Agent.EffModel) { $Agent.EffModel } else { $Agent.Model }
    $effort = if ($Agent.EffEffort) { $Agent.EffEffort } else { $Agent.Effort }
    $a = [System.Collections.Generic.List[string]]::new()
    if ($Agent.Tool -eq 'claude') {
        # stream-json: its init event says which permission mode and tools
        # the agent really got (a model without auto mode falls back to default).
        foreach ($x in '-p', '--output-format', 'stream-json', '--verbose') { $a.Add($x) }
        $a.Add($(if ($First) { '--session-id' } else { '--resume' }))
        $a.Add($SessionId)
        if ($Name) { $a.Add('--name'); $a.Add($Name) }
        foreach ($x in @(Get-CcrOverrideArgs 'claude' $model $effort)) { $a.Add($x) }
        # Like the CLI in auto mode: the account's settings, CLAUDE.md, MCP
        # servers and every tool; the web always allowed, so a model without
        # auto mode still searches. A reviewer loses the file-editing tools only.
        foreach ($x in '--permission-mode', $MasterMode, '--permission-prompts', 'none', '--allowedTools', 'WebSearch,WebFetch') { $a.Add($x) }
        if (-not $Agent.Master) { $a.Add('--disallowedTools'); $a.Add($script:CcrPanelEditTools -join ',') }
        return , $a.ToArray()
    }
    # codex as its CLI (plugins, apps, rules): the sandbox keeps a reviewer
    # from writing anything (read-only), the master writes in the folder.
    foreach ($x in 'exec', '--skip-git-repo-check', '-s') { $a.Add($x) }
    $a.Add($(if ($Agent.Master) { 'workspace-write' } else { 'read-only' }))
    if (-not $First) { $a.Add('resume'); $a.Add($SessionId) }
    $a.Add('--json')
    foreach ($x in @(Get-CcrOverrideArgs 'codex' $model $effort)) { $a.Add($x) }
    # the web live, like codex --search (exec has no such flag), unless the
    # account's config.toml chooses its own web_search mode
    if ($Agent.WebLive -ne $false) { $a.Add('-c'); $a.Add('web_search=live') }
    $a.Add('-')
    , $a.ToArray()
}

# What one turn produced: claude's stream-json events (init: the permission
# mode and tools it really got; result: the reply) or codex's JSONL events.
function ConvertFrom-CcrAgentOutput {
    param([string]$Tool, [string]$Stdout, [string]$Stderr, [object]$ExitCode)
    $r = [pscustomobject]@{ Ok = $false; Text = ''; SessionId = ''; Error = ''; In = [long]0; Out = [long]0; Denials = 0; Mode = ''; Tools = @() }
    if ($Tool -eq 'claude') {
        $j = $null
        foreach ($l in @("$Stdout" -split "`r?`n" | Where-Object { $_.TrimStart().StartsWith('{') })) {
            try { $e = $l | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            if ("$($e.type)" -eq 'system' -and "$($e.subtype)" -eq 'init') { $r.Mode = "$($e.permissionMode)"; $r.Tools = @(@($e.tools) | Where-Object { $_ } | ForEach-Object { "$_" }) }
            elseif ("$($e.type)" -eq 'result') { $j = $e }
        }
        if ($j) {
            $r.SessionId = "$($j.session_id)"
            $r.Text = "$($j.result)"
            if ($j.usage) {
                $r.In = [long]$j.usage.input_tokens + [long]$j.usage.cache_creation_input_tokens + [long]$j.usage.cache_read_input_tokens
                $r.Out = [long]$j.usage.output_tokens
            }
            $r.Denials = @($j.permission_denials | Where-Object { $_ }).Count
            if ($j.is_error -or ("$($j.subtype)" -and "$($j.subtype)" -ne 'success')) {
                $r.Error = if ("$($j.result)") { "$($j.result)" } else { "$($j.subtype)" }
            }
        }
        else { $r.Error = 'no JSON result' }
    }
    else {
        $failed = ''
        $lastErr = ''
        foreach ($l in @("$Stdout" -split "`r?`n")) {
            if (-not $l.TrimStart().StartsWith('{')) { continue }
            try { $e = $l | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            switch ("$($e.type)") {
                'thread.started' { $r.SessionId = "$($e.thread_id)" }
                'item.completed' { if ("$($e.item.type)" -eq 'agent_message') { $r.Text = "$($e.item.text)" } }
                'turn.completed' { if ($e.usage) { $r.In += [long]$e.usage.input_tokens; $r.Out += [long]$e.usage.output_tokens } }
                'turn.failed' { $failed = "$($e.error.message)"; if (-not $failed) { $failed = 'turn failed' } }
                'error' { $lastErr = "$($e.message)" }
            }
        }
        if ($failed) { $r.Error = $failed }
        elseif (-not $r.Text.Trim() -and $lastErr) { $r.Error = $lastErr }
    }
    if (-not $r.Error -and "$ExitCode" -ne '' -and [int]$ExitCode -ne 0) { $r.Error = "exit code $ExitCode" }
    if (-not $r.Error -and -not $r.Text.Trim()) { $r.Error = 'empty reply' }
    if ($r.Error) {
        $tail = "$(@("$Stderr" -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1)".Trim()
        if ($tail -and -not $r.Error.Contains($tail)) { $r.Error += " - $tail" }
    }
    $r.Ok = -not $r.Error
    $r
}

# A file another process may still hold, read as UTF-8.
function Read-CcrSharedText([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    try {
        $sr = [IO.StreamReader]::new($fs, [Text.UTF8Encoding]::new($false), $true)
        try { $sr.ReadToEnd() } finally { $sr.Dispose() }
    }
    finally { $fs.Dispose() }
}

# Agent text made safe to print: no control characters (C0 but newline and
# tab, DEL, C1) - an escape sequence in a reply must not reach the terminal.
function Format-CcrAgentText([string]$Text) {
    ("$Text" -replace "`r`n", "`n" -replace "`r", "`n") -replace '[\x00-\x08\x0B\x0C\x0E-\x1F\x7F-\x9F]', ''
}

# A y/N question on the main screen; keys typed while waiting are dropped.
# Without a console (output redirected) the answer is no.
function Read-CcrYesNo([string]$Text) {
    try {
        while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }
        [Console]::Write("$Text [y/N] ")
        $k = [Console]::ReadKey($true)
    }
    catch { [Console]::WriteLine("$Text [y/N] n (no console to ask)"); return $false }
    $yes = $k.KeyChar -in 'y', 'Y'
    [Console]::WriteLine($(if ($yes) { 'y' } else { 'n' }))
    $yes
}

# Start one agent turn as a hidden child process: prompt on stdin, output in
# files (a file never blocks the way a full pipe does). The account's env var
# is set around the start only when the tool has several accounts; the child
# copies the environment when it starts.
function Start-CcrAgentTurn {
    param([object]$Agent, [string[]]$ArgList, [string]$Prompt, [string]$Folder, [string]$TempDir, [string]$Tag)
    $in = Join-Path $TempDir "$Tag.in.txt"
    $out = Join-Path $TempDir "$Tag.out.txt"
    $err = Join-Path $TempDir "$Tag.err.txt"
    [IO.File]::WriteAllText($in, $Prompt, [Text.UTF8Encoding]::new($false))
    $sp = @{
        FilePath = $Agent.Exe; ArgumentList = ((@($ArgList) | ForEach-Object { ConvertTo-CcrWinArg $_ }) -join ' ')
        WorkingDirectory = $Folder; PassThru = $true; WhatIf = $false
        RedirectStandardInput = $in; RedirectStandardOutput = $out; RedirectStandardError = $err
    }
    if ($IsWindows) { $sp.WindowStyle = 'Hidden' }
    $prev = $null
    if ($Agent.EnvVar) {
        $prev = [Environment]::GetEnvironmentVariable($Agent.EnvVar)
        [Environment]::SetEnvironmentVariable($Agent.EnvVar, $Agent.RootPath)
    }
    $prevPath = $null
    if ($Agent.ChildPath) { $prevPath = $env:PATH; $env:PATH = $Agent.ChildPath }
    try {
        $p = Start-Process @sp
        $null = $p.Handle   # without it ExitCode stays empty
    }
    finally {
        if ($Agent.EnvVar) { [Environment]::SetEnvironmentVariable($Agent.EnvVar, $prev) }
        if ($null -ne $prevPath) { $env:PATH = $prevPath }
    }
    [pscustomobject]@{ Agent = $Agent; Process = $p; Out = $out; Err = $err; Started = [DateTime]::UtcNow }
}

function Stop-CcrAgentTurn([object]$Turn) {
    try { if ($Turn.Process -and -not $Turn.Process.HasExited) { $Turn.Process.Kill($true) } } catch { }
}

# Keys typed while agents run (TreatControlCAsInput is on): Ctrl+C stops the
# MAP; T opens the agents' tabs again; while ccr asks about a turn past the
# time mark, Enter keeps waiting and S stops that agent.
function Test-CcrPanelStop([object]$Ctx) {
    try {
        while ([Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)
            if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { $Ctx.Stopped = $true }
            elseif ("$($k.KeyChar)" -eq 't' -and $Ctx.Tabs) {
                # the agents' tabs again: one was closed, or the terminal dropped them
                $why = Open-CcrPanelTabs -Agents $Ctx.Agents -Dir $Ctx.Temp -Folder $Ctx.Folder
                [Console]::Write("`r`e[K`e[33mccr: $(if ($why) { "tabs: $why" } else { 'the agents'' tabs are open' }).`e[39m`n")
            }
            elseif ($Ctx.Asking) {
                if ($k.Key -eq [ConsoleKey]::Enter) { $Ctx.Asking.AskAt = [DateTime]::UtcNow.AddMinutes($Ctx.AskAfter); $Ctx.Asking = $null }
                elseif ("$($k.KeyChar)" -eq 's') { $Ctx.Asking.StopRequested = $true; $Ctx.Asking = $null }
            }
        }
    }
    catch { }   # no console (output redirected): nothing to read
    $Ctx.Stopped
}

# The one status line, rewritten in place.
function Write-CcrPanelStatus([string]$Text) {
    $w = try { [Math]::Max(20, [Console]::WindowWidth - 1) } catch { 119 }
    if ($Text.Length -gt $w) { $Text = $Text.Substring(0, $w - 1) + [char]0x2026 }
    [Console]::Write("`r`e[K`e[2m$Text`e[22m")
}

function Write-CcrPanelMessage([object]$Agent, [string]$Title, [object]$Res) {
    $tc = Get-CcrToolColor $Agent.Tool
    $star = if ($Agent.Master) { " $([char]0x2605)" } else { '' }
    $bar = [string][char]0x2500 * 2
    $head = "$tc$bar agent $($Agent.Index)$star $([char]0x00B7) $(Get-CcrPanelAgentLabel $Agent) $([char]0x00B7) $Title`e[39m"
    if ($Res.Ok) {
        $mark = ''
        if ($Title -like 'round*') {
            $mark = switch (Get-CcrPanelConsensus $Res.Text) {
                'AGREE' { " $([char]0x00B7) `e[32mAGREE`e[39m" }
                'CONTINUE' { " $([char]0x00B7) `e[33mCONTINUE`e[39m" }
                default { " $([char]0x00B7) `e[33mno marker`e[39m" }
            }
        }
        [Console]::Write("`r`e[K$head$mark`n$((Format-CcrAgentText $Res.Text).TrimEnd())`n`n")
    }
    else { [Console]::Write("`r`e[K$head $([char]0x00B7) `e[31mfailed: $(Format-CcrAgentText $Res.Error)`e[39m`n`n") }
}

# Run one batch of turns in parallel (a round, the master alone, or the
# reviewers after it), printing each reply as it lands. Returns $false when
# Ctrl+C stopped the panel.
function Invoke-CcrPanelBatch {
    param([object[]]$Batch, [hashtable]$Prompts, [string]$Title, [object]$Ctx)
    $turns = [System.Collections.Generic.List[object]]::new()
    $n = 0
    foreach ($a in $Batch) {
        if ($n++ -gt 0) {
            # staggered starts: several processes on one config dir would
            # all rewrite it at the same moment
            $until = [DateTime]::UtcNow.AddMilliseconds(1500)
            while ([DateTime]::UtcNow -lt $until -and -not (Test-CcrPanelStop $Ctx)) { Start-Sleep -Milliseconds 100 }
        }
        if ($Ctx.Stopped) { break }
        $sid = if ($a.Tool -eq 'claude') { $a.SessionId } else { $a.ThreadId }
        $argv = Get-CcrPanelArgv -Agent $a -First ($a.Turns -eq 0) -SessionId $sid -Name $a.Name -MasterMode $a.MasterMode
        try {
            $t = Start-CcrAgentTurn -Agent $a -ArgList $argv -Prompt $Prompts[$a.Index] -Folder $Ctx.Folder -TempDir $Ctx.Temp -Tag "a$($a.Index)-t$($a.Starts + 1)"
            # the time mark: ccr asks then, it never stops a turn on its own
            $t | Add-Member -NotePropertyName AskAt -NotePropertyValue $(if ($Ctx.AskAfter -gt 0) { $t.Started.AddMinutes($Ctx.AskAfter) } else { [DateTime]::MaxValue })
            $t | Add-Member -NotePropertyName StopRequested -NotePropertyValue $false
            $turns.Add($t)
            $Ctx.Running.Add($t)
            $a.Starts++
            Add-CcrPanelEvent $Ctx $a.Index @{ ev = 'turn'; turn = $a.Starts; title = $Title; out = (Split-Path -Leaf $t.Out) }
        }
        catch {
            $a.Active = $false
            Write-CcrPanelMessage $a $Title ([pscustomobject]@{ Ok = $false; Error = "cannot start $($a.Exe): $_" })
            Add-CcrPanelEvent $Ctx $a.Index @{ ev = 'done'; title = $Title; ok = $false; error = "cannot start $($a.Exe): $_" }
        }
    }
    $pending = [System.Collections.Generic.List[object]]::new()
    foreach ($t in $turns) { $pending.Add($t) }
    while ($pending.Count -and -not $Ctx.Stopped) {
        foreach ($t in @($pending)) {
            $a = $t.Agent
            $done = $t.Process.HasExited
            if (-not $done -and $t.StopRequested) { Stop-CcrAgentTurn $t; $done = $true }
            if (-not $done) { continue }
            [void]$pending.Remove($t)
            [void]$Ctx.Running.Remove($t)
            if ($Ctx.Asking -eq $t) { $Ctx.Asking = $null }
            $code = if ($t.StopRequested) { $null } else { try { $t.Process.ExitCode } catch { $null } }
            $res = ConvertFrom-CcrAgentOutput -Tool $a.Tool -Stdout (Read-CcrSharedText $t.Out) -Stderr (Read-CcrSharedText $t.Err) -ExitCode $code
            if ($t.StopRequested) { $res.Ok = $false; $res.Error = "stopped by you after $([int]([DateTime]::UtcNow - $t.Started).TotalMinutes) min" }
            # What a claude agent really got: a reviewer no file-editing tool;
            # a model without auto mode falls back to default mode - a master
            # then asks for acceptEdits from its next turn (round 1, where it
            # changes nothing, finds this out), a reviewer keeps reads and web.
            $note = ''
            if ($res.Ok -and $a.Tool -eq 'claude') {
                $edit = @($res.Tools | Where-Object { $_ -in $script:CcrPanelEditTools })
                if (-not $a.Master -and $edit.Count) { $res.Ok = $false; $res.Error = "a reviewer got file-editing tools: $($edit -join ', ')" }
                elseif ($res.Mode -and $res.Mode -ne $a.MasterMode) {
                    $note = "claude $(if ($a.EffModel) { $a.EffModel } else { 'default model' }) ran in $($res.Mode) mode, not $($a.MasterMode)"
                    if ($a.MasterMode -eq 'auto') {
                        if ($a.Master) { $a.MasterMode = 'acceptEdits'; $note += ' (no auto mode for this model): from its next turn it works in acceptEdits - it can change files, not run commands' }
                        else { $a.MasterMode = 'default'; $note += ' (no auto mode for this model): it reads and searches the web, no commands' }
                    }
                }
            }
            # The reply must come from this agent's own session.
            if ($res.Ok) {
                if ($a.Tool -eq 'claude') {
                    if ($res.SessionId -and $res.SessionId -ne $a.SessionId) { $res.Ok = $false; $res.Error = "answered in another session ($($res.SessionId))" }
                }
                elseif (-not $a.ThreadId) {
                    if ($res.SessionId) {
                        $a.ThreadId = $res.SessionId
                        try { Add-CcrCodexIndexName -RootPath $a.RootPath -SessionId $a.ThreadId -Name $a.Name } catch { }
                    }
                    else { $res.Ok = $false; $res.Error = 'no thread id in the codex output' }
                }
                elseif ($res.SessionId -and $res.SessionId -ne $a.ThreadId) {
                    $res.Ok = $false; $res.Error = "codex opened a new thread ($($res.SessionId)) instead of resuming $($a.ThreadId)"
                }
            }
            $a.Turns++
            $a.Done++
            $a.In += $res.In
            $a.Out += $res.Out
            $a.Denials += $res.Denials
            $Ctx.Log.Add([pscustomobject]@{ Agent = $a; Title = $Title; Res = $res; Note = $note })
            if ($res.Ok) { $a.Last = [pscustomobject]@{ Round = $Ctx.Round; Text = $res.Text; Consensus = (Get-CcrPanelConsensus $res.Text) } }
            else { $a.Active = $false }
            Write-CcrPanelMessage $a $Title $res
            if ($note) { [Console]::Write("`e[33mccr: agent $($a.Index): $note.`e[39m`n`n") }
            Add-CcrPanelEvent $Ctx $a.Index @{ ev = 'done'; title = $Title; ok = [bool]$res.Ok; error = "$($res.Error)"; note = $note
                consensus = $(if ($res.Ok -and $Title -like 'round*') { Get-CcrPanelConsensus $res.Text } else { '' })
                session = $(if ($a.Tool -eq 'claude') { $a.SessionId } else { $a.ThreadId }) }
        }
        if (-not $pending.Count) { break }
        # A turn past the time mark: ask, with a bell - never stop it on our own.
        if (-not $Ctx.Asking -and $Ctx.AskAfter -gt 0) {
            $late = @($turns | Where-Object { $pending.Contains($_) -and [DateTime]::UtcNow -ge $_.AskAt })[0]
            if ($late) { $Ctx.Asking = $late; [Console]::Write("`a") }
        }
        if ($Ctx.Asking) {
            $s = [int]([DateTime]::UtcNow - $Ctx.Asking.Started).TotalSeconds
            Write-CcrPanelStatus ("? agent {0} has been working for {1}:{2:d2} {3} Enter: keep waiting (asks again in {4} min) {3} S: stop it" -f $Ctx.Asking.Agent.Index, [int][Math]::Floor($s / 60), ($s % 60), [char]0x00B7, $Ctx.AskAfter)
        }
        else {
            $parts = foreach ($t in $turns) {
                if ($pending.Contains($t)) {
                    $s = [int]([DateTime]::UtcNow - $t.Started).TotalSeconds
                    'agent {0} {1}:{2:d2}' -f $t.Agent.Index, [int][Math]::Floor($s / 60), ($s % 60)
                }
            }
            $tok = [long]0
            foreach ($x in $Ctx.Agents) { $tok += $x.In + $x.Out }
            Write-CcrPanelStatus "$($Ctx.Status) $([char]0x00B7) thinking: $($parts -join ', ') $([char]0x00B7) $(Format-CcrTokens $tok) tokens $([char]0x00B7) $(if ($Ctx.Tabs) { "T reopens tabs $([char]0x00B7) " })Ctrl+C stops"
        }
        $until = [DateTime]::UtcNow.AddMilliseconds(250)
        while ([DateTime]::UtcNow -lt $until -and -not (Test-CcrPanelStop $Ctx)) { Start-Sleep -Milliseconds 50 }
    }
    if ($Ctx.Stopped) { foreach ($t in @($pending)) { Stop-CcrAgentTurn $t; [void]$Ctx.Running.Remove($t) } }
    $Ctx.Asking = $null
    [Console]::Write("`r`e[K")
    -not $Ctx.Stopped
}

# The whole discussion as markdown: final answer first, then the rounds,
# then the rules agent 1 received.
function Get-CcrPanelTranscript {
    param([object[]]$Agents, [string]$Question, [string]$Folder, [object[]]$Log, [string]$Outcome, [datetime]$Started)
    $ti = (Get-Culture).TextInfo
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("# ccr MAP $([char]0x00B7) $(Get-CcrPanelShort $Question 80)`n`n")
    [void]$sb.Append("- date: $($Started.ToString('yyyy-MM-dd HH:mm'))`n- folder: $Folder`n- outcome: $Outcome`n")
    foreach ($a in $Agents) {
        $id = if ($a.Tool -eq 'claude') { $a.SessionId } else { $a.ThreadId }
        $acct = if ($a.Root -and $a.Root.Label) { ", account $($a.Root.Label)" } else { '' }
        [void]$sb.Append("- agent $($a.Index)$(if ($a.Master) { ' (master)' }): $(Get-CcrPanelAgentLabel $a)$acct, session $(if ($a.Turns -and $id) { $id } else { '-' }), $(Format-CcrTokens $a.In) in / $(Format-CcrTokens $a.Out) out`n")
    }
    [void]$sb.Append("`n## Question`n`n$($Question.Trim())`n`n")
    $final = @($Log | Where-Object { $_.Title -like 'final*' -and $_.Res.Ok })[0]
    if ($final) { [void]$sb.Append("## $($ti.ToTitleCase($final.Title))`n`n$($final.Res.Text.Trim())`n`n") }
    $cur = ''
    foreach ($e in $Log) {
        if ($e.Title -like 'final*') { continue }
        if ($e.Title -ne $cur) { $cur = $e.Title; [void]$sb.Append("## $($ti.ToTitleCase($cur))`n`n") }
        $c = if ($e.Res.Ok) { Get-CcrPanelConsensus $e.Res.Text } else { 'failed' }
        if (-not $c) { $c = 'no marker' }
        [void]$sb.Append("### agent $($e.Agent.Index) $([char]0x00B7) $(Get-CcrPanelAgentLabel $e.Agent) $([char]0x00B7) $c`n`n")
        [void]$sb.Append($(if ($e.Res.Ok) { $e.Res.Text.Trim() } else { "_failed: $($e.Res.Error)_" })).Append("`n`n")
        if ($e.PSObject.Properties['Note'] -and $e.Note) { [void]$sb.Append("_ccr: $($e.Note)._`n`n") }
    }
    $fence = '```'
    [void]$sb.Append("## Rules sent to agent 1`n`n$fence`n$((Get-CcrPanelProtocol -Index 1 -Agents $Agents -Folder $Folder -Question $Question).Trim())`n$fence`n")
    $sb.ToString()
}

# Transcripts stay on this PC, next to ccr's state file.
function Save-CcrPanelTranscript([string]$Markdown, [string]$Short) {
    $state = Get-CcrStatePath
    $base = if ($state) { Split-Path -Parent $state } else { Join-Path ([IO.Path]::GetTempPath()) 'ccr' }
    $dir = Join-Path $base 'panels'
    [void][IO.Directory]::CreateDirectory($dir)
    $slug = ($Short -replace '[^\p{L}\p{N}]+', '-').Trim('-')
    if ($slug.Length -gt 40) { $slug = $slug.Substring(0, 40).Trim('-') }
    if (-not $slug) { $slug = 'panel' }
    $file = Join-Path $dir ('{0}-{1}.md' -f [DateTime]::Now.ToString('yyyyMMdd-HHmmss'), $slug)
    [IO.File]::WriteAllText($file, $Markdown, [Text.UTF8Encoding]::new($false))
    $file
}

# =============================================================================
#  MAP tabs: one terminal tab per agent shows live what it does
#  (Windows Terminal tabs; tmux windows elsewhere)
# =============================================================================

# One line of an agent's live record, agent-<i>.jsonl in the run's folder: its
# header, the start and end of each turn, the end of the MAP. The agent's tab
# follows it. Nothing is written when the run has no tabs.
function Add-CcrPanelEvent([object]$Ctx, [int]$Index, [hashtable]$Event) {
    if (-not $Ctx.Tabs) { return }
    try {
        $b = [Text.UTF8Encoding]::new($false).GetBytes((($Event | ConvertTo-Json -Compress -Depth 6) + "`n"))
        $fs = [IO.File]::Open((Join-Path $Ctx.Temp "agent-$Index.jsonl"), [IO.FileMode]::Append, [IO.FileAccess]::Write,
            [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        try { $fs.Write($b, 0, $b.Length) } finally { $fs.Dispose() }
    }
    catch { }
}

# The complete lines appended to a file since the last call; $Cursor keeps the
# byte offset and a partial last line. Another process may be writing it.
function Read-CcrNewLines([string]$Path, [hashtable]$Cursor) {
    if (-not $Cursor.ContainsKey('Off')) { $Cursor.Off = [long]0; $Cursor.Rest = [byte[]]@() }
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $fs = $null
    $buf = $null
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
        if ($fs.Length -le $Cursor.Off) { return @() }
        [void]$fs.Seek($Cursor.Off, [IO.SeekOrigin]::Begin)
        $buf = [byte[]]::new($fs.Length - $Cursor.Off)
        $got = $fs.Read($buf, 0, $buf.Length)
        if ($got -lt $buf.Length) { [Array]::Resize([ref]$buf, $got) }
        $Cursor.Off += $got
    }
    catch { return @() }
    finally { if ($fs) { $fs.Dispose() } }
    $all = [System.Collections.Generic.List[byte]]::new()
    if ($Cursor.Rest) { $all.AddRange([byte[]]$Cursor.Rest) }
    $all.AddRange($buf)
    $bytes = $all.ToArray()
    $last = [Array]::LastIndexOf($bytes, [byte]10)
    if ($last -lt 0) { $Cursor.Rest = $bytes; return @() }
    $rest = [byte[]]::new($bytes.Length - $last - 1)
    [Array]::Copy($bytes, $last + 1, $rest, 0, $rest.Length)
    $Cursor.Rest = $rest
    @([Text.Encoding]::UTF8.GetString($bytes, 0, $last + 1) -split "`r?`n" | Where-Object { $_ })
}

# The first non-empty line of a text, cut to $Max characters.
function Get-CcrOneLine([string]$Text, [int]$Max = 160) {
    $l = "$(@("$Text" -split "`r?`n" | Where-Object { $_.Trim() })[0])".Trim()
    if ($l.Length -gt $Max) { $l = $l.Substring(0, $Max - 1) + [char]0x2026 }
    $l
}

# The command inside a shell wrapper (codex runs `pwsh -Command '...'`,
# `bash -lc '...'`), else the command as it is.
function Get-CcrShellInner([string]$Command) {
    $m = [regex]::Match("$Command", "(?s)\s-(?:Command|c|lc)\s+'(.*)'\s*$")
    if ($m.Success) { return $m.Groups[1].Value.Replace("''", "'") }
    $m = [regex]::Match("$Command", '(?s)\s-(?:Command|c|lc)\s+"(.*)"\s*$')
    if ($m.Success) { return $m.Groups[1].Value }
    "$Command"
}

# A claude tool call in one line: the tool and what it works on.
function Get-CcrToolUseText([string]$Name, [object]$ToolInput) {
    $i = $ToolInput
    $arg = switch -Regex ($Name) {
        '^(Read|Write|Edit|MultiEdit)$' { "$($i.file_path)"; break }
        '^NotebookEdit$' { "$($i.notebook_path)"; break }
        '^(Grep|Glob)$' { $(if ($Name -eq 'Grep') { "`"$($i.pattern)`"" } else { "$($i.pattern)" }) + $(if ($i.path) { " in $($i.path)" } else { '' }); break }
        '^(Bash|PowerShell)$' { "$($i.command)"; break }
        '^WebFetch$' { "$($i.url)"; break }
        '^WebSearch$' { "$($i.query)"; break }
        default {
            $p = @(if ($i) { $i.PSObject.Properties | Where-Object { $_.Value -is [string] -and $_.Value } })
            if ($p.Count) { "$($p[0].Value)" } else { '' }
        }
    }
    "$Name  $(Get-CcrOneLine $arg 120)".TrimEnd()
}

# One line of an agent's output as its tab shows it: @{ Style; Text } items,
# Style = text (what the agent writes), tool (what it reads, runs, changes),
# dim (model, reasoning) or err. $State remembers the codex commands shown
# when they started. Pure: the tests feed it recorded lines.
function Format-CcrPanelEvent {
    param([string]$Tool, [string]$Line, [hashtable]$State = @{})
    $out = [System.Collections.Generic.List[object]]::new()
    $emit = { param($st, $tx) $t = (Format-CcrAgentText "$tx").TrimEnd(); if ($t) { $out.Add([pscustomobject]@{ Style = $st; Text = $t }) } }
    try { $e = $Line | ConvertFrom-Json -ErrorAction Stop } catch { return , $out.ToArray() }
    $arrow = [char]0x25B8
    if ($Tool -eq 'claude') {
        switch ("$($e.type)") {
            'system' {
                if ("$($e.subtype)" -eq 'init') {
                    $tools = @(@($e.tools) | Where-Object { $_ })
                    $tt = if ($tools.Count -le 6) { $tools -join ', ' } else { "$($tools.Count) tools" }
                    & $emit 'dim' "model $($e.model) $([char]0x00B7) $($e.permissionMode) $([char]0x00B7) $tt"
                }
            }
            'assistant' {
                foreach ($c in @($e.message.content)) {
                    switch ("$($c.type)") {
                        'text' { & $emit 'text' $c.text }
                        'tool_use' { & $emit 'tool' "$arrow $(Get-CcrToolUseText "$($c.name)" $c.input)" }
                        'thinking' { if ("$($c.thinking)".Trim()) { & $emit 'dim' "$([char]0x2026) $(Get-CcrOneLine $c.thinking 160)" } }
                    }
                }
            }
            'user' {
                foreach ($c in @($e.message.content)) {
                    if ("$($c.type)" -eq 'tool_result' -and $c.is_error) {
                        $txt = if ($c.content -is [string]) { $c.content } else { (@($c.content) | ForEach-Object { "$($_.text)" }) -join "`n" }
                        & $emit 'err' "  $([char]0x2717) $(Get-CcrOneLine $txt 160)"
                    }
                }
            }
        }
        return , $out.ToArray()
    }
    switch ("$($e.type)") {
        'item.started' {
            if ("$($e.item.type)" -eq 'command_execution') {
                if ("$($e.item.id)") { $State["$($e.item.id)"] = $true }
                & $emit 'tool' "$arrow `$ $(Get-CcrOneLine (Get-CcrShellInner "$($e.item.command)") 140)"
            }
        }
        'item.completed' {
            $it = $e.item
            switch ("$($it.type)") {
                'command_execution' {
                    if (-not ("$($it.id)" -and $State.ContainsKey("$($it.id)"))) { & $emit 'tool' "$arrow `$ $(Get-CcrOneLine (Get-CcrShellInner "$($it.command)") 140)" }
                    $code = "$($it.exit_code)"
                    if (($code -ne '' -and $code -ne '0') -or "$($it.status)" -eq 'failed') {
                        & $emit 'err' "  $([char]0x2717) exit $(if ($code) { $code } else { '?' }): $(Get-CcrOneLine "$($it.aggregated_output)" 150)"
                    }
                }
                'reasoning' { if ("$($it.text)".Trim()) { & $emit 'dim' "$([char]0x2026) $(Get-CcrOneLine $it.text 160)" } }
                'agent_message' { & $emit 'text' $it.text }
                'file_change' {
                    $paths = @(@($it.changes) | ForEach-Object { "$($_.path)" } | Where-Object { $_ })
                    $shown = (@($paths | Select-Object -First 3) -join ', ') + $(if ($paths.Count -gt 3) { " +$($paths.Count - 3)" } else { '' })
                    if ($paths.Count) { & $emit 'tool' "$([char]0x270E) $shown" }
                }
                'mcp_tool_call' { & $emit 'tool' "$arrow $($it.server).$($it.tool)" }
                'web_search' { & $emit 'tool' "$arrow web search: $(Get-CcrOneLine "$($it.query)" 120)" }
                'error' { & $emit 'err' "$([char]0x2717) $(Get-CcrOneLine "$($it.message)" 160)" }
            }
        }
        'turn.failed' { & $emit 'err' "$([char]0x2717) $(Get-CcrOneLine $(if ("$($e.error.message)") { "$($e.error.message)" } else { 'turn failed' }) 160)" }
        'error' { & $emit 'err' "$([char]0x2717) $(Get-CcrOneLine $(if ("$($e.message)") { "$($e.message)" } else { 'error' }) 160)" }
    }
    , $out.ToArray()
}

# The arguments for wt.exe: one new-tab per agent, in this window, each tab
# running Watch-CcrPanelAgent from this very script file. Every ';' inside a
# tab's command reaches wt as '\;' (wt splits its whole command line on ';').
function Get-CcrPanelTabArgs {
    param([object[]]$Agents, [string]$Dir, [string]$Folder, [string]$Self)
    $sq = { param($s) "'" + ("$s" -replace "'", "''") + "'" }
    $n = @($Agents).Count
    $out = [System.Collections.Generic.List[string]]::new()
    foreach ($x in '-w', '0') { $out.Add($x) }
    foreach ($a in $Agents) {
        if ($out.Count -gt 2) { $out.Add(';') }
        $cmd = ". $(& $sq $Self); Watch-CcrPanelAgent -Dir $(& $sq $Dir) -Index $($a.Index)"
        foreach ($x in 'new-tab', '--title', (Get-CcrPanelTabTitle $a $n), '--suppressApplicationTitle', '-d', $Folder,
            'pwsh.exe', '-NoProfile', '-Command', ($cmd -replace ';', '\;')) { $out.Add($x) }
    }
    , $out.ToArray()
}

function Get-CcrPanelTabTitle([object]$Agent, [int]$N) {
    ("MAP {0}{1}/{2} {3} {4}" -f $(if ($Agent.Master) { [string][char]0x2605 } else { '' }), $Agent.Index, $N, [char]0x00B7,
        (Get-CcrPanelAgentLabel $Agent)) -replace ';', ''
}

# Open the live tabs: Windows Terminal tabs in this window, or tmux windows
# (in the background) when ccr runs inside tmux. '' = they are open, else why
# not ('not available here ...' when neither is here).
function Open-CcrPanelTabs {
    param([object[]]$Agents, [string]$Dir, [string]$Folder)
    $self = $MyInvocation.MyCommand.ScriptBlock.File
    if (-not $self) { return 'ccr does not know its own file' }
    $wt = @(Get-Command wt.exe -CommandType Application -ErrorAction SilentlyContinue)[0]
    if ($IsWindows -and $env:WT_SESSION -and $wt) {
        # Splat the list. @(Get-CcrPanelTabArgs ...) held it as ONE element,
        # which a native command gets as a single space-joined argument: wt
        # then opened one default-profile tab and no viewer (v0.69-v0.70).
        $argv = Get-CcrPanelTabArgs -Agents $Agents -Dir $Dir -Folder $Folder -Self $self
        try { $null = & $wt.Source @argv } catch { return "wt failed: $_" }
        # wt returns before the tabs exist and says nothing when it drops a
        # request: wait for the viewers (their command line names the run).
        $leaf = Split-Path -Leaf $Dir
        $want = @($Agents).Count
        $seen = 0
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($seen -lt $want -and $sw.Elapsed.TotalSeconds -lt 5) {
            Start-Sleep -Milliseconds 250
            $seen = @(Get-CimInstance Win32_Process -Filter "Name='pwsh.exe'" -ErrorAction SilentlyContinue |
                    Where-Object { "$($_.CommandLine)".Contains($leaf) }).Count
        }
        if ($seen -lt $want) { return "Windows Terminal opened $seen of $want" }
        return ''
    }
    if ($env:TMUX -and (Get-Command tmux -CommandType Application -ErrorAction SilentlyContinue)) {
        $sq = { param($s) "'" + ("$s" -replace "'", "''") + "'" }
        $n = @($Agents).Count
        foreach ($a in $Agents) {
            $cmd = ". $(& $sq $self); Watch-CcrPanelAgent -Dir $(& $sq $Dir) -Index $($a.Index)"
            & tmux new-window -d -n (Get-CcrPanelTabTitle $a $n) -c $Folder pwsh -NoProfile -Command $cmd
            if ($LASTEXITCODE) { return "tmux failed (exit $LASTEXITCODE)" }
        }
        return ''
    }
    'not available here (Windows Terminal or tmux only)'
}

# An agent's tab: what the agent does, live - its reads, searches, commands
# and changes, its messages, turn after turn - from the run's live record.
# At the end Enter opens the agent's own session in this tab (claude --resume
# / codex resume, under its account); any other key closes the tab.
function Watch-CcrPanelAgent {
    param([Parameter(Mandatory)][string]$Dir, [Parameter(Mandatory)][int]$Index)
    try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { }
    $dot = [char]0x00B7
    $bar = [string][char]0x2500 * 2
    $style = @{ text = ''; tool = "`e[36m"; dim = "`e[2m"; err = "`e[31m" }
    $manifest = Join-Path $Dir "agent-$Index.jsonl"
    $mCur = @{}
    $turn = $null
    $state = @{}
    $hdr = $null
    $end = $null
    $sid = ''
    $tool = ''
    $tc = "`e[39m"
    $quiet = 0
    $show = {
        param($items)
        foreach ($x in @($items)) {
            $c = $style["$($x.Style)"]
            [Console]::Write("$c$($x.Text)$(if ($c) { "`e[0m" })`n")
        }
    }
    $flush = { if ($turn) { foreach ($l in @(Read-CcrNewLines $turn.Path $turn)) { & $show (Format-CcrPanelEvent $tool $l $state) } } }
    while (-not $end) {
        $news = 0
        foreach ($l in @(Read-CcrNewLines $manifest $mCur)) {
            $news++
            try { $e = $l | ConvertFrom-Json -ErrorAction Stop } catch { continue }
            switch ("$($e.ev)") {
                'agent' {
                    $hdr = $e
                    $tool = "$($e.tool)"
                    $sid = "$($e.session)"
                    $tc = Get-CcrToolColor $tool
                    try { $Host.UI.RawUI.WindowTitle = "MAP $($e.index)/$($e.n) $dot $($e.label)" } catch { }
                    [Console]::Write("$tc`e[1magent $($e.index)/$($e.n) $dot $($e.label) $dot $($e.role)`e[0m`n")
                    [Console]::Write("`e[2mfolder: $($e.folder)`nquestion: $($e.question)`e[22m`n")
                }
                'turn' {
                    & $flush
                    $turn = @{ Path = (Join-Path $Dir "$($e.out)") }
                    [Console]::Write("`n$tc$bar $($e.title) $bar`e[39m`n")
                }
                'done' {
                    & $flush
                    $turn = $null
                    if ("$($e.session)") { $sid = "$($e.session)" }
                    if ($e.ok) {
                        $c = switch ("$($e.consensus)") { 'AGREE' { "`e[32m" } 'CONTINUE' { "`e[33m" } default { "`e[2m" } }
                        [Console]::Write("$c$([char]0x2713) $($e.title)$(if ("$($e.consensus)") { " $dot $($e.consensus)" })`e[0m`n")
                    }
                    else { [Console]::Write("`e[31m$([char]0x2717) $($e.title) failed: $(Format-CcrAgentText "$($e.error)")`e[0m`n") }
                    if ("$($e.note)") { [Console]::Write("`e[33mccr: $($e.note).`e[0m`n") }
                }
                'end' { & $flush; $end = $e }
            }
        }
        if ($end) { break }
        if ($turn) {
            foreach ($l in @(Read-CcrNewLines $turn.Path $turn)) { $news++; & $show (Format-CcrPanelEvent $tool $l $state) }
        }
        if ($news) { $quiet = 0 } else { $quiet++ }
        if ($hdr -and $quiet -gt 25 -and -not (Get-Process -Id ([int]$hdr.pid) -ErrorAction SilentlyContinue)) {
            $end = [pscustomobject]@{ outcome = 'ccr is no longer running' }
            break
        }
        Start-Sleep -Milliseconds 200
    }
    [Console]::Write("`n`e[1m$bar MAP finished: $(if ("$($end.outcome)") { $end.outcome } else { 'done' }) $bar`e[22m`n")
    if ("$($end.session)") { $sid = "$($end.session)" }
    try {
        if ($sid -and "$($end.exe)") {
            $resume = @($end.resume | ForEach-Object { "$_" })
            [Console]::Write("Enter: open this agent's session here ($tool $($resume -join ' ')) $dot any other key: close the tab ")
            $k = [Console]::ReadKey($true)
            [Console]::WriteLine()
            if ($k.Key -eq [ConsoleKey]::Enter) {
                if ("$($end.var)" -and "$($end.root)") { [Environment]::SetEnvironmentVariable("$($end.var)", "$($end.root)") }
                if ("$($end.path)") { $env:PATH = "$($end.path)" }
                if ("$($end.folder)" -and (Test-Path -LiteralPath "$($end.folder)")) { Set-Location -LiteralPath "$($end.folder)" }
                & "$($end.exe)" @resume
            }
        }
        else {
            [Console]::Write("no session to open $dot any key: close the tab ")
            [void][Console]::ReadKey($true)
        }
    }
    catch { }   # no console to ask: the tab just ends
}

# =============================================================================
#  MAP state: saved next to each transcript, so a MAP can go on later
#  (ccr -Panel -Continue, or Ctrl+R on the question page)
# =============================================================================

# The state of a MAP as JSON next to its transcript (same name, .json): the
# question, the folder, the rounds, each agent with its session and last
# message, and the whole log.
function Save-CcrPanelState {
    param([string]$File, [object[]]$Agents, [string]$Question, [string]$Folder, [object[]]$Log, [int]$Round, [int]$Rounds,
        [string]$Outcome, [bool]$Agreed, [datetime]$Started)
    $state = [ordered]@{
        version = 1; question = $Question; folder = $Folder; started = $Started.ToString('yyyy-MM-dd HH:mm'); round = $Round
        rounds = $Rounds; outcome = $Outcome; agreed = $Agreed
        agents = @(foreach ($a in $Agents) {
                $lastE = @($Log | Where-Object { $_.Agent -eq $a -and "$($_.Title)" -notlike 'final*' } | Select-Object -Last 1)[0]
                [ordered]@{
                    index = [int]$a.Index; tool = $a.Tool; model = "$($a.EffModel)"; effort = "$($a.EffEffort)"
                    account = $(if ($a.Root -and $a.Root.Label) { "$($a.Root.Label)" } else { '' }); master = [bool]$a.Master
                    session = $(if ($a.Tool -eq 'claude' -and $a.Turns) { "$($a.SessionId)" } else { '' }); thread = "$($a.ThreadId)"
                    turns = [int]$a.Turns; in = [long]$a.In; out = [long]$a.Out
                    failed = $(if ($lastE -and -not $lastE.Res.Ok) { "$($lastE.Res.Error)" } else { '' })
                    last = $(if ($a.Last) { [ordered]@{ round = [int]$a.Last.Round; text = "$($a.Last.Text)"; consensus = "$($a.Last.Consensus)" } } else { $null })
                }
            })
        log = @(foreach ($e in $Log) { [ordered]@{ agent = [int]$e.Agent.Index; title = "$($e.Title)"; ok = [bool]$e.Res.Ok; text = "$($e.Res.Text)"; error = "$($e.Res.Error)"; note = "$($e.Note)" } })
    }
    [IO.File]::WriteAllText([IO.Path]::ChangeExtension($File, '.json'), ($state | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
}

# "22.5M" -> 22500000, "104k" -> 104000, "999" -> 999 (the transcript's token counts).
function ConvertFrom-CcrTokenText([string]$Text) {
    $m = [regex]::Match("$Text", '^([0-9]+(?:\.[0-9]+)?)([kM]?)$')
    if (-not $m.Success) { return [long]0 }
    $v = [double]::Parse($m.Groups[1].Value, [cultureinfo]::InvariantCulture)
    [long][Math]::Round($v * $(switch ($m.Groups[2].Value) { 'k' { 1e3 } 'M' { 1e6 } default { 1 } }))
}

# A MAP from before v0.70 has no .json: its transcript holds the same state -
# the agents with their sessions (header), the question, every round's
# messages. The final answer / summary is left out: going on supersedes it.
function ConvertFrom-CcrPanelTranscript([string]$Markdown) {
    $lines = @("$Markdown" -split "`r?`n")
    $agents = [System.Collections.Generic.List[object]]::new()
    $log = [System.Collections.Generic.List[object]]::new()
    $st = [ordered]@{ version = 0; question = ''; folder = ''; started = ''; round = 0; rounds = 0; outcome = ''; agreed = $false }
    $i = 0
    for (; $i -lt $lines.Count; $i++) {
        $l = $lines[$i]
        if ($l -match '^## ') { break }
        if ($l -match '^- date: (.+)$') { $st.started = $Matches[1].Trim() }
        elseif ($l -match '^- folder: (.+)$') { $st.folder = $Matches[1].Trim() }
        elseif ($l -match '^- outcome: (.+)$') { $st.outcome = $Matches[1].Trim() }
        elseif ($l -match '^- agent (\d+)( \(master\))?: (.+?)(?:, account ([^,]+))?, session (\S+), (\S+) in / (\S+) out$') {
            $words = @($Matches[3] -split ' ')
            $rest = @($words | Select-Object -Skip 1)
            $model = ''; $effort = ''
            if (($rest -join ' ') -like 'its default model*') { if ($rest.Count -gt 3) { $effort = $rest[3] } }
            else { if ($rest.Count -gt 0) { $model = $rest[0] }; if ($rest.Count -gt 1) { $effort = $rest[1] } }
            $sid = if ($Matches[5] -eq '-') { '' } else { $Matches[5] }
            $agents.Add([ordered]@{ index = [int]$Matches[1]; tool = $words[0]; model = $model; effort = $effort
                    account = "$($Matches[4])".Trim(); master = [bool]$Matches[2]
                    session = $(if ($words[0] -eq 'claude') { $sid } else { '' }); thread = $(if ($words[0] -eq 'codex') { $sid } else { '' })
                    turns = 0; in = (ConvertFrom-CcrTokenText $Matches[6]); out = (ConvertFrom-CcrTokenText $Matches[7]); failed = ''; last = $null })
        }
    }
    $stop = '^## (Final Answer|Final Summary|Round \d+|Rules sent to agent 1)$'
    $round = 0
    $cur = $null
    $inFinal = $false
    $qLines = [System.Collections.Generic.List[string]]::new()
    $inQuestion = $false
    $flush = {
        if ($cur) {
            $t = ($cur.Lines -join "`n").Trim()
            $note = ''
            $nm = [regex]::Match($t, '(?s)\n*_ccr: (.*)\._\s*$')
            if ($nm.Success) { $note = $nm.Groups[1].Value; $t = $t.Substring(0, $nm.Index).Trim() }
            $ok = $cur.Status -ne 'failed'
            $err = ''
            if (-not $ok) { $em = [regex]::Match($t, '(?s)^_failed: (.*)_$'); $err = if ($em.Success) { $em.Groups[1].Value } else { $t }; $t = '' }
            $log.Add([ordered]@{ agent = $cur.Agent; title = "round $($cur.Round)"; ok = $ok; text = $t; error = $err; note = $note })
        }
    }
    for (; $i -lt $lines.Count; $i++) {
        $l = $lines[$i]
        if ($l -eq '## Question') { $inQuestion = $true; continue }
        if ($inQuestion) {
            if ($l -match $stop) { $inQuestion = $false } else { $qLines.Add($l); continue }
        }
        if ($l -match '^## (Final Answer|Final Summary)$') { & $flush; $cur = $null; $inFinal = $true; continue }
        if ($l -match '^## Round (\d+)$') { & $flush; $cur = $null; $inFinal = $false; $round = [int]$Matches[1]; continue }
        if ($l -eq '## Rules sent to agent 1') { & $flush; $cur = $null; break }
        if ($inFinal) { continue }
        if ($round -and $l -match '^### agent (\d+) · .+ · (AGREE|CONTINUE|no marker|failed)$') {
            & $flush
            $cur = @{ Agent = [int]$Matches[1]; Status = $Matches[2]; Round = $round; Lines = [System.Collections.Generic.List[string]]::new() }
            continue
        }
        if ($cur) { $cur.Lines.Add($l) }
    }
    & $flush
    $st.question = ($qLines -join "`n").Trim()
    $st.round = $round
    $st.rounds = $round
    foreach ($a in $agents) {
        $mine = @($log | Where-Object { $_.agent -eq $a.index })
        $a.turns = $mine.Count
        $okE = @($mine | Where-Object { $_.ok } | Select-Object -Last 1)[0]
        if ($okE) { $a.last = [ordered]@{ round = [int]("$($okE.title)" -replace '\D', ''); text = $okE.text; consensus = (Get-CcrPanelConsensus $okE.text) } }
        $lastE = @($mine | Select-Object -Last 1)[0]
        if ($lastE -and -not $lastE.ok) { $a.failed = $lastE.error }
        if ($a.tool -eq 'claude' -and -not $a.session) { $a.turns = 0 }
        if ($a.tool -eq 'codex' -and -not $a.thread) { $a.turns = 0 }
    }
    $st.agents = @($agents)
    $st.log = @($log)
    [pscustomobject]$st | ConvertTo-Json -Depth 8 | ConvertFrom-Json
}

# A saved MAP: its .json, or - before v0.70 - its transcript.
function Get-CcrPanelState([string]$File) {
    $json = [IO.Path]::ChangeExtension($File, '.json')
    if (Test-Path -LiteralPath $json) { return (Get-Content -LiteralPath $json -Raw -Encoding utf8 | ConvertFrom-Json) }
    ConvertFrom-CcrPanelTranscript (Get-Content -LiteralPath $File -Raw -Encoding utf8)
}

# The saved MAPs of this PC, newest first: file, date, outcome, question.
function Get-CcrPanelRuns {
    $state = Get-CcrStatePath
    if (-not $state) { return @() }
    $dir = Join-Path (Split-Path -Parent $state) 'panels'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    @(Get-ChildItem -LiteralPath $dir -Filter '*.md' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 30 | ForEach-Object {
            $head = @(Get-Content -LiteralPath $_.FullName -TotalCount 12 -Encoding utf8)
            $title = "$(@($head | Where-Object { $_ -like '# ccr *' })[0])" -replace '^# ccr (MAP|panel) · ', ''
            $get = { param($k) "$(@($head | Where-Object { $_ -like "- ${k}: *" })[0])" -replace "^- ${k}: ", '' }
            [pscustomobject]@{ File = $_.FullName; Date = (& $get 'date'); Outcome = (& $get 'outcome'); Question = $title
                Agents = (@($head | Where-Object { $_ -match '^- agent \d' } | ForEach-Object { ($_ -replace '^- agent \d+( \(master\))?: ', '') -replace ',.*$', '' }) -join ' + ') }
        })
}

# The page that lists them; Enter picks one. Runs inside the alt buffer.
function Select-CcrPanelRun {
    $runs = @(Get-CcrPanelRuns)
    if (-not $runs.Count) { Show-CcrNotice 'ccr: no saved MAP on this PC yet' '33'; return $null }
    $dot = [char]0x00B7
    $cursor = 0
    while ($true) {
        $w = [Console]::WindowWidth
        $lines = [System.Collections.Generic.List[string]]::new()
        $lines.Add("`e[1mMAP $dot continue a MAP`e[22m  `e[2mthe same agents, on their own sessions, from the next round`e[22m")
        $lines.Add("`e[2m$([char]0x2191)$([char]0x2193) move $dot Enter choose $dot Esc back`e[22m")
        $lines.Add('')
        for ($i = 0; $i -lt $runs.Count; $i++) {
            $r = $runs[$i]
            $row = "  $($r.Date.PadRight(16))  $($r.Outcome.PadRight(28))  $($r.Question)"
            if ($row.Length -gt $w - 2) { $row = $row.Substring(0, $w - 3) + [char]0x2026 }
            $lines.Add($(if ($i -eq $cursor) { "`e[7m$row`e[27m" } else { $row }))
            if ($i -eq $cursor) { $lines.Add("`e[2m      $($r.Agents)`e[22m") }
        }
        Write-CcrScreen $lines
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { return $null }
        switch ($k.Key) {
            'UpArrow' { if ($cursor -gt 0) { $cursor-- } }
            'DownArrow' { if ($cursor -lt $runs.Count - 1) { $cursor++ } }
            'Enter' { return $runs[$cursor] }
            'Escape' { return $null }
        }
    }
}

# The panel page's input for going on: the MAP's own agents - their tool,
# account and role fixed, their sessions kept (Prev) - and a round limit
# past the rounds already run.
function ConvertTo-CcrPanelFromState([object]$State) {
    $agents = foreach ($x in @(@($State.agents) | Sort-Object { [int]$_.index })) {
        $a = New-CcrPanelAgent -Tool "$($x.tool)" -Model "$($x.model)" -Effort "$($x.effort)" -Account "$($x.account)" -Master ([bool]$x.master)
        $a | Add-Member -NotePropertyName Prev -NotePropertyValue $x -Force
        $a
    }
    $round = [int]$State.round
    [pscustomobject]@{ Agents = @($agents); Rounds = [Math]::Min(20, [Math]::Max([int]$State.rounds, $round + 2)); Tabs = $true; From = $round + 1 }
}

# Continue a MAP: pick it, write a message to the agents if you like (the
# answer to their questions), set the round limit, go. Returns what
# Select-CcrPath returns for a panel, plus Resume (the state) and Message.
function Select-CcrPanelContinue {
    param([object[]]$ClaudeRoots = @(), [object[]]$CodexRoots = @())
    # A local account (Ollama only) never takes part in a MAP: its agents share what they find with agents in the cloud.
    $ClaudeRoots = @($ClaudeRoots | Where-Object { $_ -and -not $_.Local }); $CodexRoots = @($CodexRoots | Where-Object { $_ -and -not $_.Local })
    while ($true) {
        $run = Select-CcrPanelRun
        if (-not $run) { return $null }
        $state = $null
        try { $state = Get-CcrPanelState $run.File } catch { }
        if (-not $state -or -not @($state.agents).Count) { Show-CcrNotice "ccr: cannot read that MAP ($($run.File))" '33'; continue }
        if (-not (Test-Path -LiteralPath "$($state.folder)" -PathType Container)) { Show-CcrNotice "ccr: its folder no longer exists: $($state.folder)" '33'; continue }
        $panel = ConvertTo-CcrPanelFromState $state
        while ($true) {
            $msg = Read-CcrPanelQuestion -Panel $panel -Folder "$($state.folder)" -Text '' -Continue $state
            if ($null -eq $msg) { break }
            $p2 = Show-CcrPanelPage -Folder "$($state.folder)" -ClaudeRoots $ClaudeRoots -CodexRoots $CodexRoots -Initial $panel -Question "$($state.question)" -Continue
            if ($p2) {
                return [pscustomobject]@{ Path = "$($state.folder)"; Tool = 'panel'; Name = ''; Root = $null; Panel = $p2; Question = "$($state.question)"
                    Resume = $state; Message = "$msg" }
            }
        }
    }
}

# What an agent reads first when a MAP goes on: the pause, its own turn that
# did not finish, and the user's message.
function Get-CcrPanelResumeNote([string]$Message, [string]$Failed) {
    $s = "The panel goes on after a pause.`n"
    if ($Failed) { $s += "Your previous turn did not finish ($Failed): pick up from where you were.`n" }
    if ("$Message".Trim()) { $s += "Message from the user to every agent:`n$("$Message".Trim())`n" }
    $s + "`n"
}

# Run a panel: check, start the agents round after round, stop at consensus
# (from round 2) or at the round limit, let the master (else the first active
# agent) write the final answer, save the transcript, print the sessions.
function Invoke-CcrPanel {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][object]$Panel,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Question,
        [Parameter(Mandatory)][string]$Folder,
        [object[]]$ClaudeRoots = @(),
        [object[]]$CodexRoots = @(),
        [switch]$MultiClaude,
        [switch]$MultiCodex,
        # Going on with a saved MAP (Select-CcrPanelContinue): its state, and
        # the user's message for the first round after the pause.
        [object]$Resume = $null,
        [string]$Message = ''
    )
    # A local account (Ollama only) never takes part in a MAP: its agents share what they find with agents in the cloud.
    $ClaudeRoots = @($ClaudeRoots | Where-Object { $_ -and -not $_.Local }); $CodexRoots = @($CodexRoots | Where-Object { $_ -and -not $_.Local })
    if (-not "$Question".Trim()) { Write-Warning 'ccr: the MAP needs a question.'; return }
    Write-CcrLog panel start @{ folder = $Folder; agents = @($Panel.Agents | ForEach-Object { "$($_.Tool)$(if ($_.Account) { "@$($_.Account)" }) $($_.Model) $($_.Effort)$(if ($_.Master) { ' (master)' })".Trim() }); resume = [bool]$Resume; dry = [bool]$WhatIfPreference }
    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) { Write-Warning "ccr: folder no longer exists: $Folder"; return }
    $agents = @($Panel.Agents | ForEach-Object { $_.PSObject.Copy() })
    $n = $agents.Count
    if ($n -lt 2 -or $n -gt $script:CcrPanelMaxAgents) { Write-Warning "ccr: a MAP needs 2 to $($script:CcrPanelMaxAgents) agents."; return }
    if (@($agents | Where-Object Master).Count -gt 1) { Write-Warning 'ccr: a MAP has at most one master.'; return }
    Update-CcrSessionPath
    $short = Get-CcrPanelShort $Question
    for ($i = 0; $i -lt $n; $i++) {
        $a = $agents[$i]
        $roots = @(if ($a.Tool -eq 'codex') { $CodexRoots } else { $ClaudeRoots })
        $root = $null
        if ($a.Account) { $root = @($roots | Where-Object { $_.Label -eq $a.Account })[0] }
        if (-not $root) { $root = @($roots | Where-Object Default)[0] }
        if (-not $root) { $root = [pscustomobject]@{ Label = ''; Path = $(if ($a.Tool -eq 'codex') { Get-CcrCodexRoot } else { Get-CcrClaudeRoot }); Default = $true } }
        $multi = if ($a.Tool -eq 'codex') { [bool]$MultiCodex } else { [bool]$MultiClaude }
        $conf = Get-CcrConfiguredModel -Tool $a.Tool -RootPaths @($root.Path)
        # an agent of a saved MAP goes on in its own session (Prev)
        $prev = if ($a.PSObject.Properties['Prev']) { $a.Prev } else { $null }
        $prevSid = if ($prev -and $a.Tool -eq 'claude') { "$($prev.session)" } else { '' }
        $prevTid = if ($prev -and $a.Tool -eq 'codex') { "$($prev.thread)" } else { '' }
        $props = [ordered]@{
            Index      = $i + 1
            Root       = $root
            RootPath   = $root.Path
            EnvVar     = $(if ($multi) { if ($a.Tool -eq 'codex') { 'CODEX_HOME' } else { 'CLAUDE_CONFIG_DIR' } } else { '' })
            EffModel   = $(if ($a.Model) { $a.Model } elseif ($conf.Model -and $conf.Model -ne '*') { $conf.Model } else { '' })
            EffEffort  = $(if ($a.Effort) { $a.Effort } elseif ($conf.Effort -and $conf.Effort -ne '*') { $conf.Effort } else { '' })
            Exe        = "$(@(Get-Command $a.Tool -CommandType Application -ErrorAction SilentlyContinue)[0].Source)"
            SessionId  = $(if ($a.Tool -eq 'claude') { if ($prevSid) { $prevSid } else { [guid]::NewGuid().ToString() } } else { '' })
            ThreadId   = $prevTid
            Name       = "MAP $(if ($a.Master) { [string][char]0x2605 })$($i + 1)/$n $([char]0x00B7) $short"
            MasterMode = $(if ($a.Tool -eq 'claude') { Get-CcrPanelMasterMode $root.Path ([bool]$a.Master) } else { '' })
            WebLive    = $(if ($a.Tool -eq 'codex') { -not (Test-CcrCodexWebSearchSet $root.Path) } else { $false })
            ChildPath  = $(if ($a.Tool -eq 'codex') { Get-CcrCodexChildPath } else { '' })
            Active     = $true
            Last       = $(if ($prev -and $prev.last) { [pscustomobject]@{ Round = [int]$prev.last.round; Text = "$($prev.last.text)"; Consensus = "$($prev.last.consensus)" } } else { $null })
            Turns      = $(if ($prevSid -or $prevTid) { [Math]::Max(1, [int]$prev.turns) } else { 0 })
            Starts     = 0
            Done       = 0
            In         = $(if ($prev) { [long]$prev.in } else { [long]0 })
            Out        = $(if ($prev) { [long]$prev.out } else { [long]0 })
            Denials    = 0
            PrevFailed = $(if ($prev) { "$($prev.failed)" } else { '' })
        }
        foreach ($key in $props.Keys) { $a | Add-Member -NotePropertyName $key -NotePropertyValue $props[$key] -Force }
    }
    foreach ($t in @($agents | Where-Object { -not $_.Exe } | ForEach-Object { $_.Tool } | Select-Object -Unique)) {
        Write-Warning "ccr: $t is not installed on this PC. Fix: ccr -Install $t   (or Ctrl+I in the picker)"
        return
    }
    foreach ($a in $agents) {
        if ($a.EnvVar) { $miss = Get-CcrAccountMissing $a.Tool $a.Root; if ($miss) { Write-Warning $miss; return } }
    }
    $master = @($agents | Where-Object Master)[0]

    if ($WhatIfPreference) {
        Write-Host "WhatIf: a MAP of $n agents in $Folder would $(if ($Resume) { "go on from round $([int]$Resume.round + 1)" } else { 'start' }) like this (the rules and the question go on stdin):" -ForegroundColor Yellow
        foreach ($a in $agents) {
            $argv = Get-CcrPanelArgv -Agent $a -First (-not $a.Turns) -SessionId $(if ($a.Tool -eq 'codex' -and $a.Turns) { $a.ThreadId } else { $a.SessionId }) -Name $a.Name -MasterMode $a.MasterMode
            $pre = if ($a.EnvVar) { "$($a.EnvVar)=$($a.RootPath) " } else { '' }
            "  agent $($a.Index)$(if ($a.Master) { ' (master)' }): $pre$($a.Exe) $((@($argv) | ForEach-Object { ConvertTo-CcrWinArg $_ }) -join ' ')"
        }
        if (@($agents | Where-Object ChildPath).Count) { "  codex agents: PATH without its WindowsApps entries (codex's sandbox cannot start the Store PowerShell)" }
        $tabsTxt = if ($Panel.Tabs -eq $false) { 'off' } elseif ($IsWindows -and $env:WT_SESSION) { 'one Windows Terminal tab per agent, live' }
        elseif ($env:TMUX) { 'one tmux window per agent, live' } else { 'not available here (Windows Terminal or tmux only)' }
        "  tabs: $tabsTxt"
        return
    }

    if ($master -and (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) {
        $dirty = @(& git -C $Folder status --porcelain 2>$null)
        if ($LASTEXITCODE -eq 0 -and $dirty.Count) {
            Write-Host "ccr: $Folder has $($dirty.Count) uncommitted change(s), and the master will change files there." -ForegroundColor Yellow
            if (-not (Read-CcrYesNo 'ccr: start the MAP anyway?')) { Write-Host 'ccr: cancelled.'; return }
        }
    }

    # After this many minutes of one turn ccr asks whether to keep waiting
    # (ccr.json "panel": { "askAfterMinutes": 30 }; 0 = never asks).
    $askAfter = 20
    try {
        $cfg = Get-CcrConfig
        if ($cfg -and $cfg.panel -and $null -ne $cfg.panel.askAfterMinutes) { $askAfter = [Math]::Max(0, [int]$cfg.panel.askAfterMinutes) }
        elseif ($cfg -and $cfg.panel -and [int]$cfg.panel.turnTimeoutMinutes -gt 0) { $askAfter = [int]$cfg.panel.turnTimeoutMinutes }
    }
    catch { }
    $ctx = [pscustomobject]@{
        Folder   = $Folder
        Temp     = (Join-Path ([IO.Path]::GetTempPath()) ('ccr-panel-{0}-{1}' -f $PID, [DateTime]::Now.ToString('yyyyMMdd-HHmmss')))
        AskAfter = $askAfter
        Asking   = $null
        Stopped  = $false
        Round    = 0
        Status   = ''
        Agents   = $agents
        Log      = [System.Collections.Generic.List[object]]::new()
        Running  = [System.Collections.Generic.List[object]]::new()
        Tabs     = $false
    }
    # a MAP that goes on: its rounds so far open the transcript (its old final
    # answer or summary is superseded)
    if ($Resume) {
        foreach ($e in @($Resume.log)) {
            if ("$($e.title)" -like 'final*') { continue }
            $ag = @($agents | Where-Object { $_.Index -eq [int]$e.agent })[0]
            if ($ag) { $ctx.Log.Add([pscustomobject]@{ Agent = $ag; Title = "$($e.title)"; Res = [pscustomobject]@{ Ok = [bool]$e.ok; Text = "$($e.text)"; Error = "$($e.error)" }; Note = "$($e.note)" }) }
        }
    }
    [void][IO.Directory]::CreateDirectory($ctx.Temp)
    # The live records of earlier runs stay for their tabs; a day later they go.
    foreach ($old in @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'ccr-panel-*' -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) })) {
        try { Remove-Item -LiteralPath $old.FullName -Recurse -Force -ErrorAction Stop } catch { }
    }
    # One tab per agent: its header goes into the live record first, then the
    # tabs open and follow the record.
    $tabsNote = ''
    if ($Panel.Tabs -ne $false) {
        $ctx.Tabs = $true
        foreach ($a in $agents) {
            Add-CcrPanelEvent $ctx $a.Index @{ ev = 'agent'; index = $a.Index; n = $n; tool = $a.Tool; label = (Get-CcrPanelAgentLabel $a)
                role = $(if ($a.Master) { 'master, can change files' } else { 'reviewer, no file changes' }); folder = $Folder
                question = (Get-CcrPanelShort $Question 120); pid = $PID; session = $a.SessionId }
        }
        $why = Open-CcrPanelTabs -Agents $agents -Dir $ctx.Temp -Folder $Folder
        if (-not $why) { $tabsNote = 'tabs: one per agent, live - Enter there at the end opens its session; T opens them again' }
        elseif ($why -like 'not available*') { $ctx.Tabs = $false; $tabsNote = "tabs: $why" }
        else { $tabsNote = "tabs: $why - T tries again" }
    }
    $prevCtrlC = try { [Console]::TreatControlCAsInput } catch { $null }
    $prevEnc = [Console]::OutputEncoding
    $agreed = $false
    $started = Get-Date
    $maxRounds = [Math]::Max(2, [int]$Panel.Rounds)
    try {
        # Ctrl+C arrives as a key to poll, so the children never see it; UTF-8
        # so Italian replies print right on a legacy code page.
        try { [Console]::TreatControlCAsInput = $true } catch { }
        try { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) } catch { }
        [Console]::Write("`e[?25l`n`e[1mccr MAP`e[22m$(if ($master) { ' with a master' }) $([char]0x00B7) $Folder`n")
        foreach ($a in $agents) {
            $tc = Get-CcrToolColor $a.Tool
            $role = if ($a.Master) { "`e[33m$([char]0x2605) master, can change files`e[39m" } else { "`e[2mreviewer, no file changes`e[22m" }
            $acct = if ($a.EnvVar) { "  `e[35m$(Format-CcrAcctLabel $a.Root.Label $a.Root.Default)`e[39m" } else { '' }
            [Console]::Write("  ${tc}agent $($a.Index)`e[39m  $(Get-CcrPanelAgentLabel $a)$acct  $role`n")
        }
        if ($tabsNote) { [Console]::Write("`e[2m$tabsNote`e[22m`n") }
        if ($Resume) { [Console]::Write("`e[2mgoes on from round $([int]$Resume.round + 1) (up to $maxRounds)$(if ("$Message".Trim()) { ', with your message' })`e[22m`n") }
        [Console]::Write("`e[2mquestion: $(Get-CcrPanelShort $Question 120)`e[22m`n`n")

        $k = if ($Resume) { [int]$Resume.round } else { 0 }
        $resumeK = $k + 1
        # One agent's prompt for a later round: the other agents' latest
        # messages; the pause and the user's message on the first round after
        # it; the rules too for an agent that has no session yet.
        $mk = {
            param($a, $items)
            $m = Get-CcrPanelRoundMessage $k $items ([bool]($a.Last -and -not $a.Last.Consensus))
            if ($Resume -and $k -eq $resumeK) { $m = (Get-CcrPanelResumeNote -Message $Message -Failed "$($a.PrevFailed)") + $m }
            if (-not $a.Turns) { $m = (Get-CcrPanelProtocol -Index $a.Index -Agents $agents -Folder $Folder -Question $Question) + "`n`n" + $m }
            $m
        }
        while (-not $ctx.Stopped) {
            $k++
            $ctx.Round = $k
            $active = @($agents | Where-Object Active)
            $agreeN = @($active | Where-Object { $_.Last -and $_.Last.Consensus -eq 'AGREE' }).Count
            $ctx.Status = "round $k/$maxRounds$(if ($k -gt 1) { " $([char]0x00B7) $agreeN/$($active.Count) agreed in round $($k - 1)" })"
            if ($k -eq 1) {
                $prompts = @{}
                foreach ($a in $active) { $prompts[$a.Index] = Get-CcrPanelProtocol -Index $a.Index -Agents $agents -Folder $Folder -Question $Question }
                [void](Invoke-CcrPanelBatch -Batch $active -Prompts $prompts -Title "round $k" -Ctx $ctx)
            }
            elseif ($master -and $master.Active) {
                # the master first, on the reviewers' previous messages ...
                $items = @(@($active | Where-Object { $_ -ne $master }) | ForEach-Object { Get-CcrPanelItem $_ })
                [void](Invoke-CcrPanelBatch -Batch @($master) -Prompts @{ $master.Index = (& $mk $master $items) } -Title "round $k" -Ctx $ctx)
                if ($ctx.Stopped) { break }
                # ... then the reviewers, on its fresh message and each other's previous ones
                $reviewers = @($agents | Where-Object { $_.Active -and -not $_.Master })
                $prompts = @{}
                foreach ($a in $reviewers) {
                    $items = @(@($agents | Where-Object { $_.Active -and $_ -ne $a }) | ForEach-Object { Get-CcrPanelItem $_ })
                    $prompts[$a.Index] = & $mk $a $items
                }
                if ($reviewers.Count) { [void](Invoke-CcrPanelBatch -Batch $reviewers -Prompts $prompts -Title "round $k" -Ctx $ctx) }
            }
            else {
                $snap = @{}
                foreach ($a in $active) { $snap[$a.Index] = Get-CcrPanelItem $a }
                $prompts = @{}
                foreach ($a in $active) {
                    $items = @(@($active | Where-Object { $_ -ne $a }) | ForEach-Object { $snap[$_.Index] })
                    $prompts[$a.Index] = & $mk $a $items
                }
                [void](Invoke-CcrPanelBatch -Batch $active -Prompts $prompts -Title "round $k" -Ctx $ctx)
            }
            if ($ctx.Stopped) { break }
            $active = @($agents | Where-Object Active)
            if ($k -eq 1 -and $active.Count -lt $n -and $active.Count -ge 2) {
                if (-not (Read-CcrYesNo "ccr: $($n - $active.Count) agent(s) failed in round 1. Go on without them?")) { break }
            }
            if ($active.Count -lt 2) { [Console]::Write("`e[33mccr: fewer than two agents left - the MAP stops.`e[39m`n"); break }
            if ($k -ge 2 -and @($active | Where-Object { $_.Last.Round -eq $k -and $_.Last.Consensus -eq 'AGREE' }).Count -eq $active.Count) { $agreed = $true; break }
            if ($k -ge $maxRounds) {
                if (Read-CcrYesNo "ccr: no consensus after $k rounds. Go on for 2 more rounds?") { $maxRounds += 2 } else { break }
            }
        }
        if (-not $ctx.Stopped) {
            $cons = if ($master -and $master.Active) { $master } else { @($agents | Where-Object Active)[0] }
            if ($cons) {
                $items = @(@($agents | Where-Object { $_.Active -and $_ -ne $cons }) | ForEach-Object { Get-CcrPanelItem $_ })
                $ctx.Status = if ($agreed) { 'consensus: writing the final answer' } else { 'no consensus: writing the summary' }
                $title = if ($agreed) { 'final answer' } else { 'final summary' }
                [void](Invoke-CcrPanelBatch -Batch @($cons) -Prompts @{ $cons.Index = (Get-CcrPanelFinalMessage $agreed $items) } -Title $title -Ctx $ctx)
            }
        }
    }
    finally {
        foreach ($t in @($ctx.Running)) { Stop-CcrAgentTurn $t }
        # the tabs' last word: the outcome, and how to open each session there
        $endTxt = if ($ctx.Stopped) { 'stopped with Ctrl+C' } elseif ($agreed) { "consensus in round $($ctx.Round)" } else { "no consensus after $($ctx.Round) round(s)" }
        foreach ($a in $agents) {
            $sid = if ($a.Tool -eq 'claude') { if ($a.Turns) { $a.SessionId } else { '' } } else { $a.ThreadId }
            Add-CcrPanelEvent $ctx $a.Index @{ ev = 'end'; outcome = $endTxt; session = $sid; exe = $a.Exe
                resume = @(if ($a.Tool -eq 'claude') { '--resume', $sid } else { 'resume', $sid })
                var = $(if ($a.Tool -eq 'claude') { 'CLAUDE_CONFIG_DIR' } else { 'CODEX_HOME' }); root = $a.RootPath; path = $a.ChildPath; folder = $Folder }
        }
        [Console]::Write("`r`e[K`e[?25h")
        if ($null -ne $prevCtrlC) { try { [Console]::TreatControlCAsInput = $prevCtrlC } catch { } }
        try { [Console]::OutputEncoding = $prevEnc } catch { }
        if (-not $ctx.Tabs) { try { [IO.Directory]::Delete($ctx.Temp, $true) } catch { } }
    }

    $mins = [int][Math]::Round(((Get-Date) - $started).TotalMinutes)
    $outcome = if ($ctx.Stopped) { 'stopped with Ctrl+C' } elseif ($agreed) { "consensus in round $($ctx.Round)" } else { "no consensus after $($ctx.Round) round(s)" }
    $file = $null
    if ($ctx.Log.Count) {
        try {
            $file = Save-CcrPanelTranscript (Get-CcrPanelTranscript -Agents $agents -Question $Question -Folder $Folder -Log $ctx.Log -Outcome $outcome -Started $started) $short
            Save-CcrPanelState -File $file -Agents $agents -Question $Question -Folder $Folder -Log $ctx.Log -Round $ctx.Round -Rounds $maxRounds -Outcome $outcome -Agreed $agreed -Started $started
        }
        catch { Write-Warning "ccr: transcript not saved: $_" }
    }
    Write-Host ''
    Write-Host "ccr: MAP finished - $outcome, $mins min." -ForegroundColor $(if ($agreed) { 'Green' } else { 'Yellow' })
    if ($file) { Write-Host "  transcript: $file" }
    if ($ctx.Tabs) { Write-Host '  tabs: Enter in an agent''s tab opens its session there, any other key closes it' }
    if (-not $agreed -and $file) { Write-Host '  to go on with the same agents: ccr -Panel -Continue (or Ctrl+R on the MAP question page)' }
    Write-Host '  sessions, in the picker as "MAP i/n" - resume one to go on alone:'
    foreach ($a in $agents) {
        $id = if ($a.Tool -eq 'claude') { $a.SessionId } else { $a.ThreadId }
        $note = if (-not $a.Turns) { if ($a.Starts) { 'stopped before its first reply' } else { 'not started' } }
        else { "$(Format-CcrTokens $a.In) in / $(Format-CcrTokens $a.Out) out$(if ($a.Denials) { ", $($a.Denials) tool call(s) denied" })$(if ($a.Starts -gt $a.Done) { ', stopped' } elseif ($a.Starts -and -not $a.Active) { ', failed' })" }
        Write-Host ("    agent {0}{1} {2,-36} {3}  {4}" -f $a.Index, $(if ($a.Master) { [char]0x2605 } else { ' ' }), (Get-CcrPanelAgentLabel $a), $(if ($a.Turns -and $id) { $id } else { '-' }), $note)
    }
    if ($master -and (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) {
        $st = @(& git -C $Folder status --short 2>$null)
        if ($LASTEXITCODE -eq 0) {
            Write-Host "  git status of the folder after the master's work:"
            if ($st.Count) { foreach ($l in $st) { Write-Host "    $l" } } else { Write-Host '    (no changes)' }
        }
    }
}

# A panel from the start (Ctrl+P, ccr -Panel): the question page first,
# with the rules ccr puts in front of it (the last panel's agents; the folder
# comes next), then the folder, then the agents. Esc steps back one page, the
# question kept. Returns what Select-CcrPath returns for a panel, or $null.
function Select-CcrPanel {
    param([AllowEmptyCollection()][object[]]$Sessions = @(), [object[]]$ClaudeRoots = @(), [object[]]$CodexRoots = @(), [string]$Question = '')
    # A local account (Ollama only) never takes part in a MAP: its agents share what they find with agents in the cloud.
    $ClaudeRoots = @($ClaudeRoots | Where-Object { $_ -and -not $_.Local }); $CodexRoots = @($CodexRoots | Where-Object { $_ -and -not $_.Local })
    $text = $Question
    while ($true) {
        $q = Read-CcrPanelQuestion -Panel (Get-CcrPanelDefault -ClaudeRoots $ClaudeRoots -CodexRoots $CodexRoots) -Folder '<the folder you pick next>' -Text $text
        if ($null -eq $q) { return $null }
        if ($q -isnot [string]) {
            # Ctrl+R: go on with a saved MAP instead
            $text = "$($q.Text)"
            $pick = Select-CcrPanelContinue -ClaudeRoots $ClaudeRoots -CodexRoots $CodexRoots
            if ($pick) { return $pick }
            continue
        }
        $text = $q
        $pick = Select-CcrPath -Sessions $Sessions -ClaudeRoots $ClaudeRoots -CodexRoots $CodexRoots -PanelOnly -InitialQuestion $q `
            -PanelClaudeRoots $ClaudeRoots -PanelCodexRoots $CodexRoots
        if ($pick) { return $pick }
    }
}

# The panel page, the last one before the start (Ctrl+P / ccr -Panel:
# question -> folder -> this page; Ctrl+N -> folder -> panel: question -> this
# page): one block of fields per agent - tool, model, effort, account (when
# the tool has several) - plus the round limit, and the round-1 command of
# the highlighted agent at the bottom. Enter starts. Returns @{ Agents;
# Rounds } or $null on Esc. Runs inside the alt buffer.
function Show-CcrPanelPage {
    param([Parameter(Mandatory)][string]$Folder, [object[]]$ClaudeRoots = @(), [object[]]$CodexRoots = @(), [object]$Initial = $null, [string]$Question = '',
        # going on with a saved MAP: its agents keep their tool, account and
        # role (their sessions go on); the model, effort and rounds can change
        [switch]$Continue)
    # A local account (Ollama only) never takes part in a MAP: its agents share what they find with agents in the cloud.
    $ClaudeRoots = @($ClaudeRoots | Where-Object { $_ -and -not $_.Local }); $CodexRoots = @($CodexRoots | Where-Object { $_ -and -not $_.Local })
    $dot = [char]0x00B7
    $state = if ($Initial) { $Initial } else { Get-CcrPanelDefault -ClaudeRoots $ClaudeRoots -CodexRoots $CodexRoots }
    $agents = [System.Collections.Generic.List[object]]::new()
    foreach ($a in @($state.Agents)) { $agents.Add($a.PSObject.Copy()) }
    $from = if ($Continue -and $state.PSObject.Properties['From']) { [int]$state.From } else { 1 }
    $rounds = [Math]::Min(20, [Math]::Max([Math]::Max(2, $from), [int]$state.Rounds))
    $tabs = [bool]($state.Tabs -ne $false)
    $cache = @{}
    function Get-PanelRoot([object]$a) {
        $roots = if ($a.Tool -eq 'codex') { @($CodexRoots) } else { @($ClaudeRoots) }
        $r = $null
        if ($a.Account) { $r = @($roots | Where-Object { $_.Label -eq $a.Account })[0] }
        if (-not $r) { $r = @($roots | Where-Object Default)[0] }
        if (-not $r) { $r = [pscustomobject]@{ Label = ''; Path = $(if ($a.Tool -eq 'codex') { Get-CcrCodexRoot } else { Get-CcrClaudeRoot }); Default = $true } }
        $r
    }
    function Get-PanelInfo([object]$a) {
        $p = (Get-PanelRoot $a).Path
        $key = "$($a.Tool)|$p"
        if (-not $cache.ContainsKey($key)) {
            $cache[$key] = [pscustomobject]@{ Choices = @(Get-CcrModelChoices -Tool $a.Tool -RootPaths @($p)); Conf = (Get-CcrConfiguredModel -Tool $a.Tool -RootPaths @($p)) }
        }
        $cache[$key]
    }
    $cursor = 0
    while ($true) {
        $w = [Console]::WindowWidth
        $fields = [System.Collections.Generic.List[object]]::new()
        for ($i = 0; $i -lt $agents.Count; $i++) {
            foreach ($f in @(if ($Continue) { 'model', 'effort' } else { 'tool', 'model', 'effort' })) { $fields.Add([pscustomobject]@{ I = $i; F = $f }) }
            $roots = if ($agents[$i].Tool -eq 'codex') { @($CodexRoots) } else { @($ClaudeRoots) }
            if ($roots.Count -gt 1 -and -not $Continue) { $fields.Add([pscustomobject]@{ I = $i; F = 'account' }) }
        }
        $fields.Add([pscustomobject]@{ I = -1; F = 'tabs' })
        $fields.Add([pscustomobject]@{ I = -1; F = 'rounds' })
        if ($cursor -ge $fields.Count) { $cursor = $fields.Count - 1 }
        $cur = $fields[$cursor]
        $ai = if ($cur.I -ge 0) { $cur.I } else { $agents.Count - 1 }
        $hasMaster = [bool](@($agents | Where-Object Master).Count)
        $lines = [System.Collections.Generic.List[string]]::new()
        if ($Continue) {
            $lines.Add("`e[1mMAP $dot continue`e[22m  `e[2m$(Format-CcrCwd $Folder 60) $dot $($agents.Count) agents on their sessions $dot goes on from round $from`e[22m")
            $lines.Add("`e[2m$([char]0x2191)$([char]0x2193) field $dot $([char]0x2190)$([char]0x2192) change $dot Del no override $dot Enter continue $dot Esc back`e[22m")
        }
        else {
            $lines.Add("`e[1mMAP`e[22m  `e[2m$(Format-CcrCwd $Folder 60) $dot $($agents.Count) agents $dot parallel rounds$(if ($hasMaster) { ', the master first from round 2' })`e[22m")
            $lines.Add("`e[2m$([char]0x2191)$([char]0x2193) field $dot $([char]0x2190)$([char]0x2192) change $dot Del no override $dot + add agent $dot - remove $dot M master $dot Enter start $dot Esc back`e[22m")
        }
        if ($Question) { $lines.Add("`e[2mquestion: $(Get-CcrPanelShort $Question ([Math]::Max(20, $w - 14)))`e[22m") }
        for ($i = 0; $i -lt $agents.Count; $i++) {
            $a = $agents[$i]
            $info = Get-PanelInfo $a
            $tc = Get-CcrToolColor $a.Tool
            $role = if ($a.Master) { "`e[33m$([char]0x2605) master: can change files`e[39m" } else { "`e[2mreviewer: no file changes`e[22m" }
            $lines.Add('')
            if ($Continue) {
                $r0 = Get-PanelRoot $a
                $lines.Add("  ${tc}agent $($i + 1)  $($a.Tool)`e[39m$(if ($r0.Label) { "  `e[35m$(Format-CcrAcctLabel $r0.Label $r0.Default)`e[39m" })  $role")
            }
            else { $lines.Add("  ${tc}agent $($i + 1)`e[39m  $role") }
            $src = if ($a.Tool -eq 'claude') { 'settings' } else { 'config.toml' }
            foreach ($fl in @($fields | Where-Object { $_.I -eq $i })) {
                $val = ''
                $note = ''
                switch ($fl.F) {
                    'tool' { $val = $a.Tool; $note = 'claude or codex' }
                    'model' {
                        if ($a.Model) { $val = $a.Model; $note = "$(@($info.Choices | Where-Object { $_.Value -eq $a.Model })[0].Note)" }
                        else { $val = '(no override)'; $note = if ($info.Conf.Model -and $info.Conf.Model -ne '*') { "${src}: $($info.Conf.Model)" } else { "${src}: not set" } }
                    }
                    'effort' {
                        if ($a.Effort) { $val = $a.Effort }
                        else { $val = '(no override)'; $note = if ($info.Conf.Effort -and $info.Conf.Effort -ne '*') { "${src}: $($info.Conf.Effort)" } else { "${src}: not set" } }
                    }
                    'account' { $r = Get-PanelRoot $a; $val = Format-CcrAcctLabel $r.Label $r.Default; $note = Get-CcrWhoAt $a.Tool $r.Path }
                }
                $row = "    $($fl.F.PadRight(8)) $([char]0x2039) $("$val".PadRight(24)) $([char]0x203A)  `e[2m$note`e[22m"
                if ($fl -eq $cur) { $row = "`e[7m$row`e[27m" }
                $lines.Add($row)
            }
        }
        $lines.Add('')
        $tabsNote = if (($IsWindows -and $env:WT_SESSION) -or $env:TMUX) { 'one tab per agent shows live what it does; at the end Enter there opens its session' }
        else { 'one tab per agent - Windows Terminal or tmux only, not available here' }
        $row = "  tabs       $([char]0x2039) $($(if ($tabs) { 'yes' } else { 'no' }).PadRight(24)) $([char]0x203A)  `e[2m$tabsNote`e[22m"
        if ($cur.F -eq 'tabs') { $row = "`e[7m$row`e[27m" }
        $lines.Add($row)
        $roundsNote = if ($Continue) { "the round limit, counting the $($from - 1) round(s) already run" } else { 'how many rounds before ccr asks whether to go on (2-20)' }
        $row = "  rounds     $([char]0x2039) $("$rounds".PadRight(24)) $([char]0x203A)  `e[2m$roundsNote`e[22m"
        if ($cur.F -eq 'rounds') { $row = "`e[7m$row`e[27m" }
        $lines.Add($row)
        # the round-1 command of the highlighted agent, so the permissions show
        $pa = $agents[$ai].PSObject.Copy()
        $pinfo = Get-PanelInfo $pa
        $pa | Add-Member -Force -NotePropertyName EffModel -NotePropertyValue $(if ($pa.Model) { $pa.Model } elseif ($pinfo.Conf.Model -and $pinfo.Conf.Model -ne '*') { $pinfo.Conf.Model } else { '' })
        $pa | Add-Member -Force -NotePropertyName EffEffort -NotePropertyValue $(if ($pa.Effort) { $pa.Effort } elseif ($pinfo.Conf.Effort -and $pinfo.Conf.Effort -ne '*') { $pinfo.Conf.Effort } else { '' })
        $goesOn = $Continue -and $pa.PSObject.Properties['Prev'] -and ("$($pa.Prev.session)" -or "$($pa.Prev.thread)")
        $pv = Get-CcrPanelArgv -Agent $pa -First (-not $goesOn) -SessionId '<id>' -Name 'MAP ...' -MasterMode $(if ($pa.Tool -eq 'claude') { Get-CcrPanelMasterMode (Get-PanelRoot $pa).Path ([bool]$pa.Master) } else { '' })
        $plain = "  agent $($ai + 1), round $($from): $($pa.Tool) $((@($pv) | ForEach-Object { ConvertTo-CcrWinArg $_ }) -join ' ')"
        if ($plain.Length -gt $w - 1) { $plain = $plain.Substring(0, $w - 2) + [char]0x2026 }
        $lines.Add('')
        $lines.Add("`e[2m$plain`e[22m")
        Write-CcrScreen $lines
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { return $null }
        $a = if ($cur.I -ge 0) { $agents[$cur.I] } else { $null }
        switch ($k.Key) {
            'UpArrow' { if ($cursor -gt 0) { $cursor-- } }
            'DownArrow' { if ($cursor -lt $fields.Count - 1) { $cursor++ } }
            'Enter' { return [pscustomobject]@{ Agents = @($agents); Rounds = $rounds; Tabs = $tabs } }
            'Escape' { return $null }
            { $_ -in 'Delete', 'Backspace' } {
                if ($a) { switch ($cur.F) { 'model' { $a.Model = ''; $a.Effort = '' } 'effort' { $a.Effort = '' } 'account' { $a.Account = '' } } }
            }
            { $_ -in 'LeftArrow', 'RightArrow' } {
                $step = if ($k.Key -eq [ConsoleKey]::RightArrow) { 1 } else { -1 }
                if ($cur.F -eq 'rounds') { $rounds = [Math]::Min(20, [Math]::Max([Math]::Max(2, $from), $rounds + $step)) }
                elseif ($cur.F -eq 'tabs') { $tabs = -not $tabs }
                elseif ($a) {
                    $info = Get-PanelInfo $a
                    switch ($cur.F) {
                        'tool' { $a.Tool = if ($a.Tool -eq 'claude') { 'codex' } else { 'claude' }; $a.Model = ''; $a.Effort = ''; $a.Account = '' }
                        'model' {
                            $vals = @('') + @($info.Choices | ForEach-Object { $_.Value })
                            $j = [array]::IndexOf($vals, $a.Model); if ($j -lt 0) { $j = 0 }
                            $a.Model = $vals[((($j + $step) % $vals.Count) + $vals.Count) % $vals.Count]
                            $ok = @(Get-CcrEffortChoices -Tool $a.Tool -Choices $info.Choices -Model $a.Model -ConfiguredModel $info.Conf.Model)
                            if ($a.Effort -and $a.Effort -notin $ok) { $a.Effort = '' }
                        }
                        'effort' {
                            $vals = @('') + @(Get-CcrEffortChoices -Tool $a.Tool -Choices $info.Choices -Model $a.Model -ConfiguredModel $info.Conf.Model)
                            $j = [array]::IndexOf($vals, $a.Effort); if ($j -lt 0) { $j = 0 }
                            $a.Effort = $vals[((($j + $step) % $vals.Count) + $vals.Count) % $vals.Count]
                        }
                        'account' {
                            $roots = if ($a.Tool -eq 'codex') { @($CodexRoots) } else { @($ClaudeRoots) }
                            $vals = @('') + @($roots | Where-Object { -not $_.Default } | ForEach-Object { $_.Label })
                            $j = [array]::IndexOf($vals, $a.Account); if ($j -lt 0) { $j = 0 }
                            $a.Account = $vals[((($j + $step) % $vals.Count) + $vals.Count) % $vals.Count]
                        }
                    }
                }
            }
            default {
                if ($Continue) { break }   # the agents of a MAP that goes on stay as they are
                $ch = $k.KeyChar
                if ($ch -eq '+' -and $agents.Count -lt $script:CcrPanelMaxAgents) {
                    $copy = $agents[$ai].PSObject.Copy()
                    $copy.Master = $false
                    $agents.Insert($ai + 1, $copy)
                }
                elseif ($ch -eq '-' -and $agents.Count -gt 2) { $agents.RemoveAt($ai) }
                elseif ($ch -in 'm', 'M') {
                    $was = $agents[$ai].Master
                    foreach ($x in $agents) { $x.Master = $false }
                    $agents[$ai].Master = -not $was
                }
            }
        }
    }
}

# The question page (the first page of Ctrl+P / ccr -Panel): the rules ccr
# adds (dim, read-only), then the question. Enter goes on to the folder (or
# the agents); an Enter inside a paste (more keys already coming) is a new line,
# and so are Shift+Enter and Ctrl+J; Ctrl+O edits it in $VISUAL / $EDITOR /
# Notepad. Returns the question, or $null on Esc. Runs inside the alt buffer.
function Read-CcrPanelQuestion {
    param([Parameter(Mandatory)][object]$Panel, [Parameter(Mandatory)][string]$Folder, [string]$Text = '',
        # going on with a saved MAP (its state): the page shows where it
        # stopped and takes an optional message to every agent instead
        [object]$Continue = $null)
    $dot = [char]0x00B7
    if ($Continue) {
        $done = [int]$Continue.round
        $qAll = @("$($Continue.question)" -split "`r?`n")
        $head = [System.Collections.Generic.List[string]]::new()
        $head.Add('the question:')
        foreach ($l in @($qAll | Select-Object -First 8)) { $head.Add("  $l") }
        if ($qAll.Count -gt 8) { $head.Add("  $([char]0x2026)") }
        $head.Add('')
        $head.Add("$done round(s) run $dot $($Continue.outcome)")
        foreach ($x in @(@($Continue.agents) | Sort-Object { [int]$_.index })) {
            $lbl = @("$($x.tool)", $(if ("$($x.model)") { "$($x.model)" } else { 'its default model' }), "$($x.effort)") | Where-Object { $_ }
            $head.Add("  agent $($x.index): $($lbl -join ' ')$(if ($x.master) { ' (master)' })$(if ("$($x.failed)") { " $dot its last turn did not finish: $($x.failed)" })")
        }
        $head.Add('')
        $head.Add("below, a message to every agent for round $($done + 1) - optional: the answers to their questions, a new hint")
        $rules = @($head)
    }
    else {
        $preview = @($Panel.Agents | ForEach-Object { $_.PSObject.Copy() })
        for ($i = 0; $i -lt $preview.Count; $i++) { $preview[$i] | Add-Member -Force -NotePropertyName Index -NotePropertyValue ($i + 1) }
        $rules = @((Get-CcrPanelProtocol -Index 1 -Agents $preview -Folder $Folder -Question '<your question>') -split "`r?`n")
    }
    $buf = [System.Text.StringBuilder]::new("$Text")
    [Console]::Write("`e[?25h")
    try {
        while ($true) {
            $w = [Console]::WindowWidth
            $h = [Console]::WindowHeight
            $wrapW = [Math]::Max(10, $w - 3)
            $shownQ = [System.Collections.Generic.List[string]]::new()
            foreach ($ql in ($buf.ToString() -split "`n")) {
                if ($ql.Length -eq 0) { $shownQ.Add(''); continue }
                for ($p = 0; $p -lt $ql.Length; $p += $wrapW) { $shownQ.Add($ql.Substring($p, [Math]::Min($wrapW, $ql.Length - $p))) }
            }
            if ($shownQ.Count -eq 0) { $shownQ.Add('') }
            $lines = [System.Collections.Generic.List[string]]::new()
            if ($Continue) {
                $lines.Add("`e[1mMAP $dot continue:`e[22m `e[2m$(Get-CcrPanelShort "$($Continue.question)" ([Math]::Max(20, $w - 20)))`e[22m")
                $lines.Add("`e[2mEnter continue $dot Shift+Enter or Ctrl+J new line $dot Ctrl+O editor $dot Esc back`e[22m")
            }
            else {
                $lines.Add("`e[1mMAP $dot your question`e[22m  `e[2mccr puts these rules in front of it (agent 1's copy)`e[22m")
                $lines.Add("`e[2mEnter next $dot Shift+Enter or Ctrl+J new line $dot Ctrl+O editor $dot Ctrl+R continue a MAP $dot Esc back`e[22m")
            }
            $lines.Add('')
            $room = [Math]::Max(3, $h - 5 - $shownQ.Count)
            $more = if ($Continue) { "$([char]0x2026)" } else { "$([char]0x2026) (the full rules are saved with the transcript)" }
            $shownR = if ($rules.Count -gt $room) { @($rules | Select-Object -First ($room - 1)) + @($more) } else { $rules }
            foreach ($l in $shownR) {
                $t = "  $l"
                if ($t.Length -gt $w - 1) { $t = $t.Substring(0, $w - 2) + [char]0x2026 }
                $lines.Add("`e[2m$t`e[22m")
            }
            $lines.Add('')
            $firstRow = $lines.Count + 1
            for ($i = 0; $i -lt $shownQ.Count; $i++) { $lines.Add($(if ($i -eq 0) { '> ' } else { '  ' }) + $shownQ[$i]) }
            Write-CcrScreen $lines
            $row = $firstRow + $shownQ.Count - 1
            $col = [Math]::Min($w, 3 + $shownQ[$shownQ.Count - 1].Length)
            [Console]::Write("`e[$row;${col}H")
            $k = [Console]::ReadKey($true)
            $ctrl = [bool]($k.Modifiers -band [ConsoleModifiers]::Control)
            if ($ctrl -and $k.Key -eq [ConsoleKey]::C) { return $null }
            if ($k.Key -eq [ConsoleKey]::Escape) { return $null }
            if ($ctrl -and $k.Key -eq [ConsoleKey]::R -and -not $Continue) { return [pscustomobject]@{ ContinueRequested = $true; Text = $buf.ToString() } }
            if (($ctrl -and $k.Key -eq [ConsoleKey]::J) -or [int]$k.KeyChar -eq 10) { [void]$buf.Append("`n"); continue }
            if ($ctrl -and $k.Key -eq [ConsoleKey]::O) {
                $tmp = Join-Path ([IO.Path]::GetTempPath()) "ccr-panel-question-$PID.md"
                [IO.File]::WriteAllText($tmp, $buf.ToString(), [Text.UTF8Encoding]::new($false))
                $stamp = [IO.File]::GetLastWriteTimeUtc($tmp)
                $ed = if ($env:VISUAL) { $env:VISUAL } elseif ($env:EDITOR) { $env:EDITOR } elseif ($IsWindows) { 'notepad.exe' } else { 'nano' }
                $edParts = @($ed -split '\s+' | Where-Object { $_ })
                [Console]::Write("`e[?1049l")   # a terminal editor draws on the main screen
                $sw = [Diagnostics.Stopwatch]::StartNew()
                try {
                    $edArgs = @(@($edParts | Select-Object -Skip 1) + @(ConvertTo-CcrWinArg $tmp)) -join ' '
                    Start-Process -FilePath $edParts[0] -ArgumentList $edArgs -NoNewWindow -Wait -WhatIf:$false
                }
                catch { Write-Host "ccr: cannot start the editor '$ed': $_" -ForegroundColor Yellow }
                if ($sw.Elapsed.TotalSeconds -lt 2 -and [IO.File]::GetLastWriteTimeUtc($tmp) -eq $stamp) {
                    # Windows 11 Notepad and VS Code without --wait hand the file
                    # to a window and return at once.
                    Write-Host "ccr: edit $tmp in the editor, save it, then press Enter here." -ForegroundColor Yellow
                    while ([Console]::ReadKey($true).Key -ne [ConsoleKey]::Enter) { }
                }
                [Console]::Write("`e[?1049h")
                try { $buf = [System.Text.StringBuilder]::new(([IO.File]::ReadAllText($tmp)).Replace("`r`n", "`n").TrimEnd()) } catch { }
                try { [IO.File]::Delete($tmp) } catch { }
                continue
            }
            if ($k.Key -eq [ConsoleKey]::Enter) {
                if ($k.Modifiers -band [ConsoleModifiers]::Shift) { [void]$buf.Append("`n"); continue }
                $more = [Console]::KeyAvailable
                if (-not $more) { Start-Sleep -Milliseconds 40; $more = [Console]::KeyAvailable }
                if ($more) { [void]$buf.Append("`n"); continue }
                $q = $buf.ToString().Trim()
                if ($q -or $Continue) { return $q }
                continue
            }
            if ($k.Key -eq [ConsoleKey]::Backspace) { if ($buf.Length) { [void]$buf.Remove($buf.Length - 1, 1) }; continue }
            if ($k.Key -eq [ConsoleKey]::Tab) { [void]$buf.Append('    '); continue }
            if ($k.KeyChar -and -not [char]::IsControl($k.KeyChar)) { [void]$buf.Append($k.KeyChar) }
        }
    }
    finally { [Console]::Write("`e[?25l") }
}

# =============================================================================
#  launch options: a model and an effort for the conversations being resumed
# =============================================================================

# Values go on command lines ccr writes for pwsh, sh and wt.exe: model ids and
# effort levels only (letters, digits, . _ - : and a [1m] suffix).
$script:CcrOptValueRe = '^[A-Za-z0-9._:\[\]-]{1,64}$'

# Claude Code's effort levels (claude --help: --effort <level>).
$script:CcrClaudeEfforts = @('low', 'medium', 'high', 'xhigh', 'max')

# Codex levels for a model its cache does not describe.
$script:CcrCodexEfforts = @('low', 'medium', 'high', 'xhigh')

# agy's levels (agy --help: --effort low|medium|high|xhigh|max, "depending on
# the model"); its model names carry a level too (gemini-4-hydrogen-high).
$script:CcrAgyEfforts = @('low', 'medium', 'high', 'xhigh', 'max')

# What a tool is set to use when no flag is passed, read from the data dirs
# the conversations will run under: claude settings.json (model,
# effortLevel; PerModel when modelSettings sets efforts per model), codex
# config.toml (top-level model, model_reasoning_effort). A value is '*' when
# those dirs disagree and '' when none sets it.
function Get-CcrConfiguredModel {
    param([Parameter(Mandatory)][ValidateSet('claude', 'codex', 'agy')][string]$Tool, [string[]]$RootPaths = @())
    $models = [System.Collections.Generic.List[string]]::new()
    $efforts = [System.Collections.Generic.List[string]]::new()
    $perModel = $false
    foreach ($p in @($RootPaths | Select-Object -Unique)) {
        $m = ''; $e = ''
        try {
            if ($Tool -eq 'agy') {
                # agy's settings.json (camelCase keys, like pickerGrouping)
                $f = Join-Path $p 'settings.json'
                if (Test-Path -LiteralPath $f) {
                    $j = Get-Content -LiteralPath $f -Raw -ErrorAction Stop | ConvertFrom-Json
                    $m = "$($j.model)"; $e = "$($j.effort)"
                }
            }
            elseif ($Tool -eq 'claude') {
                $f = Join-Path $p 'settings.json'
                if (Test-Path -LiteralPath $f) {
                    $j = Get-Content -LiteralPath $f -Raw -ErrorAction Stop | ConvertFrom-Json
                    $m = "$($j.model)"; $e = "$($j.effortLevel)"
                    if ($j.modelSettings -and @($j.modelSettings.PSObject.Properties).Count) { $perModel = $true }
                }
            }
            else {
                $f = Join-Path $p 'config.toml'
                if (Test-Path -LiteralPath $f) {
                    foreach ($line in Get-Content -LiteralPath $f -ErrorAction Stop) {
                        if ($line -match '^\s*\[') { break }   # top-level keys only
                        if ($line -match '^\s*model\s*=\s*"([^"]*)"') { $m = $Matches[1] }
                        elseif ($line -match '^\s*model_reasoning_effort\s*=\s*"([^"]*)"') { $e = $Matches[1] }
                    }
                }
            }
        }
        catch { }
        $models.Add($m); $efforts.Add($e)
    }
    $one = {
        param($list)
        $u = @($list | Select-Object -Unique)
        if ($u.Count -eq 1) { $u[0] } elseif ($u.Count -gt 1) { '*' } else { '' }
    }
    [pscustomobject]@{ Model = (& $one $models); Effort = (& $one $efforts); PerModel = $perModel }
}

# The models offered for a tool, each @{ Value; Note; Efforts }. Codex: the
# models its own /model menu lists (models_cache.json, visibility "list", in
# its priority order), each with the effort levels it supports. Claude keeps
# no such list on disk, so: the aliases `claude --model` resolves to the
# latest version, the extra options Claude Code caches in .claude.json
# (additionalModelOptionsCache), and the model settings.json names.
function Get-CcrModelChoices {
    param([Parameter(Mandatory)][ValidateSet('claude', 'codex', 'agy')][string]$Tool, [string[]]$RootPaths = @())
    $out = [System.Collections.Generic.List[object]]::new()
    $seen = @{}
    $add = {
        param([string]$Value, [string]$Note, [string[]]$Efforts)
        if (-not $Value -or $Value -notmatch $script:CcrOptValueRe -or $seen.ContainsKey($Value.ToLowerInvariant())) { return }
        $seen[$Value.ToLowerInvariant()] = $true
        $out.Add([pscustomobject]@{ Value = $Value; Note = $Note; Efforts = @($Efforts) })
    }
    $paths = @($RootPaths | Select-Object -Unique)
    $cfg = Get-CcrConfiguredModel -Tool $Tool -RootPaths $paths
    if ($Tool -eq 'agy') {
        # What `agy models` lists for the signed-in account (no file keeps it).
        foreach ($m in @(Get-CcrAgyModels)) { & $add $m.Value $m.Note $script:CcrAgyEfforts }
        if ($cfg.Model -and $cfg.Model -ne '*') { & $add $cfg.Model 'the default in settings.json' $script:CcrAgyEfforts }
        return $out
    }
    if ($Tool -eq 'claude') {
        $aliases = @(
            @('fable', 'latest Fable'), @('opus', 'latest Opus'), @('opus[1m]', 'latest Opus, 1M context'),
            @('sonnet', 'latest Sonnet'), @('sonnet[1m]', 'latest Sonnet, 1M context'), @('haiku', 'latest Haiku'))
        foreach ($a in $aliases) { & $add $a[0] $a[1] $script:CcrClaudeEfforts }
        foreach ($p in $paths) {
            try {
                $j = Get-Content -LiteralPath (Join-Path $p '.claude.json') -Raw -ErrorAction Stop | ConvertFrom-Json
                foreach ($o in @($j.additionalModelOptionsCache)) {
                    # a disabled entry is a notice ("Update to 2.1.280+ to use
                    # Opus 5.5"), not a model
                    if (-not $o.value -or $o.disabled) { continue }
                    $note = (@("$($o.label)", "$($o.description)") | Where-Object { $_ }) -join " $([char]0x00B7) "
                    & $add "$($o.value)" $note $script:CcrClaudeEfforts
                }
            }
            catch { }
        }
        if ($cfg.Model -and $cfg.Model -ne '*') { & $add $cfg.Model 'the default in settings.json' $script:CcrClaudeEfforts }
    }
    else {
        $models = @()
        foreach ($p in $paths) {
            try { $models += @((Get-Content -LiteralPath (Join-Path $p 'models_cache.json') -Raw -ErrorAction Stop | ConvertFrom-Json).models) }
            catch { }
        }
        foreach ($mm in @($models | Where-Object { "$($_.visibility)" -eq 'list' } | Sort-Object { [int]$_.priority })) {
            & $add "$($mm.slug)" "$($mm.display_name)" @($mm.supported_reasoning_levels | ForEach-Object { "$($_.effort)" } | Where-Object { $_ })
        }
        if ($cfg.Model -and $cfg.Model -ne '*') {
            $known = @($models | Where-Object { "$($_.slug)" -eq $cfg.Model })[0]
            $eff = if ($known) { @($known.supported_reasoning_levels | ForEach-Object { "$($_.effort)" } | Where-Object { $_ }) } else { $script:CcrCodexEfforts }
            & $add $cfg.Model 'the default in config.toml' $eff
        }
    }
    $out
}

# The models agy offers the signed-in account, as @{ Value; Note }, from
# `agy models` (text only, no JSON; no file keeps the list): the first word
# of a line that looks like a model id (gemini-4-hydrogen-high), the rest of
# the line as its note. Asked once per ccr run, with stdin closed and at
# most 10 s; nothing when agy is missing, signed out or slow.
function Get-CcrAgyModels {
    if ($null -ne $script:CcrAgyModelCache) { return $script:CcrAgyModelCache }
    $list = [System.Collections.Generic.List[object]]::new()
    $script:CcrAgyModelCache = $list
    $cmd = @(Get-Command agy -CommandType Application -ErrorAction SilentlyContinue)[0]
    if (-not $cmd) { return $list }
    try {
        $psi = [System.Diagnostics.ProcessStartInfo]::new($cmd.Source)
        $psi.ArgumentList.Add('models')
        $psi.UseShellExecute = $false
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['NO_COLOR'] = '1'
        $p = [System.Diagnostics.Process]::Start($psi)
        $p.StandardInput.Close()
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $null = $p.StandardError.ReadToEndAsync()
        if (-not $p.WaitForExit(10000)) { try { $p.Kill($true) } catch { }; return $list }
        foreach ($line in ($outTask.Result -split "`r?`n")) {
            $l = ($line -replace "`e\[[0-9;?]*[A-Za-z]", '') -replace '^[\s\*\-•>❯▸]+', ''
            if ($l -notmatch '^([a-z0-9][a-z0-9._]*-[a-z0-9._-]+)(?:\s+(.*))?$') { continue }
            $v = $Matches[1]
            $note = "$($Matches[2])".Trim()
            if ($v -match $script:CcrOptValueRe -and -not @($list | Where-Object { $_.Value -eq $v }).Count) { $list.Add([pscustomobject]@{ Value = $v; Note = $note }) }
        }
    }
    catch { Write-Verbose "ccr: agy models failed: $_"; Write-CcrLog agy models-failed -Err $_ }
    $list
}

# Effort levels for a model choice ('' = the configured model): the ones
# that model supports when known, else the tool's whole list.
function Get-CcrEffortChoices {
    param([string]$Tool, [object[]]$Choices = @(), [string]$Model = '', [string]$ConfiguredModel = '')
    $m = if ($Model) { $Model } elseif ($ConfiguredModel -and $ConfiguredModel -ne '*') { $ConfiguredModel } else { '' }
    $hit = if ($m) { @($Choices | Where-Object { $_.Value -eq $m })[0] } else { $null }
    if ($hit -and @($hit.Efforts).Count) { return @($hit.Efforts) }
    if ($Tool -eq 'claude') { return $script:CcrClaudeEfforts }
    if ($Tool -eq 'agy') { return $script:CcrAgyEfforts }
    $all = @($Choices | ForEach-Object { $_.Efforts } | Where-Object { $_ } | Select-Object -Unique)
    if ($all.Count) { $all } else { $script:CcrCodexEfforts }
}

# The flags that hand a model / effort to a resumed session: claude and agy
# --model / --effort, codex -m / -c model_reasoning_effort=.
function Get-CcrOverrideArgs {
    param([string]$Tool, [string]$Model = '', [string]$Effort = '')
    if ($Model -and $Model -match $script:CcrOptValueRe) {
        switch ($Tool) { 'codex' { '-m'; $Model } { $_ -in 'claude', 'agy' } { '--model'; $Model } }
    }
    if ($Effort -and $Effort -match $script:CcrOptValueRe) {
        switch ($Tool) { 'codex' { '-c'; "model_reasoning_effort=$Effort" } { $_ -in 'claude', 'agy' } { '--effort'; $Effort } }
    }
}

# One command line from an argument list, quoted for the shell that reads
# it: plain words stay bare, anything else is single-quoted (a model such as
# opus[1m] would be a glob pattern to sh).
function Join-CcrArgv {
    param([string[]]$Argv, [ValidateSet('pwsh', 'sh')][string]$Shell = 'pwsh')
    (@(foreach ($a in $Argv) {
                if ($a -match '^[A-Za-z0-9._:/=-]+$') { $a }
                elseif ($Shell -eq 'sh') { "'" + ($a -replace "'", "'\''") + "'" }
                else { "'" + ($a -replace "'", "''") + "'" }
            }) -join ' ')
}

# The model / effort a picked row resumes with ('' = no flag).
function Set-CcrLaunchOption([object]$Session, [string]$Model, [string]$Effort) {
    $Session | Add-Member -NotePropertyName LaunchModel -NotePropertyValue $Model -Force
    $Session | Add-Member -NotePropertyName LaunchEffort -NotePropertyValue $Effort -Force
}

# The data dir a picked row will run under: its target account when the
# picker re-homes it, else its own.
function Get-CcrRunRootPath([object]$Session, [object[]]$Roots) {
    $tgt = if ($Session.PSObject.Properties['TargetRoot']) { "$($Session.TargetRoot)" } else { '' }
    if ($tgt -and $tgt -ne "$($Session.Root)") {
        $r = @($Roots | Where-Object { $_.Label -eq $tgt })[0]
        if ($r) { return $r.Path }
    }
    if ($Session.PSObject.Properties['RootPath'] -and $Session.RootPath) { return $Session.RootPath }
    switch ($Session.Tool) { 'claude' { Get-CcrClaudeRoot } 'codex' { Get-CcrCodexRoot } 'agy' { Get-CcrAgyRoot } }
}

# The page behind Shift+Enter (and Ctrl+E) in the picker: a model and an
# effort for the conversations about to be resumed, one section per tool
# present in the selection. Everything starts at "no override" (no flag,
# the tool's own setting). Returns @{ claude = @{ Model; Effort }; codex =
# ... } for the tools in the selection, or $null on Esc. Runs inside the
# picker's alternate screen buffer. The rows of a local account (Ollama
# only) get a section of their own, keyed "<tool>@<label>" (Get-CcrLaunchKey):
# a model only, from this PC's Ollama, and no effort.
# A row Tab sends to another local account takes that account's section.
function Get-CcrLaunchKey([object]$Session) {
    if (-not $Session.Local) { return $Session.Tool }
    $to = if ($Session.PSObject.Properties['TargetRoot'] -and "$($Session.TargetRoot)") { "$($Session.TargetRoot)" } else { "$($Session.Root)" }
    "$($Session.Tool)@$to"
}
function Show-CcrLaunchOptions {
    param([Parameter(Mandatory)][object[]]$Sessions, [object[]]$ClaudeRoots = @(), [object[]]$CodexRoots = @())
    $dot = [char]0x00B7
    $sec = [ordered]@{}
    if (@($Sessions | Where-Object Tool -EQ 'agy').Count) { Write-CcrScreen @("`e[1mResume with a model / effort`e[22m", '', "  `e[2masking agy for its models...`e[22m") }
    foreach ($t in $script:CcrToolNames) {
        $rows = @($Sessions | Where-Object { $_.Tool -eq $t -and -not $_.Local })
        if ($rows.Count -gt 0) {
            $pool = switch ($t) { 'claude' { $ClaudeRoots } 'codex' { $CodexRoots } 'agy' { @(Get-CcrAgyRoots) } }
            $paths = @($rows | ForEach-Object { Get-CcrRunRootPath $_ $pool } | Select-Object -Unique)
            $sec[$t] = [pscustomobject]@{
                Tool       = $t
                Local      = $false
                Count      = $rows.Count
                Choices    = @(Get-CcrModelChoices -Tool $t -RootPaths $paths)
                Configured = (Get-CcrConfiguredModel -Tool $t -RootPaths $paths)
                Model      = ''
                Effort     = ''
            }
        }
        foreach ($lk in @($Sessions | Where-Object { $_.Tool -eq $t -and $_.Local } | ForEach-Object { Get-CcrLaunchKey $_ } | Select-Object -Unique)) {
            $lbl = $lk.Substring($t.Length + 1)
            $lr = @(@(if ($t -eq 'claude') { $ClaudeRoots } else { $CodexRoots }) | Where-Object { $_.Local -and $_.Label -eq $lbl })[0]
            $url = if ($lr -and "$($lr.OllamaUrl)") { "$($lr.OllamaUrl)" } else { $script:CcrOllamaUrl }
            $sec[$lk] = [pscustomobject]@{
                Tool       = $t
                Local      = $true
                Label      = $lbl
                Place      = (Get-CcrOllamaPlace $url)
                Count      = @($Sessions | Where-Object { $_.Tool -eq $t -and $_.Local -and (Get-CcrLaunchKey $_) -eq $lk }).Count
                Choices    = @((Get-CcrOllamaState $url -Refresh).Models | ForEach-Object { [pscustomobject]@{ Value = $_; Note = "Ollama on $(Get-CcrOllamaPlace $url)" } })
                Configured = [pscustomobject]@{ Model = ''; Effort = ''; PerModel = $false }
                Model      = ''
                Effort     = ''
            }
        }
    }
    $fields = @(foreach ($t in $sec.Keys) { "$t|model"; if (-not $sec[$t].Local) { "$t|effort" } })
    $cursor = 0
    while ($true) {
        $n = $Sessions.Count
        $lines = [System.Collections.Generic.List[string]]::new()
        $lines.Add("`e[1mResume with a model / effort`e[22m  `e[2m$n conversation$(if ($n -ne 1) { 's' })`e[22m")
        $lines.Add("`e[2m$([char]0x2191)$([char]0x2193) field $dot $([char]0x2190)$([char]0x2192) value $dot Del no override $dot Enter resume $dot Esc back`e[22m")
        foreach ($t in $sec.Keys) {
            $x = $sec[$t]
            $tc = Get-CcrToolColor $x.Tool
            $src = if ($x.Local) { 'the model it last ran with' } else { switch ($x.Tool) { 'claude' { 'settings' } 'codex' { 'config.toml' } 'agy' { 'settings.json' } } }
            $lines.Add('')
            $lines.Add("  $tc$($x.Tool)`e[39m$(if ($x.Local) { " `e[35m$($x.Label)`e[39m `e[2m(local, Ollama on $($x.Place))`e[22m" })  `e[2m$($x.Count) conversation$(if ($x.Count -ne 1) { 's' })`e[22m")
            foreach ($kind in @(if ($x.Local) { 'model' } else { 'model', 'effort' })) {
                $val = if ($kind -eq 'model') { $x.Model } else { $x.Effort }
                $note = if ($val) {
                    if ($kind -eq 'model') { "$(@($x.Choices | Where-Object { $_.Value -eq $val })[0].Note)" } else { '' }
                }
                else {
                    $def = if ($kind -eq 'model') { $x.Configured.Model } else { $x.Configured.Effort }
                    if ($kind -eq 'effort' -and $t -eq 'claude' -and $x.Configured.PerModel) { "$src`: per model" }
                    elseif ($x.Local) { $src }
                    elseif ($def -eq '*') { "$src`: differs per account" }
                    elseif ($def) { "$src`: $def" }
                    else { "$src`: not set" }
                }
                $shown = if ($val) { $val } else { '(no override)' }
                $row = "    $($kind.PadRight(7)) $([char]0x2039) $($shown.PadRight(24)) $([char]0x203A)  `e[2m$note`e[22m"
                if ($fields[$cursor] -eq "$t|$kind") { $row = "`e[7m$row`e[27m" }
                $lines.Add($row)
            }
        }
        $lines.Add('')
        foreach ($t in $sec.Keys) {
            $base = switch ($sec[$t].Tool) { 'claude' { 'claude --resume <id>' } 'codex' { 'codex resume <id>' } 'agy' { 'agy --conversation <id>' } }
            $flags = if ($sec[$t].Local) { @(if ($sec[$t].Tool -eq 'claude') { '--model' } else { '-m' }; if ($sec[$t].Model) { $sec[$t].Model } else { '<the model it last ran with>' }) }
            else { @(Get-CcrOverrideArgs $t $sec[$t].Model $sec[$t].Effort) }
            $lines.Add("  `e[2m$base$(if ($flags.Count) { ' ' + (Join-CcrArgv $flags 'pwsh') })`e[22m")
        }
        Write-CcrScreen $lines
        $k = [Console]::ReadKey($true)
        if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { return $null }
        $t, $kind = $fields[$cursor] -split '\|', 2
        $x = $sec[$t]
        $step = 0
        switch ($k.Key) {
            'UpArrow' { if ($cursor -gt 0) { $cursor-- } }
            'DownArrow' { if ($cursor -lt $fields.Count - 1) { $cursor++ } }
            'Tab' {
                $d = if ($k.Modifiers -band [ConsoleModifiers]::Shift) { -1 } else { 1 }
                $cursor = ($cursor + $d + $fields.Count) % $fields.Count
            }
            'LeftArrow' { $step = -1 }
            'RightArrow' { $step = 1 }
            'Delete' { if ($kind -eq 'model') { $x.Model = '' } else { $x.Effort = '' } }
            'Backspace' { if ($kind -eq 'model') { $x.Model = '' } else { $x.Effort = '' } }
            'Enter' {
                $res = @{}
                foreach ($tt in $sec.Keys) { $res[$tt] = [pscustomobject]@{ Model = $sec[$tt].Model; Effort = $sec[$tt].Effort } }
                return $res
            }
            'Escape' { return $null }
        }
        if ($step) {
            $vals = if ($kind -eq 'model') { @('') + @($x.Choices | ForEach-Object { $_.Value }) }
            else { @('') + @(Get-CcrEffortChoices -Tool $t -Choices $x.Choices -Model $x.Model -ConfiguredModel $x.Configured.Model) }
            $cur = if ($kind -eq 'model') { $x.Model } else { $x.Effort }
            $i = [array]::IndexOf($vals, $cur)
            $next = $vals[((($i + $step) % $vals.Count) + $vals.Count) % $vals.Count]
            if ($kind -eq 'model' -and $x.Local) { $x.Model = $next }
            elseif ($kind -eq 'model') {
                $x.Model = $next
                # An effort the new model does not support goes back to no override.
                $ok = @(Get-CcrEffortChoices -Tool $t -Choices $x.Choices -Model $x.Model -ConfiguredModel $x.Configured.Model)
                if ($x.Effort -and $x.Effort -notin $ok) { $x.Effort = '' }
            }
            else { $x.Effort = $next }
        }
    }
}

# The picker's key legend, broken at its separators into as many lines as
# the window needs: cut at the window's edge, it hid the keys at its end.
# The picker's guide (Ctrl+G or F1): every key with a short explanation, then what
# the signs on a row and the table on top mean. Lines for a window $Width
# wide: the explanations wrap under themselves.
function Get-CcrPickerGuide([int]$Width, [bool]$AcctMode, [bool]$LimitsOn) {
    $d = [char]0x00B7
    $sections = @(
        , @('Moving and opening',
            @("$([char]0x2191) $([char]0x2193)  PgUp PgDn  Home End", 'move'),
            @('Tab', $(if ($AcctMode) { 'mark a row, and press again to open it under another account: its own (green dot), another one (its number in the table on top: the conversation moves there), none' } else { 'mark / unmark a row' })),
            @('Enter', 'open the marked rows, or the highlighted one: the first in this tab, the others as new tabs; a conversation already open, here or on another PC, asks first'),
            @('Shift+Enter  or  Ctrl+E', 'the same, with a model and an effort you pick first'),
            @('type', "filter by tool, account, title and folder, every word separated by a space must match; the words run, bg, cleared, archived, elsewhere and @host list those rows"),
            @('Esc', 'clear the filter, then leave'))
        , @('New',
            @('Ctrl+N', 'a new conversation: the folder, then claude, codex, agy or MAP'),
            @('Ctrl+P', 'MAP: 2-4 agents discuss one question in a folder until they agree, each in a tab of its own'),
            @('Ctrl+Y', 'a copy of the highlighted conversation under a name you type: it opens here and goes on on its own, the original stays as it is (it may be open right now); agy copies only from inside, with /fork'))
        , @('Looking',
            @('Ctrl+K', 'token-usage column: the tokens of each session in the last hours, and its share'),
            @('Ctrl+J', 'the usage details of the highlighted row'),
            @('F5', 'read the conversations again, for the ones started or changed since the list opened: the filter stays, the marks go'))
        , @('Managing',
            @('Ctrl+A', 'accounts: add one, log in, copy settings, remove, turn multi-account mode off'),
            @('Ctrl+S', 'settings, saved in ccr.json: the debug log, on or off (ccr -Log shows the last lines), and auto mode for each local claude account, with a judge model (ccr -Settings)'),
            @('Ctrl+F', 'find the window of the running conversation of the highlighted row: it comes to the front with its tab selected, and its title blinks'),
            @('Ctrl+X', 'close the running conversation of the highlighted row (it is kept)'),
            @('Ctrl+I  or  Ctrl+T', 'install or update Claude Code, Codex and the Antigravity CLI (agy) with their official installers'),
            @('Del  or  Ctrl+D', 'delete the marked conversations, or the highlighted one, for good, after a confirmation'),
            @('Ctrl+G  or  F1', 'this guide'))
        , @('Signs on a row',
            @("$([char]0x25CF)  1 2 $([char]0x2026)", 'marked; a number: it opens under that account of the table on top'),
            @('run  bg  @host', "the age column: running here $d a Claude background session $d open on another PC"),
            @('(cleared)', 'a Claude conversation a /clear replaced'),
            @('(archived)', 'a Codex conversation put away with codex archive: opening it unarchives it'))
        , @('The table on top',
            @('one line per account', "its folder, who is logged in there and its usage limits: 5h and week used, the reset after $([char]0x2192); yellow from 70%, red from 90%"),
            @('a local account', 'Ollama only, on this PC (ccr -AddAccount <label> -Local) or another computer (-Ollama <address>): never the cloud, no limits, not in a MAP; Tab moves its conversations only to another local account'))
    )
    if ($LimitsOn) { $sections[2] += , @('Ctrl+L', 'ask every account for its usage limits again (otherwise those of the last 5 minutes)') }
    $keyW = 26
    $textW = [Math]::Max(20, $Width - $keyW - 5)
    $out = [System.Collections.Generic.List[string]]::new()
    $out.Add("`e[1mccr $d keys`e[22m  `e[2mv$script:CcrVersion`e[22m")
    foreach ($sec in $sections) {
        $out.Add('')
        $out.Add("`e[1m$($sec[0])`e[22m")
        foreach ($e in @($sec | Select-Object -Skip 1)) {
            $words = "$($e[1])" -split ' '
            $rows = [System.Collections.Generic.List[string]]::new()
            $line = ''
            foreach ($w in $words) {
                if ($line -and ($line.Length + 1 + $w.Length) -gt $textW) { $rows.Add($line); $line = $w }
                else { $line = if ($line) { "$line $w" } else { $w } }
            }
            if ($line) { $rows.Add($line) }
            $out.Add("  `e[36m$("$($e[0])".PadRight($keyW))`e[39m $($rows[0])")
            foreach ($r in @($rows | Select-Object -Skip 1)) { $out.Add("  $(' ' * $keyW) $r") }
        }
    }
    # one line per element: the caller collects them with @()
    $out.ToArray()
}

# The guide as a page: it scrolls when the window is lower than it.
function Show-CcrPickerGuide([bool]$AcctMode, [bool]$LimitsOn) {
    $top = 0
    while ($true) {
        $lines = @(Get-CcrPickerGuide ([Console]::WindowWidth) $AcctMode $LimitsOn)
        $room = [Math]::Max(3, [Console]::WindowHeight - 2)
        $top = [Math]::Max(0, [Math]::Min($top, $lines.Count - $room))
        $shown = [System.Collections.Generic.List[string]]::new()
        foreach ($l in @($lines | Select-Object -Skip $top -First $room)) { $shown.Add($l) }
        $more = $lines.Count -gt $room
        $shown.Add('')
        $shown.Add("`e[2m$(if ($more) { "$([char]0x2191)$([char]0x2193) scroll $([char]0x00B7) " })any other key: back to the list`e[22m")
        Write-CcrScreen $shown
        $k = [Console]::ReadKey($true)
        if ($more -and $k.Key -eq [ConsoleKey]::DownArrow) { $top++; continue }
        if ($more -and $k.Key -eq [ConsoleKey]::UpArrow) { $top--; continue }
        if ($more -and $k.Key -eq [ConsoleKey]::PageDown) { $top += $room; continue }
        if ($more -and $k.Key -eq [ConsoleKey]::PageUp) { $top -= $room; continue }
        return
    }
}

function Split-CcrHint([string]$Hint, [int]$Width) {
    $sep = " $([char]0x00B7) "
    $out = [System.Collections.Generic.List[string]]::new()
    $line = ''
    foreach ($item in $Hint -split [regex]::Escape($sep)) {
        $cand = if ($line) { $line + $sep + $item } else { $item }
        if ($cand.Length -le $Width -or -not $line) { $line = $cand }
        else { $out.Add($line); $line = $item }
    }
    if ($line) { $out.Add($line) }
    @($out | ForEach-Object { if ($_.Length -gt $Width) { $_.Substring(0, [Math]::Max(1, $Width)) } else { $_ } })
}

# =============================================================================
#  account limits: the table above the picker
# =============================================================================
# How far each account is into its usage limits, as its own tool reports them
# live: Claude Code's /usage (claude -p "/usage" - a local command: no model
# call, no session, no cost) and Codex's app-server (account/rateLimits/read,
# JSON). Neither needs ccr to read a credential. The picker asks the accounts
# whose answer is older than $script:CcrLimitsTtl seconds in the background
# (in-process runspaces: the list is usable at once) and redraws the table
# when an answer lands; answers are kept in limits.json next to the state
# file, so a picker opened again soon asks nothing. Ctrl+L asks again.
# CCR_LIMITS=0 or ccr.json "limits": false turns the asking off.
$script:CcrLimitsTtl = 300
$script:CcrMonths = @('jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec')

function Test-CcrLimitsOn {
    if ("$env:CCR_LIMITS" -eq '0') { return $false }
    $cfg = Get-CcrConfig
    -not ($cfg -and $cfg.limits -eq $false)
}

function Get-CcrLimitsPath {
    $st = Get-CcrStatePath
    if ($st) { Join-Path (Split-Path -Parent $st) 'limits.json' }
}

# "tool|dir" -> the last answer: ok, note, plan, windows (name, pct, reset =
# unix seconds or null), at (when it came), tried / error (a later failed ask).
function Get-CcrLimitsCache {
    $p = Get-CcrLimitsPath
    if ($p -and (Test-Path -LiteralPath $p)) {
        try {
            $c = Get-Content -LiteralPath $p -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable
            if ($c -is [System.Collections.IDictionary]) { return $c }
        }
        catch { }
    }
    @{}
}

function Save-CcrLimitsEntry([string]$Key, [object]$Entry) {
    $p = Get-CcrLimitsPath
    if (-not $p) { return }
    try {
        $c = Get-CcrLimitsCache
        $c[$Key] = $Entry
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $p))
        [IO.File]::WriteAllText($p, ($c | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    }
    catch { Write-Verbose "ccr: limits not cached: $_"; Write-CcrLog limits uncached -Err $_ }
}

# The first non-empty line, at most 60 characters.
function Get-CcrShortNote([string]$Text) {
    $t = "$(@("$Text" -split "`r?`n" | Where-Object { $_.Trim() })[0])".Trim()
    if ($t.Length -gt 60) { $t = $t.Substring(0, 59) + [char]0x2026 }
    $t
}

# A reset time as /usage prints it ("Oct 7, 9:59am (Europe/Rome)", "12:19am")
# -> unix seconds. The time is this PC's local time (the zone in parentheses
# is the one Claude Code runs in, i.e. this PC's); the year is the one that
# puts the date in the coming days. $null when it cannot be read.
function ConvertTo-CcrResetEpoch([string]$Text, [long]$Now) {
    $m = [regex]::Match("$Text", '^\s*(?:([A-Za-z]{3})[A-Za-z]*\.?\s+(\d{1,2}),?\s+(?:at\s+)?)?(\d{1,2})(?::(\d{2}))?\s*([ap]m)?\b', 'IgnoreCase')
    if (-not $m.Success) { return $null }
    $nowL = [DateTimeOffset]::FromUnixTimeSeconds($Now).LocalDateTime
    $h = [int]$m.Groups[3].Value
    $mi = if ($m.Groups[4].Success) { [int]$m.Groups[4].Value } else { 0 }
    if ($m.Groups[5].Success) {
        if ($h -lt 1 -or $h -gt 12) { return $null }
        if ($h -eq 12) { $h = 0 }
        if ($m.Groups[5].Value -match '^p') { $h += 12 }
    }
    if ($h -gt 23 -or $mi -gt 59) { return $null }
    try {
        if ($m.Groups[1].Success) {
            $mon = [array]::IndexOf($script:CcrMonths, $m.Groups[1].Value.ToLowerInvariant()) + 1
            if ($mon -lt 1) { return $null }
            $t = [datetime]::new($nowL.Year, $mon, [int]$m.Groups[2].Value, $h, $mi, 0, [DateTimeKind]::Local)
            if ($t -lt $nowL.AddDays(-1)) { $t = $t.AddYears(1) }
        }
        else {
            $t = [datetime]::new($nowL.Year, $nowL.Month, $nowL.Day, $h, $mi, 0, [DateTimeKind]::Local)
            if ($t -lt $nowL.AddMinutes(-1)) { $t = $t.AddDays(1) }
        }
    }
    catch { return $null }
    [DateTimeOffset]::new($t).ToUnixTimeSeconds()
}

# claude -p "/usage" (its result text) -> limits. The lines read:
#   Current session: 8% used · resets Oct 4, 12:20am (Europe/Rome)
#   Current week (all models): 50% used · resets Oct 7, 10am (Europe/Rome)
#   Current week (Fable): 40% used · resets Oct 7, 10am (Europe/Rome)
# An account without subscription limits (an API key, access turned off by
# its organisation) prints none of them.
function ConvertFrom-CcrClaudeLimits([string]$Text, [bool]$IsError, [long]$Now) {
    $wins = [System.Collections.Generic.List[object]]::new()
    if (-not $IsError) {
        foreach ($l in @("$Text" -split "`r?`n")) {
            $m = [regex]::Match($l, '^\s*Current session\s*:\s*(\d+(?:\.\d+)?)\s*%\s*used(?:.*?\bresets\s+(.+?))?\s*$', 'IgnoreCase')
            if ($m.Success) { $name = '5h'; $pct = $m.Groups[1].Value; $rs = $m.Groups[2].Value }
            else {
                $m = [regex]::Match($l, '^\s*Current week\s*\(([^)]*)\)\s*:\s*(\d+(?:\.\d+)?)\s*%\s*used(?:.*?\bresets\s+(.+?))?\s*$', 'IgnoreCase')
                if (-not $m.Success) { continue }
                $n = $m.Groups[1].Value.Trim()
                $name = if ($n -match '^all\s+models$') { 'week' } else { $n -replace '\s+only$', '' }
                $pct = $m.Groups[2].Value; $rs = $m.Groups[3].Value
            }
            $wins.Add([ordered]@{ name = $name; pct = [int][Math]::Floor([double]::Parse($pct, [cultureinfo]::InvariantCulture) + 0.5)
                    reset = $(if ($rs) { ConvertTo-CcrResetEpoch $rs $Now } else { $null }) })
        }
    }
    if ($wins.Count) { return [ordered]@{ ok = $true; note = ''; plan = ''; windows = @($wins) } }
    $note = if ($IsError) { Get-CcrShortNote $Text } else { 'no limits reported' }
    [ordered]@{ ok = $false; note = $(if ($note) { $note } else { 'no answer' }); plan = ''; windows = @() }
}

# codex app-server's reply to account/rateLimits/read (one JSON-RPC line) ->
# limits. A window is named by its length, not its slot: on a plan without
# the 5-hour window (prolite) the week is "primary".
function ConvertFrom-CcrCodexLimits([string]$Json, [long]$Now) {
    $none = { param($n) [ordered]@{ ok = $false; note = $n; plan = ''; windows = @() } }
    if ([string]::IsNullOrWhiteSpace($Json)) { return (& $none 'no answer') }
    try { $j = $Json | ConvertFrom-Json -ErrorAction Stop } catch { return (& $none 'no answer') }
    if ($j.error) { $n = Get-CcrShortNote "$($j.error.message)"; return (& $none $(if ($n) { $n } else { 'no answer' })) }
    $rl = $j.result.rateLimits
    if (-not $rl) { return (& $none 'no limits reported') }
    $all = foreach ($w in @($rl.primary, $rl.secondary)) {
        if (-not $w) { continue }
        $mins = [long]$w.windowDurationMins
        $name = if ($mins -eq 300) { '5h' } elseif ($mins -eq 10080) { 'week' } elseif ($mins -gt 0 -and $mins % 1440 -eq 0) { "$([long]($mins / 1440))d" } else { "$([long][Math]::Floor($mins / 60 + 0.5))h" }
        $pct = [int][Math]::Floor([double]$w.usedPercent + 0.5)
        $reset = if ($w.resetsAt) { [long]$w.resetsAt } else { $null }
        [ordered]@{ name = $name; pct = $pct; reset = $reset }
    }
    $all = @($all)
    $wins = @(@($all | Where-Object { $_.name -eq '5h' }) + @($all | Where-Object { $_.name -eq 'week' }) + @($all | Where-Object { $_.name -notin '5h', 'week' }))
    if (-not $wins.Count) { return (& $none 'no limits reported') }
    [ordered]@{ ok = $true; note = ''; plan = "$($rl.planType)"; windows = $wins }
}

# What one background ask brought back (text / error / fail) -> limits.
function ConvertFrom-CcrLimitsFetch([string]$Tool, [object]$Res, [long]$Now) {
    if (-not $Res -or "$($Res.fail)") {
        $n = if ($Res) { Get-CcrShortNote "$($Res.fail)" } else { '' }
        return [ordered]@{ ok = $false; note = $(if ($n) { $n } else { 'no answer' }); plan = ''; windows = @() }
    }
    if ($Tool -eq 'claude') { ConvertFrom-CcrClaudeLimits "$($Res.text)" ([bool]$Res.error) $Now }
    else { ConvertFrom-CcrCodexLimits "$($Res.text)" $Now }
}

# A reset in the coming hours as 09:59, a later one as Wed 7 09:59.
function Format-CcrResetTime([long]$Epoch, [long]$Now) {
    $t = [DateTimeOffset]::FromUnixTimeSeconds($Epoch).LocalDateTime
    $fmt = if ($Epoch - $Now -lt 20 * 3600) { 'HH:mm' } else { 'ddd d HH:mm' }
    $t.ToString($fmt, [cultureinfo]::InvariantCulture)
}

# The table's limits cell: "5h 9% → 00:19 · week 50% → Wed 7 09:59 · Fable 40%".
# Percentages from 70 yellow, from 90 red; a window whose reset has passed
# reads 0%; at 0% the reset is left out (nothing to wait for - and codex
# gives a window nobody has used a reset of its own making); a per-model week shows its reset only when it differs from the
# week's. Old figures say since when; "…" = an ask is under way.
function Format-CcrLimits([object]$Entry, [long]$Now, [bool]$Pending) {
    $more = if ($Pending) { " `e[2m$([char]0x2026)`e[22m" } else { '' }
    if (-not $Entry) { return $(if ($Pending) { "`e[2mlimits$([char]0x2026)`e[22m" } else { '' }) }
    if (-not $Entry.ok) { return "`e[2m$(if ("$($Entry.note)") { $Entry.note } else { 'no answer' })`e[22m$more" }
    $week = @(@($Entry.windows) | Where-Object { $_.name -eq 'week' })[0]
    $parts = foreach ($w in @($Entry.windows)) {
        $pct = [int]$w.pct
        $reset = $w.reset
        if ($null -ne $reset -and [long]$reset -le $Now) { $pct = 0; $reset = $null }
        if ($pct -eq 0) { $reset = $null }
        $c = if ($pct -ge 90) { "`e[31m" } elseif ($pct -ge 70) { "`e[33m" } else { '' }
        $s = "$($w.name) $c$pct%$(if ($c) { "`e[39m" })"
        $same = $w.name -notin '5h', 'week' -and $week -and $null -ne $week.reset -and $null -ne $reset -and [Math]::Abs([long]$reset - [long]$week.reset) -le 300
        if ($null -ne $reset -and -not $same) { $s += " `e[2m$([char]0x2192) $(Format-CcrResetTime ([long]$reset) $Now)`e[22m" }
        $s
    }
    $out = @($parts) -join " $([char]0x00B7) "
    $at = [long]$Entry.at
    if ($Now - $at -gt $script:CcrLimitsTtl + 60) {
        $out += " `e[2m(as of $([DateTimeOffset]::FromUnixTimeSeconds($at).LocalDateTime.ToString('HH:mm', [cultureinfo]::InvariantCulture)))`e[22m"
    }
    $out + $more
}

# One background ask, run in its own runspace (nothing of this script is
# defined there). Returns @{ text; error; fail }.
$script:CcrLimitsFetch = {
    param([string]$Tool, [string]$Path, [string]$Exe)
    $r = @{ text = ''; error = $false; fail = '' }
    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Exe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $psi.WorkingDirectory = [IO.Path]::GetTempPath()
    $psi.EnvironmentVariables[$(if ($Tool -eq 'claude') { 'CLAUDE_CONFIG_DIR' } else { 'CODEX_HOME' })] = $Path
    $p = $null
    try {
        if ($Tool -eq 'claude') {
            # /usage is a local command: no model call. Haiku only in case it
            # ever reached a model.
            $psi.Arguments = '-p /usage --no-session-persistence --output-format json --model haiku'
            $p = [System.Diagnostics.Process]::Start($psi)
            $p.StandardInput.Close()
            $null = $p.StandardError.ReadToEndAsync()
            $outTask = $p.StandardOutput.ReadToEndAsync()
            if (-not $p.WaitForExit(60000)) { $r.fail = 'no answer in 60 s'; return $r }
            try { $j = $outTask.Result | ConvertFrom-Json -ErrorAction Stop } catch { $r.fail = 'no answer'; return $r }
            $r.text = "$($j.result)"
            $r.error = [bool]$j.is_error
        }
        else {
            $psi.Arguments = 'app-server'
            $p = [System.Diagnostics.Process]::Start($psi)
            $null = $p.StandardError.ReadToEndAsync()
            $in = $p.StandardInput
            $in.WriteLine('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"ccr","version":"1"}}}')
            $in.WriteLine('{"jsonrpc":"2.0","method":"initialized"}')
            $in.WriteLine('{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read","params":null}')
            $in.Flush()
            $deadline = [DateTime]::UtcNow.AddSeconds(30)
            while ($true) {
                $task = $p.StandardOutput.ReadLineAsync()
                $left = [int]($deadline - [DateTime]::UtcNow).TotalMilliseconds
                if ($left -le 0 -or -not $task.Wait($left)) { $r.fail = 'no answer in 30 s'; break }
                $line = $task.Result
                if ($null -eq $line) { $r.fail = 'codex app-server ended'; break }
                if ($line -match '"id"\s*:\s*2\b') { $r.text = $line; break }
            }
            try { $in.Close() } catch { }
        }
    }
    catch { $r.fail = "$_" }
    finally {
        if ($p -and -not $p.HasExited -and -not $p.WaitForExit(3000)) {
            try { $p.Kill($true) } catch { try { $p.Kill() } catch { } }
        }
    }
    $r
}

# Interactive multi-select over the merged session list. Returns the chosen
# sessions, or @() on cancel. Runs in the alternate screen buffer.
function Select-CcrSession {
    param(
        [Parameter(Mandatory)][object[]]$Sessions,
        [string]$InitialFilter = '',
        # Set when no backend can open extra terminal surfaces here (not
        # Windows Terminal, not inside tmux): marking a second session then
        # shows a live warning that only the first will open.
        [switch]$NoMultiOpen,
        # Config dirs (accounts) in play per tool; more than one for either
        # tool adds an account column and an account step to Ctrl+N.
        [object[]]$ClaudeRoots = @(),
        [object[]]$CodexRoots = @(),
        # Every configured account, for the Ctrl+A page: -Root narrows the
        # listing (the lists above) but account management must still see
        # all of them, or the page shows one row and refuses Del/S/X on it.
        [object[]]$AllClaudeRoots = $null,
        [object[]]$AllCodexRoots = $null,
        # Window of the token-usage column (Ctrl+K) and details (Ctrl+J).
        [int]$UsageHours = 5,
        # Start with the usage column on (-Usage / ccr.json usageColumn).
        [switch]$Usage
    )
    if ($null -eq $AllClaudeRoots) { $AllClaudeRoots = $ClaudeRoots }
    if ($null -eq $AllCodexRoots) { $AllCodexRoots = $CodexRoots }
    $multiRoot = ($ClaudeRoots.Count -gt 1) -or ($CodexRoots.Count -gt 1)
    $defLabel = @{ claude = "$(@($ClaudeRoots | Where-Object Default)[0].Label)"; codex = "$(@($CodexRoots | Where-Object Default)[0].Label)" }
    # Account column: every row names its account, the default one in
    # parentheses. v0.87 left the default blank; Luca wants to see it (v0.95).
    $rootW = if ($multiRoot) {
        [int][Math]::Min(14, [int](@($ClaudeRoots) + @($CodexRoots) | ForEach-Object { (Format-CcrAcctLabel "$($_.Label)" $_.Default).Length } | Measure-Object -Maximum).Maximum)
    }
    else { 0 }

    if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) {
        Write-Error 'ccr: needs an interactive console.'
        return $null
    }

    $sel = [System.Collections.Generic.HashSet[string]]::new()
    # Account mode = multi-account is on (several dirs for a tool): Space
    # cycles the account the row will be opened under - its own first (a
    # plain open, green dot), then the others (a digit in the tool's colour
    # = re-homed first), then none. The legend numbers one entry per tool
    # and account - claude first, then codex, in config order - so a row
    # only ever cycles through its own tool's numbers. Persistent: it is
    # the config, not a toggle.
    $acct = @{}
    $acctMode = $multiRoot
    $entries = @()
    $n = 0
    foreach ($t in 'claude', 'codex') {
        foreach ($r in @(@(if ($t -eq 'claude') { $ClaudeRoots } else { $CodexRoots }) | Where-Object { $_.Label })) {
            $n++
            $entries += [pscustomobject]@{ N = $n; Tool = $t; Label = $r.Label; Path = $r.Path; Default = $r.Default; Local = [bool]$r.Local; Dir = ''; Who = '' }
        }
    }
    $acctIdent = @{}   # "tool|label" -> who is logged in there; filled by the account page
    $acctQuick = @{}   # "tool|label" -> email from the dir's own files; filled by the legend
    # One-run banner after an auto-update (set by Invoke-CcrAutoUpdate in the
    # run that installed it; cleared here so tabs ccr opens do not inherit it).
    $updNote = "$env:CCR_UPDATED_FROM"
    if ($updNote) { Remove-Item Env:CCR_UPDATED_FROM -ErrorAction SilentlyContinue }
    # Token usage (Ctrl+K toggles the column, Ctrl+J opens the details):
    # computed on demand and cached for the picker's lifetime.
    $usageOn = [bool]$Usage
    $usageSince = [datetime]::UtcNow.AddHours(-$UsageHours)
    $usageOf = @{}   # "tool|id" -> usage object or $null (no turn in the window)
    function Get-CcrUsageCached([object]$s) {
        $k = "$($s.Tool)|$($s.SessionId)"
        if (-not $usageOf.ContainsKey($k)) { $usageOf[$k] = Get-CcrSessionUsage -Session $s -SinceUtc $usageSince }
        $usageOf[$k]
    }
    if ($usageOn) {
        # Column on from the start: read the window before the first frame.
        Write-Host "ccr: reading token usage of the last $UsageHours h..." -ForegroundColor Yellow
        foreach ($s in $Sessions) { $null = Get-CcrUsageCached $s }
    }
    # Account limits (the table above the list): the last answers, cached
    # per account; the stale accounts are asked in the background, and an
    # answer redraws the table. Ctrl+L asks every account again.
    $limitsOn = Test-CcrLimitsOn
    $limits = if ($limitsOn) { Get-CcrLimitsCache } else { @{} }
    $limitsJobs = [System.Collections.Generic.List[object]]::new()
    function Start-CcrLimitsRefresh([bool]$Force) {
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        foreach ($t in 'claude', 'codex') {
            foreach ($r in @(if ($t -eq 'claude') { $ClaudeRoots } else { $CodexRoots })) {
                $key = "$t|$($r.Path)"
                if (@($limitsJobs | Where-Object { $_.Key -eq $key }).Count) { continue }
                $old = $limits[$key]
                if (-not $Force -and $old -and ($now - [Math]::Max([long]$old.at, [long]$old.tried)) -lt $script:CcrLimitsTtl) { continue }
                if ($r.Local -or -not (Test-Path -LiteralPath $r.Path)) { continue }   # a local account (Ollama) has no limits
                $exe = "$(@(Get-Command $t -CommandType Application -ErrorAction SilentlyContinue)[0].Source)"
                if (-not $exe) { continue }
                $ps = [powershell]::Create()
                [void]$ps.AddScript($script:CcrLimitsFetch.ToString()).AddArgument($t).AddArgument($r.Path).AddArgument($exe)
                $limitsJobs.Add([pscustomobject]@{ Key = $key; Tool = $t; PS = $ps; Handle = $ps.BeginInvoke() })
            }
        }
    }
    # The answers that came in since the last call; $true when there was one.
    function Receive-CcrLimits {
        $got = $false
        foreach ($j in @($limitsJobs)) {
            if (-not $j.Handle.IsCompleted) { continue }
            [void]$limitsJobs.Remove($j)
            $res = $null
            try { $res = @($j.PS.EndInvoke($j.Handle))[0]; if ($null -ne $res) { $res = $res.PSObject.BaseObject } } catch { }
            $j.PS.Dispose()
            $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            $e = ConvertFrom-CcrLimitsFetch $j.Tool $res $now
            $old = $limits[$j.Key]
            if ($e.ok -or -not ($old -and $old.ok)) { $e.at = $now; $limits[$j.Key] = $e }
            else { $old.tried = $now; $old.error = $e.note }   # keep the last good figures
            Save-CcrLimitsEntry $j.Key $limits[$j.Key]
            $got = $true
        }
        $got
    }
    if ($limitsOn) { Start-CcrLimitsRefresh $false }
    # The table above the list: one line per tool and account - the tool
    # (once per group), in multi-account mode the number Tab cycles
    # through and the label, the dir, who is logged in there (from the dir's
    # own files, see Get-CcrQuickIdentity) and how far it is into its usage
    # limits. Dirs go first, then the emails, when the lines would not fit.
    function Get-CcrAccountTable([int]$Width) {
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $rows = @(foreach ($t in 'claude', 'codex') {
                foreach ($r in @(if ($t -eq 'claude') { $ClaudeRoots } else { $CodexRoots })) {
                    $qk = "$t|$($r.Label)"
                    if (-not $acctQuick.ContainsKey($qk)) { $acctQuick[$qk] = Get-CcrWhoAt $t $r.Path }
                    $en = if ($acctMode -and $r.Label) { @($entries | Where-Object { $_.Tool -eq $t -and $_.Label -eq $r.Label })[0] } else { $null }
                    if ($en) { $en.Who = $acctQuick[$qk]; $en.Dir = Format-CcrCwd $r.Path 28 }
                    $key = "$t|$($r.Path)"
                    [pscustomobject]@{
                        Tool  = $t
                        N     = $(if ($en) { "$($en.N)" } else { '' })
                        Label = $(if ($acctMode -and $r.Label) { Format-CcrAcctLabel $r.Label $r.Default } else { '' })
                        Dir   = (Format-CcrCwd $r.Path 28)
                        Who   = "$($acctQuick[$qk])"
                        Lim   = $(if ($limitsOn -and -not $r.Local) { Format-CcrLimits $limits[$key] $now ([bool]@($limitsJobs | Where-Object { $_.Key -eq $key }).Count) } else { '' })
                    }
                }
            })
        $nW = [int]($rows | ForEach-Object { $_.N.Length } | Measure-Object -Maximum).Maximum
        $lblW = [int]($rows | ForEach-Object { $_.Label.Length } | Measure-Object -Maximum).Maximum
        $dirW = [int]($rows | ForEach-Object { $_.Dir.Length } | Measure-Object -Maximum).Maximum
        $whoW = [int]($rows | ForEach-Object { $_.Who.Length } | Measure-Object -Maximum).Maximum
        $limW = [int]($rows | ForEach-Object { ($_.Lim -replace "`e\[[0-9;]*m", '').Length } | Measure-Object -Maximum).Maximum
        $base = 2 + 6 + $(if ($acctMode) { 2 + $nW + 1 + $lblW } else { 0 })
        $limPart = if ($limW) { 2 + $limW } else { 0 }
        $withDirs = ($base + 2 + $dirW + 2 + $whoW + $limPart) -le $Width - 1
        $withWho = $withDirs -or (($base + 2 + $whoW + $limPart) -le $Width - 1)
        $out = [System.Collections.Generic.List[string]]::new()
        $prevTool = ''
        foreach ($r in $rows) {
            $tc = Get-CcrToolColor $r.Tool
            $toolTxt = if ($r.Tool -ne $prevTool) { $r.Tool.PadRight(6) } else { ' ' * 6 }
            $prevTool = $r.Tool
            $line = "  $tc$toolTxt`e[39m"
            if ($acctMode) { $line += "  $tc`e[1m$($r.N.PadLeft($nW))`e[22;39m `e[35m$($r.Label.PadRight($lblW))`e[39m" }
            if ($withDirs) { $line += "  $($r.Dir.PadRight($dirW))" }
            if ($withWho) { $line += "  `e[2m$($r.Who.PadRight($whoW))`e[22m" }
            if ($r.Lim) { $line += "  $($r.Lim)" }
            $out.Add($line)
        }
        # one line per element: the caller collects them with @()
        $out.ToArray()
    }
    # The rows Enter and Shift+Enter open: the marked ones, each carrying
    # the account it opens under (TargetRoot; $null = as is), or else the
    # highlighted row.
    function Get-CcrPickerSelection {
        $marked = @()
        foreach ($s in $Sessions) {
            $key = "$($s.Tool)|$($s.SessionId)"
            if ($acct.ContainsKey($key)) { $s | Add-Member -NotePropertyName TargetRoot -NotePropertyValue $acct[$key] -Force; $marked += $s }
            elseif ($sel.Contains($key)) { $s | Add-Member -NotePropertyName TargetRoot -NotePropertyValue $null -Force; $marked += $s }
        }
        if ($marked.Count -gt 0) { return $marked }
        if ($view.Count -gt 0) {
            $row = $view[$cursor]
            $row | Add-Member -NotePropertyName TargetRoot -NotePropertyValue $null -Force
            return $row
        }
    }
    # Ctrl+F, and [f] on the already-open page: the window of a running
    # conversation to the front, its tab selected, blinking.
    function Find-CcrPickerWindow([object]$s) {
        if ($s.RunningOn) { Show-CcrNotice "ccr: '$($s.Title)' is open on $($s.RunningOn) - its window is there." '33' }
        elseif (-not $s.Running) { Show-CcrNotice "ccr: '$($s.Title)' is not running - there is no window to find." '33' }
        elseif ($s.RunKind -eq 'bg') { Show-CcrNotice "ccr: '$($s.Title)' is a background session - it has no window." '33' }
        elseif ($WhatIfPreference) { Show-CcrNotice "WhatIf: would bring the window of '$($s.Title)' (pid $($s.ProcessId)) to the front." '33' }
        else {
            [Console]::Write("`e[H`e[33mccr: looking for the window of '$($s.Title)'...`e[39m`e[K")
            $why = Show-CcrSessionWindow -Session $s
            if ($why) { Show-CcrNotice $why '33' }
        }
    }
    # Before Enter / Shift+Enter open rows that are already open (here or on
    # another PC): $true = open them all.
    function Confirm-CcrPickerOpen([object[]]$rows) {
        $open = @($rows | Where-Object { $_.Running -or $_.RunningOn })
        if (-not $open.Count) { return $true }
        $ans = Show-CcrOpenConfirm -Sessions $open
        if ($ans -eq 'find') { Find-CcrPickerWindow $open[0] }
        $ans -eq 'open'
    }
    # A local account (Ollama only) gives and takes no conversation: its rows
    # cycle through their own account only, and no other row goes there.
    function Get-CcrAcctAvail([object]$row) {
        @($entries | Where-Object { $_.Tool -eq $row.Tool -and [bool]$_.Local -eq [bool]$row.Local } | ForEach-Object { $_.Label })
    }
    function Get-CcrAcctNumber([string]$tool, [string]$label) {
        $e = @($entries | Where-Object { $_.Tool -eq $tool -and $_.Label -eq $label })
        if ($e.Count) { "$($e[0].N)" } else { '?' }
    }
    $filter = $InitialFilter
    $cursor = 0
    $top = 0
    $prevCtrlC = [Console]::TreatControlCAsInput
    [Console]::TreatControlCAsInput = $true
    $rawMode = Enter-CcrRawKeys   # Ctrl+S reaches ReadKey (v0.106)
    # Legacy codepages (e.g. 850/1252 on Italian Windows) have no glyph for the
    # marks/arrows and render "?" - write UTF-8 for the picker's lifetime.
    $prevEnc = [Console]::OutputEncoding
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    [Console]::Write("`e[?1049h`e[?25l")
    try {
        while ($true) {
            # --- refilter (recomputed every pass; cheap at <= 500 rows) ---
            # Every word of the filter must match somewhere (fzf's rule in ccr.py).
            $words = @("$filter" -split '\s+' | Where-Object { $_ })
            $view = if ($words.Count) {
                @($Sessions | Where-Object {
                        $hay = "$($_.Tool) $($_.Root) $($_.Title) $($_.Cwd)$(if ($_.Cleared) { ' cleared' })$(if ($_.Archived) { ' archived' })$(if ($_.Running) { ' run' })$(if ($_.Running -and $_.RunKind -eq 'bg') { ' bg' })$(if ($_.RunningOn) { " elsewhere @$($_.RunningOn)" })"
                        -not @($words | Where-Object { $hay.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -lt 0 }).Count
                    })
            }
            else { $Sessions }

            # --- layout ---
            $w = [Console]::WindowWidth
            $h = [Console]::WindowHeight
            # The key legend wraps onto as many lines as the window needs.
            # The essentials; every other key is in the guide (Ctrl+G or F1).
            $hint = "$([char]0x2191)$([char]0x2193) move $([char]0x00B7) Tab $(if ($acctMode) { 'mark/account' } else { 'mark' }) $([char]0x00B7) Enter open $([char]0x00B7) Ctrl+N new $([char]0x00B7) Ctrl+S settings $([char]0x00B7) Ctrl+G/F1 guide: all the keys $([char]0x00B7) Esc cancel $([char]0x00B7) type to filter $([char]0x00B7) v$script:CcrVersion"
            $hintLines = @(Split-CcrHint $hint ($w - 1))
            $tableLines = @(Get-CcrAccountTable $w)
            $viewH = [Math]::Max(1, $h - 1 - $hintLines.Count - $tableLines.Count - $(if ($updNote) { 1 } else { 0 }))
            if ($cursor -gt $view.Count - 1) { $cursor = [Math]::Max(0, $view.Count - 1) }
            if ($cursor -lt $top) { $top = $cursor }
            elseif ($cursor -ge $top + $viewH) { $top = $cursor - $viewH + 1 }
            if ($top -gt [Math]::Max(0, $view.Count - $viewH)) { $top = [Math]::Max(0, $view.Count - $viewH) }

            # row = status(1) sp tool(6) sp [account(rootW) sp] age(6) [sp usage(6) sp share(6)] 2sp title 2sp cwd
            $cwdW = [Math]::Min(45, [Math]::Max(12, [int]($w * 0.4)))
            $titleW = $w - 21 - $cwdW - $(if ($multiRoot -and $rootW) { $rootW + 1 } else { 0 }) - $(if ($usageOn) { 14 } else { 0 })
            # The window's tokens across the listed sessions, for the share.
            $usageSum = if ($usageOn) { [long](($usageOf.Values | Where-Object { $_ } | ForEach-Object { $_.Total } | Measure-Object -Sum).Sum) } else { 0L }
            if ($titleW -lt 10) { $cwdW = [Math]::Max(8, $cwdW + $titleW - 10); $titleW = [Math]::Max(1, $w - 23 - $cwdW) }

            # --- render one full frame ---
            $sb = [System.Text.StringBuilder]::new()
            [void]$sb.Append("`e[H")
            if ($updNote) {
                $uFrom, $uTo = $updNote -split '>', 2
                [void]$sb.Append("`e[1;32mccr updated v$uFrom -> v$uTo`e[22;39m`e[K`n")
            }
            $counts = "$($view.Count)/$($Sessions.Count)"
            $nMove = 0; $nSame = 0
            foreach ($s in $Sessions) { $k2 = "$($s.Tool)|$($s.SessionId)"; if ($acct.ContainsKey($k2)) { if ($acct[$k2] -eq "$($s.Root)") { $nSame++ } else { $nMove++ } } }
            if ($sel.Count + $nSame) { $counts += " $([char]0x00B7) $($sel.Count + $nSame) marked" }
            if ($nMove) { $counts += " $([char]0x00B7) $nMove re-homed" }
            if ($NoMultiOpen -and ($sel.Count + $acct.Count) -gt 1) { $counts += " ! only the first will open (no tmux)" }
            $hdr = "filter> $filter"
            $pad = $w - 1 - $hdr.Length - $counts.Length - 2
            if ($pad -lt 1) { $pad = 1 }
            $line1 = $hdr + (' ' * $pad) + $counts
            if ($line1.Length -gt $w - 1) { $line1 = $line1.Substring(0, $w - 1) }
            [void]$sb.Append($line1).Append("`e[K`n")
            foreach ($tl in $tableLines) { [void]$sb.Append($tl).Append("`e[K`n") }
            [void]$sb.Append("`e[2m").Append($hintLines -join "`e[K`n").Append("`e[22m`e[K")

            # One cell of a row: cut with an ellipsis ($scroll = -1), or - on
            # the highlighted row, while the picker waits for a key - rotated
            # through its column one character per tick (marquee) when the
            # text is longer than the column. Always padded to $width.
            function Get-CcrCell([string]$text, [int]$width, [int]$scroll) {
                if ($width -lt 1) { return '' }
                if ($text.Length -le $width) { return $text.PadRight($width) }
                if ($scroll -lt 0) { return $text.Substring(0, [Math]::Max(0, $width - 1)) + [char]0x2026 }
                $loop = $text + '   '
                ($loop + $loop).Substring($scroll % $loop.Length, $width)
            }
            function Test-CcrRowOverflow([object]$s) {
                $room = $titleW - $(if ($titleW -ge 20) { $(if ($s.Cleared) { 10 } else { 0 }) + $(if ($s.Archived) { 11 } else { 0 }) } else { 0 })
                ($s.Title.Length -gt $room) -or ((Format-CcrCwd $s.Cwd 100000).Length -gt $cwdW)
            }
            function Format-CcrPickerRow([object]$s, [int]$scroll) {
                $key = "$($s.Tool)|$($s.SessionId)"
                # Green dot = marked for opening. Running sessions show a
                # red "run" in the age column (informational only).
                # Green dot = open as is; a digit in the tool's colour = open
                # under legend entry N (moving the conversation there first).
                $mark = if ($acct.ContainsKey($key) -and $acct[$key] -ne "$($s.Root)") { "$(Get-CcrToolColor $s.Tool)`e[1m$(Get-CcrAcctNumber $s.Tool $acct[$key])`e[22;39m" }
                elseif ($acct.ContainsKey($key) -or $sel.Contains($key)) { "`e[32m$([char]0x25CF)`e[39m" }
                else { ' ' }
                $toolColor = Get-CcrToolColor $s.Tool
                # Age column: red "run" = running here ("bg" = a claude
                # background session), yellow "@host" = open on another PC.
                $age = if ($s.Running) { "`e[31m" + $(if ($s.RunKind -eq 'bg') { 'bg' } else { 'run' }).PadLeft(6) + "`e[39m" }
                elseif ($s.RunningOn) { $h = "@$($s.RunningOn)"; "`e[33m" + $h.Substring(0, [Math]::Min(6, $h.Length)).PadLeft(6) + "`e[39m" }
                else { (Format-CcrAge $s.LastActivity).PadLeft(6) }
                # Usage column (Ctrl+K): total tokens in the window and, in
                # parentheses, the session's share of the window's tokens
                # across the listed sessions; blank when it had no turn in it.
                $usageTxt = if ($usageOn) {
                    $uu = $usageOf["$($s.Tool)|$($s.SessionId)"]
                    if ($uu) { " `e[33m$((Format-CcrTokens $uu.Total).PadLeft(6)) $((Format-CcrShare $uu.Total $usageSum).PadLeft(6))`e[39m" } else { ' ' * 14 }
                }
                else { '' }
                # "(cleared)" in yellow after the title when a /clear replaced
                # this conversation, "(archived)" dimmed for a codex one that
                # `codex archive` put away (opening it unarchives it); the
                # title is shortened to make room.
                $suffix = ''; $suffixTxt = ''
                if ($titleW -ge 20) {
                    if ($s.Cleared) { $suffix += ' (cleared)'; $suffixTxt += " `e[33m(cleared)`e[39m" }
                    if ($s.Archived) { $suffix += ' (archived)'; $suffixTxt += " `e[2m(archived)`e[22m" }
                }
                $titleTxt = Get-CcrCell $s.Title ($titleW - $suffix.Length) $scroll
                if ($suffix) { $titleTxt += $suffixTxt }
                # Static: the "…\last\two" shortening; rotating: the whole path.
                $cwdTxt = if ($scroll -ge 0) { Get-CcrCell (Format-CcrCwd $s.Cwd 100000) $cwdW $scroll } else { (Format-CcrCwd $s.Cwd $cwdW).PadRight($cwdW) }
                # Account column (multi-root only): the account whose dir the
                # session lives in, "(default)" for the default one.
                $rootTxt = if ($multiRoot -and $rootW) {
                    $lbl = Format-CcrAcctLabel "$($s.Root)" ("$($s.Root)" -eq $defLabel[$s.Tool]); if ($lbl.Length -gt $rootW) { $lbl = $lbl.Substring(0, $rootW) }
                    "`e[35m $($lbl.PadRight($rootW))`e[39m"
                }
                else { '' }
                "$mark $toolColor$($s.Tool.PadRight(6))`e[39m$rootTxt$age$usageTxt  $titleTxt  `e[2m$cwdTxt`e[22m"
            }

            if ($view.Count -eq 0) {
                [void]$sb.Append("`n`e[2m  (no matches)`e[22m`e[K")
            }
            else {
                $end = [Math]::Min($top + $viewH, $view.Count)
                for ($i = $top; $i -lt $end; $i++) {
                    $row = Format-CcrPickerRow $view[$i] -1
                    if ($i -eq $cursor) { $row = "`e[7m$row`e[27m" }
                    [void]$sb.Append("`n").Append($row).Append("`e[K")
                }
            }
            [void]$sb.Append("`e[J")
            [Console]::Write($sb.ToString())

            # --- marquee on the highlighted row while waiting for a key ---
            # A title or path cut to fit starts rotating through its column
            # after a short pause, one character every 150 ms; the first key
            # stops it and is handled as usual. An answer about the account
            # limits redraws the whole frame (the table above the list).
            $redraw = $false
            if ($view.Count -gt 0 -and (Test-CcrRowOverflow $view[$cursor])) {
                $headerLines = 1 + $hintLines.Count + $(if ($updNote) { 1 } else { 0 }) + $tableLines.Count
                $rowLine = $headerLines + 1 + ($cursor - $top)
                $tick = 0
                while (-not [Console]::KeyAvailable) {
                    Start-Sleep -Milliseconds 150
                    if ($limitsJobs.Count -and (Receive-CcrLimits)) { $redraw = $true; break }
                    $tick++
                    if ($tick -lt 4) { continue }
                    [Console]::Write("`e[$rowLine;1H`e[7m$(Format-CcrPickerRow $view[$cursor] ($tick - 4))`e[27m`e[K")
                }
            }

            elseif ($limitsJobs.Count) {
                while (-not [Console]::KeyAvailable) {
                    Start-Sleep -Milliseconds 100
                    if (Receive-CcrLimits) { $redraw = $true; break }
                }
            }
            if ($redraw) { continue }

            # --- input ---
            $k = [Console]::ReadKey($true)
            if ($k.Key -eq [ConsoleKey]::C -and ($k.Modifiers -band [ConsoleModifiers]::Control)) { return $null }
            $ctrl = [bool]($k.Modifiers -band [ConsoleModifiers]::Control)
            # Shift+Enter: the same rows as Enter, resumed with a model and an
            # effort picked on a page (one section per tool in the
            # selection). Ctrl+E does the same - it is the key of ccr.py,
            # whose fzf picker cannot tell Shift+Enter from Enter.
            if (($k.Key -eq [ConsoleKey]::Enter -and ($k.Modifiers -band [ConsoleModifiers]::Shift)) -or ($ctrl -and $k.Key -eq [ConsoleKey]::E)) {
                $toOpen = @(Get-CcrPickerSelection)
                if ($toOpen.Count -eq 0) { continue }
                if (-not (Confirm-CcrPickerOpen $toOpen)) { continue }
                $opts = Show-CcrLaunchOptions -Sessions $toOpen -ClaudeRoots $AllClaudeRoots -CodexRoots $AllCodexRoots
                if ($null -eq $opts) { continue }
                foreach ($s in $toOpen) { $lk = Get-CcrLaunchKey $s; Set-CcrLaunchOption $s $opts[$lk].Model $opts[$lk].Effort }
                return $toOpen
            }
            # Ctrl+I (or Ctrl+T): install or update claude / codex. Ctrl+T is
            # the key of ccr.py, whose fzf picker sees Ctrl+I as Tab.
            if ($ctrl -and $k.Key -in [ConsoleKey]::I, [ConsoleKey]::T) {
                $inst = Show-CcrInstallPage
                if ($null -eq $inst) { continue }
                # The installer draws on the main screen and may ask questions.
                [Console]::Write("`e[?25h`e[?1049l")
                [Console]::TreatControlCAsInput = $prevCtrlC
                Exit-CcrRawKeys $rawMode; $rawMode = $null
                try { $null = Invoke-CcrInstall -Tool $inst.Tool -WhatIf:$WhatIfPreference }
                catch { Write-Warning "ccr: installing $($inst.Tool) failed: $_" }
                Write-Host ''
                Write-Host 'ccr: press any key to go back to the picker' -ForegroundColor DarkGray
                [void][Console]::ReadKey($true)
                return [pscustomobject]@{ Restart = $true; Filter = $filter }
            }
            # Ctrl+S: the settings page (v0.104): the debug log, the judges.
            if ($ctrl -and $k.Key -eq [ConsoleKey]::S) {
                Show-CcrSettingsPage
                continue
            }
            # Ctrl+A: the account page (the same key as the fzf picker of
            # ccr.py, where Ctrl+M is indistinguishable from Enter).
            if ($ctrl -and $k.Key -eq [ConsoleKey]::A) {
                $act = Show-CcrAccountPage -ClaudeRoots $AllClaudeRoots -CodexRoots $AllCodexRoots -Identity $acctIdent
                if ($null -eq $act) { continue }
                # add / remove / disable: leave the alt buffer (login flows and
                # progress draw on the main screen), do it, then restart the
                # picker so the listing reflects the new ccr.json.
                [Console]::Write("`e[?25h`e[?1049l")
                [Console]::TreatControlCAsInput = $prevCtrlC
                Exit-CcrRawKeys $rawMode; $rawMode = $null
                try {
                    if ($WhatIfPreference) {
                        Write-Host "WhatIf: would $($act.Action) $(if ($act.Label) { "$($act.Tool) account '$($act.Label)'" } else { 'multi-account mode' })$(if ($act.CopySettings) { ' (copying the default account settings)' })." -ForegroundColor Yellow
                    }
                    else {
                        Write-CcrLog account $act.Action @{ tool = "$($act.Tool)"; label = "$($act.Label)" }
                        switch ($act.Action) {
                            'add' { Add-CcrAccount -Label $act.Label -Tool $act.Tool -CopySettings:([bool]$act.CopySettings) }
                            'settings' { Copy-CcrSettings $act.Tool $act.From $act.To }
                            'login' { Add-CcrAccount -Label $act.Label -Tool $act.Tool }
                            'relogin' { Reset-CcrLogin -Label $act.Label -Tool $act.Tool }
                            'add-local' { Add-CcrLocalAccount -Label $act.Label -Tool $act.Tool -Url "$($act.Url)" }
                            'remove' { Remove-CcrAccount -Label $act.Label -Tool $act.Tool }
                            'disable' { Disable-CcrMultiAccount }
                        }
                    }
                }
                catch { Write-CcrLog account failed @{ action = $act.Action; tool = "$($act.Tool)"; label = "$($act.Label)" } -Err $_; Write-Warning "ccr: $($act.Action) failed: $_" }
                Write-Host ''
                Write-Host 'ccr: press any key to go back to the picker' -ForegroundColor DarkGray
                [void][Console]::ReadKey($true)
                return [pscustomobject]@{ Restart = $true; Filter = $filter }
            }
            if ($k.Key -eq [ConsoleKey]::X -and $ctrl) {
                # Ctrl+X: close the running conversation of the highlighted row
                # (a stray background session, a forgotten tab). Kept on disk.
                if ($view.Count -gt 0) {
                    $s = $view[$cursor]
                    if ($s.RunningOn) { Show-CcrNotice "ccr: '$($s.Title)' is open on $($s.RunningOn) - close it there." '33' }
                    elseif (-not $s.Running) { Show-CcrNotice "ccr: '$($s.Title)' is not running - nothing to close." '33' }
                    elseif (Show-CcrCloseConfirm -Session $s) {
                        if ($WhatIfPreference) { Show-CcrNotice "WhatIf: would close '$($s.Title)' (pid $($s.ProcessId))." '33' }
                        else {
                            [Console]::Write("`e[H`e[33mccr: closing '$($s.Title)'...`e[39m`e[K")
                            Write-CcrLog picker close -Session $s -Data @{ proc = $s.ProcessId; kind = "$($s.RunKind)" }
                            if (Stop-CcrSession -Session $s) { $s.Running = $false; $s.ProcessId = $null; $s.RunKind = '' }
                            else { Show-CcrNotice "ccr: could not close '$($s.Title)' (pid $($s.ProcessId))." }
                        }
                    }
                }
                continue
            }
            # Ctrl+F: find the window of the running conversation of the
            # highlighted row - to the front, its tab selected, blinking.
            if ($k.Key -eq [ConsoleKey]::F -and $ctrl) {
                if ($view.Count -gt 0) { Find-CcrPickerWindow $view[$cursor] }
                continue
            }
            # Ctrl+Y: a copy of the highlighted conversation under a name asked
            # here, opened like Enter; from there it goes on on its own. The
            # original stays as it is and may be open right now: no question.
            if ($k.Key -eq [ConsoleKey]::Y -and $ctrl) {
                if ($view.Count -gt 0 -and $view[$cursor].Tool -eq 'agy') {
                    Show-CcrNotice "ccr: agy makes a copy only from inside the conversation - /fork there" '33'
                }
                elseif ($view.Count -gt 0) {
                    $s = $view[$cursor]
                    $dflt = "$($s.Title) (copy)"
                    $name = Read-CcrInput -Prompt 'name of the copy> ' `
                        -Hint "a copy of $($s.Tool) $([char]0x00B7) '$($s.Title)' $([char]0x00B7) Enter confirm (empty = '$dflt') $([char]0x00B7) Esc back"
                    if ($null -ne $name) {
                        $name = $name.Trim()
                        if (-not $name) { $name = $dflt }
                        Set-CcrLaunchOption $s '' ''
                        $s | Add-Member -NotePropertyName TargetRoot -NotePropertyValue $null -Force
                        $s | Add-Member -NotePropertyName ForkName -NotePropertyValue $name -Force
                        return $s
                    }
                }
                continue
            }
            # Ctrl+G: the guide - every key, the signs on a row, the table on top.
            # F1 too: on a Mac, Grammarly's AI Chat takes Ctrl+G system-wide.
            if (($k.Key -eq [ConsoleKey]::G -and $ctrl) -or $k.Key -eq [ConsoleKey]::F1) {
                Show-CcrPickerGuide $acctMode $limitsOn
                continue
            }
            # Ctrl+L: ask every account for its usage limits again.
            if ($k.Key -eq [ConsoleKey]::L -and $ctrl) {
                if ($limitsOn) { Start-CcrLimitsRefresh $true }
                continue
            }
            # F5: read the conversations again (v0.102) - a picker left open
            # in a tab does not see the ones started or changed since. The
            # caller lists from the top, as after Ctrl+A; the filter stays.
            if ($k.Key -eq [ConsoleKey]::F5) {
                return [pscustomobject]@{ Restart = $true; Filter = $filter }
            }
            if ($k.Key -eq [ConsoleKey]::K -and $ctrl) {
                # Ctrl+K: the usage column on/off. Turning it on reads the
                # transcripts written inside the window (once per picker).
                $usageOn = -not $usageOn
                if ($usageOn) {
                    $todo = @($Sessions | Where-Object { -not $usageOf.ContainsKey("$($_.Tool)|$($_.SessionId)") })
                    if ($todo.Count) {
                        [Console]::Write("`e[H`e[33mccr: reading token usage of the last $UsageHours h...`e[39m`e[K")
                        foreach ($s in $todo) { $null = Get-CcrUsageCached $s }
                    }
                }
                continue
            }
            if ($k.Key -eq [ConsoleKey]::J -and $ctrl) {
                # Ctrl+J: the usage details of the highlighted row, plus the
                # window split session by session (every listed session).
                if ($view.Count -gt 0) {
                    $s = $view[$cursor]
                    [Console]::Write("`e[H`e[33mccr: reading token usage of the last $UsageHours h...`e[39m`e[K")
                    $all = @(foreach ($x in $Sessions) { $ux = Get-CcrUsageCached $x; if ($ux) { @{ Session = $x; Usage = $ux } } })
                    Show-CcrUsagePage -Session $s -Usage (Get-CcrUsageCached $s) -Hours $UsageHours -SinceUtc $usageSince -All $all
                }
                continue
            }
            if ($k.Key -eq [ConsoleKey]::N -and $ctrl) {
                # Ctrl+N: pick a folder (and tool, and account) for a brand-new conversation.
                $newPick = Select-CcrPath -Sessions $Sessions -ClaudeRoots $ClaudeRoots -CodexRoots $CodexRoots -PanelClaudeRoots $AllClaudeRoots -PanelCodexRoots $AllCodexRoots
                if ($newPick) { return [pscustomobject]@{ NewSessionPath = $newPick.Path; NewSessionTool = $newPick.Tool; NewSessionName = $newPick.Name; NewSessionRoot = $newPick.Root; NewSessionPanel = $newPick.Panel; NewSessionQuestion = $newPick.Question; NewSessionModel = $newPick.Model } }
                continue
            }
            if ($k.Key -eq [ConsoleKey]::P -and $ctrl) {
                # Ctrl+P: a panel - the question first, then the folder, then the agents.
                $newPick = Select-CcrPanel -Sessions $Sessions -ClaudeRoots $AllClaudeRoots -CodexRoots $AllCodexRoots
                if ($newPick) { return [pscustomobject]@{ NewSessionPath = $newPick.Path; NewSessionTool = 'panel'; NewSessionName = ''; NewSessionRoot = $null; NewSessionPanel = $newPick.Panel; NewSessionQuestion = $newPick.Question; NewSessionResume = $newPick.Resume; NewSessionMessage = $newPick.Message } }
                continue
            }
            # Ctrl+D deletes like Del, for keyboards without a Del key (every
            # terminal sends it; ccr.py's key too). Ctrl+Backspace as well, and
            # Ctrl+H, the ^H a terminal sends for it (ccr.py: fzf's ctrl-h).
            $keyName = if ($ctrl -and ($k.Key -eq [ConsoleKey]::D -or $k.Key -eq [ConsoleKey]::Backspace -or $k.Key -eq [ConsoleKey]::H)) { 'Delete' } else { "$($k.Key)" }
            switch ($keyName) {
                'UpArrow' { if ($cursor -gt 0) { $cursor-- } }
                'DownArrow' { if ($cursor -lt $view.Count - 1) { $cursor++ } }
                'PageUp' { $cursor = [Math]::Max(0, $cursor - $viewH) }
                'PageDown' { $cursor = [Math]::Min([Math]::Max($view.Count - 1, 0), $cursor + $viewH) }
                'Home' { $cursor = 0 }
                'End' { $cursor = [Math]::Max($view.Count - 1, 0) }
                # Tab marks / cycles the account, as in ccr.py (fzf's key); Space
                # types into the filter there and here (v0.86).
                'Tab' {
                    if ($view.Count -gt 0 -and -not $ctrl) {
                        $row = $view[$cursor]
                        $key = "$($row.Tool)|$($row.SessionId)"
                        # agy has one account: Tab only marks its rows.
                        if ($acctMode -and $row.Tool -in 'claude', 'codex') {
                            # none -> own account -> the others -> none, over the
                            # accounts that have a dir for this row's tool.
                            $own = "$($row.Root)"
                            $cycle = @(@($own) + @(Get-CcrAcctAvail $row | Where-Object { $_ -ne $own }) | Where-Object { $_ })
                            if ($cycle.Count -eq 0) { Show-CcrNotice "ccr: no account has a $($row.Tool) dir configured" '33' }
                            else {
                                $cur = if ($acct.ContainsKey($key)) { [array]::IndexOf($cycle, $acct[$key]) } else { -1 }
                                if ($cur + 1 -ge $cycle.Count) { $acct.Remove($key) } else { $acct[$key] = $cycle[$cur + 1] }
                                [void]$sel.Remove($key)
                            }
                        }
                        else {
                            if (-not $sel.Add($key)) { [void]$sel.Remove($key) }
                            $acct.Remove($key)
                        }
                    }
                }
                'Enter' {
                    # Plain Enter: no model / effort flags (Shift+Enter above sets them).
                    $toOpen = @(Get-CcrPickerSelection)
                    foreach ($s in $toOpen) { Set-CcrLaunchOption $s '' '' }
                    # A conversation already open, here or on another PC: ask
                    # first - two processes would append to the same transcript.
                    if ($toOpen.Count -gt 0 -and (Confirm-CcrPickerOpen $toOpen)) { return $toOpen }
                }
                'Delete' {
                    # The marked rows, or the highlighted one; rows still open are kept.
                    $rows = @(Get-CcrPickerSelection)
                    $kept = @($rows | Where-Object { $_.Running -or $_.RunningOn })
                    $victims = @($rows | Where-Object { -not ($_.Running -or $_.RunningOn) })
                    if ($rows.Count -eq 0) { }
                    elseif ($rows.Count -eq 1 -and $kept.Count) {
                        if ($kept[0].RunningOn) { Show-CcrNotice "ccr: '$($kept[0].Title)' is open on $($kept[0].RunningOn) - close it there first." }
                        else { Show-CcrNotice "ccr: '$($kept[0].Title)' is running right now - close it first (Ctrl+X)." }
                    }
                    elseif ($victims.Count -eq 0) {
                        Show-CcrNotice 'ccr: every marked conversation is open right now - close them first (Ctrl+X).'
                    }
                    elseif ($(if ($rows.Count -eq 1) { Show-CcrDeleteConfirm -Session $victims[0] } else { Show-CcrDeleteManyConfirm -Sessions $victims -Kept $kept })) {
                        if ($WhatIfPreference) {
                            Show-CcrNotice "WhatIf: would delete $(($victims | ForEach-Object { "'$($_.Title)'" }) -join ', ')." '33'
                        }
                        else {
                            $failed = @()
                            foreach ($victim in $victims) {
                                $err = $null
                                try { $ok = Remove-CcrSessionData -Session $victim }
                                catch { $ok = $false; $err = $_ }
                                Write-CcrLog delete $(if ($ok) { 'done' } else { 'failed' }) -Session $victim -Err $err
                                $key = "$($victim.Tool)|$($victim.SessionId)"
                                if ($ok) {
                                    [void]$sel.Remove($key)
                                    $acct.Remove($key)
                                    $Sessions = @($Sessions | Where-Object { "$($_.Tool)|$($_.SessionId)" -ne $key })
                                }
                                else { $failed += "'$($victim.Title)'$(if ($err) { ": $err" })" }
                            }
                            if ($failed.Count) { Show-CcrNotice "ccr: delete failed for $($failed -join ', ')." }
                        }
                    }
                }
                'Escape' {
                    if ($filter) { $filter = ''; $cursor = 0; $top = 0 }
                    else { return $null }
                }
                'Backspace' {
                    if ($filter) { $filter = $filter.Substring(0, $filter.Length - 1); $cursor = 0; $top = 0 }
                }
                default {
                    if ($k.KeyChar -and -not [char]::IsControl($k.KeyChar)) {
                        $filter += $k.KeyChar
                        $cursor = 0; $top = 0
                    }
                }
            }
        }
    }
    finally {
        [Console]::Write("`e[?25h`e[?1049l")
        [Console]::OutputEncoding = $prevEnc
        [Console]::TreatControlCAsInput = $prevCtrlC
        Exit-CcrRawKeys $rawMode
    }
}

# =============================================================================
#  release channels: ccr (stable) and ccrtest (test), side by side
# =============================================================================

# Channels are branches of the public repo, served raw by GitHub. Two copies
# live next to each other: Resume-CcSessions.ps1 (stable = main, loaded by
# the profile) and Resume-CcSessions.test.ps1 (test branch), and the channel
# of a copy is its file name. `ccr -Update` refreshes the stable copy from
# main, `ccrtest -Update` the test copy from the test branch, and
# `ccr -Channel test` installs/refreshes the test copy in the first place.
$script:CcrChannels = [ordered]@{ stable = 'main'; test = 'test' }

function Get-CcrChannelOf([string]$Path) {
    if ($Path -match '\.test\.ps1$') { 'test' } else { 'stable' }
}
function Get-CcrChannelPath([string]$Channel, [string]$AnyCopyPath) {
    $dir = Split-Path -Parent $AnyCopyPath
    if ($Channel -eq 'test') { Join-Path $dir 'Resume-CcSessions.test.ps1' } else { Join-Path $dir 'Resume-CcSessions.ps1' }
}

function Get-CcrFileVersion([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return 'none' }
    $m = [regex]::Match(((Get-Content -LiteralPath $Path -TotalCount 30) -join "`n"), "CcrVersion = '([^']+)'")
    if ($m.Success) { $m.Groups[1].Value } else { '?' }
}

# The branch head through the API - never cached, unlike the raw CDN, which
# serves a branch URL from cache for minutes after a push. $null when the
# API is unreachable.
function Get-CcrBranchHead([string]$Branch, [int]$TimeoutSec = 15) {
    try { (Invoke-RestMethod -Uri "https://api.github.com/repos/Cepstral/claude-codex-resume/commits/$Branch" -Headers @{ 'User-Agent' = 'ccr' } -TimeoutSec $TimeoutSec).sha }
    catch { $null }
}

# Download one revision of this script to a temp file and parse-check it.
# Returns @{ Tmp; Version }; the caller removes Tmp.
function Receive-CcrScript([string]$Ref, [int]$TimeoutSec = 30) {
    $url = "https://raw.githubusercontent.com/Cepstral/claude-codex-resume/$Ref/Resume-CcSessions.ps1"
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) "ccr-update-$PID.ps1"
    Invoke-WebRequest -Uri $url -OutFile $tmp -UseBasicParsing -TimeoutSec $TimeoutSec
    $errs = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($tmp, [ref]$null, [ref]$errs)
    if ($errs) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw "the downloaded file does not parse ($($errs[0].Message)) - nothing replaced"
    }
    @{ Tmp = $tmp; Version = (Get-CcrFileVersion $tmp) }
}

function Install-CcrScript([string]$Tmp, [string]$TargetPath) {
    Copy-Item -LiteralPath $Tmp -Destination $TargetPath -Force
    if ($IsWindows) { Unblock-File -LiteralPath $TargetPath -ErrorAction SilentlyContinue }
}

function Update-CcrSelf {
    param(
        [Parameter(Mandatory)][string]$Channel,
        [Parameter(Mandatory)][string]$TargetPath,
        [switch]$WhatIf
    )
    $branch = $script:CcrChannels[$Channel]
    if (-not $branch) { throw "ccr: unknown channel '$Channel' (known: $($script:CcrChannels.Keys -join ', '))" }
    # Fetch by commit, which is immutable; fall back to the branch URL when
    # the API is unreachable.
    $sha = Get-CcrBranchHead $branch 15
    $ref = if ($sha) { $sha } else { $branch }
    $at = if ($sha) { "branch $branch @ $($sha.Substring(0, 7))" } else { "branch $branch (head unknown, raw URL may lag)" }
    if ($WhatIf) { "would download $at -> $TargetPath"; return }
    $got = Receive-CcrScript -Ref $ref
    try {
        $had = Get-CcrFileVersion $TargetPath
        Install-CcrScript $got.Tmp $TargetPath
        if ($sha) { Set-CcrChannelState $Channel @{ sha = $sha } }
        $cmd = if ($Channel -eq 'test') { 'ccrtest' } else { 'ccr' }
        Write-Host "ccr: channel '$Channel' ($at) v$had -> v$($got.Version) at $TargetPath. Run: $cmd" -ForegroundColor Green
        if ($got.Version -eq $had) { Write-Host "ccr: same version as before - nothing newer on that branch." }
    }
    finally { Remove-Item -LiteralPath $got.Tmp -Force -ErrorAction SilentlyContinue }
}

# --- auto-update -------------------------------------------------------------
# On the first run in a shell, and then once an hour per channel, ccr asks
# GitHub for the branch head at start; when the installed commit differs,
# the new file is downloaded, parse-checked and swapped in before the run
# - with a message - and the picker's first line says "updated vX -> vY"
# for that run only. ccr.state.json next to ccr.json remembers the
# installed commit and the last check. $env:CCR_AUTO_UPDATE = '0' turns
# it off.
$script:CcrAutoUpdateHours = 1
$script:CcrAutoChecked = $false   # this shell has checked at least once

# Per machine, never in a synced dir: a shared state would tell a second PC
# that the latest commit is installed while it still runs an old file.
# $env:CCR_STATE overrides the location (tests).
function Get-CcrStatePath {
    if ($env:CCR_STATE) { return $env:CCR_STATE }
    $base = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } elseif ($env:XDG_CACHE_HOME) { $env:XDG_CACHE_HOME } elseif ($HOME) { Join-Path $HOME '.cache' } else { return $null }
    Join-Path (Join-Path $base 'ccr') 'ccr.state.json'
}

function Get-CcrState {
    $p = Get-CcrStatePath
    if ($p -and (Test-Path -LiteralPath $p)) {
        try { return (Get-Content -LiteralPath $p -Raw -ErrorAction Stop | ConvertFrom-Json -AsHashtable) } catch { }
    }
    @{}
}

function Set-CcrChannelState([string]$Channel, [hashtable]$Values) {
    $p = Get-CcrStatePath
    if (-not $p) { return }
    $state = Get-CcrState
    $st = if ($state[$Channel] -is [System.Collections.IDictionary]) { $state[$Channel] } else { @{} }
    foreach ($k in $Values.Keys) { $st[$k] = $Values[$k] }
    $state[$Channel] = $st
    New-Item -ItemType Directory -Path (Split-Path -Parent $p) -Force | Out-Null
    $state | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $p -Encoding utf8NoBOM
}

function ConvertTo-CcrVersion([string]$V) {
    try { [version]($V -replace '[^0-9.]', '' -replace '^\.+|\.+$', '') } catch { [version]'0.0' }
}

# Is this copy a file of a git checkout (a .git next to it)? Then it is a
# developer's working copy: never replaced by itself.
function Test-CcrInCheckout([string]$Path) { Test-Path -LiteralPath (Join-Path (Split-Path -Parent $Path) '.git') }

# Returns @{ From; To } when a newer version was installed, else $null.
# Never a downgrade, and never inside a git checkout - an uncommitted edit
# would be silently replaced by the pushed version.
function Invoke-CcrAutoUpdate([string]$Channel, [string]$SelfPath) {
    if ($env:CCR_AUTO_UPDATE -eq '0' -or -not (Get-CcrStatePath) -or (Test-CcrInCheckout $SelfPath)) { return $null }
    $branch = $script:CcrChannels[$Channel]
    if (-not $branch) { return $null }
    $st = (Get-CcrState)[$Channel]
    if ($st -isnot [System.Collections.IDictionary]) { $st = @{} }
    $last = if ($st['checked']) { [long]$st['checked'] } else { 0L }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ($script:CcrAutoChecked -and $now - $last -lt $script:CcrAutoUpdateHours * 3600) { return $null }
    # Recorded before the network call, also when it fails: a slow or
    # offline network costs one short timeout per hour, not one per run.
    $script:CcrAutoChecked = $true
    Set-CcrChannelState $Channel @{ checked = $now }
    $sha = Get-CcrBranchHead $branch 3
    Write-CcrLog update check @{ channel = $Channel; branch = $branch; head = $(if ($sha) { $sha } else { 'no answer' }); installed = "$($st['sha'])" }
    if (-not $sha -or $sha -eq "$($st['sha'])") { return $null }
    $target = Get-CcrChannelPath $Channel $SelfPath
    $got = Receive-CcrScript -Ref $sha -TimeoutSec 10
    try {
        $had = Get-CcrFileVersion $target
        if ((ConvertTo-CcrVersion $got.Version) -le (ConvertTo-CcrVersion $had)) {   # same (e.g. a docs-only commit) or older
            Set-CcrChannelState $Channel @{ sha = $sha }
            return $null
        }
        Suspend-CcrLoader
        Write-Host "ccr: auto-updating channel '$Channel' v$had -> v$($got.Version) (branch $branch @ $($sha.Substring(0, 7)))..." -ForegroundColor Yellow
        Resume-CcrLoader
        Write-CcrLog update auto @{ channel = $Channel; from = $had; to = $got.Version }
        Install-CcrScript $got.Tmp $target
        Set-CcrChannelState $Channel @{ sha = $sha }
        @{ From = $had; To = $got.Version }
    }
    finally { Remove-Item -LiteralPath $got.Tmp -Force -ErrorAction SilentlyContinue }
}

# The test channel, side by side with the stable one: its functions are
# loaded in a child scope for this one call and never replace the stable
# ones. Every ccr parameter passes through (ccrtest -Update, -WhatIf, -n ...).
function ccrtest {
    $stable = $MyInvocation.MyCommand.ScriptBlock.File
    if (-not $stable) { $stable = Join-Path (Split-Path -Parent $PROFILE) 'Resume-CcSessions.ps1' }
    $test = Get-CcrChannelPath 'test' $stable
    if (-not (Test-Path -LiteralPath $test)) {
        Write-Host "ccr: no test copy yet - install it with: ccr -Channel test" -ForegroundColor Yellow
        return
    }
    & { param($testFile, $passArgs) . $testFile; Resume-CcSessions @passArgs } $test $args
}

# =============================================================================
#  public entry point
# =============================================================================

function Resume-CcSessions {
    <#
    .SYNOPSIS
        Multi-select picker to reopen past Claude Code and Codex conversations
        as tabs of the current Windows Terminal window.
    .DESCRIPTION
        Lists past claude + codex sessions merged and sorted by last message
        date (matching each tool's own --resume/resume ordering), lets you mark
        several with Space, and resumes each selection ("claude --resume <id>"
        / "codex resume <id>" in the session's recorded folder, with the
        tools' own model and effort settings; Shift+Enter picks a model and
        an effort for them first).
        The FIRST selection takes over the tab ccr runs in, so the launcher
        tab never sits idle; the remaining ones open as Windows Terminal tabs.
        With a single selection ccr simply resumes it right here. -NewWindow
        instead sends every selection to a fresh window and keeps this tab.

        Picker keys: Up/Down/PgUp/PgDn/Home/End move, Tab marks/unmarks,
        Enter opens the marked set (or the highlighted row if nothing is
        marked; one already open, here or on another PC, asks first), Ctrl+L asks every account for its usage limits again (the
        table above the list), F5 reads the conversations again (the filter stays), Shift+Enter (or Ctrl+E) opens it with a model and an effort
        chosen on a page - one section for the claude rows (--model,
        --effort), one for the codex rows (-m, -c model_reasoning_effort),
        each shown only when the selection has such rows, all starting at
        "no override" - Del (or Ctrl+D or Ctrl+Backspace, for keyboards without Del)
        PERMANENTLY deletes the marked conversations, or the highlighted one,
        after a full-screen confirmation (one row: title, folder, dates, size,
        last prompt or reply; several: one list with the total size; codex
        deletions go through 'codex delete' so its catalog stays consistent;
        running sessions are refused, and kept when marked with others), Esc clears the filter then
        cancels, typing filters (spaces can't be typed into the filter -
        Tab marks).

        A title or folder cut to fit its column rotates through it on the
        highlighted row while the picker waits (the fzf picker of ccr.py
        shows the full text in its preview pane instead).

        A green dot = marked. Sessions running right now in some terminal show
        a red "run" in the age column (codex ones only when started via "codex
        resume <id>" - fresh ones expose no session id to match). Titles:
        claude custom/AI titles; codex has no auto-titles - /rename a thread
        in codex to name it (ccr reads the catalog and the legacy
        session_index for those names). A claude conversation that a /clear
        replaced shows a yellow "(cleared)" after its title - /clear starts
        a new session under the same name - and "cleared" works as a
        filter word to list them all.
    .EXAMPLE
        ccr
        Pick from the 200 most recent sessions of both tools (-Top 0 for all).
    .EXAMPLE
        ccr Kit
        Open the picker already filtered to "Kit" (Backspace/Esc clear it).
    .EXAMPLE
        ccr -n
        Start a NEW conversation: pick from every folder past sessions used,
        most recently used first. Enter on a folder asks which tool - claude,
        codex or MAP (c / x / p jump) - then, for claude, a session name
        (empty = claude's auto title), and starts it in this tab; MAP asks
        the question, then the agents. Esc steps back one page. Same menu as
        Ctrl+N inside the picker.
    .EXAMPLE
        ccr -n Kitchen renovation
        Same, with the name box prefilled to "Kitchen renovation".
    .EXAMPLE
        ccr -Tool codex -Top 15
        Only codex sessions, 15 most recent.
    .EXAMPLE
        ccr -NewWindow
        Open the selected tabs in a fresh Windows Terminal window.
    .EXAMPLE
        ccr -WhatIf
        Run the picker, then print the wt.exe command line instead of launching.
    .EXAMPLE
        ccr -AddAccount work
        Second account (multi-account mode): creates a config dir per tool
        next to the tool's default dir (OneDrive/.claude-work next to
        OneDrive/.claude, ~/.codex-work next to ~/.codex; an existing dir
        with a login inside is reused as is), runs each tool's own login
        flow inside it, and records both in ccr.json next to this script.
        The first time the dirs in use today become the "default" account
        (nothing moves). -Tool claude / -Tool codex limits it to one tool;
        -CopySettings gives the new dir the default account's settings:
        claude = the status line (statusLine in settings.json + the
        statusline* files), codex = config.toml.
        ccr -Accounts shows who is logged in where; ccr -RemoveAccount work
        moves its sessions to the default account and forgets the entry;
        ccr -DisableAccounts does that for every account and turns
        multi-account mode off. Dirs and logins are never deleted.
    .EXAMPLE
        ccr -AddAccount local -Local
        A local account: its conversations only ever reach the Ollama
        server of this PC - never Anthropic, OpenAI, ollama.com or a synced
        folder. No login. The dirs go to %LOCALAPPDATA%\ccr-local\local\
        (claude, codex), pointed at Ollama, and ccr.json lists them under
        claudeLocalRoots / codexLocalRoots (older ccr versions ignore them).
        Ctrl+N asks for the model among those installed in Ollama; a resume
        uses the model the conversation last ran with (Shift+Enter picks
        another). Before every start ccr checks that Ollama answers here,
        that its cloud is off, that the dir still points at Ollama and that
        the model is a local one. A local account is never in a MAP or the
        usage limits, takes no copied settings, and ccr -RemoveAccount local
        only forgets it. Tab moves its conversations only to another local
        account.
    .EXAMPLE
        ccr -AddAccount albus -Ollama http://192.168.0.40:11434
        A local account on the Ollama of another computer of the network
        (a GPU box): the conversations stay in this PC's dir and go to that
        address only. ccr.json lists it under claudeOllamaRoots /
        codexOllamaRoots; the same checks run against that Ollama, whose
        cloud must be off. Tab moves a conversation between 'local' and
        'albus', asking first when it goes further (this PC -> LAN ->
        internet).
    .EXAMPLE
        ccr   then Ctrl+A
        The account page. The first time it explains that the dirs in use
        today become the "default" account and asks tool + label for the
        additional one, then runs that tool's login (like ccr -AddAccount).
        Afterwards it lists the accounts (grouped by account) with who is
        logged in where: + adds one (with a checkbox to copy the default
        account's settings - claude: status line, codex: config.toml),
        Del removes the highlighted one (its sessions go to the default
        account), S copies those settings from the default account to the
        highlighted one, L logs this PC in to the highlighted account (an
        account added on another PC through a synced ccr.json shows "not
        on this PC" until then; ccr -AddAccount <label> does the same from
        the command line); on an account already logged in here, the
        default one included, L logs it in again (v0.108): the tool's
        logout, then its login, with the same login or another one. X turns
        multi-account mode off (every session goes to the default account).
        While multi-account mode is on, the picker's Tab cycles the
        account a row opens under: its own (green dot = plain open), then
        the others (a digit in the tool's colour, numbered as in the
        legend: one entry per tool and account), then none. Enter
        opens each row under the chosen account, moving the conversation
        into that account's dir first when it differs (both claude and
        codex; running sessions are refused).
    .EXAMPLE
        ccr -Settings
        The settings page (Ctrl+S in the picker), saved in ccr.json: for now
        the debug log. On, ccr writes down what it does in logs next to
        ccr.json, one file per PC and day, kept 14 days (CCR_DEBUG=1: on for
        one run). ccr -Log lists the files and shows the last lines of this
        PC's. Never the text of a conversation, and for a local account not
        even its title, folder or command.
    .EXAMPLE
        ccr   then Ctrl+X
        Close the running conversation of the highlighted row (a stray
        background session, a forgotten tab). The age column shows red
        "run" for a conversation running on this PC, red "bg" for a claude
        background session, and yellow "@host" for one open on another PC
        that shares the data dir (claude's registry records the host).
        Ctrl+X confirms (pid, kind, status), then stops a background
        session with `claude stop`, anything else by ending its process;
        the conversation is kept. "@host" rows cannot be closed, deleted
        or moved from here, and Enter asks before opening one.
    .EXAMPLE
        ccr   then Ctrl+K / Ctrl+J
        Token usage. Ctrl+K adds a column with each session's total tokens
        of the last 5 hours (-UsageHours changes the window; -Usage, or
        "usageColumn": true in ccr.json, starts with the column on), read from
        the transcripts written in that window: claude's per-turn usage
        blocks, codex's per-turn token_count events. Ctrl+J opens the
        details of the highlighted row: fresh input / cache write / cache
        read / output (thinking), the models, a 30-minute timeline, and
        for codex the rate-limit meter the session saw at its last turn
        (Claude Code does not record its meter) - then the window split
        session by session: every listed session with turns in it,
        largest first, with its share. The order of the list does not
        change.
    .EXAMPLE
        ccr -Root work
        With several accounts configured, list only the "work" account's
        sessions. Without -Root every account is listed, with an account
        column; a session always resumes under the account it belongs to
        (CLAUDE_CONFIG_DIR / CODEX_HOME set per launched process), and
        Ctrl+N asks which account a new conversation goes to.
    .EXAMPLE
        ccr -Update
        Refresh this (stable) copy from the main branch on GitHub. Open tabs
        pick the new version up by themselves on their next ccr.
        ccr also checks its channel by itself - on the first run in a
        shell, then once an hour: a newer version is installed before the
        run (with a message) and the picker's first line says
        "ccr updated vX -> vY" for that run.
        $env:CCR_AUTO_UPDATE = '0' turns the check off.
    .EXAMPLE
        ccr -Install codex
        Install codex on this PC - or update it when it is there - with the
        vendor's published installer, downloaded from its official URL now
        and run as published (irm https://chatgpt.com/codex/install.ps1 |
        iex; claude: https://claude.ai/install.ps1). An installed tool is
        updated the way it was installed (claude update, npm, winget), one
        installed another way is left alone. -Install all does both, -WhatIf
        prints the command. Ctrl+I in the picker (or Ctrl+T, the key of the
        macOS picker) opens the same as a page.
    .EXAMPLE
        ccr -Panel "why does the nightly import skip rows?"
        A MAP (multi-agent panel; -MAP works too): two to four fresh agents
        (claude and/or codex, each with its
        model, effort and account) discuss one question in a folder until
        they agree. Also Ctrl+P in the picker (or Ctrl+N -> folder -> panel).
        The question page comes first, with the rules ccr puts in front of
        it, then the folder, then the panel page, which sets the agents and
        the round limit (Enter starts); M makes one agent the master, the only
        one allowed to change files (the others are reviewers that change no
        file; with a master it works first from round 2). Every agent works
        like its CLI in auto mode, web search included, and no turn is ever
        cut: after 20 minutes ccr asks (Enter waits, S stops that turn).
        ccr puts fixed rules in front
        of the question, runs parallel rounds, stops at consensus (from round
        2), lets the master (else agent 1) write the final answer, saves the
        whole discussion under %LOCALAPPDATA%\ccr\panels and leaves the agents'
        sessions in the picker as "MAP i/n". Each agent gets a tab (Windows
        Terminal; tmux windows elsewhere) showing live what it reads, runs,
        changes and writes; at the end Enter there opens its session. Quote
        the question.
        -WhatIf prints the round-1 commands.
    .EXAMPLE
        ccr -Panel -Continue
        Go on with a saved MAP: pick it (newest first), write a message to its
        agents if you like - the answers to their questions, a new hint - set
        the round limit, and the same agents continue on their own sessions
        from the next round. Also Ctrl+R on the MAP question page.
    .EXAMPLE
        ccr -Channel test   then   ccrtest
        Install the test channel (the repo's test branch) as a side-by-side
        copy, Resume-CcSessions.test.ps1 next to this file, and run it as
        ccrtest - same parameters, same keys, never replacing the stable ccr.
        ccrtest -Update refreshes it from its branch.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [Alias('ccr')]
    param(
        # Words after the command pre-seed the picker's filter: `ccr Kit`
        # opens filtered to "Kit" (Backspace/Esc clear it as usual).
        [Parameter(Position = 0, ValueFromRemainingArguments)][string[]]$Filter,
        # With the account commands, the tool they act on (agy has no
        # accounts); for the list, the one tool to show.
        [ValidateSet('claude', 'codex', 'agy', 'all')][string]$Tool = 'all',
        # How many recent sessions the picker gets; 0 = no limit, show all.
        [ValidateRange(0, [int]::MaxValue)][int]$Top = 200,
        # Jump straight to the new-conversation folder menu (same as Ctrl+N
        # inside the picker). The exact alias 'n' avoids the -New/-NewWindow
        # prefix ambiguity: `ccr -n` works.
        [Alias('n')][switch]$New,
        [switch]$NewWindow,
        # Release channels: -Update refreshes THIS copy from its own channel
        # (stable = main for ccr, test branch for ccrtest); -Channel test
        # installs/refreshes the side-by-side test copy (run it as ccrtest),
        # -Channel stable the stable one.
        [ValidateSet('stable', 'test')][string]$Channel = '',
        [switch]$Update,
        # Install or update claude / codex / agy with the vendors' published
        # installers (the same as Ctrl+I in the picker); all = claude and
        # codex - agy only when named.
        [ValidateSet('claude', 'codex', 'agy', 'all')][string]$Install = '',
        # A panel: several fresh agents discuss one question until they agree
        # (Ctrl+P in the picker); the words after it prefill the question.
        [Alias('MAP')][switch]$Panel,
        # Go on with a saved MAP (with -Panel or alone): pick it, then the same
        # agents continue on their own sessions from the next round.
        [switch]$Continue,
        # Multi-account: restrict the list to one configured account (label
        # from ccr.json). Also the account Ctrl+N/-n defaults to.
        [string]$Root = '',
        # Multi-account management: -Accounts lists the configured accounts
        # and their login state; -AddAccount <label> creates the config dirs
        # for a new account (per -Tool), runs the tools' own login flows in
        # them, and records them in ccr.json; -RemoveAccount <label> only
        # forgets the entry (no data is deleted).
        [switch]$Accounts,
        [string]$AddAccount = '',
        [string]$RemoveAccount = '',
        [switch]$DisableAccounts,
        # With -AddAccount: give the new dir the default account's settings
        # (claude: status line, codex: config.toml).
        [Alias('CopyStatusline')][switch]$CopySettings,
        # With -AddAccount: a local account - Ollama on this PC only, never
        # Anthropic, OpenAI or a synced folder; no login.
        [switch]$Local,
        # With -AddAccount: a local account on the Ollama of another computer
        # (http://192.168.0.40:11434); implies -Local.
        [string]$Ollama = '',
        # Start the picker with the token-usage column on (Ctrl+K toggles
        # it); ccr.json "usageColumn": true makes that the default.
        [switch]$Usage,
        # Window, in hours, of the token-usage column (Ctrl+K) and details
        # (Ctrl+J) in the picker; 0 = ccr.json "usageHours", else 5 = the
        # length of Claude's usage window.
        [ValidateRange(0, 24 * 365)][int]$UsageHours = 0,
        # The settings page (Ctrl+S in the picker): the debug log, and auto
        # mode for the local claude accounts (their judges).
        [switch]$Settings,
        # The debug log: on or off, its files, the last lines of this PC's.
        [switch]$Log,
        # The version, as ccr.py --version prints it.
        [switch]$Version,
        # -WhatIf by another name, as in ccr.py (--dry-run / -DryRun).
        [switch]$DryRun
    )
    if ($DryRun) { $WhatIfPreference = $true }
    if ($Version) { "ccr $script:CcrVersion (powershell)"; return }
    # What Ollama said is kept for one run only: a shell dot-sources this file
    # once, so the empty cache set there would otherwise last as long as the
    # tab (up to v0.93: models added since missing, an old "cloud off" trusted).
    $script:CcrOllamaStates = @{}
    $script:CcrAgyModelCache = $null   # `agy models`, the same way (Get-CcrAgyModels)
    # --- GNU spellings (ccr --update, --root work, --dry-run ...) ------------
    # The ones ccr.py uses on macOS; PowerShell would take them as filter
    # words, so translate them and run again. One or two dashes and any
    # case work on both platforms.
    if ($Filter -and @($Filter | Where-Object { $_ -like '--*' }).Count) {
        $map = @{ update = 'Update'; channel = 'Channel'; root = 'Root'; accounts = 'Accounts'; 'add-account' = 'AddAccount'
            'remove-account' = 'RemoveAccount'; 'disable-accounts' = 'DisableAccounts'; 'copy-settings' = 'CopySettings'
            'copy-statusline' = 'CopySettings'; local = 'Local'; ollama = 'Ollama'; tool = 'Tool'; top = 'Top'; new = 'New'; 'new-window' = 'NewWindow'
            'dry-run' = 'WhatIf'; dryrun = 'WhatIf'; whatif = 'WhatIf'; 'usage-hours' = 'UsageHours'; usage = 'Usage'; install = 'Install'; panel = 'Panel'; map = 'Panel'; continue = 'Continue'
            version = 'Version'; settings = 'Settings'; log = 'Log'; filter = '' }
        $takesValue = 'Channel', 'Root', 'AddAccount', 'RemoveAccount', 'Tool', 'Top', 'UsageHours', 'Install', 'Ollama'
        $again = @{} + $PSBoundParameters
        $again.Remove('Filter')
        $rest = @()
        for ($i = 0; $i -lt $Filter.Count; $i++) {
            $tok = $Filter[$i]
            $name, $val = if ($tok -like '--*=*') { $tok.Substring(2) -split '=', 2 } else { $tok.Substring(2), $null }
            if ($tok -like '--*' -and $map.ContainsKey($name.ToLowerInvariant())) {
                $p = $map[$name.ToLowerInvariant()]
                if (-not $p) { if ($null -eq $val) { $i++; $val = $Filter[$i] }; $rest += $val }   # --filter kit: the words themselves
                elseif ($p -in $takesValue) { if ($null -eq $val) { $i++; $val = $Filter[$i] }; $again[$p] = $val }
                else { $again[$p] = $true }
            }
            else { $rest += $tok }
        }
        if ($rest.Count) { $again['Filter'] = $rest }
        Resume-CcSessions @again
        return
    }
    $filterText = if ($Filter) { ($Filter -join ' ').Trim() } else { '' }

    # --- the debug log (v0.104): on or off for this run, then its first line -----
    # (the filter words are not written down: only how long they are)
    Initialize-CcrLog
    $runClock = [Diagnostics.Stopwatch]::StartNew()
    if ($Log) { Show-CcrLog; return }   # not itself written down
    Write-CcrLog run start @{
        args = @($PSBoundParameters.Keys | Where-Object { $_ -ne 'Filter' } | ForEach-Object { "$_=$($PSBoundParameters[$_])" })
        filter = $filterText.Length; dry = [bool]$WhatIfPreference; pc = [Environment]::MachineName
        os = [Runtime.InteropServices.RuntimeInformation]::OSDescription; shell = "pwsh $($PSVersionTable.PSVersion)"
        script = "$($MyInvocation.MyCommand.ScriptBlock.File)"; config = "$script:CcrConfigPath"
    }
    if ($Settings) {
        if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) { Write-Error 'ccr: needs an interactive console.'; return }
        $prevCtrlC = [Console]::TreatControlCAsInput
        [Console]::TreatControlCAsInput = $true
        $prevEnc = [Console]::OutputEncoding
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
        [Console]::Write("`e[?1049h`e[?25l")
        try { Show-CcrSettingsPage }
        finally {
            [Console]::Write("`e[?25h`e[?1049l")
            [Console]::OutputEncoding = $prevEnc
            [Console]::TreatControlCAsInput = $prevCtrlC
        }
        return
    }

    # --- release channels (before the self-heal, on purpose) -----------------
    if ($Update -or $Channel) {
        $selfPath = $MyInvocation.MyCommand.ScriptBlock.File
        if (-not $selfPath) { $selfPath = Join-Path (Split-Path -Parent $PROFILE) 'Resume-CcSessions.ps1' }
        $ch = if ($Channel) { $Channel } else { Get-CcrChannelOf $selfPath }
        Write-CcrLog update self @{ channel = $ch; target = (Get-CcrChannelPath $ch $selfPath); dry = [bool]$WhatIfPreference }
        try { Update-CcrSelf -Channel $ch -TargetPath (Get-CcrChannelPath $ch $selfPath) -WhatIf:$WhatIfPreference }
        catch { Write-CcrLog update self-failed -Err $_; throw }
        return
    }

    # --- the loader (v0.101) ---------------------------------------------------
    # From here to the picker ccr checks for updates and reads every
    # conversation; on an interactive console a line shows it moving
    # (Start-CcrLoader). Not for -Install and the account commands, which
    # print as they go and list nothing. The finally clears it on every way
    # out, Ctrl+C and errors included; whatever prints before that stops or
    # suspends it first. PowerShell's own progress bars (the update download,
    # a large Copy-Item) would draw over it: off until the finally.
    $prevProgress = $ProgressPreference
    if (-not ($Install -or $Accounts -or $AddAccount -or $RemoveAccount -or $DisableAccounts)) {
        $ProgressPreference = 'SilentlyContinue'
        Start-CcrLoader 'checking for updates'
    }
    try {
        # --- auto-update (throttled; a message only when something is installed) --
        # Runs before the self-heal below, which then delegates this invocation
        # to the freshly installed file. The banner the picker shows for this
        # one run travels in an env var that the picker clears.
        $selfPath = $MyInvocation.MyCommand.ScriptBlock.File
        if (-not $selfPath) { $selfPath = Join-Path (Split-Path -Parent $PROFILE) 'Resume-CcSessions.ps1' }
        if (-not $WhatIfPreference -and -not $env:CCR_UPDATED_FROM) {   # not again in the run that was just updated
            try {
                $upd = Invoke-CcrAutoUpdate -Channel (Get-CcrChannelOf $selfPath) -SelfPath $selfPath
                if ($upd) { $env:CCR_UPDATED_FROM = "$($upd.From)>$($upd.To)" }
            }
            catch { Write-CcrLog update auto-failed -Err $_; Suspend-CcrLoader; Write-Warning "ccr: auto-update failed: $_"; Resume-CcrLoader }
        }

        # --- stale-shell self-heal ---------------------------------------------
        # A shell loads this file once, at startup; after an update every already
        # open tab (including tabs ccr itself opened) keeps the old function. If
        # the file on disk carries a different version, reload it and delegate
        # this invocation to the fresh code. The path comes from the function's
        # own definition, so it follows wherever the profile loads the file from.
        try {
            $m = [regex]::Match(((Get-Content -LiteralPath $selfPath -TotalCount 30 -ErrorAction Stop) -join "`n"),
                "CcrVersion = '([^']+)'")
            if ($m.Success -and $m.Groups[1].Value -ne $script:CcrVersion) {
                Stop-CcrLoader   # the fresh code runs its own
                Write-Host "ccr: v$($m.Groups[1].Value) is on disk, this shell had loaded v$($script:CcrVersion) - reloading (run '. `$PROFILE' to make it stick)." -ForegroundColor Yellow
                $inv = ". `"$selfPath`"; Resume-CcSessions -Tool $Tool -Top $Top"
                if ($filterText) { $inv += " -Filter '$($filterText -replace "'", "''")'" }
                if ($New) { $inv += ' -New' }
                if ($NewWindow) { $inv += ' -NewWindow' }
                if ($Accounts) { $inv += ' -Accounts' }
                if ($AddAccount) { $inv += " -AddAccount '$AddAccount'" }
                if ($CopySettings) { $inv += ' -CopySettings' }
                if ($Local) { $inv += ' -Local' }
                if ($Ollama) { $inv += " -Ollama '$($Ollama -replace "'", "''")'" }
                if ($RemoveAccount) { $inv += " -RemoveAccount '$RemoveAccount'" }
                if ($DisableAccounts) { $inv += ' -DisableAccounts' }
                if ($Root) { $inv += " -Root '$($Root -replace "'", "''")'" }
                if ($UsageHours -ne 5) { $inv += " -UsageHours $UsageHours" }
                if ($Install) { $inv += " -Install $Install" }
                if ($Panel) { $inv += ' -Panel' }
                if ($Continue) { $inv += ' -Continue' }
                if ($Usage) { $inv += ' -Usage' }
                if ($WhatIfPreference) { $inv += ' -WhatIf' }
                & ([scriptblock]::Create($inv))
                return
            }
        }
        catch { }

        # --- installing the tools (-Install; Ctrl+I in the picker) ---------------
        if ($Install) {
            $ok = $true
            # all = claude and codex; agy, which not everyone uses, only when named
            foreach ($t in @(if ($Install -eq 'all') { 'claude', 'codex' } else { $Install })) {
                if (-not (Invoke-CcrInstall -Tool $t -WhatIf:$WhatIfPreference)) { $ok = $false }
            }
            if (-not $ok) { $global:LASTEXITCODE = 1 }
            return
        }

        # --- account management (multi-account) --------------------------------
        if ($Accounts) { Show-CcrAccounts; return }
        if (($AddAccount -or $RemoveAccount) -and $Tool -eq 'agy') {
            Write-Error 'ccr: agy keeps one account per user (its sign-in is in the system keychain) - there is no agy account to add or remove; /logout inside agy switches it.'
            return
        }
        if ($AddAccount -or $RemoveAccount -or $DisableAccounts) {
            if ($WhatIfPreference) {
                # The login flows are external processes, so -WhatIf must stop
                # here (the same notice the picker's account page prints).
                $what = if ($AddAccount -and $Ollama) { "add the local $Tool account '$AddAccount' (Ollama at $Ollama only) in $(Expand-CcrPath (Get-CcrLocalDirSpec $AddAccount '<tool>'))" }
                elseif ($AddAccount -and $Local) { "add the local $Tool account '$AddAccount' (Ollama on this PC only) in $(Expand-CcrPath (Get-CcrLocalDirSpec $AddAccount '<tool>'))" }
                elseif ($AddAccount) { "add $Tool account '$AddAccount'$(if ($CopySettings) { ' (copying the default account settings)' })" }
                elseif ($RemoveAccount) { "remove $Tool account '$RemoveAccount'" } else { 'disable multi-account mode' }
                Write-Host "WhatIf: would $what." -ForegroundColor Yellow
                return
            }
            try {
                if ($AddAccount -and ($Local -or $Ollama)) { Add-CcrLocalAccount -Label $AddAccount -Tool $Tool -Url $Ollama }
                elseif ($AddAccount) { Add-CcrAccount -Label $AddAccount -Tool $Tool -CopySettings:$CopySettings }
                elseif ($RemoveAccount) { Remove-CcrAccount -Label $RemoveAccount -Tool $Tool }
                else { Disable-CcrMultiAccount }
            }
            catch { Write-Error "$_" }
            return
        }

        # Config dirs (accounts) per tool. One unlabeled root each unless ccr.json
        # says otherwise; -Root narrows the LISTING to a single configured account.
        # Multi-account mode (explicit config dir on every launch) depends on how
        # many accounts are configured for that tool, not on how many are listed:
        # a session must always start under its own account's dir.
        $allClaudeRoots = @(Get-CcrClaudeRoots)
        $allCodexRoots = @(Get-CcrCodexRoots)
        $multiClaude = $allClaudeRoots.Count -gt 1
        $multiCodex = $allCodexRoots.Count -gt 1
        $claudeRoots = $allClaudeRoots
        $codexRoots = $allCodexRoots
        if ($Root) {
            $known = @(@($allClaudeRoots.Label) + @($allCodexRoots.Label) | Where-Object { $_ } | Select-Object -Unique)
            if ($Root -notin $known) {
                Stop-CcrLoader
                Write-Error "ccr: no account '$Root' in $($script:CcrConfigPath) (known: $($known -join ', '))"
                return
            }
            # Copies, not the same objects: the narrowed entry is shown as the
            # default of the listing, while the full lists keep the real default.
            $claudeRoots = @($allClaudeRoots | Where-Object { $_.Label -eq $Root } | ForEach-Object { [pscustomobject]@{ Label = $_.Label; Path = $_.Path; Default = $true; Local = $_.Local; OllamaUrl = $_.OllamaUrl } })
            $codexRoots = @($allCodexRoots | Where-Object { $_.Label -eq $Root } | ForEach-Object { [pscustomobject]@{ Label = $_.Label; Path = $_.Path; Default = $true; Local = $_.Local; OllamaUrl = $_.OllamaUrl } })
        }
        Write-CcrLog run accounts @{ claude = @($allClaudeRoots | ForEach-Object { Format-CcrLogRoot $_ }); codex = @($allCodexRoots | ForEach-Object { Format-CcrLogRoot $_ }); root = $Root }

        # The files of every listed account first - a cheap count that gives
        # the loader its total - then each account is read with them, the
        # loader moving file by file. Codex's running map is made once, for
        # all its accounts (up to v0.100: once per account).
        $load = $script:CcrLoad   # $null without a loader
        if ($load) { $load.Label = 'counting conversations' }
        $work = [System.Collections.Generic.List[object]]::new()
        if ($Tool -in 'claude', 'all') {
            foreach ($r in $claudeRoots) { $f = @(Get-CcrClaudeFiles $r); $work.Add([pscustomobject]@{ Tool = 'claude'; Root = $r; Files = $f; Count = $f.Count }) }
        }
        if ($Tool -in 'codex', 'all') {
            foreach ($r in $codexRoots) { $f = Get-CcrCodexFiles $r; $work.Add([pscustomobject]@{ Tool = 'codex'; Root = $r; Files = $f; Count = $f.Count }) }
        }
        # agy: one index for all its conversations; no account to narrow to,
        # so -Root leaves it out.
        if ($Tool -in 'agy', 'all' -and -not $Root) {
            $work.Add([pscustomobject]@{ Tool = 'agy'; Root = (Get-CcrAgyRoots); Files = $null; Count = 1 })
        }
        if ($load) { $load.Total = [long](($work | Measure-Object -Property Count -Sum).Sum) }
        $sessions = [System.Collections.Generic.List[object]]::new()
        $codexRunning = $null
        foreach ($w in $work) {
            $before = if ($load) { $load.Done } else { 0 }
            if ($load) { $load.Label = "$($w.Tool) $([char]0x00B7) $(if ($w.Root.Label) { $w.Root.Label } else { 'default' })" }
            $readClock = [Diagnostics.Stopwatch]::StartNew()
            $got = switch ($w.Tool) {
                'claude' { Get-CcrClaudeSession -Root $w.Root -Files $w.Files }
                'codex' {
                    $run = if (-not $w.Count) { @{} } else {
                        if ($null -eq $codexRunning) { $codexRunning = Get-CcrCodexRunningMap }
                        $codexRunning
                    }
                    Get-CcrCodexSession -Root $w.Root -Files $w.Files -Running $run
                }
                'agy' { Get-CcrAgySession }
            }
            foreach ($s in $got) { $sessions.Add($s) }
            Write-CcrLog list read @{ tool = $w.Tool; acct = $(if ($w.Tool -eq 'agy') { '' } else { "$($w.Root.Label)" }); files = [int]$w.Count; rows = @($got | Where-Object { $_ }).Count; ms = $readClock.ElapsedMilliseconds }
            if ($load) { $load.Done = $before + $w.Count }
        }
        if ($sessions.Count -eq 0 -and -not ($New -or $Panel -or $Continue)) {
            Stop-CcrLoader
            $absent = @('claude', 'codex' | Where-Object { -not (Get-Command $_ -CommandType Application, ExternalScript -ErrorAction SilentlyContinue) })
            Write-Warning "ccr: no sessions found.$(if ($absent.Count) { " Not installed on this PC: $($absent -join ', ') - ccr -Install $($absent[0]) installs it." })"
            return
        }

        $sorted = @($sessions | Sort-Object LastActivity -Descending)
        if ($Top -gt 0) { $sorted = @($sorted | Select-Object -First $Top) }
        Write-CcrLog list done @{ rows = $sessions.Count; shown = $sorted.Count; ms = $runClock.ElapsedMilliseconds }
    }
    finally { Stop-CcrLoader; $ProgressPreference = $prevProgress }

    if ($New -or $Panel -or $Continue) {
        # -n / -Panel: skip the session picker, go straight to the folder menu
        # (works with no session at all: the "here" row is always there).
        if ([Console]::IsInputRedirected -or [Console]::IsOutputRedirected) {
            Write-Error 'ccr: needs an interactive console.'
            return
        }
        $prevCtrlC = [Console]::TreatControlCAsInput
        [Console]::TreatControlCAsInput = $true
        $prevEnc = [Console]::OutputEncoding
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
        [Console]::Write("`e[?1049h`e[?25l")
        # Any text after `ccr -n` prefills the NAME box, after `ccr -Panel` the
        # question - never the folder filter. -Panel is Ctrl+P: the question
        # first, then the folder, then the agents.
        try {
            $newPick = if ($Continue) { Select-CcrPanelContinue -ClaudeRoots $allClaudeRoots -CodexRoots $allCodexRoots }
            elseif ($Panel) { Select-CcrPanel -Sessions $sorted -Question $filterText -ClaudeRoots $allClaudeRoots -CodexRoots $allCodexRoots }
            else {
                Select-CcrPath -Sessions $sorted -ClaudeRoots $claudeRoots -CodexRoots $codexRoots -InitialName $filterText `
                    -PanelClaudeRoots $allClaudeRoots -PanelCodexRoots $allCodexRoots
            }
        }
        finally {
            [Console]::Write("`e[?25h`e[?1049l")
            [Console]::OutputEncoding = $prevEnc
            [Console]::TreatControlCAsInput = $prevCtrlC
        }
        $picked = if ($newPick) { [pscustomobject]@{ NewSessionPath = $newPick.Path; NewSessionTool = $newPick.Tool; NewSessionName = $newPick.Name; NewSessionRoot = $newPick.Root; NewSessionModel = $newPick.Model; NewSessionPanel = $newPick.Panel; NewSessionQuestion = $newPick.Question; NewSessionResume = $newPick.Resume; NewSessionMessage = $newPick.Message } } else { $null }
    }
    else {
        $canMultiOpen = $IsWindows -or [bool]$env:TMUX
        # Token-usage defaults from ccr.json ("usageColumn": true starts the
        # picker with the column on, "usageHours": N sets the window); the
        # parameters win over the file.
        $cfgU = Get-CcrConfig
        if (-not $UsageHours) { $UsageHours = if ($cfgU -and [int]$cfgU.usageHours -gt 0) { [int]$cfgU.usageHours } else { 5 } }
        $usageDefault = [bool]$Usage -or [bool]($cfgU -and $cfgU.usageColumn)
        $picked = Select-CcrSession -Sessions $sorted -InitialFilter $filterText -NoMultiOpen:(-not $canMultiOpen) -ClaudeRoots $claudeRoots -CodexRoots $codexRoots -AllClaudeRoots $allClaudeRoots -AllCodexRoots $allCodexRoots -UsageHours $UsageHours -Usage:$usageDefault
    }
    if ($null -eq $picked) { Write-CcrLog picker cancel; Write-Host 'ccr: cancelled.'; return }
    if ($picked -isnot [System.Array] -and $picked.PSObject.Properties['Restart']) {
        Write-CcrLog picker restart
        # An account was added from inside the picker, or F5: run again from
        # the top with the same arguments, so the listing and the account
        # column reflect the new ccr.json and the conversations as they are now.
        $again = @{} + $PSBoundParameters
        if ($picked.Filter) { $again['Filter'] = @($picked.Filter) } else { $again.Remove('Filter') }
        Resume-CcSessions @again
        return
    }

    # With several accounts, a tool process must see the config dir of the
    # account its conversation belongs to (CLAUDE_CONFIG_DIR / CODEX_HOME). In
    # this shell that is a scoped env change around the call; in new tabs it
    # is prefixed to the command. Single-account tools get no override.
    function Get-CcrRootVar([string]$ToolName) {
        # agy: one dir and no variable for it, so never an override.
        switch ($ToolName) {
            'claude' { if ($multiClaude) { 'CLAUDE_CONFIG_DIR' } }
            'codex' { if ($multiCodex) { 'CODEX_HOME' } }
        }
    }
    # $Extra: more variables for that start (a local account's model tiers).
    function Get-CcrLaunchVars([string]$ToolName, [string]$RootPath, [System.Collections.IDictionary]$Extra) {
        $vars = [ordered]@{}
        $var = Get-CcrRootVar $ToolName
        if ($var -and $RootPath) { $vars[$var] = $RootPath }
        if ($Extra) { foreach ($k in $Extra.Keys) { $vars[$k] = "$($Extra[$k])" } }
        $vars
    }
    function Invoke-CcrWithRoot([string]$ToolName, [string]$RootPath, [scriptblock]$Body, [System.Collections.IDictionary]$Extra = $null) {
        $vars = Get-CcrLaunchVars $ToolName $RootPath $Extra
        if (-not $vars.Count) { & $Body; return }
        $prev = @{}
        foreach ($k in $vars.Keys) { $prev[$k] = [System.Environment]::GetEnvironmentVariable($k); [System.Environment]::SetEnvironmentVariable($k, $vars[$k]) }
        try { & $Body } finally { foreach ($k in $vars.Keys) { [System.Environment]::SetEnvironmentVariable($k, $prev[$k]) } }
    }
    function Get-CcrRootPrefix([string]$ToolName, [string]$RootPath, [string]$Shell, [System.Collections.IDictionary]$Extra = $null) {
        $vars = Get-CcrLaunchVars $ToolName $RootPath $Extra
        (@(foreach ($k in $vars.Keys) {
                    if ($Shell -eq 'sh') { "$k='$($vars[$k] -replace "'", "'\''")' " }
                    else { "`$env:$k='$($vars[$k] -replace "'", "''")'; " }
                }) -join '')
    }

    # New-conversation flow (Ctrl+N or -n): take over this tab, cc-style.
    $single = if ($picked -is [System.Array]) { $null } else { $picked }
    if ($single -and $single.PSObject.Properties['NewSessionPath']) {
        $dir = $single.NewSessionPath
        if ($single.NewSessionTool -eq 'panel') {
            # A panel runs its agents here, in this tab, without handing it over.
            # A MAP that goes on keeps its own agents: the remembered panel is
            # for new ones.
            $resume = if ($single.PSObject.Properties['NewSessionResume']) { $single.NewSessionResume } else { $null }
            $message = if ($single.PSObject.Properties['NewSessionMessage']) { "$($single.NewSessionMessage)" } else { '' }
            if (-not $WhatIfPreference -and -not $resume) { Save-CcrPanelDefault $single.NewSessionPanel }
            Invoke-CcrPanel -Panel $single.NewSessionPanel -Question $single.NewSessionQuestion -Folder $dir -Resume $resume -Message $message `
                -ClaudeRoots $allClaudeRoots -CodexRoots $allCodexRoots -MultiClaude:$multiClaude -MultiCodex:$multiCodex -WhatIf:$WhatIfPreference
            return
        }
        $newTool = "$($single.NewSessionTool)"
        if ($newTool -notin $script:CcrToolNames) { Write-Warning "ccr: unknown tool '$newTool'"; return }
        $newName = if ($single.PSObject.Properties['NewSessionName']) { "$($single.NewSessionName)".Trim() } else { '' }
        $newRoot = $null
        $toolRoots = switch ($newTool) { 'claude' { $claudeRoots } 'codex' { $codexRoots } 'agy' { @(Get-CcrAgyRoots) } }
        if (Get-CcrRootVar $newTool) {
            $lbl = "$($single.NewSessionRoot)"
            $newRoot = @($toolRoots | Where-Object { $_.Label -eq $lbl } | Select-Object -First 1)[0]
            if (-not $newRoot) { $newRoot = @($toolRoots | Where-Object Default | Select-Object -First 1)[0] }
        }
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
            Write-CcrLog launch new-failed @{ tool = $newTool; why = 'the folder no longer exists' }
            Write-Warning "ccr: folder no longer exists: $dir"
            return
        }
        if (-not (Get-Command $newTool -CommandType Application, ExternalScript -ErrorAction SilentlyContinue)) { Update-CcrSessionPath }
        if (-not (Get-Command $newTool -CommandType Application, ExternalScript -ErrorAction SilentlyContinue)) {
            Write-CcrLog launch new-failed @{ tool = $newTool; why = "$newTool is not installed" }
            Write-Warning "ccr: $newTool is not installed on this PC. Fix: ccr -Install $newTool   (or Ctrl+I in the picker)"
            return
        }
        $miss = if ($newRoot -and $newRoot.Local) { '' } else { Get-CcrAccountMissing $newTool $newRoot }
        if ($miss) { Write-CcrLog launch new-failed @{ tool = $newTool; acct = "$($newRoot.Label)"; why = $miss }; Write-Warning $miss; return }
        # A local account (Ollama only): checked again right before the start,
        # with its model; what the agent writes in a synced folder syncs.
        $newArgs = @(if ($newTool -eq 'claude' -and $newName) { '--name', $newName }
            if ($newTool -eq 'agy') { Get-CcrAgyTitleArgs })
        $newVars = $null
        if ($newRoot -and $newRoot.Local) {
            $newModel = if ($single.PSObject.Properties['NewSessionModel']) { "$($single.NewSessionModel)" } else { '' }
            $bad = Get-CcrLocalProblem $newTool $newRoot $newModel -Refresh
            if (-not $bad -and -not $newModel) { $bad = "ccr: no model chosen for the local $newTool account '$($newRoot.Label)'" }
            if ($bad) { Write-CcrLog launch new-failed @{ tool = $newTool; acct = "$($newRoot.Label)"; local = $true; why = $bad }; Write-Warning $bad; return }
            $judge = Initialize-CcrLocalJudge $newTool $newRoot $newModel
            if (-not $WhatIfPreference) { Add-CcrLocalWaits $newTool $newRoot.Path -AutoMode:([bool]$judge) }
            $newArgs += @(Get-CcrLocalArgs $newTool $newRoot.Path $newModel $newRoot.OllamaUrl)
            $newVars = Get-CcrLocalEnv $newTool $newModel $judge (Get-CcrLocalWindow $newTool $newRoot $newModel)
            if (Test-CcrSyncedPath $dir) {
                Write-Host "ccr: $dir is inside a synced folder - the files the agent writes there sync too (the conversation itself stays on this PC)." -ForegroundColor Yellow
                if (-not $WhatIfPreference) { Start-Sleep -Seconds 3 }
            }
            Set-CcrLocalLastModel $newTool $newRoot.Label $newModel
        }
        $nd = [ordered]@{ tool = $newTool; acct = "$($newRoot.Label)" }
        if ($newRoot -and $newRoot.Local) { $nd.local = $true; $nd.model = $newModel; $nd.judge = $judge }
        else { $nd.name = $newName; $nd.cwd = $dir; $nd.cmd = "$(Get-CcrRootPrefix $newTool $newRoot.Path 'pwsh' $newVars)$(Join-CcrArgv (@($newTool) + $newArgs) 'pwsh')" }
        $nd.dry = [bool]$WhatIfPreference
        Write-CcrLog launch new $nd
        $what = "start a new $newTool session here$(if ($newRoot) { " (account: $($newRoot.Label))" })"
        if ($PSCmdlet.ShouldProcess($dir, $what)) {
            Set-Location -LiteralPath $dir
            $tabTitle = if ($newName) { "$newTool $([char]0x00B7) $newName" } else { "$newTool $([char]0x00B7) new" }
            try { $Host.UI.RawUI.WindowTitle = $tabTitle } catch { }
            $toolClock = [Diagnostics.Stopwatch]::StartNew()
            Invoke-CcrWithRoot $newTool $newRoot.Path { & $newTool @newArgs } -Extra $newVars
            Write-CcrLog launch exited @{ tool = $newTool; acct = "$($newRoot.Label)"; code = $LASTEXITCODE; s = [Math]::Round($toolClock.Elapsed.TotalSeconds) }
        }
        else {
            "this tab: $(Get-CcrRootPrefix $newTool $newRoot.Path 'pwsh' $newVars)$(Join-CcrArgv (@($newTool) + $newArgs) 'pwsh')   (cd $dir)"
        }
        return
    }
    if (@($picked).Count -eq 0) { Write-CcrLog picker cancel; Write-Host 'ccr: cancelled.'; return }
    Write-CcrLog picker open @{ count = @($picked).Count }

    # Validate and build one launch entry per selection. Claude must run from
    # the recorded cwd (resume fails elsewhere); codex resumes from anywhere.
    # A tool that is not installed here (a codex conversation of the VS Code
    # extension, say, on a PC without the CLI) cannot resume anything.
    $absentTool = @{}
    foreach ($t in @(@($picked) | ForEach-Object { $_.Tool } | Select-Object -Unique)) {
        if (-not (Get-Command $t -CommandType Application, ExternalScript -ErrorAction SilentlyContinue)) {
            Update-CcrSessionPath
            if (-not (Get-Command $t -CommandType Application, ExternalScript -ErrorAction SilentlyContinue)) { $absentTool[$t] = $true }
        }
    }
    $launch = [System.Collections.Generic.List[object]]::new()
    foreach ($s in @($picked)) {
        if ($absentTool[$s.Tool]) {
            Write-Warning "ccr: skipping '$($s.Tool) $([char]0x00B7) $($s.Title)' - $($s.Tool) is not installed on this PC (ccr -Install $($s.Tool), or Ctrl+I in the picker)"
            Write-CcrLog launch skip -Session $s -Data @{ why = "$($s.Tool) is not installed" }
            continue
        }
        if ($s.SessionId -notmatch $(if ($s.Tool -eq 'agy') { $script:CcrAgyIdRe } else { '^[0-9a-fA-F-]{36}$' })) {
            Write-Warning "ccr: skipping '$($s.Title)' - unexpected session id '$($s.SessionId)'"
            Write-CcrLog launch skip -Session $s -Data @{ why = 'unexpected session id' }
            continue
        }
        $cwd = $s.Cwd
        if (-not $cwd -or -not (Test-Path -LiteralPath $cwd -PathType Container)) {
            # claude and agy resume from the folder the conversation belongs
            # to (agy lists and resumes by folder); codex resumes anywhere.
            if ($s.Tool -ne 'codex') {
                Write-Warning "ccr: skipping '$($s.Tool) $([char]0x00B7) $($s.Title)' - recorded folder no longer exists: $cwd"
                Write-CcrLog launch skip -Session $s -Data @{ why = 'the recorded folder no longer exists' }
                continue
            }
            Write-Warning "ccr: 'codex $([char]0x00B7) $($s.Title)' - recorded folder missing ($cwd), starting in $HOME"
            $cwd = $HOME
        }
        # Ctrl+Y, a copy: claude copies the transcript itself and takes the
        # name at the start; codex's copy is made right before the start
        # (New-CcrCodexFork, below), and <copy> stands for its id until then.
        # agy forks only from inside a session (/fork).
        $forkName = if ($s.PSObject.Properties['ForkName']) { "$($s.ForkName)" } else { '' }
        if ($forkName -and $s.Tool -eq 'agy') {
            Write-Warning "ccr: '$($s.Title)' - agy makes a copy only from inside the conversation (/fork); skipped"
            Write-CcrLog launch skip -Session $s -Data @{ why = 'agy copies only from inside (/fork)' }
            continue
        }
        # Model / effort flags only when the Shift+Enter page chose them;
        # otherwise the tool's own settings apply.
        $argv = @(switch ($s.Tool) {
                'claude' { if ($forkName) { 'claude', '--resume', $s.SessionId, '--fork-session', '--name', $forkName } else { 'claude', '--resume', $s.SessionId } }
                'codex' { if ($forkName) { 'codex', 'resume', '<copy>' } else { 'codex', 'resume', $s.SessionId } }
                'agy' { @('agy', '--conversation', $s.SessionId) + @(Get-CcrAgyTitleArgs) }
            })
        $lm = if ($s.PSObject.Properties['LaunchModel']) { "$($s.LaunchModel)" } else { '' }
        $le = if ($s.PSObject.Properties['LaunchEffort']) { "$($s.LaunchEffort)" } else { '' }
        $vars = $null
        $isLocal = [bool]($s.PSObject.Properties['Local'] -and $s.Local)
        $pool = switch ($s.Tool) { 'claude' { $allClaudeRoots } 'codex' { $allCodexRoots } 'agy' { @(Get-CcrAgyRoots) } }
        $rootPath = if ($s.PSObject.Properties['RootPath']) { $s.RootPath } else { $null }
        # Account mode: a TargetRoot label different from the row's own account
        # means "move this conversation there, then open it there" - between
        # local accounts (Ollama), or between accounts that talk to a cloud,
        # never from one kind to the other.
        $moveTo = $null
        $tgt = if ($s.PSObject.Properties['TargetRoot']) { "$($s.TargetRoot)" } else { '' }
        if ($tgt -and $tgt -ne "$($s.Root)") {
            $moveTo = @($pool | Where-Object { $_.Label -eq $tgt } | Select-Object -First 1)[0]
            if ($moveTo -and [bool]$moveTo.Local -ne $isLocal) { Write-Warning "ccr: '$($s.Title)' - conversations never move between a local account (Ollama) and one that talks to a cloud; skipped"; Write-CcrLog launch skip -Session $s -Data @{ why = "local and cloud accounts never mix ($tgt)" }; continue }
            if (-not $moveTo) { Write-Warning "ccr: no $($s.Tool) dir for account '$tgt' - '$($s.Title)' stays under '$($s.Root)'" }
            elseif ($s.Running) { Write-Warning "ccr: '$($s.Title)' is running - close it before moving it to '$tgt'; skipped"; Write-CcrLog launch skip -Session $s -Data @{ why = "running, not moved to $tgt" }; continue }
            elseif ($s.RunningOn) { Write-Warning "ccr: '$($s.Title)' is open on $($s.RunningOn) - close it there before moving it to '$tgt'; skipped"; Write-CcrLog launch skip -Session $s -Data @{ why = "open on $($s.RunningOn), not moved to $tgt" }; continue }
            elseif (-not $isLocal -and (Get-CcrAccountMissing $s.Tool $moveTo)) { Write-Warning "$(Get-CcrAccountMissing $s.Tool $moveTo)   '$($s.Title)' skipped, not moved."; Write-CcrLog launch skip -Session $s -Data @{ why = (Get-CcrAccountMissing $s.Tool $moveTo) }; continue }
            else { $rootPath = $moveTo.Path }
        }
        if ($isLocal) {
            # A local account (Ollama only): the model the conversation last
            # ran with, unless Shift+Enter picked another; checked here against
            # the account it opens under - the one Tab moves it to, if any.
            # None there (an old claude, nothing recorded yet): the model last
            # picked for that account on this PC, as Ctrl+N offers first.
            if (-not $lm) { $lm = Get-CcrSessionModel $s }
            $own = @($pool | Where-Object { $_.Local -and $_.Label -eq $s.Root })[0]
            $lroot = if ($moveTo) { $moveTo } else { $own }
            if (-not $lm -and $lroot) { $lm = Get-CcrLocalLastModel $s.Tool $lroot.Label }
            $bad = if (-not $lroot) { "ccr: the local account '$($s.Root)' is no longer in ccr.json" }
            elseif (-not $lm) { "ccr: no model found in the transcript, and none picked for '$($lroot.Label)' on this PC yet - Shift+Enter (or Ctrl+E) picks one" }
            else { Get-CcrLocalProblem $s.Tool $lroot $lm -Refresh }
            if ($bad) { Write-Warning "$bad   '$($s.Title)' skipped$(if ($moveTo) { ', not moved' })."; Write-CcrLog launch skip -Session $s -Data @{ why = $bad }; continue }
            # Moving it where it travels further than before: from its next
            # turn the whole conversation goes there, so ask first.
            if ($moveTo -and $own -and (Get-CcrOllamaReachRank $moveTo.OllamaUrl) -gt (Get-CcrOllamaReachRank $own.OllamaUrl)) {
                Write-Host "ccr: '$($s.Title)' moves from '$($own.Label)' (Ollama on $(Get-CcrOllamaPlace $own.OllamaUrl)) to '$($moveTo.Label)' (Ollama on $(Get-CcrOllamaPlace $moveTo.OllamaUrl)): from its next turn the whole conversation is sent to $($moveTo.OllamaUrl)." -ForegroundColor Yellow
                if (-not $WhatIfPreference -and (Read-Host 'Move it? [y/N]') -notmatch '^\s*(y|yes)\s*$') { Write-Host "ccr: '$($s.Title)' not moved, not opened."; Write-CcrLog launch skip -Session $s -Data @{ why = "the move to $($moveTo.Label) was declined" }; continue }
            }
            $judge = Initialize-CcrLocalJudge $s.Tool $lroot $lm
            if (-not $WhatIfPreference) { Add-CcrLocalWaits $s.Tool $lroot.Path -AutoMode:([bool]$judge) }
            $argv += @(Get-CcrLocalArgs $s.Tool $lroot.Path $lm $lroot.OllamaUrl)
            $vars = Get-CcrLocalEnv $s.Tool $lm $judge (Get-CcrLocalWindow $s.Tool $lroot $lm)
        }
        else { $argv += @(Get-CcrOverrideArgs $s.Tool $lm $le) }
        $cmd = Join-CcrArgv $argv 'pwsh'
        $cmdSh = Join-CcrArgv $argv 'sh'
        $launch.Add([pscustomobject]@{ Tool = $s.Tool; Title = $(if ($forkName) { $forkName } else { $s.Title }); Cwd = $cwd; Command = $cmd; CommandSh = $cmdSh; Argv = $argv; RootPath = $rootPath; Session = $s; MoveTo = $moveTo; Vars = $vars; Fork = $forkName; Model = $lm; Effort = $le })
    }
    if ($launch.Count -eq 0) { Write-CcrLog launch nothing; Write-Warning 'ccr: nothing to open.'; return }

    # The first selection takes over THIS tab (which would otherwise sit idle
    # at a prompt); the rest open as new tabs. With -NewWindow (Windows only),
    # or when not on an interactive console, everything goes to the terminal
    # backend instead: Windows Terminal on Windows, tmux windows elsewhere.
    if (-not $IsWindows) { $NewWindow = $false }
    $inline = $null
    $tabs = @($launch)
    if (-not $NewWindow -and -not [Console]::IsOutputRedirected) {
        $inline = $launch[0]
        $tabs = @($launch | Select-Object -Skip 1)
    }
    if ($tabs.Count -gt 0 -and -not $IsWindows -and -not $env:TMUX) {
        Write-Warning 'ccr: opening several sessions outside Windows needs tmux - only the first selection starts (in this tab).'
        $tabs = @()
    }

    $moves = @($launch | Where-Object MoveTo)
    $codexForks = @($launch | Where-Object { $_.Fork -and $_.Tool -eq 'codex' })
    $what = ($launch | ForEach-Object { "$($_.Tool):$($_.Title)$(if ($_.Fork) { " (a copy of '$($_.Session.Title)')" })$(if ($_.MoveTo) { " -> account $($_.MoveTo.Label)" })" }) -join ', '
    $go = $PSCmdlet.ShouldProcess($what, "open as terminal tabs$(if ($moves.Count) { ", re-homing $($moves.Count)" })")
    if ($go) {
        # Archived codex conversations first: codex will not resume (or ccr
        # move) one that is still in archived_sessions.
        foreach ($l in @($launch | Where-Object { $_.Session.PSObject.Properties['Archived'] -and $_.Session.Archived })) {
            try { Restore-CcrCodexArchived $l.Session; Write-Host "ccr: unarchived '$($l.Title)'" }
            catch { Write-CcrLog launch unarchive-failed -Session $l.Session -Err $_; Write-Warning "ccr: could not unarchive '$($l.Title)': $_" }
        }
        # Re-home first, so the resume finds the transcript in its new dir. A
        # failed move leaves the transcript where it was, so the launch falls
        # back to the source account instead of resuming in a dir without it.
        foreach ($m in $moves) {
            try {
                $null = Move-CcrSessionToRoot -Session $m.Session -TargetRoot $m.MoveTo
                Write-Host "ccr: moved '$($m.Title)' to account '$($m.MoveTo.Label)'"
                Write-CcrLog launch moved -Session $m.Session -Data @{ to = "$($m.MoveTo.Label)" }
            }
            catch {
                Write-CcrLog launch move-failed -Session $m.Session -Data @{ to = "$($m.MoveTo.Label)" } -Err $_
                Write-Warning "ccr: could not move '$($m.Title)' to '$($m.MoveTo.Label)': $_ - it opens under '$($m.Session.Root)' instead"
                $m.RootPath = $m.Session.RootPath
                $m.MoveTo = $null
            }
        }
        # Ctrl+Y on a codex row: its app-server makes and names the copy, and
        # the resume opens that. No copy, nothing opened.
        foreach ($l in $codexForks) {
            try {
                $newId = New-CcrCodexFork -RootPath $l.RootPath -SessionId $l.Session.SessionId -Name $l.Fork
                Write-Host "ccr: copied '$($l.Session.Title)' as '$($l.Fork)'"
                $l.Argv = @($l.Argv | ForEach-Object { if ($_ -eq '<copy>') { $newId } else { $_ } })
                $l.Command = Join-CcrArgv $l.Argv 'pwsh'
                $l.CommandSh = Join-CcrArgv $l.Argv 'sh'
            }
            catch {
                Write-CcrLog launch copy-failed -Session $l.Session -Err $_
                Write-Warning "ccr: could not copy '$($l.Session.Title)': $_"
                if ($inline -eq $l) { $inline = $null }
                $tabs = @($tabs | Where-Object { $_ -ne $l })
            }
        }
    }

    # wt.exe args as a flat array; ';' as its own element needs no escaping.
    # Built after the re-home step, so each command carries the dir the
    # transcript actually ended up in.
    $wtArgs = @()
    if ($IsWindows -and $tabs.Count -gt 0) {
        $wtArgs = if ($NewWindow) { @('-w', 'new') } else { @('-w', '0') }
        $first = $true
        foreach ($s in $tabs) {
            if (-not $first) { $wtArgs += ';' }
            $cwd = $s.Cwd.TrimEnd('\', '/')
            if ($cwd -match '^[A-Za-z]:$') { $cwd += '\' }   # bare "D:" is drive-relative
            $title = "$($s.Tool) $([char]0x00B7) $($s.Title)" -replace '["\;]', ' '
            if ($title.Length -gt 40) { $title = $title.Substring(0, 39) + [char]0x2026 }
            # wt.exe splits its whole command line on ';' - inside a quoted
            # argument too - so every ';' of the command a tab runs (the
            # account's env assignment carries one) must reach it as '\;',
            # or wt takes the rest for a subcommand of its own and fails
            # with "Impossibile trovare il file specificato". Other
            # backslashes, single quotes and [brackets] pass through as they
            # are (verified against wt 1.x); the title is stripped of ';'
            # further up.
            $tabCmd = ((Get-CcrRootPrefix $s.Tool $s.RootPath 'pwsh' $s.Vars) + $s.Command) -replace ';', '\;'
            $wtArgs += @('new-tab', '-d', $cwd, '--title', $title, 'pwsh.exe', '-NoExit', '-Command', $tabCmd)
            $first = $false
        }
    }

    # The debug log: every conversation and how it opens - the command too,
    # except for a local account's.
    foreach ($l in $launch) {
        $how = if ($l -eq $inline) { 'this tab' } elseif ($tabs -contains $l) { if ($IsWindows) { 'wt tab' } else { 'tmux window' } } else { 'not opened' }
        $d = [ordered]@{ how = $how }
        if ($l.MoveTo) { $d.to = "$($l.MoveTo.Label)" }
        if ($l.Fork) { $d.copy = $true }
        if ($l.Model) { $d.model = $l.Model }
        if ($l.Effort) { $d.effort = $l.Effort }
        if (-not ($l.Session.PSObject.Properties['Local'] -and $l.Session.Local)) { $d.cmd = (Get-CcrRootPrefix $l.Tool $l.RootPath 'pwsh' $l.Vars) + $l.Command }
        $d.dry = -not $go
        Write-CcrLog launch open -Session $l.Session -Data $d
    }
    if ($go) {
        if ($tabs.Count -gt 0) {
            if ($IsWindows) { wt.exe @wtArgs }
            else {
                # tmux runs the command via sh -c; the window closes when the
                # agent exits. Command text: fixed words, a validated uuid and any
                # model / effort picked with Shift+Enter, quoted for sh.
                foreach ($s in $tabs) { & tmux new-window -c $s.Cwd ((Get-CcrRootPrefix $s.Tool $s.RootPath 'sh' $s.Vars) + $s.CommandSh) }
            }
        }
        if ($inline) {
            # Run the first selection in this very shell, like `cc` does:
            # cd to the recorded folder and hand the tab over to the agent.
            Set-Location -LiteralPath $inline.Cwd
            try { $Host.UI.RawUI.WindowTitle = "$($inline.Tool) $([char]0x00B7) $($inline.Title)" } catch { }
            # SPLAT the argument list: claude resolves to the npm .ps1 shim,
            # which would receive a plain array argument as one value and
            # forward it to node as a single joined string.
            $exe = $inline.Argv[0]
            $exeArgs = @($inline.Argv | Select-Object -Skip 1)
            $toolClock = [Diagnostics.Stopwatch]::StartNew()
            Invoke-CcrWithRoot $inline.Tool $inline.RootPath { & $exe @exeArgs } -Extra $inline.Vars
            Write-CcrLog launch exited -Session $inline.Session -Data @{ code = $LASTEXITCODE; s = [Math]::Round($toolClock.Elapsed.TotalSeconds) }
        }
    }
    else {
        foreach ($m in $moves) { "move: $($m.Tool) $([char]0x00B7) $($m.Title)  ->  account '$($m.MoveTo.Label)' ($($m.MoveTo.Path))" }
        foreach ($l in $codexForks) { "copy: codex $([char]0x00B7) $($l.Session.Title)  ->  '$($l.Fork)'  (codex app-server: thread/fork, thread/name/set; <copy> = the copy's id)" }
        if ($inline) { "this tab: $(Get-CcrRootPrefix $inline.Tool $inline.RootPath 'pwsh' $inline.Vars)$($inline.Command)   (cd $($inline.Cwd))" }
        if ($tabs.Count -gt 0) {
            if ($IsWindows) { "wt.exe $($wtArgs -join ' ')" }
            else { foreach ($s in $tabs) { "tmux new-window -c $($s.Cwd) $((Get-CcrRootPrefix $s.Tool $s.RootPath 'sh' $s.Vars) + $s.CommandSh)" } }
        }
    }
}
