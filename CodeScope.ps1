<#
CodeScope.ps1 -- CodeScope: the frugal context toolkit (cross-project, PowerShell 5.1+)

Purpose: mechanically enforce Context-Budget.md. Serve MAPS before BODIES,
exact line ranges only on demand. Token estimate = chars / 4.

Commands:
  CodeScope.ps1 size  <path...>                   Sizes + token estimates + verdict
                                                 (dirs aggregate by extension, then list
                                                  EXCERPT-ONLY files, worst first)
  CodeScope.ps1 map   <path> [-OutFile FILE] [-ext .py,.ts]  Symbol map: names + line ranges, NO bodies
  CodeScope.ps1 show  <file>                      Signatures-only view of one file
  CodeScope.ps1 get   <file> <START-END | symbol>  Print exact numbered lines or one symbol body
  CodeScope.ps1 head  <file> [n=30]               First n numbered lines (big-file safe)
  CodeScope.ps1 tail  <file> [n=30]               Last n numbered lines (the rule-3 log workflow)
  CodeScope.ps1 grep  <pattern> [path] [-ext .py,.ts] [-Ctx n | -A n | -B n] [-OutFile FILE]
                                                 Regex hunt -> path:line: match (capped 200);
                                                 -Ctx/-A/-B print context lines around hits;
                                                 -OutFile keeps bulk hits out of context
  CodeScope.ps1 log   <file> [-OutFile FILE]      Normalize a PowerShell '>'-redirected
                                                 (UTF-16) log to UTF-8 no BOM so
                                                 head/tail/grep read it cleanly;
                                                 writes <file>.u8 (or -OutFile target)
  CodeScope.ps1 test [verbose]                    Self-check: runs the built-in symbol
                                                 corpus (block comments, strings, raw
                                                 strings, lua/ruby/python), PASS/FAIL
                                                 per case; positional 'verbose' dumps
                                                 the actual map on failure
  CodeScope.ps1 guard <project-root> [-OutFile F] [-Bank <memory-bank-dir>] [-ForeignSchema]
                                                 PICK UP safety net: writes CONTEXT-GUARD.md
                                                 = EXCERPT-ONLY deny-list (pre-computed, so
                                                 rule-1 checks cost one small read) + bank
                                                 lint verdict delegated to handoff.ps1
                                                 -LintOnly. Exit 1 = lint FAIL.
                                                 -ForeignSchema (T8): forwards the switch
                                                 to handoff.ps1 for foreign-schema banks
                                                 (e.g. sylvara: ACTIVE_CONTEXT.md, no
                                                 ticket.md). Explicit opt-in, never
                                                 auto-detected -- same contract as T7.
  CodeScope.ps1 help

Typical workflow:  size -> map -> grep -> get   (never read a big file whole)
Limitations: heuristic regex symbol extraction (no full parser). Multi-line /* */
block comments AND C++ raw strings R"delim( ... )delim" are tracked (braces/quotes
inside them are ignored). Mapped languages: python, lua, ruby, brace-family (C/C++/
JS/TS/Go/Rust/PS), json, markdown. Run `CodeScope.ps1 test` after ANY symbol-engine change.
#>
param(
  [Parameter(Position = 0)]
  [string]$Command = 'help',
  [Parameter(ValueFromRemainingArguments = $true)]
  [string[]]$Rest
)

$ErrorActionPreference = 'Stop'

# Dirs never scanned/mapped/grepped (noise, vendored code, build output)
# NOTE: venv pattern is \.venv-anything / venv-anything (llm-harness has .venv-ml, 36k files!)
$script:ExcludeDirs = '[\\/](node_modules|\.git|\.?venv[^\\/]*|env|site-packages|__pycache__|\.tox|\.mypy_cache|\.pytest_cache|build|dist|target|out|obj|bin|debug|release|x64|\.next|\.idea|\.vs|third_party|vendor|\.gradle|\.egg-info)([\\/]|$)'
# Extensions treated as text when grep has no -ext filter
$script:TextExts = @('.py', '.pyi', '.c', '.cpp', '.cc', '.cxx', '.h', '.hpp', '.hxx', '.cu', '.cs', '.java', '.rs', '.go', '.js', '.jsx', '.mjs', '.cjs', '.ts', '.tsx', '.ps1', '.psm1', '.md', '.markdown', '.json', '.txt', '.toml', '.yaml', '.yml', '.ini', '.cfg', '.xml', '.html', '.css', '.scss', '.sql', '.bat', '.cmake', '.log', '.lua', '.rb')
# Binary extensions: never line-counted or symbol-mapped
$script:BinExts = @('.zip', '.png', '.jpg', '.jpeg', '.gif', '.ico', '.bmp', '.webp', '.exe', '.dll', '.pyd', '.pdb', '.lib', '.obj', '.a', '.so', '.bin', '.woff', '.woff2', '.ttf', '.eot', '.mp3', '.mp4', '.wav', '.pdf', '.gz', '.7z', '.rar')

function Test-IsExcluded([string]$p) { return ($p -match $script:ExcludeDirs) }

function Get-FileType([string]$path) {
  $ext = [IO.Path]::GetExtension($path).ToLowerInvariant()
  # NOTE: switch case labels are matched as whole strings -- never list
  # comma-separated extensions in a label. Use a script-block condition with -contains.
  if ($ext -in @('.py', '.pyi')) { return 'python' }
  if ($ext -eq '.lua') { return 'lua' }
  if ($ext -eq '.rb') { return 'ruby' }
  if ($ext -in @('.md', '.markdown')) { return 'markdown' }
  if ($ext -eq '.json') { return 'json' }
  if ($ext -in @('.c', '.cpp', '.cc', '.cxx', '.h', '.hpp', '.hxx', '.cu', '.cs', '.java', '.rs', '.go', '.js', '.jsx', '.mjs', '.cjs', '.ts', '.tsx', '.ps1', '.psm1')) { return 'brace' }
  return 'text'
}

function Format-Tok([double]$chars) {
  # double, not int: projects contain multi-GB binaries and [int] overflows (~2.1GB),
  # which with ErrorActionPreference=Stop kills the whole script silently.
  $t = [Math]::Ceiling($chars / 4.0)
  if ($t -ge 1e9) { return ('{0:0.0}B' -f ($t / 1e9)) }
  if ($t -ge 1000) { return ('{0:0.0}k' -f ($t / 1000.0)) }
  return [string][int]$t
}

