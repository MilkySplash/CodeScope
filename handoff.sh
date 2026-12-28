#!/usr/bin/env bash
#
# handoff.sh -- mechanizes the HAND OFF step of the Memory-Bank protocol.
# Native bash port of handoff.ps1 (context-toolkit). LINT + PICKUP + ARCHIVE +
# NEXT are pure bash (coreutils/grep/sed/find). INDEX prefers the native
# _bank_index.sh (pwsh _bank_index.ps1 fallback); COMMIT still delegates to
# version.ps1 (project-toolkit) until that is ported.
#
# Usage:
#   ./handoff.sh -Bank <root>/memory-bank -LintOnly
#   ./handoff.sh -Bank <root>/memory-bank -Pickup
#   ./handoff.sh -Bank <root>/memory-bank -Project <root> -TicketName "..." -NextTicket "..." -Index -Commit -CommitMsg "what landed"
#
# Linux notes:
#   - activeContext.md size is a WARN at >30 KB (not a hard Fail) -- per the
#     committed rules, bloat is a symptom to archive, not a byte-gate.
#   - The global-rules 20 KB cap remains a hard Fail (Context-Budget rule 8).
#   - INDEX is native (_bank_index.sh); only COMMIT still shells out to pwsh (version.ps1).

set -uo pipefail

# ---- args ----
Bank="" Project="" RulesDir="" CommitMsg="handoff"
LintOnly=0 Pickup=0 ForeignSchema=0 Index=0 Commit=0
TicketName="" NextTicket=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    -Bank)          Bank="${2:--Bank needs a value}"; shift 2;;
    -Project)       Project="${2:--Project needs a value}"; shift 2;;
    -RulesDir)      RulesDir="${2:--RulesDir needs a value}"; shift 2;;
    -CommitMsg)     CommitMsg="${2:--CommitMsg needs a value}"; shift 2;;
    -TicketName)    TicketName="${2:--TicketName needs a value}"; shift 2;;
    -NextTicket)    NextTicket="${2:--NextTicket needs a value}"; shift 2;;
    -LintOnly)      LintOnly=1; shift;;
    -Pickup)        Pickup=1; shift;;
    -ForeignSchema) ForeignSchema=1; shift;;
    -Index)         Index=1; shift;;
    -Commit)        Commit=1; shift;;
    -h|--help)
      cat <<'HELP'
handoff.sh -- memory-bank handoff mechanics (native bash port of handoff.ps1).
Usage: handoff.sh -Bank <memory-bank-dir> [options]
  -LintOnly        Run LINT only, then exit.
  -Pickup          Flip ticket ISSUED -> IN PROGRESS (idempotent).
  -ForeignSchema   Foreign-schema bank (ACTIVE_CONTEXT.md); skip canonical checks.
  -TicketName N    Archive ticket.md -> archive/tickets/N.md
  -NextTicket N    Create new ticket.md skeleton (refuses if exists).
  -Index           Regenerate INDEX.md (needs -Project; native _bank_index.sh, pwsh .ps1 fallback).
  -Commit          Snapshot (needs -Project; delegates to version.ps1).
  -CommitMsg M     Commit message (default: handoff).
  -RulesDir D      Override rules dir (default: <repo>/Rules).
HELP
      exit 0;;
    *) echo "handoff.sh: unknown argument: $1" >&2; exit 2;;
  esac
done

# ---- defaults ----
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -z "$RulesDir" ]] && RulesDir="$(cd "$script_dir/../.." && pwd)/Rules"

fails=0
fail() { printf '  FAIL  %s\n' "$1"; fails=$((fails+1)); }
ok()   { printf '  ok    %s\n' "$1"; }
warn() { printf '  warn  %s\n' "$1"; }

# ---- validate ----
if [[ -z "$Bank" ]]; then
  echo "handoff.sh: -Bank is mandatory (path to memory-bank dir)" >&2; exit 2
fi
if [[ ! -d "$Bank" ]]; then
  echo "handoff.sh: bank directory not found: $Bank" >&2; exit 2
fi
Bank="$(cd "$Bank" && pwd)"
tk="$Bank/ticket.md"

