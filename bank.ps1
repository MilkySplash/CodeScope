<#
bank.ps1 -- ONE entry point for memory-bank operations across every project.
Phase 13.69 (bank hardening [C]). Wraps, never replaces, the existing tools:

  handoff.ps1     -> lint / pickup / archive / index / commit  (context-toolkit)
  CodeScope.ps1   -> guard (EXCERPT-ONLY deny-list + bank lint)(context-toolkit)
  _bank_index.ps1 -> INDEX.md regeneration                     (project-toolkit)

Subcommands
  status   Per-bank health snapshot: ticket state, sizes vs budgets, INDEX
           freshness, CONTEXT-GUARD age. Read-only; never blocks.
  lint     handoff.ps1 -LintOnly per bank. Exit 1 if ANY bank fails.
  index    Regenerate INDEX.md per bank (calls _bank_index.ps1 DIRECTLY).
  guard    CodeScope.ps1 guard per bank -> <project>\CONTEXT-GUARD.md.
  backup   Zip the Cline tree + configured banks into backupDir, then VERIFY
           the artifact (size + entry count). Never trusts its own [OK] line.
  help     Usage.

Design rules
  * NO project path is hard-coded here. The active-bank list lives in
    banks.json beside this script; a new project = scaffold + one config line.
    Toolkit locations resolve from $PSScriptRoot and can be overridden in config.
  * -Bank <name> acts on one bank; omit it to act on ALL configured banks.
  * status/lint/guard change nothing (guard writes only its own manifest);
    index and backup write on purpose (INDEX.md / a zip).

Why 'index' bypasses handoff.ps1 -- the trap this wrapper exists to avoid
  handoff.ps1 runs lint FIRST, lint FAILS on a stale INDEX.md and says "run
  -Index", but -Index only executes after lint passes. Regenerating an already
  stale INDEX through handoff is therefore impossible. So 'index' calls
  _bank_index.ps1 -BankPath directly.

Usage
  powershell -ExecutionPolicy Bypass -File bank.ps1 status
  powershell -ExecutionPolicy Bypass -File bank.ps1 lint -Bank <name>
  powershell -ExecutionPolicy Bypass -File bank.ps1 index
  powershell -ExecutionPolicy Bypass -File bank.ps1 guard -Bank <name>
  powershell -ExecutionPolicy Bypass -File bank.ps1 backup
  powershell -ExecutionPolicy Bypass -File bank.ps1 status -Config <path\banks.json>
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [ValidateSet('status', 'lint', 'index', 'guard', 'backup', 'help')]
  [string]$Command = 'help',

  [string]$Bank,
  [string]$Config,
  [string]$OutFile,
  [string]$CommitMsg = 'bank backup'
)

$ErrorActionPreference = 'Stop'

# Cross-platform child shell (pwsh on Linux, powershell on Windows)
$PwshExe = $(if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { 'powershell' })
$script:failed = 0

function Write-Head([string]$t) { Write-Host ('== ' + $t + ' ==') }
function Write-Ok([string]$t) { Write-Host ('  ok    ' + $t) }
function Write-Info([string]$t) { Write-Host ('  --    ' + $t) }
function Write-Bad([string]$t) { Write-Host ('  FAIL  ' + $t); $script:failed++ }
# ---------------------------------------------------------------- config ----
function Get-BankEntries($entries, [string]$filter) {
  foreach ($e in $entries) {
    if ($filter -and ($e.name -ne $filter)) { continue }
    [pscustomobject]@{
      Name    = $e.name
      Project = $e.project
      # bank defaults to <project>\memory-bank -- one config line per project
      Bank    = $(if ($e.bank) { $e.bank } else { Join-Path $e.project 'memory-bank' })
      Foreign = ($e.schema -eq 'foreign')
    }
  }
}