function Strip-Code([string]$line) {
  # Remove string literals and // comments so brace counting is not fooled
  $s = $line
  $s = $s -replace '"(?:[^"\\]|\\.)*"', '""'
  $s = $s -replace "'(?:[^'\\]|\\.)'", "''"
  $s = $s -replace '//.*$', ''
  return $s
}

function Strip-CodeState($line, $inBlock, $raw) {
  # Strip-Code v3: strings + // comments + multi-line /* */ state tracking
  # + C++ raw strings R"delim( ... )delim" (single- or multi-line).
  # Braces/quotes inside comments or raw strings cannot skew depth counting.
  # $raw = active raw-string delimiter ($null = not inside one; '' is a
  # VALID empty delimiter -- never use '' as the "outside" sentinel).
  # Returns @{ Code = stripped line; InBlock; Raw }.
  $re = 'R"(?<rdel>[^()"\s]{0,16})\(|/\*|\*/|//|"(?:[^"\\]|\\.)*"|''(?:[^''\\]|\\.)*'''
  if ($inBlock) {
    $idx = $line.IndexOf('*/')
    if ($idx -lt 0) { return @{ Code = ''; InBlock = $true; Raw = $raw } }
    $inBlock = $false
    $line = $line.Substring($idx + 2)
  }
  if ($null -ne $raw) {
    # Inside a multi-line raw string: look for the )delim" closer.
    $closeTok = ')' + $raw + '"'
    $idx = $line.IndexOf($closeTok)
    if ($idx -lt 0) { return @{ Code = ''; InBlock = $inBlock; Raw = $raw } }
    $line = $line.Substring($idx + $closeTok.Length)
    $raw = $null
  }
  $sb = New-Object System.Text.StringBuilder
  $pos = 0
  while ($pos -lt $line.Length) {
    $m = [regex]::Match($line.Substring($pos), $re)
    if (-not $m.Success) { [void]$sb.Append($line.Substring($pos)); break }
    $abs = $pos + $m.Index
    [void]$sb.Append($line.Substring($pos, $m.Index))
    $tok = $m.Value
    if ($tok.StartsWith('R"')) {
      # False-positive guard: a quote or word char immediately before means
      # this raw-string opener sits INSIDE a string literal (e.g. PowerShell
      # quoting it) -- real C++ raw strings are never preceded by those.
      # Skip it as plain text. (Corpus case t10, 2026-12-19: without the
      # guard, the brace after it was swallowed and map merged the rest of
      # the file into one symbol. NOTE: never write the literal token in a
      # comment here either -- it would open a real raw string!)
      if ($abs -gt 0 -and $line[$abs - 1] -match "[`'`"\\\w]") {
        [void]$sb.Append($tok); $pos = $abs + $tok.Length; continue
      }
      if ($tok.StartsWith('R"(')) {
        # Raw string: find )delim" on this line, else carry the delimiter to
        # the next line (multi-line raw strings are legal C++).
        $delim = $m.Groups['rdel'].Value
        $closeTok = ')' + $delim + '"'
        $close = $line.IndexOf($closeTok, $abs + $tok.Length)
        if ($close -lt 0) { return @{ Code = $sb.ToString(); InBlock = $inBlock; Raw = $delim } }
        $pos = $close + $closeTok.Length
      }
      else { [void]$sb.Append('""'); $pos = $abs + $tok.Length }  # R-delimited token in prose -- blank, keep scanning
    }
    elseif ($tok -eq '/*') {
      # NOTE: a comment can open AND close on the same line -- scan for the
      # closer before committing to InBlock (corpus case t2, 2026-12-19).
      $close = $line.IndexOf('*/', $abs + 2)
      if ($close -lt 0) { return @{ Code = $sb.ToString(); InBlock = $true; Raw = $raw } }
      $pos = $close + 2
    }
    elseif ($tok -eq '//') { break }            # rest of line is a comment
    elseif ($tok -eq '*/') { $pos = $abs + 2 }  # stray closer -- skip it
    else { [void]$sb.Append('""'); $pos = $abs + $tok.Length }  # blank the string
  }
  return @{ Code = $sb.ToString(); InBlock = $inBlock; Raw = $raw }
}

function Split-Args([string[]]$argList) {
  $pos = New-Object System.Collections.ArrayList
  $oFile = $null
  $bank = $null
  $foreign = $false
  $exts = $null
  $ctx = @{ C = -1; A = -1; B = -1 }   # grep context lines (-1 = not given)
  for ($i = 0; $i -lt $argList.Count; $i++) {
    # NOTE: use -OutFile, not -o: PowerShell resolves '-o' against common
    # parameters (-OutVariable/-OutBuffer) before $Rest binding and errors out.
    # NOTE: context flag is -Ctx, NOT -C: '-C' prefix-resolves against the
    # script's own -Command parameter and hijacks dispatch to help (proven
    # 2026-12-19 with a controlled repro). Any new flag must not prefix-match
    # Command/Rest or any common parameter.
    if (($argList[$i] -eq '-OutFile' -or $argList[$i] -eq '-out') -and $i + 1 -lt $argList.Count) { $oFile = $argList[$i + 1]; $i++ }
    elseif ($argList[$i] -eq '-Bank' -and $i + 1 -lt $argList.Count) { $bank = $argList[$i + 1]; $i++ }
    elseif ($argList[$i] -eq '-ForeignSchema') { $foreign = $true }   # switch, no value (exact match: no prefix-resolve risk)
    elseif ($argList[$i] -eq '-Ctx' -and $i + 1 -lt $argList.Count) { $n = [int]$argList[$i + 1]; $ctx.C = $n; $ctx.A = $n; $ctx.B = $n; $i++ }
    elseif ($argList[$i] -in '-A', '-B' -and $i + 1 -lt $argList.Count) {
      $ctx[$argList[$i].Substring(1)] = [int]$argList[$i + 1]; $i++
    }
    elseif ($argList[$i] -eq '-ext' -and $i + 1 -lt $argList.Count) {
      $exts = @($argList[$i + 1].Split(',') | ForEach-Object {
        $e = $_.Trim().ToLowerInvariant()
        if ($e -and -not $e.StartsWith('.')) { $e = '.' + $e }
        $e
      })
      $i++
    }
    else { [void]$pos.Add($argList[$i]) }
  }
  return @{ Pos = $pos; Out = $oFile; Bank = $bank; Foreign = $foreign; Exts = $exts; Ctx = $ctx }
}

