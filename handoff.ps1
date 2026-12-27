<#
handoff.ps1 -- mechanizes the HAND OFF step of the Memory-Bank protocol (W1+W2, audit 2026-12-20).
The narrative stays with Cline; the mechanics live here. Wraps existing tools:

  LINT    Budget/integrity checks. Red lint BLOCKS everything else (exit 1).
          - activeContext.md warn if >30 KB     - global rules total <= 20 KB (hard Fail)
          - bank markdown-only (no scratch)     - INDEX.md exists and is fresh
          - ticket.md exists, <= 60 lines, has a "- [" progress log
  PICKUP  Idempotent: flip ticket.md Status: ISSUED -> IN PROGRESS + Started
          date. No-op (still ok) if already IN PROGRESS; fails on any other
          status (DONE/BLOCKED/malformed header) instead of flipping blind.
          Runs BEFORE lint on purpose -- the session-start marker must not be
          blocked by budget lint; it only touches the Status:/Started: lines.
  ARCHIVE Moves ticket.md -> archive\tickets\<TicketName>.md
  NEXT    Creates a new ticket.md skeleton (plain Status:/Started: header)
  INDEX   Regenerates INDEX.md via _bank_index.ps1 -BankPath (looks for the
          script at <Project>\_bank_index.ps1, then <Project>\build\_bank_index.ps1)
  COMMIT  version.ps1 commit -Message <CommitMsg> (snapshot of <Project>)

Usage (typical full handoff -- lint always runs first):
  powershell -ExecutionPolicy Bypass -File handoff.ps1 -Bank <root>\memory-bank -Project <root> -TicketName "Phase 13.12 - short info" -NextTicket "13.13 -- next title" -Index -Commit -CommitMsg "what landed"
  Lint only:  ... -Bank <...> -LintOnly
  Pickup:     ... -Bank <...> -Pickup   (session start: ISSUED -> IN PROGRESS)

-ForeignSchema (T7, 2026-12-23): for banks that deliberately use a DIFFERENT
  schema (e.g. sylvara: PROJECT/PRODUCT/SYSTEM/ACTIVE_CONTEXT.md contract,
  no ticket.md). Explicit opt-in switch -- lint then checks the foreign
  contract (ACTIVE_CONTEXT.md must exist) and SKIPS the canonical-schema
  checks (activeContext.md budget, ticket.md contract) with a loud WARN.
  Never auto-detected on purpose: switching schemas must be a decision, not
  an accident. Global checks (rules budget, markdown-only, INDEX fresh)
  still apply.

T4 CONTRACT AUDIT (2026-12-23) -- from the T1 failure-mode list:
  Path coupling (FIXED here): $RulesDir was hardcoded (now a param, global
   default kept); -Index assumed llm-harness layout <Project>\build\... AND
   called the script with -Bank, but the toolkit's _bank_index.ps1 (T3) is
   stamped at the project root and takes -BankPath. Both fixed: root-first
   lookup, -BankPath call.
  -Root default trap (FIXED here): this script never guesses a root -- -Bank
   is mandatory; -Project is only used for -Index/-Commit and fails loudly
   when missing.
  init clobber / exclude-list drift: NOT handoff.ps1's surface -- already
   handled by init-project.ps1 preflight (T3) and version.ps1
   -Exclude/.versionignore externalization (T1). Documented, nothing to fix.
  Ticket header: ONE canonical format = plain "Status:"/"Started:" lines
   (T1 decision), matching bank-template\ticket.md. The NEXT skeleton used to
   emit "> **Created:** ... | **Status:** ..." -- now emits the plain form.
#>
param(
  [Parameter(Mandatory=$true)][string]$Bank,
  [string]$Project,
  [switch]$LintOnly,
  [switch]$Pickup,
  [switch]$ForeignSchema,
  [string]$TicketName,
  [string]$NextTicket,
  [switch]$Index,
  [switch]$Commit,
  [string]$CommitMsg = 'handoff',
  [string]$RulesDir
)
$ErrorActionPreference = 'Stop'
if (-not $RulesDir) { $RulesDir = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'Rules' }
$script:fails = 0
$Bank = (Get-Item -LiteralPath $Bank).FullName   # normalize; throws if missing
$tk = Join-Path $Bank 'ticket.md'

function Fail([string]$m){ Write-Host ('  FAIL  ' + $m); $script:fails++ }
function Ok([string]$m){ Write-Host ('  ok    ' + $m) }

