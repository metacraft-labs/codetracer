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
# It also pins the two refusals: an install with no zstd.h, and one with no
# library file of a known layout, must throw rather than export a guessed
# path; and an absent install (zstd not provisioned) must export nothing.
#
# NO MOCKS. The production function is dot-sourced and called on real
# directory trees. The library files are empty placeholders: what is under
# test is which path the resolver names for a layout, which depends only on
# which files exist, not on their contents. That the named file really links
# is checked where a MinGW gcc exists, by building ct-print in a recorder's
# windows-check lane.
#
# Runs on Linux/macOS pwsh as well as Windows; the resolver only joins paths
# and tests for their presence.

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

function New-ZstdTree {
  # Creates $Root with each relative path in $Files as an empty file.
  param([string]$Root, [string[]]$Files)
  foreach ($relative in $Files) {
    $path = Join-Path $Root $relative
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    [IO.File]::WriteAllBytes($path, [byte[]]@())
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
} finally {
  Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "zstd-binding: $($script:Checks - $script:Failures)/$($script:Checks) checks passed"
if ($script:Failures -gt 0) {
  throw "zstd-binding: $($script:Failures) check(s) failed."
}
