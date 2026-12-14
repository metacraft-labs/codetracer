Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function ConvertTo-ZstdFileArch {
  param([string]$Arch)
  switch ($Arch) {
    "x64" { return "win64" }
    "arm64" { return "win64" }
    default { throw "Unsupported zstd arch '$Arch'." }
  }
}

# Symbols only the MSVC runtime (vcruntime / the UCRT's header inlines)
# defines. A MinGW gcc link cannot resolve any of them: linking every member
# of a cl.exe-built zstd 1.5.6 archive (`-Wl,--whole-archive`) with WinLibs
# gcc left exactly these, plus `fprintf`, which the UCRT headers inline over
# `__local_stdio_printf_options` (measured 2026-12-04). The CI failure that
# motivated this check (win-ci-bare-001, a vcpkg MSVC `zstd.lib`) reported
# the first four. `__chkstk` is matched as an exact name: MinGW's own stack
# probe is `___chkstk_ms`.
$script:MsvcRuntimeOnlySymbols = @(
  "__security_cookie", "__security_check_cookie", "__GSHandlerCheck", "__chkstk",
  "__isa_available", "__report_rangecheckfailure", "__local_stdio_printf_options"
)

function Read-UInt16LE {
  param([byte[]]$Bytes, [long]$Offset)
  return [int]$Bytes[$Offset] -bor ([int]$Bytes[$Offset + 1] -shl 8)
}

function Read-UInt32LE {
  param([byte[]]$Bytes, [long]$Offset)
  return [long]([BitConverter]::ToUInt32($Bytes, [int]$Offset))
}

function Get-CoffSymbolName {
  # A COFF symbol's 8-byte name field holds the name inline, NUL-padded, or
  # (first four bytes zero) an offset into the string table that follows the
  # symbol records (PE/COFF spec, "Symbol Name Representation").
  param([byte[]]$Bytes, [long]$Record, [long]$StringTable, [long]$End)
  if ([BitConverter]::ToUInt32($Bytes, [int]$Record) -eq 0) {
    $start = $StringTable + (Read-UInt32LE -Bytes $Bytes -Offset ($Record + 4))
    if ($start -ge $End) { throw "a symbol name points past the end of its object" }
    $stop = [Array]::IndexOf($Bytes, [byte]0, [int]$start, [int]($End - $start))
    if ($stop -lt 0) { $stop = $End }
    return [Text.Encoding]::ASCII.GetString($Bytes, [int]$start, [int]($stop - $start))
  }
  $length = 0
  while ($length -lt 8 -and $Bytes[$Record + $length] -ne 0) { $length++ }
  return [Text.Encoding]::ASCII.GetString($Bytes, [int]$Record, $length)
}