# ---------------- PICKUP (before lint -- see header note) ----------------
if ($Pickup) {
  if (-not (Test-Path -LiteralPath $tk)) { Fail 'ticket.md not found -- nothing to pick up' }
  else {
    $bytes = [System.IO.File]::ReadAllBytes($tk)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $content = [System.IO.File]::ReadAllText($tk)
    if ($content -match '(?m)^Status:[ \t]*IN PROGRESS') {
      Ok 'ticket already IN PROGRESS -- no flip needed (idempotent)'
    }
    elseif ($content -match '(?m)^Status:[ \t]*ISSUED') {
      $today = Get-Date -Format 'yyyy-MM-dd'
      # Line-based edit: preserves the file's own newline style (\r\n vs \n)
      # and avoids the (?m)$ vs \r trap that silently skips the Started: fill.
      $nl = if ($content.Contains("`r`n")) { "`r`n" } else { "`n" }
      $lines = $content -split "`r`n|`n"
      for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^Status:[ \t]*ISSUED') { $lines[$i] = 'Status: IN PROGRESS' }
        elseif ($lines[$i] -match '^Started:[ \t]*$') { $lines[$i] = 'Started: ' + $today }
      }
      [System.IO.File]::WriteAllText($tk, [string]::Join($nl, $lines), (New-Object System.Text.UTF8Encoding($hasBom)))
      Ok ('ticket picked up: ISSUED -> IN PROGRESS, Started: ' + $today)
    }
    else {
      Fail 'no plain "Status: ISSUED" header -- canonical format is plain Status:/Started: lines (see bank-template\ticket.md); fix the header first'
    }
  }
}

# ---------------- LINT ----------------
Write-Host '== LINT =='

if ($ForeignSchema) {
  # Foreign-schema contract (T7): ACTIVE_CONTEXT.md is sylvara's "what to do
  # next" source of truth; existence is the foreign equivalent of the
  # activeContext.md + ticket.md checks below.
  $fa = Join-Path $Bank 'ACTIVE_CONTEXT.md'
  if (Test-Path -LiteralPath $fa) { Ok 'foreign schema: ACTIVE_CONTEXT.md present' } else { Fail 'foreign schema marker missing: ACTIVE_CONTEXT.md' }
  Write-Host '  warn  -ForeignSchema: canonical checks skipped (activeContext.md budget, ticket.md contract)' -ForegroundColor Yellow
}
else {
  $ac = Join-Path $Bank 'activeContext.md'
  if (Test-Path -LiteralPath $ac) {
    $kb = [math]::Round((Get-Item -LiteralPath $ac).Length / 1KB, 1)
    if ($kb -gt 30) { Write-Host ('  warn  activeContext.md {0} KB > 30 KB -- symptom that archiving lapsed; slim at PICK UP' -f $kb) -ForegroundColor Yellow } else { Ok ('activeContext.md {0} KB' -f $kb) }
  } else { Fail 'activeContext.md missing' }
}

if (Test-Path -LiteralPath $RulesDir) {
  $rkb = [math]::Round(((Get-ChildItem -LiteralPath $RulesDir -File | Measure-Object -Property Length -Sum).Sum) / 1KB, 1)
  if ($rkb -gt 20) { Fail ('global rules total {0} KB > 20 KB budget' -f $rkb) } else { Ok ('global rules {0} KB (<= 20)' -f $rkb) }
} else { Fail 'rules directory not found' }

$bad = @(Get-ChildItem -LiteralPath $Bank -Recurse -File | Where-Object { $_.Extension -ne '.md' })
if ($bad.Count -gt 0) { foreach ($f in $bad) { Fail ('non-markdown in bank: ' + $f.FullName.Substring($Bank.Length + 1)) } }
else { Ok 'bank is markdown-only' }

$idx = Join-Path $Bank 'INDEX.md'
if (Test-Path -LiteralPath $idx) {
  $ixTime = (Get-Item -LiteralPath $idx).LastWriteTime
  $stale = @(Get-ChildItem -LiteralPath $Bank -Recurse -File -Filter *.md | Where-Object { $_.Name -ne 'INDEX.md' -and $_.LastWriteTime -gt $ixTime })
  if ($stale.Count -gt 0) { if ($Index) { Write-Host ('  warn  INDEX.md stale (' + $stale.Count + ' file(s)) -- regenerating via -Index below') } else { Fail ('INDEX.md older than ' + $stale.Count + ' bank md file(s) -- run -Index') } } else { Ok 'INDEX.md fresh' }
} else { Fail 'INDEX.md missing' }

