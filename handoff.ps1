<#
handoff.ps1 -- mechanizes the HAND OFF step of the Memory-Bank protocol (W1+W2, audit 2026-12-20).
The narrative stays with Cline; the mechanics live here. Wraps existing tools:

  LINT    Budget/integrity checks. Red lint BLOCKS everything else (exit 1).
          - activeContext.md <= 15 KB           - global rules total <= 20 KB
          - bank markdown-only (no scratch)     - INDEX.md exists and is fresh
          - ticket.md exists, <= 60 lines, has a "- [" progress log
  ARCHIVE Moves ticket.md -> archive\tickets\<TicketName>.md
  NEXT    Creates a new ticket.md skeleton (Status: ISSUED) in house format
  INDEX   Regenerates INDEX.md via <Project>\build\_bank_index.ps1 -Bank
  COMMIT  version.ps1 commit -Message <CommitMsg> (snapshot of <Project>)

Usage (typical full handoff -- lint always runs first):
  powershell -ExecutionPolicy Bypass -File handoff.ps1 -Bank <root>\memory-bank -Project <root> -TicketName "Phase 13.12 - short info" -NextTicket "13.13 -- next title" -Index -Commit -CommitMsg "what landed"
  Lint only:  ... -Bank <...> -LintOnly
#>
param(
  [Parameter(Mandatory=$true)][string]$Bank,
  [string]$Project,
  [switch]$LintOnly,
  [string]$TicketName,
  [string]$NextTicket,
  [switch]$Index,
  [switch]$Commit,
  [string]$CommitMsg = 'handoff'
)
$ErrorActionPreference = 'Stop'
$script:fails = 0
$RulesDir = 'C:\Users\jonat\Documents\Cline\Rules'
$Bank = (Get-Item -LiteralPath $Bank).FullName   # normalize; throws if missing

function Fail([string]$m){ Write-Host ('  FAIL  ' + $m); $script:fails++ }
function Ok([string]$m){ Write-Host ('  ok    ' + $m) }

# ---------------- LINT ----------------
Write-Host '== LINT =='

$ac = Join-Path $Bank 'activeContext.md'
if (Test-Path -LiteralPath $ac) {
  $kb = [math]::Round((Get-Item -LiteralPath $ac).Length / 1KB, 1)
  if ($kb -gt 15) { Fail ('activeContext.md {0} KB > 15 KB budget' -f $kb) } else { Ok ('activeContext.md {0} KB (<= 15)' -f $kb) }
} else { Fail 'activeContext.md missing' }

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

$tk = Join-Path $Bank 'ticket.md'
if (Test-Path -LiteralPath $tk) {
  $lines = @(Get-Content -LiteralPath $tk)
  if ($lines.Count -gt 60) { Fail ('ticket.md {0} lines > 60-line budget' -f $lines.Count) } else { Ok ('ticket.md {0} lines (<= 60)' -f $lines.Count) }
  if (-not ($lines -match '^\s*- \[')) { Fail 'ticket.md has no "- [ ]" progress-log checklist' } else { Ok 'ticket.md progress log present' }
} else { Fail 'ticket.md missing -- nothing to hand off' }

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
    $today = Get-Date -Format 'yyyy-MM-dd'
    $skel = @(
      ('# Ticket: ' + $NextTicket),
      '',
      ('> **Created:** ' + $today + ' | **Status:** ISSUED (queued at handoff, ' + $today + ')'),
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
    $idxScript = Join-Path $Project 'build\_bank_index.ps1'
    if (-not (Test-Path -LiteralPath $idxScript)) { Fail ('index script not found: ' + $idxScript) }
    else { & $idxScript -Bank $Bank | Out-Null; Ok 'INDEX.md regenerated' }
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