function Get-ScanFiles([string]$root, $exts, [bool]$includeExcluded = $false) {
  if (Test-Path -LiteralPath $root -PathType Leaf) {
    return @(Get-Item -LiteralPath $root)
  }
  return @(Get-ChildItem -LiteralPath $root -Recurse -File -ErrorAction SilentlyContinue |
    Where-Object {
      ($includeExcluded -or -not (Test-IsExcluded $_.FullName)) -and
      ($null -eq $exts -or $exts -contains $_.Extension.ToLowerInvariant())
    })
}
# Returns array of [pscustomobject]@{ Kind; Name; Start; End } (1-based, inclusive)
function Get-Symbols([string]$path) {
  $out = New-Object System.Collections.ArrayList
  $lines = [IO.File]::ReadAllLines($path)
  if ($lines.Count -eq 0) { return $out }
  $lang = Get-FileType $path

  if ($lang -eq 'markdown') {
    $heads = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $lines.Count; $i++) {
      if ($lines[$i] -match '^(#{1,6})\s+(.+?)\s*$') {
        [void]$heads.Add([pscustomobject]@{ Kind = ('h' + $Matches[1].Length); Name = $Matches[2]; Start = $i + 1; End = 0 })
      }
    }
    for ($k = 0; $k -lt $heads.Count; $k++) {
      if ($k + 1 -lt $heads.Count) { $heads[$k].End = $heads[$k + 1].Start - 1 }
      else { $heads[$k].End = $lines.Count }
      [void]$out.Add($heads[$k])
    }
    return $out
  }

  if ($lang -in 'python', 'lua', 'ruby') {
    # Indent/keyword languages. Python ends on dedent; lua/ruby end on an
    # 'end' keyword at the definition's indent (dedent logic as fallback).
    $defs = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $lines.Count; $i++) {
      $re = if ($lang -eq 'python') { '^(?<ind>[ \t]*)(?:async[ \t]+)?(?<kw>def|class)[ \t]+(?<name>[A-Za-z_]\w*)' }
            else { '^(?<ind>[ \t]*)(?:local[ \t]+)?(?<kw>function|def|class|module)\b[ \t]*(?<name>[A-Za-z_][\w:.]*)?' }
      if ($lines[$i] -match $re) {
        $nm = $Matches['name']
        if ([string]::IsNullOrEmpty($nm)) { continue }   # anonymous block -- skip
        [void]$defs.Add([pscustomobject]@{
          Kw = $Matches['kw']; Name = $nm
          Ind = $Matches['ind'].Length; Start = $i + 1 })
      }
    }
    for ($k = 0; $k -lt $defs.Count; $k++) {
      $si = $defs[$k].Start - 1          # 0-based start index
      $end = $lines.Count
      for ($j = $si + 1; $j -lt $lines.Count; $j++) {
        if ($lines[$j].Trim().Length -eq 0) { continue }
        $curInd = $lines[$j].Length - $lines[$j].TrimStart(' ', "`t").Length
        if ($curInd -le $defs[$k].Ind) {
          if ($lang -ne 'python' -and $lines[$j].Trim() -match '^end\b') { $end = $j + 1 }
          else { $end = $j }              # 1-based last body line (dedent)
          break
        }
      }
      while ($end -gt ($defs[$k].Start + 1) -and $lines[$end - 1].Trim().Length -eq 0) { $end-- }
      [void]$out.Add([pscustomobject]@{ Kind = $defs[$k].Kw; Name = $defs[$k].Name; Start = $defs[$k].Start; End = $end })
    }
    return $out
  }

  if ($lang -eq 'brace') {
    # Heuristic: a depth-0 block opening a brace whose header line looks like a
    # declaration (keyword, call-like signature, or JS/TS arrow function) starts
    # a symbol; the symbol ends where brace depth returns to 0.
    $defRe = '\b(?:class|struct|enum|interface|namespace|template|trait|impl|type|func|fn|def|operator|function)\s+(?:<[^<>]*>\s*)?[A-Za-z_~][\w:-]*'
    $arrowRe = '(?:export\s+)?(?:default\s+)?(?:const|let|var)\s+(?<name>[A-Za-z_]\w*)\s*(?::[^=]{0,100})?=\s*(?:async\s+)?(?:function\b[^;{]*|\([^)]*\)\s*=>|[A-Za-z_]\w*\s*=>)'
    $depth = 0
    $startIdx = -1
    $startText = ''
    $inBlock = $false    # multi-line /* */ comment state (Strip-Code v2)
    $raw = $null         # active C++ raw-string delimiter, $null = none (v3)
    for ($i = 0; $i -lt $lines.Count; $i++) {
      $st = Strip-CodeState $lines[$i] $inBlock $raw
      $code = $st.Code
      $inBlock = $st.InBlock
      $raw = $st.Raw
      $trimmed = $code.TrimStart()
      if ($startIdx -lt 0 -and $depth -eq 0 -and $code -match '\{' -and $trimmed -notmatch '^(//|/\*|\*|#)') {
        if ($trimmed -notmatch '^(return|if|else|elseif|while|for|foreach|switch|catch|do|try|finally)\b' -and ($code -match $defRe -or $code -match $arrowRe -or $code -match '[A-Za-z_]\w*\s*\(')) {
          $startIdx = $i
          $startText = $lines[$i].Trim()
        }
      }
      $open = ([regex]::Matches($code, '\{')).Count
      $close = ([regex]::Matches($code, '\}')).Count
      $newDepth = $depth + $open - $close
      if ($startIdx -ge 0 -and $newDepth -le 0) {
        $name = ''
        if ($startText -match $defRe) { $name = $Matches[0].Trim() -replace '^(class|struct|enum|interface|namespace|template|trait|impl|type|func|fn|def|operator|function)\s+', '' }
        elseif ($startText -match $arrowRe) { $name = $Matches['name'] }
        elseif ($startText -match '([A-Za-z_]\w*)\s*\(') { $name = $Matches[1] }
        else { $name = $startText.Substring(0, [Math]::Min(50, $startText.Length)) }
        $kind = 'def'
        if ($startText -match '^\s*(?:export\s+)?(?:default\s+)?(class|struct|enum|interface|namespace|trait)\b') { $kind = $Matches[1] }
        [void]$out.Add([pscustomobject]@{ Kind = $kind; Name = $name; Start = $startIdx + 1; End = $i + 1 })
        $startIdx = -1
        $depth = 0
        continue
      }
      $depth = [Math]::Max(0, $newDepth)
    }
    return $out
  }

  if ($lang -eq 'json') {
    # Top-level keys only (depth 0)
    $depth = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
      $code = Strip-Code $lines[$i]
      if ($depth -eq 0 -and $code -match '"([^"]+)"\s*:') {
        [void]$out.Add([pscustomobject]@{ Kind = 'key'; Name = $Matches[1]; Start = $i + 1; End = $i + 1 })
      }
      $depth = [Math]::Max(0, $depth + ([regex]::Matches($code, '\{')).Count - ([regex]::Matches($code, '\}')).Count)
    }
    return $out
  }

  return $out   # text: no symbol map
}
function Render-Map($files, [string]$rootFull) {
  $sb = New-Object System.Text.StringBuilder
  foreach ($f in $files) {
    $rel = $f.FullName
    if ($rootFull -and $f.FullName.Length -gt $rootFull.Length) {
      $rel = $f.FullName.Substring($rootFull.Length).TrimStart('\', '/')
    }
    $fi = Get-Item -LiteralPath $f.FullName
    $ext = $fi.Extension.ToLowerInvariant()
    if ($script:BinExts -contains $ext) {
      [void]$sb.AppendLine(('- {0}  (binary, ~{1} tok if read raw -- never read it)' -f $rel, (Format-Tok $fi.Length)))
      continue
    }
    $lineCount = -1
    if ($fi.Length -le 5MB) {
      try { $lineCount = ([IO.File]::ReadAllLines($f.FullName)).Count } catch { $lineCount = -1 }
    }
    [void]$sb.AppendLine(('- {0}  ({1} lines, ~{2} tok)' -f $rel, $lineCount, (Format-Tok $fi.Length)))
    if ($fi.Length -gt 5MB) { [void]$sb.AppendLine('    (too big to map -- grep it)'); continue }
    try { $syms = Get-Symbols $f.FullName } catch { continue }
    foreach ($s in $syms) {
      [void]$sb.AppendLine(('    L{0}-{1}  {2}  {3}' -f $s.Start, $s.End, $s.Kind, $s.Name))
    }
    if (@($syms).Count -eq 0 -and (Get-FileType $f.FullName) -in 'brace', 'python', 'lua', 'ruby') {
      [void]$sb.AppendLine('    (no symbols found -- grep it)')
    }
  }
  return $sb.ToString()
}

function Show-Usage {
  # Dynamic: print the header comment block (lines after '<#' up to '#>').
  # The block lines are PLAIN TEXT (no leading '#') -- print raw lines.
  # Do NOT hard-code a line count -- it rots the moment the header grows.
  $lines = [IO.File]::ReadAllLines($PSCommandPath)
  for ($i = 1; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match '^#>') { break }
    Write-Output $lines[$i]
  }
}

