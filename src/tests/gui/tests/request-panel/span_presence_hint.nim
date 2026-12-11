## span_presence_hint.nim
##
## The request-panel suites' check of ``meta.dat`` bit 13, the optional
## span-stream presence hint (``FlagHasSpanStream``).  Eight suites read a
## recorded container and call it: the six per-language ViewModel tests
## (Python, Ruby, PHP, Elixir, JavaScript, native), the demo-recipe test and
## the cross-language conformance suite.
##
## ## What a suite may require of the bit
##
## Nothing about its value.  The span stream is found by the structural
## presence of ``spans.dat`` (``hasSpanStreamFiles``), and bit 13 is only a
## hint of it (trace-format ``internal-files.md`` §"Stream-presence flags are
## a hint, not a gate"): a writer that creates ``spans.dat`` lazily, after
## ``meta.dat`` is written, leaves it clear, and a writer that knows its
## stream when it writes ``meta.dat`` may set it.  A suite that requires the
## bit SET rejects every lazily written recording; one that requires it CLEAR
## rejects a writer that stamps the hint.  Both gate on the hint.
##
## What a suite CAN require is that the decoder reports the bit faithfully:
## ``readMetaDat``'s ``hasSpanStream`` must be exactly the bit the raw header
## stores.  ``spanHintFidelityError`` checks that.  It reads the flags word
## from the bytes at the offsets the format fixes for every ``meta.dat``
## version -- four magic bytes ``"CTMD"``, a ``u16`` version, then the
## ``u16`` flags word, little-endian -- and never through the decoder it is
## checking, which would agree with itself whatever it did.
##
## ## Why every call checks both values of the bit
##
## Every committed fixture records bit 13 clear.  Comparing the header as
## recorded could therefore never catch a decoder that drops the bit: it
## would compare clear with clear.  So ``spanHintFidelityError`` also decodes
## the same header with only bit 13 flipped and checks that one too.  The
## flip is a legal header: the bit is a known flag, it gates no ``meta.dat``
## body block, and no other byte changes.
##
## ``withSpanStreamHint`` applies the same flip to a whole container image,
## so a suite can show that a recording whose writer stamped the hint meets
## the same contract and decodes to the same spans as one whose writer did
## not (``request_span_conformance_test.nim``,
## ``request_span_presence_hint_is_not_a_gate``).
##
## It is deliberately NOT a ``*_test.nim`` file, so ``just test-vm-native`` /
## ``just test-vm-js`` do not try to run it as a suite.

import results
import codetracer_ctfs/container
import codetracer_trace_writer/meta_dat

