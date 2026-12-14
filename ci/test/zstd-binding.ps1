Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# Gate for the zstd binding env.ps1 exports: CT_ZSTD_INCLUDE_DIR and
# CT_ZSTD_LIBRARY_FILE, which codetracer-trace-format-nim's zstd_bindings.nim
# reads on Windows (and nothing else). env.ps1 takes both from
# `Resolve-ZstdBinding` in non-nix-build/windows/ensure-zstd.ps1, which has to
# name the right file for each layout `Ensure-Zstd` can leave behind:
#
#   * download    -- the facebook/zstd release zip: include\, static\
#                    libzstd_static.lib, and dll\ with the DLL's import
#                    library, which must NOT be picked (it would link the
#                    DLL, which nothing puts on a consumer's PATH);
#   * manual-copy -- a copy of an adopted C:\zstd: include\ and lib\, whose
#                    archive name depends on who built it.
#
# It also pins the refusals: an install with no zstd.h, one with no library
# file of a known layout, and one whose only library a MinGW gcc cannot link
# (an MSVC build, as on win-ci-bare-001, or an import library) must throw
# rather than export a path; and an absent install (zstd not provisioned)
# must export nothing. Get-MingwArchiveRefusal, which makes that call, is
# checked on each kind of archive member it distinguishes, each paired with
# a control that must pass. Finally, Ensure-Zstd must replace an existing
# install that cannot bind and must not adopt such a C:\zstd.
#
# NO MOCKS. The production functions are dot-sourced and called on real
# directory trees holding real `ar` archives of real COFF objects, written
# here byte for byte to the PE/COFF specification
# (https://learn.microsoft.com/en-us/windows/win32/debug/pe-format). Each
# object carries the symbols that matter to the decision: an MSVC object the
# `@comp.id` record cl.exe writes and the vcruntime references
# (`__security_cookie`, `__GSHandlerCheck`, `__chkstk`) a /GS build leaves
# undefined; a MinGW object `___chkstk_ms` and libc references. Those are
# the symbols measured in a cl-built zstd 1.5.6 archive and in the
# facebook/zstd release's MinGW archive. The objects hold no code: whether
# a library is linkable is decided from the symbol table, which is all the
# resolver reads. That a library it accepts really links is checked where a
# MinGW gcc exists, by building ct-print in a recorder's windows-check lane.
#
# Runs on Linux/macOS pwsh as well as Windows. The Ensure-Zstd section needs
# a `zstd.exe` that reports a version, which here is a shell script, so it
# runs on Linux/macOS only.

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$zstdScript = Join-Path $repoRoot "non-nix-build/windows/ensure-zstd.ps1"
$envPs1Path = Join-Path $repoRoot "env.ps1"

$script:Failures = 0
$script:Checks = 0

function Assert-True {
  param([bool]$Condition, [string]$Message)
  $script:Checks++
  if (-not $Condition) {
    $script:Failures++
    Write-Host "  FAIL: $Message"
  } else {
    Write-Host "  ok:   $Message"
  }
}

function Assert-Equal {
  param($Expected, $Actual, [string]$Message)
  Assert-True -Condition ($Expected -eq $Actual) -Message "$Message (expected '$Expected', got '$Actual')"
}