# ---------------- head / tail ----------------
function Invoke-HeadTail([string[]]$pos, [bool]$isTail) {
  $name = if ($isTail) { 'tail' } else { 'head' }
  if ($pos.Count -lt 1) { Write-Output ("usage: CodeScope.ps1 {0} <file> [n=30]" -f $name); return }
  $file = $pos[0]
  $n = 30
  if ($pos.Count -gt 1) { $n = [int]$pos[1] }
  if (-not (Test-Path -LiteralPath $file)) { Write-Output ("MISSING: {0}" -f $file); return }
  $fi = Get-Item -LiteralPath $file
  # Same guard as size: never ReadAllLines on giant files.
  if ($fi.Length -gt 60MB) { Write-Output ('{0} is {1:N0} KB -- too big; grep it instead' -f $file, ($fi.Length / 1KB)); return }
  $lines = [IO.File]::ReadAllLines($file)
  if ($isTail) {
    $start = [Math]::Max(1, $lines.Count - $n + 1)
    $end = $lines.Count
  }
  else {
    $start = 1
    $end = [Math]::Min($n, $lines.Count)
  }
  Write-Output ('{0}  L{1}-{2} of {3} lines' -f $file, $start, $end, $lines.Count)
  for ($i = $start; $i -le $end; $i++) {
    '{0,6}: {1}' -f $i, $lines[$i - 1]
  }
}

# ---------------- danger list (shared by size + guard) ----------------
# Text files that must NEVER be read whole (Context-Budget rule 1: >= 60 KB OR
# >= 1,500 lines). Known binaries skipped. Files that can't be line-counted
# (>= 60 MB, or ReadAllLines failure) go to a separate NON-TEXT bucket: they
# can't flood context as text, so they get ONE summary line instead of deny-list
# rows (real-tree finding 2026-12-22: 24 of 34 rows were model binaries,
# drowning the ~10 real text threats). Worst-first by KB within each bucket.
function Format-SizeKB([double]$kb) {
  if ($kb -ge 1MB) { return ('{0:N1} GB' -f ($kb / 1MB)) }
  if ($kb -ge 1KB) { return ('{0:N0} MB' -f ($kb / 1KB)) }
  return ('{0:N0} KB' -f $kb)
}
function Get-DangerFiles([string]$root) {
  $danger = New-Object System.Collections.ArrayList
  $nonText = New-Object System.Collections.ArrayList
  foreach ($f in @(Get-ScanFiles $root $null)) {
    if ($f.Extension -and $script:BinExts -contains $f.Extension.ToLowerInvariant()) { continue }
    $lines = -1
    if ($f.Length -lt 60MB) { try { $lines = ([IO.File]::ReadAllLines($f.FullName)).Count } catch { $lines = -1 } }
    if ($lines -lt 0) {
      # Uncountable: huge file or unreadable as text -- not a text-context threat.
      if ($f.Length -ge 60KB) { [void]$nonText.Add([pscustomobject]@{ Path = $f.FullName; KB = [math]::Round($f.Length / 1KB) }) }
      continue
    }
    if ($f.Length -ge 60KB -or $lines -ge 1500) {
      [void]$danger.Add([pscustomobject]@{ Path = $f.FullName; KB = [math]::Round($f.Length / 1KB); Lines = $lines })
    }
  }
  return [pscustomobject]@{
    Danger  = @($danger | Sort-Object KB -Descending)
    NonText = @($nonText | Sort-Object KB -Descending)
  }
}