# ---------------- PICKUP (before lint -- session-start marker must not be blocked) ----------------
if [[ $Pickup -eq 1 ]]; then
  if [[ ! -f "$tk" ]]; then
    fail "ticket.md not found -- nothing to pick up"
  elif grep -qE '^Status:[[:space:]]*IN PROGRESS' "$tk"; then
    ok "ticket already IN PROGRESS -- no flip needed (idempotent)"
  elif grep -qE '^Status:[[:space:]]*ISSUED' "$tk"; then
    today="$(date +%Y-%m-%d)"
    sed -i -e 's/^Status:[[:space:]]*ISSUED/Status: IN PROGRESS/' \
           -e 's/^Started:[[:space:]]*$/Started: '"$today"'/' "$tk"
    ok "ticket picked up: ISSUED -> IN PROGRESS, Started: $today"
  else
    fail 'no plain "Status: ISSUED" header -- canonical format is plain Status:/Started: lines (see bank-template/ticket.md); fix the header first'
  fi
fi
# ---------------- LINT ----------------
echo '== LINT =='

if [[ $ForeignSchema -eq 1 ]]; then
  fa="$Bank/ACTIVE_CONTEXT.md"
  if [[ -f "$fa" ]]; then ok "foreign schema: ACTIVE_CONTEXT.md present"; else fail "foreign schema marker missing: ACTIVE_CONTEXT.md"; fi
  warn "-ForeignSchema: canonical checks skipped (activeContext.md budget, ticket.md contract)"
else
  ac="$Bank/activeContext.md"
  if [[ -f "$ac" ]]; then
    kb="$(awk -v b="$(wc -c < "$ac")" 'BEGIN{printf "%.1f", b/1024}')"
    # WARN (not Fail) at >30 KB -- bloat is a symptom to archive, not a byte-gate (committed rules).
    if awk -v k="$kb" 'BEGIN{exit !(k>30)}'; then
      warn "activeContext.md ${kb} KB > 30 KB -- symptom that archiving lapsed; slim at PICK UP"
    else
      ok "activeContext.md ${kb} KB"
    fi
  else
    fail "activeContext.md missing"
  fi
fi

if [[ -d "$RulesDir" ]]; then
  rkb="$(find "$RulesDir" -maxdepth 1 -type f -printf '%s\n' | awk '{s+=$1} END{printf "%.1f", s/1024}')"
  if awk -v k="$rkb" 'BEGIN{exit !(k>20)}'; then fail "global rules total ${rkb} KB > 20 KB budget"; else ok "global rules ${rkb} KB (<= 20)"; fi
else
  fail "rules directory not found: $RulesDir"
fi

