# CodeScope

**The frugal context toolkit** — scope out code, then take only the slice you need.

CodeScope is a single-file PowerShell tool that keeps AI-assisted coding sessions
alive by enforcing a **context budget**. When an LLM assistant works on a codebase,
its working memory is limited; stuffing whole files into it until the session dies
is the failure mode. CodeScope makes the frugal path mechanical:

> **size → map → grep → get** — never read a big file whole.

- `size` — weigh files/dirs first: KB, token estimate, and an honest *verdict*
  (`OK to read whole` / `EXCERPT-ONLY`); directory scans also list the
  EXCERPT-ONLY danger set, worst first
- `map` — a symbol map of a file or project: names + exact line ranges, **no bodies**
- `grep` — find *where* before reading *anywhere* (capped hits, optional context lines)
- `get` — pull exact numbered lines, or one whole symbol body
- `show` — signatures-only view of one file
- `head` / `tail` — big-file-safe first/last N lines (the build-log workflow)
- `log` — normalize UTF-16 redirected logs to UTF-8 no BOM so the above read cleanly
- `test` — built-in 13-case symbol-corpus self-check (run after ANY symbol-engine change)
- `guard` — PICK UP safety net: writes `<project>\CONTEXT-GUARD.md` — the
  pre-computed EXCERPT-ONLY deny-list (text threats only; binaries/model
  weights collapse into one summary line -- so rule-1 checks cost one small
  read) plus the bank-lint verdict, delegated to `handoff.ps1 -LintOnly`;
  exit 1 = FAIL

## Requirements

- Windows with PowerShell 5.1+ (no modules, no dependencies — one .ps1 file)

## Usage

```powershell
# Weigh before you read
CodeScope.ps1 size src\

# PICK UP safety net -- pre-computed deny-list manifest
CodeScope.ps1 guard C:\path\to\project

# Navigate a project in one cheap shot
CodeScope.ps1 map src\ -OutFile map.txt

# Find where, then pull the exact range
CodeScope.ps1 grep "function Parse-Config" src\ -ext .ps1
CodeScope.ps1 get src\parser.ps1 Parse-Config

# Check a build log without ingesting the crate
CodeScope.ps1 log build.log
CodeScope.ps1 tail build.log.u8 30

# Self-check after touching the symbol engine
CodeScope.ps1 test
```

## How it stays cheap

- Symbol extraction is heuristic regex (python, lua, ruby, brace-family
  C/C++/JS/TS/Go/Rust/PS, json, markdown) — no full parser, on purpose.
- Block comments (`/* */`) and C++ raw strings `R"delim( )delim"` are tracked,
  so braces/quotes inside them can't skew the map.
- Token estimate = chars / 4. Venvs/build/node_modules/third-party dirs and
  binaries are excluded automatically.
- Bulk output goes to files (`-OutFile`), keeping only signal in the terminal.

## Known limitations

- Heuristic regex, not a parser — exotic constructs may map imperfectly.
- `#` comments are not stripped (braces/quotes inside a `#` comment can skew
  a PowerShell map).
- Unknown languages: `map` prints "(no symbol pattern -- grep it)" and falls back.

## Test

```
CodeScope.ps1 test
-- test: 13 passed, 0 failed
RESULT: PASS
```

## Roadmap (ideas, not commitments)

- **All-OS availability** (2026-12-19): make CodeScope usable beyond Windows.
  - *Option A -- cheaper:* verify/patch for PowerShell 7 (`pwsh`), which runs on
    Windows, Linux, and macOS; the script is plain .NET regex + file IO, mostly
    portable already.
  - *Option B -- full:* a C++ port as a standalone exe -- zero dependencies,
    instant startup, embeddable in other tools. Corpus-first: port the 13 `test`
    cases as the specification before writing any engine code.
  - Either way, the 13-case corpus is the acceptance gate -- it encodes the
    hard-won edge cases (block comments, raw strings, phantom defs, quoting).

## Origin

Built out of necessity: three AI sessions died mid-task from context overflow
(185k / 139k / 140k tokens against a 131k limit). CodeScope is the librarian
that measures the books before any page gets carried over.