function Get-Config([string]$explicitPath, [string]$filter) {
  $path = if ($explicitPath) { $explicitPath } else { Join-Path $PSScriptRoot 'banks.json' }
  if (-not (Test-Path -LiteralPath $path)) { throw ('config not found: ' + $path) }
  $cfg = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
  if (-not $cfg.banks -or @($cfg.banks).Count -eq 0) { throw ('config lists no banks: ' + $path) }

  # Toolkit locations default from THIS script's own location (sibling toolkit),
  # so nothing project-specific is baked into the script.
  $ctxTk = $(if ($cfg.toolkits.contextToolkit) { $cfg.toolkits.contextToolkit } else { $PSScriptRoot })
  $prjTk = $(if ($cfg.toolkits.projectToolkit) { $cfg.toolkits.projectToolkit } else { Join-Path (Split-Path $PSScriptRoot -Parent) 'project-toolkit' })

  $banks = @(Get-BankEntries $cfg.banks $filter)
  if ($filter -and ($banks.Count -eq 0)) { throw ('no bank named "' + $filter + '" in ' + $path) }

  [pscustomobject]@{
    Path        = $path
    Handoff     = (Join-Path $ctxTk 'handoff.ps1')
    CodeScope   = (Join-Path $ctxTk 'CodeScope.ps1')
    IndexScript = (Join-Path $prjTk '_bank_index.ps1')
    BackupDir   = $cfg.backupDir
    Exclude     = @($cfg.backupExclude)
    ActiveKB    = $(if ($cfg.budgets.activeContextKB) { $cfg.budgets.activeContextKB } else { 15 })
    TicketLines = $(if ($cfg.budgets.ticketLines) { $cfg.budgets.ticketLines } else { 60 })
    Banks       = $banks
  }
}

# -------------------------------------------------------------- helpers ----
function Get-TicketState([string]$bankDir) {
  $tk = Join-Path $bankDir 'ticket.md'
  if (-not (Test-Path -LiteralPath $tk)) { return $null }
  $lines = @(Get-Content -LiteralPath $tk)
  $title = ''
  foreach ($l in $lines) { if ($l -match '^#\s+(.*)$') { $title = $Matches[1].Trim(); break } }
  # Canonical header is a PLAIN 'Status:' line (T1). The bold form is tolerated
  # so a malformed header is REPORTED instead of silently missed.
  $state = 'MALFORMED (no Status: line)'
  foreach ($l in $lines) {
    if ($l -match 'Status:?\*{0,2}\s*:?\s*(.+)$') { $state = $Matches[1].Trim(); break }
  }
  return [pscustomobject]@{ Title = $title; State = $state; Lines = $lines.Count }
}

function Test-IndexFresh([string]$bankDir) {
  $idx = Join-Path $bankDir 'INDEX.md'
  if (-not (Test-Path -LiteralPath $idx)) { return 'MISSING' }
  $it = (Get-Item -LiteralPath $idx).LastWriteTime
  $stale = @(Get-ChildItem -LiteralPath $bankDir -Recurse -File -Filter *.md |
    Where-Object { $_.Name -ne 'INDEX.md' -and $_.LastWriteTime -gt $it })
  if ($stale.Count -eq 0) { return 'FRESH' }
  return ('STALE (' + $stale.Count + ' newer md)')
}