if (-not $ForeignSchema) {
  if (Test-Path -LiteralPath $tk) {
    $lines = @(Get-Content -LiteralPath $tk)
    if ($lines.Count -gt 60) { Fail ('ticket.md {0} lines > 60-line budget' -f $lines.Count) } else { Ok ('ticket.md {0} lines (<= 60)' -f $lines.Count) }
    if (-not ($lines -match '^\s*- \[')) { Fail 'ticket.md has no "- [ ]" progress-log checklist' } else { Ok 'ticket.md progress log present' }
  } else { Fail 'ticket.md missing -- nothing to hand off' }
}

if ($script:fails -gt 0) {
  Write-Host ("`nLINT: {0} FAIL(s) -- handoff BLOCKED. Fix, then re-run." -f $script:fails) -ForegroundColor Red
  exit 1
}
Write-Host 'LINT: all green.' -ForegroundColor Green
if ($LintOnly) { exit 0 }

# ---------------- ARCHIVE ----------------
if ($TicketName) {
  if (-not (Test-Path -LiteralPath $tk)) { Fail 'ticket.md not found -- cannot archive' }
  else {
    $ad = Join-Path $Bank 'archive\tickets'
    New-Item -ItemType Directory -Force -Path $ad | Out-Null
    if ($TicketName -notmatch '\.md$') { $TicketName = $TicketName + '.md' }
    $dest = Join-Path $ad $TicketName
    if (Test-Path -LiteralPath $dest) { Fail ('archive target already exists: ' + $TicketName) }
    else { Move-Item -LiteralPath $tk -Destination $dest; Ok ('ticket archived -> archive\tickets\' + $TicketName) }
  }
}

# ---------------- NEXT-TICKET SKELETON ----------------
if ($NextTicket) {
  if (Test-Path -LiteralPath $tk) { Fail 'ticket.md still exists -- refusing to overwrite (archive first?)' }
  else {
    $skel = @(
      ('# Ticket: ' + $NextTicket),
      '',
      'Status: ISSUED',
      'Started: ',
      '',
      '## Progress log (update as you go -- this is THE resume point; never stall silently)',
      '- [ ] 1. <step>',
      '',
      '## What',
      '<goal and why -- one short paragraph>',
      '',
      '## Pull',
      '<files to read, via INDEX.md line ranges>',
      '',
      '## Touch',
      '<files this ticket may change -- surgical scope>',
      '',
      '## Done when',
      '<verifiable completion criteria>',
      '',
      '## Notes',
      '<invariants, gotchas, solutions.md pointers>'
    )
    [System.IO.File]::WriteAllLines($tk, [string[]]$skel, (New-Object System.Text.UTF8Encoding($true)))
    Ok 'new ticket.md skeleton created (ISSUED) -- fill in the steps'
  }
}

# ---------------- INDEX ----------------
if ($Index) {
  if (-not $Project) { Fail '-Index needs -Project (root containing build\_bank_index.ps1)' }
  else {
    $idxScript = Join-Path $Project '_bank_index.ps1'
    if (-not (Test-Path -LiteralPath $idxScript)) { $idxScript = Join-Path $Project 'build\_bank_index.ps1' }
    if (-not (Test-Path -LiteralPath $idxScript)) { Fail ('index script not found at ' + (Join-Path $Project '_bank_index.ps1') + ' or ' + (Join-Path $Project 'build\_bank_index.ps1')) }
    else { & $idxScript -BankPath $Bank | Out-Null; Ok 'INDEX.md regenerated' }
  }
}

# ---------------- COMMIT ----------------
if ($Commit) {
  if (-not $Project) { Fail '-Commit needs -Project' }
  else {
    $vps = Join-Path $Project 'version.ps1'
    if (-not (Test-Path -LiteralPath $vps)) { Fail ('version.ps1 not found: ' + $vps) }
    else { & $vps commit -Message $CommitMsg; Ok ('version.ps1 snapshot: ' + $CommitMsg) }
  }
}

if ($script:fails -gt 0) { Write-Host ("`nDONE WITH {0} FAIL(s)." -f $script:fails); exit 1 }
Write-Host "`nHANDOFF MECHANICS COMPLETE. Narrative (bank updates, solutions.md, next ticket) = Cline's job."
exit 0