# ---------------- size ----------------
function Invoke-Size([string[]]$paths) {
  foreach ($p in $paths) {
    if (-not (Test-Path -LiteralPath $p)) { Write-Output ("MISSING: {0}" -f $p); continue }
    $item = Get-Item -LiteralPath $p
    if ($item.PSIsContainer) {
      Write-Output ("== {0} ==" -f $item.FullName)
      Get-ScanFiles $p $null | Group-Object Extension | Sort-Object { ($_.Group | Measure-Object Length -Sum).Sum } -Descending |
        ForEach-Object {
          $sum = ($_.Group | Measure-Object Length -Sum).Sum
          '{0,-10} {1,6} files {2,9:N0} KB  ~{3} tok' -f $_.Name, $_.Count, ($sum / 1KB), (Format-Tok $sum)
        }
      $res = Get-DangerFiles $p
      $danger = @($res.Danger)
      if ($danger.Count -gt 0) {
        Write-Output ('-- EXCERPT-ONLY ({0}) -- never read whole; map + grep + get only:' -f $danger.Count)
        $danger | Select-Object -First 25 | ForEach-Object {
          Write-Output ('   {0}  {1} lines, {2:N0} KB' -f $_.Path, $_.Lines, $_.KB)
        }
        if ($danger.Count -gt 25) { Write-Output ('   ... +{0} more (run: CodeScope.ps1 guard {1} for the full manifest)' -f ($danger.Count - 25), $p) }
      }
      else { Write-Output '-- no EXCERPT-ONLY files (all under 60 KB / 1,500 lines)' }
      if (@($res.NonText).Count -gt 0) {
        Write-Output ('-- non-text/huge excluded: {0} file(s), largest {1} (never read as text)' -f @($res.NonText).Count, (Format-SizeKB @($res.NonText)[0].KB))
      }
    }
    else {
      # Don't ReadAllLines on giant binaries/logs (6+ GB files exist in the wild)
      if ($item.Length -le 60MB) { $lines = ([IO.File]::ReadAllLines($item.FullName)).Count } else { $lines = -1 }
      $verdict = if ($item.Length -lt 60KB -and $lines -lt 1500) { 'OK to read whole' } else { 'EXCERPT-ONLY (use map + get)' }
      '{0}  {1} lines, {2:N0} KB, ~{3} tok -- {4}' -f $item.FullName, $lines, ($item.Length / 1KB), (Format-Tok $item.Length), $verdict
    }
  }
}

# ---------------- map / show ----------------
function Invoke-Map([string[]]$pos, $oFile, $exts) {
  if ($pos.Count -lt 1) { Write-Output 'usage: CodeScope.ps1 map <path> [-OutFile FILE] [-ext .py,.ts]'; return }
  $root = $pos[0]
  if (-not (Test-Path -LiteralPath $root)) { Write-Output ("MISSING: {0}" -f $root); return }
  $rootFull = ''
  if ((Get-Item -LiteralPath $root).PSIsContainer) { $rootFull = [IO.Path]::GetFullPath($root).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar }
  $files = @(Get-ScanFiles $root $exts | Sort-Object FullName)
  if ($files.Count -eq 0) { Write-Output 'no files matched'; return }
  $text = Render-Map $files $rootFull
  if ($oFile) {
    # If the user passed an absolute path, use it as-is; Join-Path with a rooted
    # child would produce a malformed path ("path format is not supported").
    $dest = if ([IO.Path]::IsPathRooted($oFile)) { $oFile } else { Join-Path (Get-Location) $oFile }
    [IO.File]::WriteAllText($dest, $text, (New-Object Text.UTF8Encoding($false)))
    $fi = Get-Item -LiteralPath $dest
    Write-Output ('map written: {0}  ({1} files, ~{2} tok) -- read THIS, not the code' -f $fi.FullName, $files.Count, (Format-Tok $fi.Length))
  }
  else {
    Write-Output $text
    if ($text.Length -gt 30KB) { Write-Output ('[hint: map is ~{0} tok -- rerun with -OutFile FILE to keep it out of context]' -f (Format-Tok $text.Length)) }
  }
}

# ---------------- get ----------------
function Invoke-Get([string[]]$pos) {
  if ($pos.Count -lt 2) { Write-Output 'usage: CodeScope.ps1 get <file> <START-END | symbol>'; return }
  $file = $pos[0]; $range = $pos[1]
  if (-not (Test-Path -LiteralPath $file)) { Write-Output ("MISSING: {0}" -f $file); return }
  $lines = [IO.File]::ReadAllLines($file)
  $start = 0; $end = 0
  if ($range -match '^(\d+)(?:\s*-\s*(\d+))?$') {
    $start = [int]$Matches[1]
    if ($Matches[2]) { $end = [int]$Matches[2] } else { $end = $start }
  }
  else {
    $syms = @(Get-Symbols $file | Where-Object { $_.Name -ieq $range })
    if ($syms.Count -eq 0) { $syms = @(Get-Symbols $file | Where-Object { $_.Name -like ('*' + $range + '*') }) }
    if ($syms.Count -eq 0) {
      Write-Output ('symbol not found: {0}. Available:' -f $range)
      Get-Symbols $file | ForEach-Object { '  L{0}-{1} {2} {3}' -f $_.Start, $_.End, $_.Kind, $_.Name }
      return
    }
    if ($syms.Count -gt 1) { Write-Output ('ambiguous ({0} matches) -- showing first:' -f $syms.Count) }
    $start = $syms[0].Start; $end = $syms[0].End
  }
  $start = [Math]::Max(1, $start); $end = [Math]::Min($lines.Count, $end)
  Write-Output ('{0}  L{1}-{2}' -f $file, $start, $end)
  for ($i = $start; $i -le $end; $i++) {
    '{0,5}: {1}' -f $i, $lines[$i - 1]
  }
}