function Invoke-Tool([string]$script, [string[]]$toolArgs) {
  # Launch in a child powershell rather than `& $script @toolArgs`: splatting an
  # ARRAY binds positionally (that turned '-Bank' into a PATH), and a child
  # process gives a reliable ExitCode plus captured stdout/stderr.
  if (-not (Test-Path -LiteralPath $script)) { throw ('tool not found: ' + $script) }
  $tmpOut = Join-Path ([System.IO.Path]::GetTempPath()) ('banktool_' + [System.IO.Path]::GetRandomFileName() + '.out')
  $tmpErr = Join-Path ([System.IO.Path]::GetTempPath()) ('banktool_' + [System.IO.Path]::GetRandomFileName() + '.err')
  try {
    $cliArgs = @('-ExecutionPolicy', 'Bypass', '-File', ('"' + $script + '"'))
    $cliArgs += ($toolArgs | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } })
    # -WindowStyle is Windows-only; splat so the parameter is only passed there.
    $sp = @{ FilePath = $PwshExe; ArgumentList = $cliArgs; Wait = $true; PassThru = $true; RedirectStandardOutput = $tmpOut; RedirectStandardError = $tmpErr }
    if (-not $IsLinux -and -not $IsMacOS) { $sp['WindowStyle'] = 'Hidden' }
    $p = Start-Process @sp
    $lines = @()
    foreach ($f in @($tmpOut, $tmpErr)) {
      if (Test-Path -LiteralPath $f) { $lines += @(Get-Content -LiteralPath $f) }
    }
    return @{ Output = $lines; Code = $p.ExitCode }
  }
  finally {
    foreach ($f in @($tmpOut, $tmpErr)) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force } }
  }
}
# ---------------------------------------------------------- subcommands ----
function Do-Status($cfg) {
  foreach ($b in $cfg.Banks) {
    Write-Head ('status: ' + $b.Name)
    if (-not (Test-Path -LiteralPath $b.Bank)) { Write-Bad ('bank dir missing: ' + $b.Bank); continue }

    $t = Get-TicketState $b.Bank
    if ($null -eq $t) { Write-Bad 'ticket.md missing' }
    else {
      Write-Host ('  ticket  ' + $t.State + '  |  ' + $t.Lines + '/' + $cfg.TicketLines + ' lines  |  ' + $t.Title)
      if ($t.Lines -gt $cfg.TicketLines) { Write-Bad ('ticket.md ' + $t.Lines + ' lines > ' + $cfg.TicketLines) }
      if ($t.State -like 'MALFORMED*') { Write-Bad $t.State }
    }

    $ac = Join-Path $b.Bank 'activeContext.md'
    if (Test-Path -LiteralPath $ac) {
      $kb = [math]::Round((Get-Item -LiteralPath $ac).Length / 1KB, 1)
      if ($kb -gt $cfg.ActiveKB) { Write-Bad ('activeContext.md ' + $kb + ' KB > ' + $cfg.ActiveKB) }
      else { Write-Ok ('activeContext.md ' + $kb + ' KB (<= ' + $cfg.ActiveKB + ')') }
    }
    elseif (-not $b.Foreign) { Write-Bad 'activeContext.md missing' }

    $f = Test-IndexFresh $b.Bank
    if ($f -eq 'FRESH') { Write-Ok 'INDEX.md fresh' } else { Write-Bad ('INDEX.md ' + $f) }

    $gd = Join-Path $b.Project 'CONTEXT-GUARD.md'
    if (Test-Path -LiteralPath $gd) {
      $age = [math]::Round((New-TimeSpan -Start (Get-Item -LiteralPath $gd).LastWriteTime -End (Get-Date)).TotalHours, 1)
      if ($age -gt 48) { Write-Info ('CONTEXT-GUARD.md ' + $age + ' h old -- refresh at PICK UP') }
      else { Write-Ok ('CONTEXT-GUARD.md ' + $age + ' h old') }
    }
    else { Write-Info 'no CONTEXT-GUARD.md (run: bank.ps1 guard)' }
  }
}

function Do-Lint($cfg) {
  foreach ($b in $cfg.Banks) {
    Write-Head ('lint: ' + $b.Name)
    $a = @('-Bank', $b.Bank, '-LintOnly')
    if ($b.Foreign) { $a += '-ForeignSchema' }
    $r = Invoke-Tool $cfg.Handoff $a
    foreach ($l in $r.Output) { Write-Host $l }
    if ($r.Code -ne 0) { Write-Bad ($b.Name + ' lint FAILED (exit ' + $r.Code + ')') }
    else { Write-Ok ($b.Name + ' lint green') }
  }
}