# bank markdown-only (recursive; non-.md files are a FAIL)
bad=()
while IFS= read -r -d '' f; do bad+=("$f"); done < <(find "$Bank" -type f ! -name '*.md' -print0)
if [[ ${#bad[@]} -gt 0 ]]; then
  for f in "${bad[@]}"; do fail "non-markdown in bank: $(realpath --relative-to="$Bank" "$f" 2>/dev/null || printf '%s' "$f")"; done
else
  ok "bank is markdown-only"
fi

# INDEX.md freshness
idx="$Bank/INDEX.md"
if [[ -f "$idx" ]]; then
  stale=()
  while IFS= read -r -d '' f; do stale+=("$f"); done < <(find "$Bank" -name '*.md' ! -name 'INDEX.md' -newer "$idx" -print0)
  if [[ ${#stale[@]} -gt 0 ]]; then
    if [[ $Index -eq 1 ]]; then warn "INDEX.md stale (${#stale[@]} file(s)) -- regenerating via -Index below"; else fail "INDEX.md older than ${#stale[@]} bank md file(s) -- run -Index"; fi
  else
    ok "INDEX.md fresh"
  fi
else
  fail "INDEX.md missing"
fi

if [[ $ForeignSchema -eq 0 ]]; then
  if [[ -f "$tk" ]]; then
    nlines="$(wc -l < "$tk")"
    if [[ $nlines -gt 60 ]]; then fail "ticket.md ${nlines} lines > 60-line budget"; else ok "ticket.md ${nlines} lines (<= 60)"; fi
    if grep -qE '^[[:space:]]*- \[' "$tk"; then ok "ticket.md progress log present"; else fail 'ticket.md has no "- [ ]" progress-log checklist'; fi
  else
    fail "ticket.md missing -- nothing to hand off"
  fi
fi

if [[ $fails -gt 0 ]]; then
  printf '\nLINT: %d FAIL(s) -- handoff BLOCKED. Fix, then re-run.\n' "$fails"
  exit 1
fi
echo 'LINT: all green.'
if [[ $LintOnly -eq 1 ]]; then exit 0; fi
# ---------------- ARCHIVE ----------------
if [[ -n "$TicketName" ]]; then
  if [[ ! -f "$tk" ]]; then
    fail "ticket.md not found -- cannot archive"
  else
    ad="$Bank/archive/tickets"
    mkdir -p "$ad"
    [[ "$TicketName" != *.md ]] && TicketName="${TicketName}.md"
    dest="$ad/$TicketName"
    if [[ -e "$dest" ]]; then fail "archive target already exists: $TicketName"; else mv "$tk" "$dest"; ok "ticket archived -> archive/tickets/$TicketName"; fi
  fi
fi

# ---------------- NEXT-TICKET SKELETON ----------------
if [[ -n "$NextTicket" ]]; then
  if [[ -f "$tk" ]]; then
    fail "ticket.md still exists -- refusing to overwrite (archive first?)"
  else
    cat > "$tk" <<EOF
# Ticket: $NextTicket

Status: ISSUED
Started: 

## Progress log (update as you go -- this is THE resume point; never stall silently)
- [ ] 1. <step>

## What
<goal and why -- one short paragraph>

## Pull
<files to read, via INDEX.md line ranges>

## Touch
<files this ticket may change -- surgical scope>

## Done when
<verifiable completion criteria>

## Notes
<invariants, gotchas, solutions.md pointers>
EOF
    ok "new ticket.md skeleton created (ISSUED) -- fill in the steps"
  fi
fi

# ---------------- INDEX (prefers native _bank_index.sh; pwsh _bank_index.ps1 fallback) ----------------
if [[ $Index -eq 1 ]]; then
  if [[ -z "$Project" ]]; then
    fail "-Index needs -Project (root to index, and to locate the index script)"
  else
    # Prefer a native bash generator: a stamped copy in the project, else the
    # canonical sibling project-toolkit copy. Fall back to the pwsh .ps1.
    prjTk="$(cd "$script_dir/../project-toolkit" 2>/dev/null && pwd)"
    idxScript=""
    for cand in "$Project/_bank_index.sh" "$Project/build/_bank_index.sh" \
                "$prjTk/_bank_index.sh" "$Project/_bank_index.ps1" "$Project/build/_bank_index.ps1"; do
      [[ -f "$cand" ]] && { idxScript="$cand"; break; }
    done
    if [[ -z "$idxScript" ]]; then
      fail "index script not found (looked for _bank_index.sh/.ps1 in $Project, $Project/build, and project-toolkit)"
    elif [[ "$idxScript" == *.sh ]]; then
      if "$idxScript" -BankPath "$Bank" >/dev/null 2>&1; then
        ok "INDEX.md regenerated (via _bank_index.sh)"
      else
        fail "index regeneration failed ($(basename "$idxScript"))"
      fi
    elif command -v pwsh >/dev/null 2>&1; then
      if pwsh "$idxScript" -BankPath "$Bank" >/dev/null 2>&1; then
        ok "INDEX.md regenerated (via _bank_index.ps1)"
      else
        fail "index regeneration failed ($(basename "$idxScript"))"
      fi
    else
      fail "-Index fallback needs pwsh (to run $(basename "$idxScript"))"
    fi
  fi
fi

# ---------------- COMMIT (delegates to version.ps1 -- project-toolkit, deferred) ----------------
if [[ $Commit -eq 1 ]]; then
  if [[ -z "$Project" ]]; then
    fail "-Commit needs -Project"
  elif ! command -v pwsh >/dev/null 2>&1; then
    fail "-Commit needs pwsh (to run the not-yet-ported version.ps1)"
  else
    vps="$Project/version.ps1"
    if [[ ! -f "$vps" ]]; then
      fail "version.ps1 not found: $vps"
    elif pwsh "$vps" commit -Message "$CommitMsg"; then
      ok "version.ps1 snapshot: $CommitMsg"
    else
      fail "version.ps1 commit failed"
    fi
  fi
fi

if [[ $fails -gt 0 ]]; then printf '\nDONE WITH %d FAIL(s).\n' "$fails"; exit 1; fi
printf '\n%s\n' "HANDOFF MECHANICS COMPLETE. Narrative (bank updates, solutions.md, next ticket) = Cline's job."
exit 0