function Assert-Throws {
  # Asserts that $Script threw AND that the message names $MessageContains, so
  # a throw for an unrelated reason does not count as the refusal under test.
  param([scriptblock]$Script, [string]$MessageContains, [string]$Message)

  $threw = $false
  $text = ""
  try {
    & $Script | Out-Null
  } catch {
    $threw = $true
    $text = [string]$_.Exception.Message
  }
  Assert-True -Condition $threw -Message "$Message (threw)"
  if ($threw) {
    Assert-True -Condition ($text -like "*$MessageContains*") `
      -Message "$Message (message names '$MessageContains'; got: $text)"
  }
}

# --- COFF objects and ar archives ------------------------------------------
#
# A symbol is @{ Name; Section; Class }: Section 0 with Class 2 (EXTERNAL) is
# an undefined reference, Section -1 an absolute symbol (where cl.exe puts
# @comp.id, Class 3 STATIC), Section 1 a definition.

function Get-Undefined { param([string]$Name) @{ Name = $Name; Section = 0; Class = 2 } }
function Get-Defined { param([string]$Name) @{ Name = $Name; Section = 1; Class = 2 } }
$compId = @{ Name = "@comp.id"; Section = -1; Class = 3 }

function New-CoffObject {
  # Kind "coff": a regular COFF file header (20 bytes) and 18-byte symbols.
  # Kind "bigobj": the /bigobj ANON_OBJECT_HEADER_BIGOBJ (56 bytes) and
  # 20-byte symbols. Either has one empty `.text` section header (40 bytes),
  # which the definitions (Section 1) refer to. Names longer than 8 bytes go
  # to the string table.
  param([object[]]$Symbols, [string]$Kind = "coff")
  $big = $Kind -eq "bigobj"
  $headerSize = $(if ($big) { 56 } else { 20 }) + 40
  $strings = [IO.MemoryStream]::new()
  $records = [IO.MemoryStream]::new()
  $rw = [IO.BinaryWriter]::new($records)
  foreach ($symbol in $Symbols) {
    $nameBytes = [Text.Encoding]::ASCII.GetBytes($symbol.Name)
    if ($nameBytes.Length -le 8) {
      $rw.Write($nameBytes); $rw.Write([byte[]]::new(8 - $nameBytes.Length))
    } else {
      $rw.Write([uint32]0); $rw.Write([uint32](4 + $strings.Length))
      $strings.Write($nameBytes, 0, $nameBytes.Length); $strings.WriteByte(0)
    }
    $rw.Write([uint32]0)                                         # Value
    if ($big) { $rw.Write([int32]$symbol.Section) } else { $rw.Write([int16]$symbol.Section) }
    $rw.Write([uint16]0)                                         # Type
    $rw.Write([byte]$symbol.Class); $rw.Write([byte]0)           # StorageClass, NumberOfAuxSymbols
  }
  $rw.Flush()
  $out = [IO.MemoryStream]::new()
  $w = [IO.BinaryWriter]::new($out)
  if ($big) {
    $w.Write([uint16]0); $w.Write([uint16]0xFFFF); $w.Write([uint16]2); $w.Write([uint16]0x8664)
    $w.Write([uint32]0)                                          # TimeDateStamp
    $w.Write(([Guid]"d1baa1c7-baee-4ba9-af20-faf66aa4dcb8").ToByteArray())
    $w.Write([uint32]0); $w.Write([uint32]0); $w.Write([uint32]0); $w.Write([uint32]0)
    $w.Write([uint32]1)                                          # NumberOfSections
    $w.Write([uint32]$headerSize); $w.Write([uint32]$Symbols.Count)
  } else {
    $w.Write([uint16]0x8664); $w.Write([uint16]1); $w.Write([uint32]0)
    $w.Write([uint32]$headerSize); $w.Write([uint32]$Symbols.Count)
    $w.Write([uint16]0); $w.Write([uint16]0)
  }
  # IMAGE_SECTION_HEADER: Name, then sizes and pointers all zero, then
  # Characteristics CNT_CODE | MEM_EXECUTE | MEM_READ.
  $w.Write([Text.Encoding]::ASCII.GetBytes(".text`0`0`0")); $w.Write([byte[]]::new(28))
  $w.Write([uint32]0x60000020)
  $w.Write($records.ToArray())
  $w.Write([uint32](4 + $strings.Length)); $w.Write($strings.ToArray())
  $w.Flush()
  return ,$out.ToArray()
}

function New-ImportObject {
  # A short-format import-library member (IMPORT_OBJECT_HEADER) for one
  # function of a DLL, as MSVC's lib.exe writes them.
  $tail = [Text.Encoding]::ASCII.GetBytes("ZSTD_compress`0libzstd.dll`0")
  $out = [IO.MemoryStream]::new(); $w = [IO.BinaryWriter]::new($out)
  $w.Write([uint16]0); $w.Write([uint16]0xFFFF); $w.Write([uint16]0); $w.Write([uint16]0x8664)
  $w.Write([uint32]0); $w.Write([uint32]$tail.Length); $w.Write([uint16]0); $w.Write([uint16]0)
  $w.Write($tail); $w.Flush()
  return ,$out.ToArray()
}

function New-LtcgObject {
  # An anonymous object whose class is not /bigobj, as cl /GL writes for
  # link-time code generation.
  $out = [IO.MemoryStream]::new(); $w = [IO.BinaryWriter]::new($out)
  $w.Write([uint16]0); $w.Write([uint16]0xFFFF); $w.Write([uint16]1); $w.Write([uint16]0x8664)
  $w.Write([uint32]0); $w.Write(([Guid]"0cb3fe38-d9a5-4dab-ac9b-d6b6222653c2").ToByteArray())
  $w.Write([byte[]]::new(32)); $w.Flush()
  return ,$out.ToArray()
}

function Write-ArArchive {
  # Writes an ar archive: the global header, a `/` symbol index (empty), a
  # `//` long-name table when a member name exceeds 15 bytes (MSVC's
  # CMake-path member names do), then each member, 2-byte aligned.
  param([string]$Path, [object[]]$Members)
  $ascii = [Text.Encoding]::ASCII
  $out = [IO.MemoryStream]::new()
  $writeMember = {
    param([string]$Name, [byte[]]$Data)
    $header = "{0,-16}{1,-12}{2,-6}{3,-6}{4,-8}{5,-10}```n" -f $Name, "0", "0", "0", "644", $Data.Length
    $headerBytes = $ascii.GetBytes($header)
    $out.Write($headerBytes, 0, $headerBytes.Length)
    $out.Write($Data, 0, $Data.Length)
    if ($Data.Length % 2) { $out.WriteByte(10) }
  }
  $out.Write($ascii.GetBytes("!<arch>`n"), 0, 8)
  & $writeMember "/" ([byte[]]::new(4))
  $longNames = [Text.StringBuilder]::new()
  $names = @{}
  foreach ($member in $Members) {
    if ($member.Name.Length -gt 15) {
      $names[$member.Name] = "/" + $longNames.Length
      [void]$longNames.Append($member.Name + "/`n")
    } else {
      $names[$member.Name] = $member.Name + "/"
    }
  }
  if ($longNames.Length -gt 0) { & $writeMember "//" $ascii.GetBytes($longNames.ToString()) }
  foreach ($member in $Members) { & $writeMember $names[$member.Name] $member.Data }
  New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
  [IO.File]::WriteAllBytes($Path, $out.ToArray())
}

# The two archive kinds the layouts hold. MinGW: what gcc leaves in the
# release's libzstd_static.lib members. MSVC: what cl.exe /GS leaves in a
# vcpkg / CMake zstd_static.lib member, under its long CMake path name.
$mingwMembers = @(
  @{ Name = "zstd_decompress.o"; Data = (New-CoffObject -Symbols @(
        (Get-Defined "ZSTD_decompress"), (Get-Undefined "___chkstk_ms"), (Get-Undefined "memcpy"))) },
  @{ Name = "zstd_compress.o"; Data = (New-CoffObject -Symbols @(
        (Get-Defined "ZSTD_compress"), (Get-Undefined "__mingw_vfprintf"), (Get-Undefined "malloc"))) })
$msvcMembers = @(
  @{ Name = "CMakeFiles\libzstd_static.dir\lib\common\entropy_common.c.obj"; Data = (New-CoffObject -Symbols @(
        $compId, (Get-Defined "FSE_readNCount"), (Get-Undefined "__security_cookie"),
        (Get-Undefined "__security_check_cookie"), (Get-Undefined "__GSHandlerCheck"))) },
  @{ Name = "CMakeFiles\libzstd_static.dir\lib\decompress\zstd_decompress.c.obj"; Data = (New-CoffObject -Symbols @(
        $compId, (Get-Defined "ZSTD_decompress"), (Get-Undefined "__chkstk"), (Get-Undefined "memcpy"))) })

function New-ZstdTree {
  # Creates $Root with each relative path in $Files: a `.lib` / `.a` path
  # becomes an archive of the kind its key in $Archives names ("mingw",
  # "msvc", "import"; "mingw" when absent), anything else an empty file.
  param([string]$Root, [string[]]$Files, [hashtable]$Archives = @{})
  foreach ($relative in $Files) {
    $path = Join-Path $Root $relative
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    if ($relative -match '\.(lib|a)$') {
      $kind = if ($Archives.ContainsKey($relative)) { $Archives[$relative] } else { "mingw" }
      $members = switch ($kind) {
        "mingw" { $mingwMembers }
        "msvc" { $msvcMembers }
        "import" { @(@{ Name = "libzstd.dll"; Data = (New-ImportObject) }) }
      }
      Write-ArArchive -Path $path -Members $members
    } else {
      [IO.File]::WriteAllBytes($path, [byte[]]@())
    }
  }
  return $Root
}

. $zstdScript

$scratch = Join-Path ([IO.Path]::GetTempPath()) ("ct-zstd-binding-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $scratch | Out-Null

try {
  Write-Host "download layout (release zip)"
  # The file list is the v1.5.6 win64 release zip's, minus README and example\.
  $download = New-ZstdTree -Root (Join-Path $scratch "download\zstd-v1.5.6-win64") -Files @(
    "zstd.exe", "include\zstd.h", "static\libzstd_static.lib",
    "dll\libzstd.dll", "dll\libzstd.dll.a")
  $binding = Resolve-ZstdBinding -ZstdDir $download
  Assert-Equal -Expected (Join-Path $download "include") -Actual $binding.IncludeDir `
    -Message "the include dir is the install's include\"
  Assert-Equal -Expected (Join-Path $download "static\libzstd_static.lib") -Actual $binding.LibraryFile `
    -Message "the library is the static archive, not dll\libzstd.dll.a"

  Write-Host "manual-copy layout (adopted C:\zstd with lib\zstd.lib)"
  $manual = New-ZstdTree -Root (Join-Path $scratch "manual\zstd-v1.5.6-win64") -Files @(
    "zstd.exe", "include\zstd.h", "lib\zstd.lib")
  $binding = Resolve-ZstdBinding -ZstdDir $manual
  Assert-Equal -Expected (Join-Path $manual "include") -Actual $binding.IncludeDir `
    -Message "the include dir is the install's include\"
  Assert-Equal -Expected (Join-Path $manual "lib\zstd.lib") -Actual $binding.LibraryFile `
    -Message "the library is lib\zstd.lib"

  Write-Host "manual-copy layout (MinGW CMake install)"
  $mingw = New-ZstdTree -Root (Join-Path $scratch "mingw\zstd-v1.5.6-win64") -Files @(
    "include\zstd.h", "lib\libzstd.a", "lib\libzstd.dll.a", "lib\zstd.lib")
  $binding = Resolve-ZstdBinding -ZstdDir $mingw
  Assert-Equal -Expected (Join-Path $mingw "lib\libzstd.a") -Actual $binding.LibraryFile `
    -Message "the MinGW archive lib\libzstd.a wins over the other names"

  Write-Host "not provisioned"
  Assert-True -Condition ($null -eq (Resolve-ZstdBinding -ZstdDir "")) `
    -Message "an empty ZSTD_DIR binds nothing"
  Assert-True -Condition ($null -eq (Resolve-ZstdBinding -ZstdDir (Join-Path $scratch "absent"))) `
    -Message "a ZSTD_DIR that does not exist binds nothing"

  Write-Host "refusals"
  # dll\libzstd.dll.a is present on purpose: the refusal must not fall back
  # to the import library.
  $noLibrary = New-ZstdTree -Root (Join-Path $scratch "nolib") -Files @(
    "include\zstd.h", "dll\libzstd.dll.a", "lib\README.txt")
  Assert-Throws -Script { Resolve-ZstdBinding -ZstdDir $noLibrary } `
    -MessageContains "CT_ZSTD_LIBRARY_FILE" `
    -Message "an install with no known static library is refused"
  $noHeader = New-ZstdTree -Root (Join-Path $scratch "noheader") -Files @(
    "static\libzstd_static.lib")
  Assert-Throws -Script { Resolve-ZstdBinding -ZstdDir $noHeader } `
    -MessageContains "CT_ZSTD_INCLUDE_DIR" `
    -Message "an install with no zstd.h is refused"

  Write-Host "MSVC-built libraries are refused (win-ci-bare-001)"
  # The win-ci-bare-001 layout: an adopted vcpkg tree whose lib\zstd.lib is
  # an MSVC static archive. It used to be exported and failed the link.
  $msvc = New-ZstdTree -Root (Join-Path $scratch "msvc\zstd-v1.5.6-win64") -Files @(
    "zstd.exe", "include\zstd.h", "lib\zstd.lib") -Archives @{ "lib\zstd.lib" = "msvc" }
  Assert-Throws -Script { Resolve-ZstdBinding -ZstdDir $msvc } `
    -MessageContains "CT_ZSTD_LIBRARY_FILE" `
    -Message "an install whose only library is an MSVC build is refused"
  Assert-Throws -Script { Resolve-ZstdBinding -ZstdDir $msvc } `
    -MessageContains "zstd.lib' member 'CMakeFiles\libzstd_static.dir\lib\common\entropy_common.c.obj' was compiled by MSVC" `
    -Message "the refusal names the library and the MSVC member"
  # An MSVC archive earlier in the order must not shadow a MinGW one later.
  $mixed = New-ZstdTree -Root (Join-Path $scratch "mixed\zstd-v1.5.6-win64") -Files @(
    "include\zstd.h", "lib\zstd_static.lib", "lib\zstd.lib") `
    -Archives @{ "lib\zstd_static.lib" = "msvc"; "lib\zstd.lib" = "mingw" }
  $binding = Resolve-ZstdBinding -ZstdDir $mixed
  Assert-Equal -Expected (Join-Path $mixed "lib\zstd.lib") -Actual $binding.LibraryFile `
    -Message "an MSVC lib\zstd_static.lib is skipped for a MinGW lib\zstd.lib"
  $importOnly = New-ZstdTree -Root (Join-Path $scratch "import\zstd-v1.5.6-win64") -Files @(
    "include\zstd.h", "lib\zstd.lib") -Archives @{ "lib\zstd.lib" = "import" }
  Assert-Throws -Script { Resolve-ZstdBinding -ZstdDir $importOnly } `
    -MessageContains "import-library entry" `
    -Message "an install whose lib\zstd.lib is an MSVC import library is refused"
  $placeholder = Join-Path $scratch "placeholder\zstd-v1.5.6-win64"
  # The library files the previous revision of this test wrote: empty.
  New-ZstdTree -Root $placeholder -Files @("include\zstd.h", "lib\placeholder.txt") | Out-Null
  [IO.File]::WriteAllBytes((Join-Path $placeholder "lib\zstd.lib"), [byte[]]@())
  Assert-Throws -Script { Resolve-ZstdBinding -ZstdDir $placeholder } `
    -MessageContains "no ar archive signature" `
    -Message "an empty file named like a library is refused"

  Write-Host "archive members: each finding, and its control"
  $archiveDir = Join-Path $scratch "archives"
  function Test-Archive {
    # Writes one archive of $Members and returns the refusal ($null = linkable).
    param([string]$Name, [object[]]$Members)
    $path = Join-Path $archiveDir $Name
    Write-ArArchive -Path $path -Members $Members
    return Get-MingwArchiveRefusal -Path $path
  }
  Assert-True -Condition ($null -eq (Test-Archive "mingw.a" $mingwMembers)) `
    -Message "control: a MinGW archive is linkable"
  $nearMiss = New-CoffObject -Symbols @(
    (Get-Undefined "___chkstk_ms"), (Get-Undefined "__chkstk_ms"),
    (Get-Defined "__security_cookie_local"), @{ Name = "@feat.00"; Section = -1; Class = 3 })
  $refusal = Test-Archive "near-miss.a" @(@{ Name = "probe.o"; Data = $nearMiss })
  Assert-True -Condition ($null -eq $refusal) `
    -Message "control: ___chkstk_ms, __chkstk_ms, a defined look-alike and @feat.00 are not evidence (got: $refusal)"

  $compIdOnly = New-CoffObject -Symbols @($compId, (Get-Defined "f"))
  $refusal = Test-Archive "compid.a" @(@{ Name = "a.o"; Data = $compIdOnly })
  Assert-True -Condition ("$refusal" -like "*@comp.id*") `
    -Message "an @comp.id record alone marks a member MSVC-built (got: $refusal)"

  $gsOnly = New-CoffObject -Symbols @((Get-Defined "f"), (Get-Undefined "__GSHandlerCheck"), (Get-Undefined "__chkstk"))
  $refusal = Test-Archive "gs.a" @(@{ Name = "a.o"; Data = $gsOnly })
  Assert-True -Condition ("$refusal" -like "*MSVC-runtime-only symbols*__GSHandlerCheck, __chkstk*") `
    -Message "MSVC-runtime references alone are refused (got: $refusal)"

  $bigMingw = New-CoffObject -Kind bigobj -Symbols @((Get-Defined "f"), (Get-Undefined "memcpy"))
  $refusal = Test-Archive "big-mingw.a" @(@{ Name = "a.o"; Data = $bigMingw })
  Assert-True -Condition ($null -eq $refusal) `
    -Message "control: a /bigobj member without evidence is linkable (got: $refusal)"

  $bigMsvc = New-CoffObject -Kind bigobj -Symbols @($compId, (Get-Undefined "__security_cookie"))
  $refusal = Test-Archive "big-msvc.a" @(@{ Name = "a.o"; Data = $bigMsvc })
  Assert-True -Condition ("$refusal" -like "*@comp.id*") `
    -Message "a /bigobj member is read too (got: $refusal)"

  $refusal = Test-Archive "ltcg.lib" @(@{ Name = "a.obj"; Data = (New-LtcgObject) })
  Assert-True -Condition ("$refusal" -like "*GNU ld cannot read*") `
    -Message "a cl /GL object is refused (got: $refusal)"

  $late = @($mingwMembers) + @(@{ Name = "late.o"; Data = (New-CoffObject -Symbols @($compId)) })
  $refusal = Test-Archive "late.a" $late
  Assert-True -Condition ("$refusal" -like "*member 'late.o'*") `
    -Message "every member is read, not only the first (got: $refusal)"
  $thin = Join-Path $archiveDir "thin.a"
  [IO.File]::WriteAllBytes($thin, [Text.Encoding]::ASCII.GetBytes("!<thin>`n"))
  Assert-True -Condition ("$(Get-MingwArchiveRefusal -Path $thin)" -like "*thin archive*") `
    -Message "a thin archive is refused"
  $truncated = Join-Path $archiveDir "truncated.a"
  $whole = [IO.File]::ReadAllBytes((Join-Path $archiveDir "mingw.a"))
  [IO.File]::WriteAllBytes($truncated, $whole[0..($whole.Length - 40)])
  Assert-True -Condition ("$(Get-MingwArchiveRefusal -Path $truncated)" -like "*truncated*") `
    -Message "a truncated archive is refused"
  # Member names that point outside the archive's own bytes must come back
  # as refusals, not exceptions, so Resolve-ZstdBinding can try the next
  # candidate. Each archive is `//` holding "ab/\n", then one named member.
  function New-RawArArchive {
    param([string]$Name, [string]$MemberName, [byte[]]$Data)
    $ascii = [Text.Encoding]::ASCII
    $header = { param($n, $size) $ascii.GetBytes(("{0,-16}{1,-12}{2,-6}{3,-6}{4,-8}{5,-10}" -f $n, "0", "0", "0", "644", $size) + "```n") }
    $path = Join-Path $archiveDir $Name
    [IO.File]::WriteAllBytes($path, [byte[]]($ascii.GetBytes("!<arch>`n") + (& $header "//" 4) +
        $ascii.GetBytes("ab/`n") + (& $header $MemberName $Data.Length) + $Data))
    return $path
  }
  foreach ($case in @(
      @{ Member = "/999"; Expect = "*long name lies outside the name table*" },
      @{ Member = "/99999999999"; Expect = "*long name lies outside the name table*" },
      @{ Member = "#1/50"; Expect = "*name runs past its data*" })) {
    $path = New-RawArArchive -Name "badname.a" -MemberName $case.Member -Data ([byte[]]::new(4))
    $refusal = $null
    try { $refusal = Get-MingwArchiveRefusal -Path $path } catch { $refusal = "threw: $($_.Exception.Message)" }
    Assert-True -Condition ("$refusal" -like $case.Expect) `
      -Message "a member named '$($case.Member)' is refused, not thrown (got: $refusal)"
  }

  Write-Host "env.ps1 exports the binding"
  # A structural check, by AST rather than by grep, that env.ps1 feeds both
  # variables from Resolve-ZstdBinding. Running env.ps1 itself provisions a
  # toolchain, which is the recorders' windows-check lanes' job, not this one.
  $ast = [System.Management.Automation.Language.Parser]::ParseFile($envPs1Path, [ref]$null, [ref]$null)
  $calls = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.CommandAst] -and
        $node.GetCommandName() -eq "Resolve-ZstdBinding"
      }, $true))
  Assert-Equal -Expected 1 -Actual $calls.Count -Message "env.ps1 calls Resolve-ZstdBinding once"
  $exported = @($ast.FindAll({
        param($node)
        $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
        $node.Member.Extent.Text -eq "SetEnvironmentVariable" -and
        $node.Arguments.Count -ge 1 -and
        $node.Arguments[0].Extent.Text -in @('"CT_ZSTD_INCLUDE_DIR"', '"CT_ZSTD_LIBRARY_FILE"')
      }, $true) | ForEach-Object { $_.Arguments[0].Extent.Text } | Sort-Object -Unique)
  Assert-Equal -Expected 2 -Actual $exported.Count -Message "env.ps1 sets both CT_ZSTD_* variables"

  Write-Host "Ensure-Zstd keeps, replaces and adopts by linkability"
  try { $isWindowsHost = $IsWindows } catch { $isWindowsHost = $true }
  if ($isWindowsHost) {
    Write-Host "  skipped: needs a zstd.exe that reports a version; here it is a shell script (Linux/macOS)"
  } else {
    . (Join-Path $repoRoot "non-nix-build/windows/toolchain-utils.ps1")
    $toolchain = @{ ZSTD_VERSION = "1.5.6"; ZSTD_WIN_X64_SHA256 = "unused-no-download-expected" }
    function New-ZstdExe {
      param([string]$Path)
      New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
      [IO.File]::WriteAllText($Path, "#!/bin/sh`necho '*** Zstandard CLI (64-bit) v1.5.6, by Yann Collet ***'`n")
      & chmod 755 $Path
    }
    $root = Join-Path $scratch "ensure-root"
    $installDir = Join-Path $root "zstd/1.5.6/zstd-v1.5.6-win64"
    $absentManual = Join-Path $scratch "no-manual-zstd"

    # Kept: a release-layout install whose exe reports the pinned version.
    New-ZstdTree -Root $installDir -Files @("include\zstd.h", "static\libzstd_static.lib") | Out-Null
    New-ZstdExe -Path (Join-Path $installDir "zstd.exe")
    $marker = Join-Path $installDir "kept.marker"
    [IO.File]::WriteAllText($marker, "")
    Ensure-Zstd -Root $root -Arch x64 -Toolchain $toolchain -ManualRoot $absentManual | Out-Null
    Assert-True -Condition (Test-Path -LiteralPath $marker) `
      -Message "control: a linkable install at the pinned version is kept"

    # Replaced: the win-ci-bare-001 install (right version, MSVC lib\zstd.lib),
    # with a MinGW library install to adopt in its place.
    Remove-Item -LiteralPath (Join-Path $root "zstd") -Recurse -Force
    New-ZstdTree -Root $installDir -Files @("include\zstd.h", "lib\zstd.lib") `
      -Archives @{ "lib\zstd.lib" = "msvc" } | Out-Null
    New-ZstdExe -Path (Join-Path $installDir "zstd.exe")
    $mingwManual = New-ZstdTree -Root (Join-Path $scratch "manual-mingw") -Files @(
      "include\zstd.h", "lib\zstd.lib")
    New-ZstdExe -Path (Join-Path $mingwManual "bin/zstd.exe")
    $manualBefore = @(Get-ChildItem -LiteralPath $mingwManual -Recurse -File | ForEach-Object {
        "$($_.FullName) $((Get-FileHash -LiteralPath $_.FullName).Hash)" })
    Ensure-Zstd -Root $root -Arch x64 -Toolchain $toolchain -ManualRoot $mingwManual | Out-Null
    $bound = ""
    try {
      $bound = (Resolve-ZstdBinding -ZstdDir $installDir).LibraryFile
    } catch {
      $bound = "refused: $($_.Exception.Message)"
    }
    Assert-Equal -Expected (Join-Path $installDir "lib\zstd.lib") -Actual $bound `
      -Message "an MSVC-only install at the pinned version is replaced, and the result binds"
    $meta = Get-Content -LiteralPath (Join-Path $root "zstd/1.5.6/zstd.install.meta") -Raw
    Assert-True -Condition ($meta -match "install_arm=manual-copy") `
      -Message "the replacement came from the linkable manual install"
    $manualAfter = @(Get-ChildItem -LiteralPath $mingwManual -Recurse -File | ForEach-Object {
        "$($_.FullName) $((Get-FileHash -LiteralPath $_.FullName).Hash)" })
    Assert-True -Condition (($manualBefore -join "|") -eq ($manualAfter -join "|")) `
      -Message "the adopted manual install is left byte for byte as it was"

    # Not adopted: an MSVC-only manual install. The next arm is the release
    # download; with a sha256 that cannot match, reaching it shows as a
    # refusal to install an unverified archive, after a download attempt.
    Remove-Item -LiteralPath (Join-Path $root "zstd") -Recurse -Force
    $msvcManual = New-ZstdTree -Root (Join-Path $scratch "manual-msvc") -Files @(
      "include\zstd.h", "lib\zstd.lib") -Archives @{ "lib\zstd.lib" = "msvc" }
    $msvcBefore = @(Get-ChildItem -LiteralPath $msvcManual -Recurse -File | ForEach-Object {
        "$($_.FullName) $((Get-FileHash -LiteralPath $_.FullName).Hash)" })
    # An empty pin makes the download arm refuse before it fetches anything.
    $offline = @{ ZSTD_VERSION = "1.5.6"; ZSTD_WIN_X64_SHA256 = "" }
    $adoptInfo = $null
    $downloadRefusal = ""
    try {
      Ensure-Zstd -Root $root -Arch x64 -Toolchain $offline -ManualRoot $msvcManual `
        -InformationVariable adoptInfo 6>$null | Out-Null
    } catch {
      $downloadRefusal = [string]$_.Exception.Message
    }
    $adoptLog = ($adoptInfo | ForEach-Object { [string]$_.MessageData }) -join "`n"
    Assert-True -Condition ($adoptLog -like "*Not adopting the manual zstd install*was compiled by MSVC*") `
      -Message "an MSVC-only manual install is not adopted, and the log says why"
    Assert-True -Condition ($downloadRefusal -like "*ZSTD_WIN_X64_SHA256 is not set*") `
      -Message "Ensure-Zstd went on to the release download arm (got: $downloadRefusal)"
    Assert-True -Condition (-not (Test-Path -LiteralPath (Join-Path $root "zstd/1.5.6/zstd.install.meta"))) `
      -Message "and nothing was recorded as installed from it"
    $msvcAfter = @(Get-ChildItem -LiteralPath $msvcManual -Recurse -File | ForEach-Object {
        "$($_.FullName) $((Get-FileHash -LiteralPath $_.FullName).Hash)" })
    Assert-True -Condition (($msvcBefore -join "|") -eq ($msvcAfter -join "|")) `
      -Message "the refused manual install is left byte for byte as it was"
  }
} finally {
  Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "zstd-binding: $($script:Checks - $script:Failures)/$($script:Checks) checks passed"
if ($script:Failures -gt 0) {
  throw "zstd-binding: $($script:Failures) check(s) failed."
}