function Do-Index($cfg) {
  # DIRECT call on purpose -- see the header note (handoff lint blocks a stale INDEX).
  if (-not (Test-Path -LiteralPath $cfg.IndexScript)) { throw ('index script not found: ' + $cfg.IndexScript) }
  foreach ($b in $cfg.Banks) {
    Write-Head ('index: ' + $b.Name)
    if (-not (Test-Path -LiteralPath $b.Bank)) { Write-Bad ('bank dir missing: ' + $b.Bank); continue }
    & $cfg.IndexScript -BankPath $b.Bank | Out-Null
    if (Test-Path -LiteralPath (Join-Path $b.Bank 'INDEX.md')) { Write-Ok 'INDEX.md regenerated' }
    else { Write-Bad 'INDEX.md not written' }
  }
}

function Do-Guard($cfg) {
  foreach ($b in $cfg.Banks) {
    Write-Head ('guard: ' + $b.Name)
    $dest = $(if ($OutFile) { $OutFile } else { Join-Path $b.Project 'CONTEXT-GUARD.md' })
    $a = @('guard', $b.Project, '-OutFile', $dest, '-Bank', $b.Bank)
    if ($b.Foreign) { $a += '-ForeignSchema' }
    $r = Invoke-Tool $cfg.CodeScope $a
    foreach ($l in $r.Output) { Write-Host $l }
    if ($r.Code -ne 0) { Write-Bad ($b.Name + ' guard FAILED (exit ' + $r.Code + ')') }
    elseif (Test-Path -LiteralPath $dest) { Write-Ok ('manifest -> ' + $dest) }
    else { Write-Bad ('manifest not written: ' + $dest) }
  }
}
function Do-Backup($cfg) {
  if (-not $cfg.BackupDir) { Write-Bad 'config has no backupDir -- cannot back up'; return }
  Add-Type -AssemblyName System.IO.Compression.FileSystem

  # Roots = the Cline tree (parent of Tools\) + each bank's BANK directory.
  # Deliberately the bank dir, NOT the project root: a project root can hold
  # gigabytes of model weights that have no business in a bank backup.
  $roots = @((Split-Path (Split-Path $PSScriptRoot -Parent) -Parent))
  foreach ($b in $cfg.Banks) {
    if (-not $b.Bank) { continue }
    if ($roots -notcontains $b.Bank) { $roots += $b.Bank }
  }
  # Drop any root already covered by an earlier one (e.g. a toolkit bank that
  # lives inside the Cline tree) -- no duplicated payloads in the zip.
  $roots = @($roots | Where-Object {
    $r = $_.TrimEnd('\', '/') -replace '\\', '/'
    -not (@($roots | Where-Object { $o = $_.TrimEnd('\', '/') -replace '\\', '/'; ($o -ne $r) -and $r.StartsWith($o + '/') }).Count)
  })

  $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
  if (-not (Test-Path -LiteralPath $cfg.BackupDir)) { New-Item -ItemType Directory -Force -Path $cfg.BackupDir | Out-Null }
  $zip = Join-Path $cfg.BackupDir ('Cline-banks-' + $stamp + '.zip')

  # Stage into TEMP (outside every source tree) so excludes apply and the zip
  # never contains itself. Removed in the finally block -- leave the scene clean.
  $stage = Join-Path ([System.IO.Path]::GetTempPath()) ('bankstage_' + $stamp)
  if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
  New-Item -ItemType Directory -Force -Path $stage | Out-Null

  $count = 0
  try {
    foreach ($root in $roots) {
      if (-not (Test-Path -LiteralPath $root)) { Write-Info ('skip missing root: ' + $root); continue }
      $tag = ($root -replace '[^A-Za-z0-9]+', '_').Trim('_')
      $dest = Join-Path $stage $tag
      New-Item -ItemType Directory -Force -Path $dest | Out-Null
      Get-ChildItem -LiteralPath $root -Recurse -File -Force | Where-Object {
        # Normalize separators on BOTH sides (Windows backslash patterns like
        # \.git\ must also match POSIX '/' paths) and wrap each pattern with '*'
        # on both ends -- they are directory markers, so a bare pattern matches
        # no file. (13.78: backslash patterns never matched on Linux -- fixed.)
        $p = $_.FullName -replace '\\', '/'
        -not (@($cfg.Exclude | Where-Object { $p -like ('*' + ($_ -replace '\\', '/') + '*') }).Count)
      } | ForEach-Object {
        $rel = ($_.FullName.Substring($root.Length) -replace '\\', '/').TrimStart('/')
        $target = Join-Path $dest $rel
        $td = Split-Path $target -Parent
        if (-not (Test-Path -LiteralPath $td)) { New-Item -ItemType Directory -Force -Path $td | Out-Null }
        Copy-Item -LiteralPath $_.FullName -Destination $target -Force
        $count++
      }
    }

    Write-Head 'backup'
    if ($count -eq 0) { Write-Bad 'nothing staged -- refusing to write an empty zip'; return }
    # ZipFile::CreateFromDirectory, not Compress-Archive: on Linux pwsh the latter
    # silently skips dot-files/dot-dirs (verified 2026-12-24: 307 .git files staged,
    # 0 zipped -> the entry-count verify caught it). CreateFromDirectory takes the
    # whole staged tree on every platform; config excludes already pruned it.
    [System.IO.Compression.ZipFile]::CreateFromDirectory($stage, $zip, [System.IO.Compression.CompressionLevel]::Optimal, $false)

    # VERIFY the artifact -- never trust the write (13.68 lesson).
    $z = [System.IO.Compression.ZipFile]::OpenRead($zip)
    try { $entries = $z.Entries.Count } finally { $z.Dispose() }
    $size = [math]::Round((Get-Item -LiteralPath $zip).Length / 1KB, 1)
    Write-Info ('staged files: ' + $count)
    if ($entries -lt $count) { Write-Bad ('zip has ' + $entries + ' entries < ' + $count + ' staged -- TRUNCATED') }
    elseif ($size -le 0) { Write-Bad 'zip is empty' }
    else { Write-Ok ($zip + ' -- ' + $size + ' KB, ' + $entries + ' entries') }
  }
  finally {
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
  }
  Write-Info ('note: a backup is not a commit -- still run your project VCS (' + $CommitMsg + ')')
}

function Show-Help {
  Write-Host @'
bank.ps1 -- unified memory-bank entry point (config: banks.json beside this script)

  status [-Bank name]   ticket state, sizes vs budgets, INDEX freshness, guard age
  lint   [-Bank name]   handoff.ps1 -LintOnly per bank (exit 1 on any failure)
  index  [-Bank name]   regenerate INDEX.md (direct _bank_index.ps1 call)
  guard  [-Bank name]   CodeScope guard -> <project>\CONTEXT-GUARD.md
  backup                zip the Cline tree + banks into backupDir, then verify
  help                  this text

-Omit -Bank to act on every configured bank. Exit code 0 = all green.
New project: scaffold its bank (project-toolkit\init-project.ps1) + add one
entry to banks.json -- never edit this script.
'@
}

# ------------------------------------------------------------------ main ----
if ($Command -eq 'help') { Show-Help; exit 0 }

$cfg = Get-Config $Config $Bank
Write-Info ('config: ' + $cfg.Path + '  |  banks: ' + (($cfg.Banks | ForEach-Object { $_.Name }) -join ', '))

switch ($Command) {
  'status' { Do-Status $cfg }
  'lint' { Do-Lint $cfg }
  'index' { Do-Index $cfg }
  'guard' { Do-Guard $cfg }
  'backup' { Do-Backup $cfg }
}

if ($script:failed -gt 0) {
  Write-Host ''
  Write-Host ($script:failed.ToString() + ' FAILURE(S).') -ForegroundColor Red
  exit 1
}
Write-Host ''
Write-Host ($Command.ToUpper() + ': all green.') -ForegroundColor Green
exit 0