function Get-CoffObjectMsvcEvidence {
  <#
    .SYNOPSIS
      What in one archive member shows it needs the MSVC toolchain to link;
      `$null` when nothing does.

    .DESCRIPTION
      Reads the member's COFF symbol table (regular or /bigobj header). Two
      findings mark an object a MinGW gcc cannot link:

        * an `@comp.id` symbol -- the compiler-identification record cl.exe
          writes into every object it compiles (all 36 members of a cl-built
          zstd 1.5.6 archive carry it; none of the 33 members of the
          MinGW-built release archive does). A cl object is compiled against
          the MSVC runtime and the UCRT headers, which MinGW does not provide.
        * an undefined reference to a symbol in `$script:MsvcRuntimeOnlySymbols`,
          which is the link failure itself, whoever compiled the object.

      A member in the short import format is an import library entry: it
      links zstd's DLL, which nothing puts on a consumer's PATH. Any other
      anonymous object (a cl /GL link-time-code-generation object) is not
      COFF that GNU ld can read. Both are reported as evidence too.

      Format: Microsoft PE/COFF specification, sections "COFF File Header",
      "COFF Symbol Table", "Import Library Format" --
      https://learn.microsoft.com/en-us/windows/win32/debug/pe-format
  #>
  param([byte[]]$Bytes, [long]$Start, [long]$Length)

  $end = $Start + $Length
  if ($Length -lt 20) { return "is too short to be a COFF object" }

  $bigObj = $false
  if ((Read-UInt16LE -Bytes $Bytes -Offset $Start) -eq 0 -and
      (Read-UInt16LE -Bytes $Bytes -Offset ($Start + 2)) -eq 0xFFFF) {
    $version = Read-UInt16LE -Bytes $Bytes -Offset ($Start + 4)
    if ($version -eq 0) {
      return "is an import-library entry (it links zstd's DLL, not a static copy)"
    }
    # ANON_OBJECT_HEADER_BIGOBJ: version 2 and this class GUID.
    $bigObjClass = [Guid]"d1baa1c7-baee-4ba9-af20-faf66aa4dcb8"
    if ($version -ge 2 -and $Length -ge 56 -and
        ([Guid]::new([byte[]]$Bytes[($Start + 12)..($Start + 27)])) -eq $bigObjClass) {
      $bigObj = $true
    } else {
      return "is an MSVC anonymous object (e.g. cl /GL link-time code), which GNU ld cannot read"
    }
  }

  if ($bigObj) {
    $symbolTable = $Start + (Read-UInt32LE -Bytes $Bytes -Offset ($Start + 48))
    $symbolCount = Read-UInt32LE -Bytes $Bytes -Offset ($Start + 52)
    $recordSize = 20
  } else {
    $machine = Read-UInt16LE -Bytes $Bytes -Offset $Start
    if ($machine -notin @(0x8664, 0xAA64, 0x14C)) {
      return ("is not a COFF object (machine field 0x{0:X4})" -f $machine)
    }
    $symbolTable = $Start + (Read-UInt32LE -Bytes $Bytes -Offset ($Start + 8))
    $symbolCount = Read-UInt32LE -Bytes $Bytes -Offset ($Start + 12)
    $recordSize = 18
  }
  if ($symbolCount -eq 0) { return $null }
  $stringTable = $symbolTable + $symbolCount * $recordSize
  if ($symbolTable -lt $Start -or $stringTable -gt $end) {
    return "has a symbol table outside its own bytes"
  }

  $references = [Collections.Generic.List[string]]::new()
  $index = 0
  while ($index -lt $symbolCount) {
    $record = $symbolTable + $index * $recordSize
    if ($bigObj) {
      $section = [BitConverter]::ToInt32($Bytes, [int]($record + 12))
      $storageClass = $Bytes[$record + 18]
      $auxCount = $Bytes[$record + 19]
    } else {
      $section = [BitConverter]::ToInt16($Bytes, [int]($record + 12))
      $storageClass = $Bytes[$record + 16]
      $auxCount = $Bytes[$record + 17]
    }
    # Only absolute symbols (section -1, where @comp.id lives) and undefined
    # externals (section 0, storage class EXTERNAL) can be evidence, so only
    # their names are decoded.
    if ($section -eq -1 -or ($section -eq 0 -and $storageClass -eq 2)) {
      $name = Get-CoffSymbolName -Bytes $Bytes -Record $record -StringTable $stringTable -End $end
      if ($section -eq -1 -and $name -eq "@comp.id") {
        return "was compiled by MSVC cl.exe (it carries an @comp.id record)"
      }
      if ($section -eq 0 -and $name -in $script:MsvcRuntimeOnlySymbols -and
          -not $references.Contains($name)) {
        $references.Add($name)
      }
    }
    $index += 1 + $auxCount
  }
  if ($references.Count -gt 0) {
    return "references MSVC-runtime-only symbols MinGW cannot resolve: $($references -join ', ')"
  }
  return $null
}