# ---------------- grep ----------------
function Invoke-Grep([string[]]$pos, $exts, $ctx, $oFile) {
  if ($pos.Count -lt 1) { Write-Output 'usage: CodeScope.ps1 grep <pattern> [path] [-ext .py,.ts] [-Ctx n|-A n|-B n] [-OutFile FILE]'; return }
  $pattern = $pos[0]
  $root = if ($pos.Count -gt 1) { $pos[1] } else { '.' }
  if ($null -eq $exts) { $exts = $script:TextExts }
  # Exclusions (node_modules, third_party, build, ...) exist to keep BROAD scans
  # quiet. If the user explicitly points at a path INSIDE an excluded dir, honor
  # that intent -- they asked to search vendored code on purpose.
  $inc = $false
  try { $inc = Test-IsExcluded ([IO.Path]::GetFullPath($root)) } catch { }
  $files = @(Get-ScanFiles $root $exts $inc)
  if ($files.Count -eq 0) { Write-Output 'no files matched'; return }
  $before = [Math]::Max(0, $ctx.B)
  $after = [Math]::Max(0, $ctx.A)
  if ($ctx.C -ge 0) { $before = $ctx.C; $after = $ctx.C }
  $withCtx = ($before -gt 0 -or $after -gt 0)
  $sb = New-Object System.Text.StringBuilder
  $hits = 0
  $results = Select-String -LiteralPath $files.FullName -Pattern $pattern -ErrorAction SilentlyContinue
  $cache = @{}   # file path -> lines (read once per file even with many hits)
  foreach ($h in $results) {
    if ($hits -ge 200) { [void]$sb.AppendLine('... capped at 200 hits (narrow the pattern)'); break }
    if (-not $withCtx) {
      $txt = $h.Line.Trim()
      if ($txt.Length -gt 180) { $txt = $txt.Substring(0, 180) }
      [void]$sb.AppendLine(('{0}:{1}: {2}' -f $h.Path, $h.LineNumber, $txt))
    }
    else {
      if (-not $cache.ContainsKey($h.Path)) {
        try { $cache[$h.Path] = [IO.File]::ReadAllLines($h.Path) } catch { $cache[$h.Path] = $null }
      }
      $all = $cache[$h.Path]
      if ($null -eq $all) {
        [void]$sb.AppendLine(('{0}:{1}: {2}' -f $h.Path, $h.LineNumber, '(binary -- line not shown)'))
      }
      else {
        $s = [Math]::Max(1, $h.LineNumber - $before)
        $e = [Math]::Min($all.Count, $h.LineNumber + $after)
        for ($i = $s; $i -le $e; $i++) {
          [void]$sb.AppendLine(('{0}:{1}: {2}' -f $h.Path, $i, $all[$i - 1]))
        }
        [void]$sb.AppendLine('--')
      }
    }
    $hits++
  }
  if ($oFile) {
    $dest = if ([IO.Path]::IsPathRooted($oFile)) { $oFile } else { Join-Path (Get-Location) $oFile }
    [IO.File]::WriteAllText($dest, $sb.ToString(), (New-Object Text.UTF8Encoding($false)))
    Write-Output ('grep written: {0}  ({1} hits in {2} file(s)) -- read THIS file, not the terminal' -f $dest, $hits, $files.Count)
  }
  else {
    Write-Output $sb.ToString()
    Write-Output ('-- {0} hit(s) in {1} file(s)' -f $hits, $files.Count)
  }
}

# ---------------- log ----------------
function Get-LogEncoding([string]$path) {
  # BOM sniff, then a null-byte heuristic for BOM-less UTF-16LE.
  # Returns @{ Name; Enc } -- Enc is $null when there is nothing to convert.
  $fs = [IO.File]::OpenRead($path)
  try {
    $buf = New-Object byte[] 256
    $read = $fs.Read($buf, 0, 256)
  } finally { $fs.Dispose() }
  if ($read -ge 3 -and $buf[0] -eq 0xEF -and $buf[1] -eq 0xBB -and $buf[2] -eq 0xBF) {
    return @{ Name = 'utf8'; Enc = $null }          # already UTF-8, nothing to do
  }
  if ($read -ge 2 -and $buf[0] -eq 0xFF -and $buf[1] -eq 0xFE) {
    return @{ Name = 'utf16le'; Enc = [Text.Encoding]::Unicode }
  }
  if ($read -ge 2 -and $buf[0] -eq 0xFE -and $buf[1] -eq 0xFF) {
    return @{ Name = 'utf16be'; Enc = [Text.Encoding]::BigEndianUnicode }
  }
  # No BOM: PowerShell '>' always writes one, so BOM-less UTF-16 is rare --
  # but if a large share of sampled bytes are NUL, it is UTF-16LE.
  $zeros = 0
  $sample = [Math]::Min($read, 256)
  for ($i = 0; $i -lt $sample; $i++) { if ($buf[$i] -eq 0) { $zeros++ } }
  if ($sample -ge 16 -and $zeros * 2 -ge $sample) {
    return @{ Name = 'utf16le-no-bom'; Enc = [Text.Encoding]::Unicode }
  }
  return @{ Name = 'utf8/ansi'; Enc = $null }
}

function Invoke-Log([string[]]$pos, $oFile) {
  if ($pos.Count -lt 1) { Write-Output 'usage: CodeScope.ps1 log <file> [-OutFile FILE]'; return }
  $file = $pos[0]
  if (-not (Test-Path -LiteralPath $file)) { Write-Output ("MISSING: {0}" -f $file); return }
  $fi = Get-Item -LiteralPath $file
  if ($fi.Length -gt 60MB) { Write-Output ('{0} is {1:N0} KB -- too big to normalize; grep it instead' -f $file, ($fi.Length / 1KB)); return }
  $det = Get-LogEncoding $file
  if ($null -eq $det.Enc) {
    Write-Output ('{0}: {1} -- nothing to convert; head/tail/grep work directly.' -f $file, $det.Name)
    return
  }
  $text = [IO.File]::ReadAllText($file, $det.Enc)
  $dest = if ($oFile) {
    if ([IO.Path]::IsPathRooted($oFile)) { $oFile } else { Join-Path (Get-Location) $oFile }
  } else { $file + '.u8' }
  [IO.File]::WriteAllText($dest, $text, (New-Object Text.UTF8Encoding($false)))
  $nLines = ([regex]::Matches($text, "`n")).Count + 1
  Write-Output ('normalized: {0}  ({1} -> UTF-8 no BOM, {2} lines)' -f $dest, $det.Name, $nLines)
  Write-Output ('now point head/tail/grep at THIS file:  CodeScope.ps1 grep <pattern> "{0}"' -f $dest)
}