const
  MetaDatMember* = "meta.dat"
    ## The container member that holds the metadata header.

  SpanStreamHintBit* = 13
    ## Bit 13 of the ``meta.dat`` flags word: ``FlagHasSpanStream``.

  RawMagic = [0x43'u8, 0x54, 0x4D, 0x44]
    ## ``"CTMD"``, the first four bytes of every ``meta.dat``.

  RawFlagsOffset = 6
    ## The flags word follows the magic (4 bytes) and the version (2 bytes).

  RawFlagsEnd = RawFlagsOffset + 2
    ## The shortest ``meta.dat`` whose flags word can be read at all.

  HintByte = RawFlagsOffset + SpanStreamHintBit div 8
    ## The flags word is little-endian, so bits 8..15 live in its second
    ## byte, ``meta.dat`` byte 7.

  HintMask = 1'u8 shl (SpanStreamHintBit mod 8)
    ## Bit 13 of the word is bit 5 of that byte.

proc stateName(hint: bool): string =
  if hint: "set" else: "clear"

proc rawSpanStreamHint*(metaDat: openArray[byte]): Result[bool, string] =
  ## Bit 13 of ``metaDat``'s flags word, read from the bytes themselves.
  ##
  ## Refuses only what has no flags word to read: fewer than eight bytes, or
  ## bytes that do not start with the ``meta.dat`` magic.  It does not judge
  ## the version or any other flag; ``readMetaDat`` does that, and the suites
  ## keep asserting that it accepts the header.
  if metaDat.len < RawFlagsEnd:
    return err("meta.dat is " & $metaDat.len & " bytes, too short to " &
      "hold its flags word (bytes " & $RawFlagsOffset & ".." &
      $(RawFlagsEnd - 1) & ")")
  for i, b in RawMagic:
    if metaDat[i] != b:
      return err("meta.dat does not start with the \"CTMD\" magic")
  ok((metaDat[HintByte] and HintMask) != 0)

proc setHint(bytes: var seq[byte]; at: int; hint: bool) =
  ## Set (``hint``) or clear bit 13 in the flags byte at ``bytes[at]``,
  ## leaving its other seven bits alone.
  if hint:
    bytes[at] = bytes[at] or HintMask
  else:
    bytes[at] = bytes[at] and not HintMask

proc spanHintFidelityError*(metaDat: openArray[byte];
                            decoded: MetaDatContents): string =
  ## ``""`` when ``readMetaDat`` reports bit 13 of ``metaDat`` exactly as it
  ## is stored, in both directions; otherwise every way it does not.
  ##
  ## ``decoded`` is what the calling suite got from ``readMetaDat(metaDat)``,
  ## so the decode checked first is the suite's own.  The same header with
  ## only bit 13 flipped is then decoded here: it must be accepted, because
  ## a hint is not a gate, and it must report the flipped value.
  let raw = rawSpanStreamHint(metaDat)
  if raw.isErr:
    return "cannot read bit " & $SpanStreamHintBit &
      " from the raw header: " & raw.error
  let stored = raw.get()
  var problems: seq[string] = @[]
  if decoded.hasSpanStream != stored:
    problems.add("the raw header has bit " & $SpanStreamHintBit & " " &
      stateName(stored) & " but readMetaDat reports hasSpanStream = " &
      $decoded.hasSpanStream)

  var flipped = @metaDat
  setHint(flipped, HintByte, not stored)
  let reread = readMetaDat(flipped)
  if reread.isErr:
    problems.add("readMetaDat refuses the same header with bit " &
      $SpanStreamHintBit & " " & stateName(not stored) &
      " (a hint must decode either way): " & reread.error)
  elif reread.get().hasSpanStream != not stored:
    problems.add("with bit " & $SpanStreamHintBit & " " &
      stateName(not stored) & " in the raw header, readMetaDat reports " &
      "hasSpanStream = " & $reread.get().hasSpanStream)

  for i, p in problems:
    if i > 0:
      result.add("; ")
    result.add(p)

proc withSpanStreamHint*(container: openArray[byte];
                         hint: bool): Result[seq[byte], string] =
  ## A copy of the container image ``container`` whose ``meta.dat`` has bit
  ## 13 set (``hint``) or clear.  Every other byte of the image is unchanged:
  ## the flags byte is patched where the container stores it, found through
  ## the container's own member mapping (``locateMember`` with the geometry
  ## its header declares), so no member moves and no other flag changes.
  let geometry = declaredGeometry(container)
  let runs = ? locateMember(container, MetaDatMember, geometry.blockSize,
    geometry.maxEntries)
  # The member's bytes are the concatenation of its runs; find the run that
  # holds member byte ``HintByte`` and that byte's place in the image.
  var memberOffset = 0
  for run in runs:
    if HintByte < memberOffset + run.len:
      let at = run.at + (HintByte - memberOffset)
      var patched = @container
      setHint(patched, at, hint)
      return ok(patched)
    memberOffset += run.len
  err(MetaDatMember & " is " & $memberOffset & " bytes, too short to hold " &
    "its flags word (bytes " & $RawFlagsOffset & ".." & $(RawFlagsEnd - 1) &
    ")")