function Get-MingwArchiveRefusal {
  <#
    .SYNOPSIS
      Why a MinGW gcc cannot link the static archive at $Path; `$null` when
      every member is an object it can link.

    .DESCRIPTION
      `.lib` and `.a` name the same container, an `ar` archive of COFF
      objects, whichever toolchain produced it; only the members tell an
      MSVC-built archive from a MinGW one (see Get-CoffObjectMsvcEvidence).
      The archive is walked member by member; the symbol-index members (`/`,
      `/SYM64/`, `/<ECSYMBOLS>/`) and the long-name table (`//`) are
      skipped, and the first member with evidence decides. A file that is
      not an `ar` archive, a thin archive and a truncated one are refused:
      none of them is something to export as a static library.
  #>
  param([Parameter(Mandatory = $true)][string]$Path)

  $bytes = [IO.File]::ReadAllBytes($Path)
  $magic = if ($bytes.Length -ge 8) { [Text.Encoding]::ASCII.GetString($bytes, 0, 8) } else { "" }
  if ($magic -eq "!<thin>`n") { return "is a thin archive, which holds no object code" }
  if ($magic -ne "!<arch>`n") { return "is not a static library (no ar archive signature)" }

  $longNames = $null
  $offset = 8
  while ($offset -lt $bytes.Length) {
    if ($offset + 60 -gt $bytes.Length) { return "is truncated (a member header runs past the end)" }
    if ($bytes[$offset + 58] -ne 0x60 -or $bytes[$offset + 59] -ne 0x0A) {
      return "has a malformed member header at offset $offset (no ``\n terminator)"
    }
    $rawName = [Text.Encoding]::ASCII.GetString($bytes, $offset, 16).TrimEnd()
    $sizeText = [Text.Encoding]::ASCII.GetString($bytes, $offset + 48, 10).Trim()
    $size = 0L
    if (-not [long]::TryParse($sizeText, [ref]$size) -or $size -lt 0) {
      return "has a malformed member header at offset $offset"
    }
    $data = $offset + 60
    if ($data + $size -gt $bytes.Length) { return "is truncated (member at offset $offset)" }

    $name = $rawName
    $objectStart = $data
    $objectLength = $size
    $isIndex = $rawName -in @("/", "/SYM64/", "/<ECSYMBOLS>/")
    if ($rawName -eq "//") {
      $longNames = [Text.Encoding]::ASCII.GetString($bytes, [int]$data, [int]$size)
      $isIndex = $true
    } elseif ($rawName -match '^/(\d+)$' -and $null -ne $longNames) {
      # A malformed offset is a refusal like any other, not an exception:
      # Resolve-ZstdBinding must still move on to its next candidate.
      $at = 0
      if (-not [int]::TryParse($Matches[1], [ref]$at) -or $at -ge $longNames.Length) {
        return "has a member at offset $offset whose long name lies outside the name table"
      }
      $stop = $longNames.IndexOfAny([char[]]@("`n", [char]0), $at)
      if ($stop -lt 0) { $stop = $longNames.Length }
      $name = $longNames.Substring($at, $stop - $at).TrimEnd('/')
    } elseif ($rawName -match '^#1/(\d+)$') {
      # BSD long name: the name is the first N bytes of the member's data.
      $nameLength = 0L
      if (-not [long]::TryParse($Matches[1], [ref]$nameLength) -or $nameLength -gt $size) {
        return "has a member at offset $offset whose name runs past its data"
      }
      $name = [Text.Encoding]::ASCII.GetString($bytes, [int]$data, [int]$nameLength).TrimEnd([char]0)
      $objectStart = $data + $nameLength
      $objectLength = $size - $nameLength
    } else {
      $name = $rawName.TrimEnd('/')
    }

    if (-not $isIndex) {
      $evidence = $null
      try {
        $evidence = Get-CoffObjectMsvcEvidence -Bytes $bytes -Start $objectStart -Length $objectLength
      } catch {
        $evidence = "is malformed ($($_.Exception.Message))"
      }
      if ($null -ne $evidence) { return "member '$name' $evidence" }
    }
    $offset = $data + $size + ($size % 2)
  }
  return $null
}