# ---------------- test ----------------
function Invoke-Test([string[]]$pos) {
  # Self-check for the symbol engine: built-in corpus of deliberately tricky
  # snippets with expected ranges. Run after ANY change to Get-Symbols /
  # Strip-Code*. "A map is not gospel" -> "a map with a test suite".
  # NOTE: verbose is POSITIONAL, not -Verbose: '-Verbose' prefix-resolves
  # against common parameters before $Rest binding (the -C incident species).
  $verbose = @($pos | Where-Object { $_ -ieq 'verbose' }).Count -gt 0
  $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('codescope_test_' + (Get-Date -Format 'yyyyMMdd_HHmmss'))
  New-Item -ItemType Directory -Force $tmp | Out-Null
  $cases = @(
    @{ Name = 'c-simple'; File = 't1.c'; Expect = @{ foo = '1-3' }
       Lines = @('int foo() {', '    return 1;', '}') }
    @{ Name = 'c-blockcomment-dangling-brace'; File = 't2.c'; Expect = @{ foo = '1-4'; bar = '5-7' }
       Lines = @('int foo() {', '    /* dangling { brace */', '    return 1;', '}', 'int bar() {', '    return 2;', '}') }
    @{ Name = 'cpp-string-with-brace'; File = 't3.cpp'; Expect = @{ f = '1-4' }
       Lines = @('void f() {', '    const char* s = "{ unclosed";', '    g();', '}') }
    @{ Name = 'cpp-multiline-comment-braces-quotes'; File = 't4.cpp'; Expect = @{ g = '4-6' }
       Lines = @('/* header', '   with { braces",', '   and quotes */', 'int g() {', '    return 0;', '}') }
    @{ Name = 'lua'; File = 't5.lua'; Expect = @{ add = '1-3'; greet = '5-7' }
       Lines = @('local function add(a, b)', '    return a + b', 'end', '', 'function greet(name)', '    print(name)', 'end') }
    @{ Name = 'ruby'; File = 't6.rb'; Expect = @{ Foo = '1-5'; bar = '2-4'; top_level = '7-9' }
       Lines = @('class Foo', '  def bar', '    42', '  end', 'end', '', 'def top_level', '  1', 'end') }
    @{ Name = 'python'; File = 't7.py'; Expect = @{ alpha = '1-2'; Beta = '4-6'; gamma = '5-6' }
       Lines = @('def alpha():', '    return 1', '', 'class Beta:', '    def gamma(self):', '        return 2') }
    @{ Name = 'cpp-raw-string-braces'; File = 't8.cpp'; Expect = @{ h = '1-4' }
       Lines = @('void h() {', '    const char* s = R"(text { with } braces)";', '    g();', '}') }
    @{ Name = 'cpp-multiline-raw-string'; File = 't9.cpp'; Expect = @{ k = '1-7' }
       Lines = @('void k() {', '    const char* s = R"(', 'line { one', 'line } two )not-closer', ')" ;', '    g();', '}') }
    @{ Name = 'ps-quoted-raw-paren'; File = 't10.ps1'; Expect = @{ j = '1-5' }
       Lines = @('function j {', '    if ($x.StartsWith(''R"('')) {', '        k', '    }', '}') }
    @{ Name = 'ps-quoted-comment-tokens'; File = 't11.ps1'; Expect = @{ m = '1-7' }
       Lines = @('function m {', '    if ($tok -eq ''/*'') {', '        n', '    }', '    elseif ($tok -eq ''//'') { break }', '    return @{ a = 1 }', '}') }
    @{ Name = 'ps-hyphenated-funcname'; File = 't12.ps1'; Expect = @{ 'Get-Thing' = '1-3' }
       Lines = @('function Get-Thing($x) {', '    return $x', '}') }
    @{ Name = 'js-toplevel-return-hashtable'; File = 't13.js'; Forbid = @('Foo'); Expect = @{ q = '1-3' }
       Lines = @('function q() {', '    return 1;', '}', 'return @{ Code = Foo() }') }
  )
  $pass = 0; $fail = 0
  foreach ($c in $cases) {
    $path = Join-Path $tmp $c.File
    Set-Content -LiteralPath $path -Value $c.Lines -Encoding ascii
    $actual = @{}
    foreach ($s in @(Get-Symbols $path)) { $actual[$s.Name] = '{0}-{1}' -f $s.Start, $s.End }
    $ok = $true
    foreach ($k in $c.Expect.Keys) {
      $got = if ($actual.ContainsKey($k)) { 'L' + $actual[$k] } else { '<missing>' }
      if ($got -ne ('L' + $c.Expect[$k])) {
        Write-Output ('  FAIL {0}: {1} expected L{2}, got {3}' -f $c.Name, $k, $c.Expect[$k], $got)
        if ($verbose) {
          Write-Output ('  ---- actual map: {0} ----' -f $c.Name)
          foreach ($s in @(Get-Symbols $path)) {
            Write-Output ('      L{0}-{1}  {2}  {3}' -f $s.Start, $s.End, $s.Kind, $s.Name)
          }
          Write-Output '  ---------------------------'
        }
        $ok = $false
      }
    }
    foreach ($fb in @($c.Forbid | Where-Object { $_ })) {
      if ($actual.ContainsKey($fb)) {
        Write-Output ('  FAIL {0}: forbidden symbol {1} present' -f $c.Name, $fb)
        $ok = $false
      }
    }
    if ($ok) { Write-Output ('  PASS ' + $c.Name); $pass++ } else { $fail++ }
  }
  Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
  Write-Output ('-- test: {0} passed, {1} failed' -f $pass, $fail)
  if ($fail -gt 0) { Write-Output 'RESULT: FAIL' } else { Write-Output 'RESULT: PASS' }
}

