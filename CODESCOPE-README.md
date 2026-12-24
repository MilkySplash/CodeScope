# CodeScope.ps1 -- command reference

> Moved out of the global ruleset 2026-12-20 (ruleset budget). On-demand reference for
> `C:\Users\jonat\Documents\Cline\Tools\context-toolkit\CodeScope.ps1`. The mandate stays
> in `Context-Budget.md`: use CodeScope for big-file analysis -- workflow **size -> map ->
> grep -> get**, never read a big file whole. Run: `powershell -ExecutionPolicy Bypass -File <CodeScope.ps1> <cmd> ...`

| Command | What it gives you | Use it for |
|---|---|---|
| `size <path...>` | Per-extension file counts, KB, token estimate, verdict (`OK to read whole` / `EXCERPT-ONLY`); dir scans also list the EXCERPT-ONLY set, worst first (cap 25) | Decide read-vs-map BEFORE reading anything |
| `map <path> [-OutFile F] [-ext .py,.ts]` | Symbol map: names + exact line ranges, NO bodies. Writes to file if `-OutFile` given (preferred for big projects; warns >30 KB inline) | Navigate a project in one cheap shot (llm-harness: ~460k tok raw → ~18k tok map) |
| `grep <pattern> [path] [-ext ...] [-Ctx n \| -A n \| -B n] [-OutFile F]` | `file:line: match`, capped at 200 hits; context lines around hits; `-OutFile` writes bulk hits to a file | Find WHERE before reading ANYWHERE; context saves the grep→get round-trip; explicit paths INTO excluded dirs (third_party etc.) are honored |
| `show <file>` | Signatures-only view of one file | Choose which symbol/range to pull |
| `get <file> <START-END \| symbol>` | Exact numbered lines: one range or one whole symbol body | The ONLY way to ingest code from an EXCERPT-ONLY file |
| `head <file> [n=30]` / `tail <file> [n=30]` | First/last n numbered lines | The rule-3/4 log workflow: tail a build log, grep its failure lines |
| `test [verbose]` | Runs the built-in symbol corpus (block comments, strings, C++ raw strings, lua/ruby/python/ps-quoting, quoted comment tokens, hyphenated names, phantom-def `Forbid`) — PASS/FAIL per case; positional `verbose` dumps the actual map on FAIL | After ANY change to the symbol engine in CodeScope.ps1 |
| `guard <project-root> [-OutFile F] [-Bank <memory-bank-dir>] [-ForeignSchema]` | Writes `<project>\CONTEXT-GUARD.md`: EXCERPT-ONLY deny-list (pre-computed TEXT threats only; non-text/huge files -- model weights, archives -- collapse into ONE summary line instead of table rows) + bank-lint verdict delegated to `handoff.ps1 -LintOnly` (no duplicated checks); exit 1 = lint FAIL. `-ForeignSchema` (T8) forwards T7's opt-in switch for foreign-schema banks (e.g. sylvara: ACTIVE_CONTEXT.md, no ticket.md -- without it guard SKIPS the lint); explicit, never auto-detected | PICK UP safety net: the deny-list costs ONE small manifest read instead of a re-scan; gitignore the manifest in VCS projects |
| `log <file> [-OutFile F]` | Sniffs encoding (BOM + null-byte heuristic), writes a UTF-8 no-BOM copy `<file>.u8`; no-op if already UTF-8 | PowerShell `>` writes UTF-16 — normalize BEFORE head/tail/grep on redirected logs |

Notes: token estimate = chars/4; venvs/build/node_modules/third-party dirs and binaries are excluded automatically (unless a grep path points INSIDE one on purpose); symbol extraction is heuristic regex covering python/lua/ruby/brace-family/json/markdown — block comments and C++ raw strings are tracked, and `map` prints "(no symbol pattern -- grep it)" when a code file yields nothing. Known flags: use `-OutFile`, not `-o`, and `-Ctx`, not `-C` — PowerShell prefix-resolves short flags against `-Command`/`-OutVariable`/`-OutBuffer` before `$Rest` binding and hijacks them.