function Resolve-ZstdBinding {
  <#
    .SYNOPSIS
      Name the header directory and the static library a MinGW gcc build
      links zstd from, inside an install made by `Ensure-Zstd`.

    .DESCRIPTION
      codetracer-trace-format-nim's `zstd_bindings.nim` takes zstd on Windows
      only from `CT_ZSTD_INCLUDE_DIR` and `CT_ZSTD_LIBRARY_FILE`; it injects
      no host path of its own. `env.ps1` exports both from this result, so a
      consumer (ct-print, the recorders' writer) never has to know which arm
      of `Ensure-Zstd` produced the tree. The arms leave different layouts:

        * download    -- the facebook/zstd release zip:
                         `include\`, `static\libzstd_static.lib` (a MinGW-built
                         ar archive), and `dll\` (the DLL and its import
                         library, which this deliberately does not pick).
        * manual-copy -- a copy of `C:\zstd`, a library install with
                         `include\` and `lib\`; the archive's name depends on
                         who built it (`libzstd.a` from a MinGW CMake install,
                         or `zstd_static.lib` / `zstd.lib`).

      The consumers link with MinGW gcc, so a candidate is taken only when
      Get-MingwArchiveRefusal finds nothing in it a MinGW link cannot
      resolve. `lib\zstd.lib` in particular may be an MSVC build (a vcpkg
      static triplet names its archive so; on win-ci-bare-001 one failed
      ct-print's link on `__security_cookie` / `__GSHandlerCheck` /
      `__chkstk`) or zstd's own CMake MSVC import library.

      Returns `$null` when `$ZstdDir` is empty or absent, i.e. zstd was not
      provisioned. Throws when the directory exists but holds no `zstd.h` or
      no library a MinGW gcc can link, naming every candidate it rejected
      and why: exporting such a path would only move the failure to a link
      error in some later, unrelated build.
  #>
  param([AllowEmptyString()][string]$ZstdDir)

  if ([string]::IsNullOrWhiteSpace($ZstdDir) -or
      -not (Test-Path -LiteralPath $ZstdDir -PathType Container)) {
    return $null
  }

  $includeDir = Join-Path $ZstdDir "include"
  if (-not (Test-Path -LiteralPath (Join-Path $includeDir "zstd.h") -PathType Leaf)) {
    throw "zstd is installed at '$ZstdDir' but '$includeDir' holds no zstd.h; cannot export CT_ZSTD_INCLUDE_DIR."
  }

  # Ordered by layout: the download arm's archive first, then the names a
  # manual-copy `lib\` is known to use. The first one present that a MinGW
  # gcc can link wins.
  $candidates = @(
    (Join-Path $ZstdDir "static\libzstd_static.lib"),
    (Join-Path $ZstdDir "lib\libzstd.a"),
    (Join-Path $ZstdDir "lib\zstd_static.lib"),
    (Join-Path $ZstdDir "lib\zstd.lib")
  )
  $rejected = [Collections.Generic.List[string]]::new()
  foreach ($candidate in $candidates) {
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
      $refusal = Get-MingwArchiveRefusal -Path $candidate
      if ($null -eq $refusal) {
        return @{ IncludeDir = $includeDir; LibraryFile = $candidate }
      }
      $rejected.Add("'$candidate' $refusal")
    }
  }
  if ($rejected.Count -gt 0) {
    throw ("zstd is installed at '$ZstdDir' but has no static library a MinGW gcc can link; " +
           "cannot export CT_ZSTD_LIBRARY_FILE. Rejected: $($rejected -join '; ').")
  }
  throw ("zstd is installed at '$ZstdDir' but none of its known static library files exists " +
         "(looked for: $($candidates -join ', ')); cannot export CT_ZSTD_LIBRARY_FILE.")
}

function Get-ZstdInstallRefusal {
  # Why the zstd tree at $ZstdDir cannot serve a MinGW build (Resolve-ZstdBinding's
  # refusal), or `$null` when it can. Ensure-Zstd asks this of an existing
  # install before keeping it and of C:\zstd before adopting it.
  param([Parameter(Mandatory = $true)][string]$ZstdDir)
  try {
    if ($null -eq (Resolve-ZstdBinding -ZstdDir $ZstdDir)) { return "'$ZstdDir' does not exist" }
    return $null
  } catch {
    return $_.Exception.Message
  }
}

function Ensure-Zstd {
  param(
    [Parameter(Mandatory = $true)][string]$Root,
    [Parameter(Mandatory = $true)][string]$Arch,
    [Parameter(Mandatory = $true)][hashtable]$Toolchain,
    # The library install this adopts when it is usable. A parameter only so
    # the adoption decision can be exercised against a tree other than the
    # host's; env.ps1 always takes the default.
    [string]$ManualRoot = "C:\zstd"
  )

  $version = $Toolchain["ZSTD_VERSION"]
  $zstdArch = ConvertTo-ZstdFileArch -Arch $Arch
  $asset = "zstd-v$version-$zstdArch.zip"
  $zstdVersionRoot = Join-Path $Root "zstd/$version"
  $extractDir = Join-Path $zstdVersionRoot "zstd-v$version-$zstdArch"
  $zstdExe = Join-Path $extractDir "zstd.exe"
  $zstdIncludeDir = Join-Path $extractDir "include"
  $zstdLibDir = Join-Path $extractDir "lib"

  # Also check for a manually installed zstd at C:\zstd.
  $manualZstdRoot = $ManualRoot

  if (Test-Path -LiteralPath $zstdExe -PathType Leaf) {
    $currentVersion = ""
    try {
      $versionOutput = & $zstdExe --version 2>&1
      if ($versionOutput -match 'v([0-9]+\.[0-9]+\.[0-9]+)') {
        $currentVersion = $Matches[1]
      }
    } catch {}

    if ($currentVersion -eq $version) {
      # The version of zstd.exe says nothing about the library beside it.
      # win-ci-bare-001 kept an install whose lib\zstd.lib was an MSVC
      # build, adopted from C:\zstd, and every run accepted it here and then
      # failed ct-print's MinGW link. An install that cannot bind is
      # provisioned again below (it lives in the install root, so replacing
      # it touches nothing of the host's).
      $installRefusal = Get-ZstdInstallRefusal -ZstdDir $extractDir
      if ($null -eq $installRefusal) {
        Write-Host "zstd $version already installed at $extractDir"
        return
      }
      Write-Host "zstd $version at $extractDir cannot serve a MinGW build; provisioning it again. $installRefusal"
    }
  }

  # An install from the retired junction arm is a link to C:\zstd. Remove the
  # link itself before any arm below clears the version root, so that the
  # recursive delete has no way into the host's tree.
  $existing = Get-Item -LiteralPath $extractDir -Force -ErrorAction SilentlyContinue
  if ($null -ne $existing -and ($existing.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    Write-Host "Removing the link at $extractDir (its target is left alone)."
    [IO.Directory]::Delete($extractDir, $false)
  }

  # If there is a manual installation at C:\zstd with include/lib, adopt it.
  #
  # RELOCATABILITY: this arm used to JUNCTION `$extractDir` at `C:\zstd`. It is
  # a COPY now, for the same reason as the LLVM system arm -- a junction bakes
  # an absolute machine-global path into the tree, so the entry only works on
  # a host that has that exact directory. And as with LLVM, a provisioning run
  # that reports zero reparse points for ZSTD is reporting that the host had no
  # `C:\zstd`, i.e. that this branch was never taken -- a host-dependent
  # observation, not evidence that the branch is safe.
  #
  # Only a C:\zstd a MinGW gcc can link is adopted. A library install built
  # with MSVC (a vcpkg tree, say) is left where it is, read and never
  # modified, and the pinned release is downloaded instead.
  $adoptManual = (Test-Path -LiteralPath (Join-Path $manualZstdRoot "include") -PathType Container) -and
    (Test-Path -LiteralPath (Join-Path $manualZstdRoot "lib") -PathType Container)
  if ($adoptManual) {
    $manualRefusal = Get-ZstdInstallRefusal -ZstdDir $manualZstdRoot
    if ($null -ne $manualRefusal) {
      Write-Host "Not adopting the manual zstd install at '$manualZstdRoot'; downloading the zstd $version release instead. $manualRefusal"
      $adoptManual = $false
    }
  }
  if ($adoptManual) {
    $parentDir = Split-Path -Parent $zstdVersionRoot
    New-Item -ItemType Directory -Force -Path $parentDir | Out-Null
    Ensure-CleanDirectory -Path $zstdVersionRoot

    Write-Host "Copying manual zstd install from '$manualZstdRoot' into the install root; a junction there would not survive relocation."
    Copy-Item -LiteralPath $manualZstdRoot -Destination $extractDir -Recurse -Force

    # A C:\zstd adopted for its include/ and lib/ is a library install
    # (CMake/vcpkg layout), which keeps zstd.exe under bin\ or not at all.
    # Consumers look for it at the root: ensure-clingo.ps1 unpacks clingo's
    # .tar.zst with it, and on win-ci-bare-001 every run failed there with
    # "zstd.exe not found at ...\zstd-v1.5.6-win64\zstd.exe" while this arm
    # reported ZSTD ok. It also made the up-to-date check above miss, so each
    # run re-copied. Take bin\'s exe (with its DLLs), else the pinned release's.
    if (-not (Test-Path -LiteralPath $zstdExe -PathType Leaf)) {
      $binDir = Join-Path $extractDir "bin"
      if (Test-Path -LiteralPath (Join-Path $binDir "zstd.exe") -PathType Leaf) {
        Write-Host "The manual zstd install keeps zstd.exe under bin\; copying it (and its DLLs) to $extractDir."
        Get-ChildItem -LiteralPath $binDir -File |
          Where-Object { $_.Extension -in @(".exe", ".dll") } |
          Copy-Item -Destination $extractDir -Force
      } else {
        Write-Host "The manual zstd install has no zstd.exe; taking it from the pinned zstd $version release."
        $tempZip = Join-Path $env:TEMP $asset
        $tempDir = Join-Path $env:TEMP ("zstd-exe-" + [guid]::NewGuid().ToString("N"))
        Download-File -Url "https://github.com/facebook/zstd/releases/download/v$version/$asset" -OutFile $tempZip
        try {
          $expected = $Toolchain["ZSTD_WIN_X64_SHA256"]
          if ([string]::IsNullOrWhiteSpace($expected)) {
            throw "ZSTD_WIN_X64_SHA256 is not set in toolchain-versions.env; refusing to install an unverified zstd."
          }
          Assert-FileSha256 -Path $tempZip -Expected $expected
          Expand-Archive -Path $tempZip -DestinationPath $tempDir -Force
          $releaseExe = Get-ChildItem -LiteralPath $tempDir -Recurse -File -Filter "zstd.exe" | Select-Object -First 1
          if ($null -eq $releaseExe) {
            throw "The zstd $version release archive '$asset' contains no zstd.exe."
          }
          Copy-Item -LiteralPath $releaseExe.FullName -Destination $zstdExe -Force
        } finally {
          Remove-Item -LiteralPath $tempZip -Force -ErrorAction SilentlyContinue
          Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
      }
      if (-not (Test-Path -LiteralPath $zstdExe -PathType Leaf)) {
        throw "zstd $version (manual-copy from '$manualZstdRoot') left no zstd.exe at '$zstdExe'."
      }
    }
    $relative = Write-InstallPointer -Root $Root -Component "zstd" `
      -VersionRoot $zstdVersionRoot -InstallDir $extractDir -Metadata @{
        zstd_version = $version
        zstd_arch = $zstdArch
        install_arm = "manual-copy"
        manual_source = $manualZstdRoot
      }
    Write-Host "Installed zstd $version (manual-copy) at $extractDir (install-relative: $relative)"
    return
  }

  # Download from GitHub releases.
  #
  # Verify against the SHA256 pinned in toolchain-versions.env. zstd releases
  # do NOT ship a per-asset checksums sidecar under a predictable name (the
  # old `zstd-v<ver>-release-notes-checksums.txt` URL 404s), so this code used
  # to warn-and-proceed with NO verification. The release asset itself is
  # immutable (fixed tag), so its digest is stable and belongs in the pin file
  # alongside every other Windows toolchain SHA. Hard-fail on mismatch, and
  # refuse a missing pin before fetching anything.
  $expected = $Toolchain["ZSTD_WIN_X64_SHA256"]
  if ([string]::IsNullOrWhiteSpace($expected)) {
    throw "ZSTD_WIN_X64_SHA256 is not set in toolchain-versions.env; refusing to install an unverified zstd."
  }
  New-Item -ItemType Directory -Force -Path $zstdVersionRoot | Out-Null
  $baseUrl = "https://github.com/facebook/zstd/releases/download/v$version"
  $zipUrl = "$baseUrl/$asset"

  $tempZip = Join-Path $env:TEMP $asset
  Download-File -Url $zipUrl -OutFile $tempZip

  try {
    Assert-FileSha256 -Path $tempZip -Expected $expected

    Ensure-CleanDirectory -Path $zstdVersionRoot
    Expand-Archive -Path $tempZip -DestinationPath $zstdVersionRoot -Force
  } finally {
    Remove-Item -LiteralPath $tempZip -Force -ErrorAction SilentlyContinue
  }

  # The zstd zip may or may not contain the exe directly in the expected dir.
  if (-not (Test-Path -LiteralPath $extractDir -PathType Container)) {
    # Try to find the extracted directory.
    $candidates = Get-ChildItem -LiteralPath $zstdVersionRoot -Directory -ErrorAction SilentlyContinue
    if ($candidates.Count -eq 1) {
      Rename-Item -LiteralPath $candidates[0].FullName -NewName (Split-Path -Leaf $extractDir)
    }
  }

  # Verify that at least the include and lib directories exist.
  if (-not (Test-Path -LiteralPath $zstdIncludeDir -PathType Container) -and
      -not (Test-Path -LiteralPath $zstdLibDir -PathType Container)) {
    Write-Warning "zstd extraction completed at '$zstdVersionRoot' but include/lib directories were not found at expected location '$extractDir'."
  }

  $relative = Write-InstallPointer -Root $Root -Component "zstd" `
    -VersionRoot $zstdVersionRoot -InstallDir $extractDir -Metadata @{
      zstd_version = $version
      zstd_arch = $zstdArch
      install_arm = "download"
    }

  Write-Host "Installed zstd $version (download) to $extractDir (install-relative: $relative)"
}