# ---------------- guard ----------------
# PICK UP safety net (Context-Budget rules 1+5): pre-computes the EXCERPT-ONLY
# deny-list so rule-1 checks cost ONE small manifest read at session start.
# Bank checks are DELEGATED to handoff.ps1 -LintOnly (the blocking gate lives
# there -- no duplicated check logic, single home).
function Invoke-Guard([string[]]$pos, $oFile, $bankArg, $foreign) {
  if ($pos.Count -lt 1) { Write-Output 'usage: CodeScope.ps1 guard <project-root> [-OutFile FILE] [-Bank <memory-bank-dir>] [-ForeignSchema]'; return }
  if (-not (Test-Path -LiteralPath $pos[0])) { Write-Output ("MISSING: {0}" -f $pos[0]); return }
  $rootItem = Get-Item -LiteralPath $pos[0]
  $rootFull = $rootItem.FullName
  $isDir = $rootItem.PSIsContainer

  $res = Get-DangerFiles $rootFull
  $danger = @($res.Danger)
  $nonText = @($res.NonText)

  $bank = if ($bankArg) { $bankArg } else { Join-Path $rootFull 'memory-bank' }
  $lintLines = @()
  $lintFail = $false
  $bankNote = ''
  if (-not $isDir) { $bankNote = 'project root is a file -- bank lint skipped' }
  elseif (-not $foreign -and -not (Test-Path -LiteralPath (Join-Path $bank 'ticket.md'))) { $bankNote = ('no ticket.md under ' + $bank + ' -- bank lint skipped') }
  else {
    $handoff = Join-Path $PSScriptRoot 'handoff.ps1'
    if (-not (Test-Path -LiteralPath $handoff)) { $bankNote = 'handoff.ps1 not found beside CodeScope.ps1 -- bank lint skipped' }
    else {
      try {
        # -ForeignSchema (T8) forwards the T7 opt-in to handoff.ps1; never auto-detected.
        if ($foreign) { $lintLines = @(& $handoff -Bank $bank -LintOnly -ForeignSchema *>&1 | ForEach-Object { [string]$_ }) }
        else { $lintLines = @(& $handoff -Bank $bank -LintOnly *>&1 | ForEach-Object { [string]$_ }) }
        $lintFail = ($LASTEXITCODE -ne 0)
      }
      catch { $bankNote = ('bank lint errored: ' + $_.Exception.Message); $lintFail = $true }
    }
  }

  $verdict = if ($lintFail) { 'FAIL (bank lint -- slim/fix FIRST, Context-Budget rule 5)' } else { 'PASS' }
  $now = Get-Date -Format 'yyyy-MM-dd HH:mm'

  $md = New-Object System.Collections.ArrayList
  [void]$md.Add(('# CONTEXT-GUARD -- ' + $rootFull))
  [void]$md.Add('')
  [void]$md.Add(('> Generated ' + $now + ' by `CodeScope.ps1 guard` -- regenerate when the tree changes materially.'))
  [void]$md.Add(('> **Verdict: ' + $verdict + '**  |  deny-list: ' + $danger.Count + ' file(s)  |  non-text excluded: ' + $nonText.Count))
  [void]$md.Add('')
  [void]$md.Add('## EXCERPT-ONLY deny-list -- NEVER read whole (Context-Budget rule 1)')
  [void]$md.Add('Use `map` + `grep` + `get` (or `head`/`tail` for logs). Everything else is under 60 KB / 1,500 lines.')
  [void]$md.Add('')
  if ($danger.Count -gt 0) {
    [void]$md.Add('| file | lines | KB |')
    [void]$md.Add('|---|---:|---:|')
    foreach ($d in $danger) {
      $rel = if ($isDir -and $d.Path.Length -gt $rootFull.Length) { $d.Path.Substring($rootFull.Length + 1) } else { $d.Path }
      [void]$md.Add(('| ' + $rel + ' | ' + $d.Lines + ' | ' + $d.KB + ' |'))
    }
  }
  else {
    [void]$md.Add('(none -- every scanned file is under 60 KB / 1,500 lines)')
  }
  if ($nonText.Count -gt 0) {
    [void]$md.Add('')
    [void]$md.Add('## Non-text / huge files (excluded from deny-list)')
    [void]$md.Add(('{0} file(s), largest {1} -- model weights, archives, binaries. Not text: read_files cannot use them as text; never attempt.' -f $nonText.Count, (Format-SizeKB $nonText[0].KB)))
  }
  [void]$md.Add('')
  $lintHeading = '## Bank lint (blocking gate stays at HAND OFF: handoff.ps1 -LintOnly'
  if ($foreign) { $lintHeading += ' -ForeignSchema' }
  [void]$md.Add($lintHeading + ')')
  [void]$md.Add('')
  if ($bankNote) { [void]$md.Add($bankNote) }
  else { foreach ($l in $lintLines) { [void]$md.Add('> ' + $l) } }

  $text = [string]::Join("`n", $md.ToArray()) + "`n"
  $dest = if ($oFile) {
    if ([IO.Path]::IsPathRooted($oFile)) { $oFile } else { Join-Path (Get-Location) $oFile }
  }
  elseif ($isDir) { Join-Path $rootFull 'CONTEXT-GUARD.md' }
  else { Join-Path $rootItem.DirectoryName 'CONTEXT-GUARD.md' }
  [IO.File]::WriteAllText($dest, $text, (New-Object Text.UTF8Encoding($false)))

  $lintState = if ($bankNote) { 'skipped' } elseif ($lintFail) { 'FAIL' } else { 'green' }
  Write-Output ('guard: {0} EXCERPT-ONLY file(s) | non-text: {1} | bank lint: {2}' -f $danger.Count, $nonText.Count, $lintState)
  Write-Output ('manifest -> ' + $dest)
  if ($lintFail) {
    Write-Output 'GUARD: FAIL -- bank over budget or integrity broken; slim/fix FIRST.'
    exit 1
  }
  Write-Output 'GUARD: PASS'
  exit 0
}

# ---------------- dispatch ----------------
$parsed = Split-Args $Rest
switch ($Command.ToLowerInvariant()) {
  'size' { Invoke-Size $parsed.Pos.ToArray() }
  'map'  { Invoke-Map $parsed.Pos.ToArray() $parsed.Out $parsed.Exts }
  'show' { Invoke-Map $parsed.Pos.ToArray() $null $parsed.Exts }
  'get'  { Invoke-Get $parsed.Pos.ToArray() }
  'head' { Invoke-HeadTail $parsed.Pos.ToArray() $false }
  'tail' { Invoke-HeadTail $parsed.Pos.ToArray() $true }
  'grep' { Invoke-Grep $parsed.Pos.ToArray() $parsed.Exts $parsed.Ctx $parsed.Out }
  'log'  { Invoke-Log $parsed.Pos.ToArray() $parsed.Out }
  'test' { Invoke-Test $parsed.Pos.ToArray() }
  'guard' { Invoke-Guard $parsed.Pos.ToArray() $parsed.Out $parsed.Bank $parsed.Foreign }
  default { Show-Usage }
}
