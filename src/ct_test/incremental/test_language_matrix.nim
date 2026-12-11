## The advisory language -> incremental-testing strategy table
## (`languageStrategy`).
##
## The engine never picks a backend from a language name: `detectBackend`
## reads the recorded trace and is the only authority. The table is the
## expectation a detected backend is checked against. A Rust test whose trace
## detected as source would have its dependencies hashed as source text instead
## of instruction bytes, risking a false skip or a needless re-run, and
## `backendIsExpected` is how a report notices. A wrong row hides such a
## mismatch, or reports one where there is none. This suite pins the documented
## table:
##
##   * interpreted languages (Python, Ruby, JavaScript, TypeScript, Lua, WASM)
##     expect the source backend, discover dependencies from the recording's
##     function and call records, and hash source text;
##   * native languages (C, C++, Rust, Go, Pascal, D, Fortran, Ada, Crystal,
##     Odin, V, Lean, Julia, Assembly) expect the native backend, discover
##     dependencies from the native calltrace, and hash compiled instruction
##     bytes;
##   * Nim, the one language recorded either way, expects BOTH backends and
##     leaves discovery and hashing to whichever the trace was detected as;
##   * names are trimmed and matched regardless of letter case, and the common
##     aliases (cpp, cxx, js, ecmascript, ts, webassembly, wat, golang, asm)
##     resolve to their canonical entry;
##   * an unknown or empty name is an error, never a guessed strategy;
##   * every language the table lists falls into exactly one of the three
##     groups, carries that group's backends, discovery and hash kinds, and
##     cites the evidence it was classified from.

import std/[unittest, strutils, algorithm]
import results

import language_matrix  # re-exports `backends`: TraceBackend and its values

const
  InterpretedLanguages = ["Python", "Ruby", "JavaScript", "TypeScript", "Lua",
                          "WASM"]
  NativeLanguages = ["C", "C++", "Rust", "Go", "Pascal", "D", "Fortran", "Ada",
                     "Crystal", "Odin", "V", "Lean", "Julia", "Assembly"]
  DualLanguages = ["Nim"]

suite "languageStrategy: the three groups":

  test "interpreted languages expect the source backend and hash source text":
    for lang in InterpretedLanguages:
      checkpoint("language: " & lang)
      let res = languageStrategy(lang)
      require res.isOk
      let s = res.value
      check s.mechanism == lmSourceInterpreted
      check s.expectedBackends == @[tbSourceInterpreted]
      check s.discovery == ddCanonicalFunctionCall
      check s.shallowHash == shSourceText

  test "native languages expect the native backend and hash instruction bytes":
    for lang in NativeLanguages:
      checkpoint("language: " & lang)
      let res = languageStrategy(lang)
      require res.isOk
      let s = res.value
      check s.mechanism == lmNativeDwarf
      check s.expectedBackends == @[tbNativeDwarf]
      check s.discovery == ddNativeCalltrace
      check s.shallowHash == shInstructionBytes

  test "Nim expects both backends and leaves discovery and hashing to the trace":
    let res = languageStrategy("Nim")
    require res.isOk
    let s = res.value
    check s.mechanism == lmDual
    check s.expectedBackends.len == 2
    check tbSourceInterpreted in s.expectedBackends
    check tbNativeDwarf in s.expectedBackends
    check s.discovery == ddPerTrace
    check s.shallowHash == shPerTrace

  test "every listed language falls into exactly one group, with that group's fields":
    let listed = supportedLanguages()
    check listed.len > 0
    for key in listed:
      checkpoint("language: " & key)
      let res = languageStrategy(key)
      require res.isOk
      let s = res.value
      check s.language.toLowerAscii() == key
      check s.matrixCitation.len > 0
      check (s.mechanism == lmDual) == (key == "nim")
      case s.mechanism
      of lmSourceInterpreted:
        check s.expectedBackends == @[tbSourceInterpreted]
        check s.discovery == ddCanonicalFunctionCall
        check s.shallowHash == shSourceText
      of lmNativeDwarf:
        check s.expectedBackends == @[tbNativeDwarf]
        check s.discovery == ddNativeCalltrace
        check s.shallowHash == shInstructionBytes
      of lmDual:
        check s.expectedBackends.len == 2
        check tbSourceInterpreted in s.expectedBackends
        check tbNativeDwarf in s.expectedBackends
        check s.discovery == ddPerTrace
        check s.shallowHash == shPerTrace

  test "supportedLanguages lists every documented language, lowercased and sorted":
    let listed = supportedLanguages()
    check listed == sorted(listed)
    for key in listed:
      check key == key.toLowerAscii()
    for group in [@InterpretedLanguages, @NativeLanguages, @DualLanguages]:
      for lang in group:
        check lang.toLowerAscii() in listed

suite "languageStrategy: backendIsExpected":

  test "a single-backend language accepts its backend and rejects the other":
    for lang in InterpretedLanguages:
      checkpoint("language: " & lang)
      let res = languageStrategy(lang)
      require res.isOk
      check res.value.backendIsExpected(tbSourceInterpreted)
      check not res.value.backendIsExpected(tbNativeDwarf)
    for lang in NativeLanguages:
      checkpoint("language: " & lang)
      let res = languageStrategy(lang)
      require res.isOk
      check res.value.backendIsExpected(tbNativeDwarf)
      check not res.value.backendIsExpected(tbSourceInterpreted)

  test "Nim accepts a trace detected through either backend":
    let res = languageStrategy("Nim")
    require res.isOk
    check res.value.backendIsExpected(tbSourceInterpreted)
    check res.value.backendIsExpected(tbNativeDwarf)

suite "languageStrategy: looking a name up":

  test "aliases, letter case and surrounding whitespace resolve to the canonical entry":
    for (name, canonical) in [
        ("c++", "C++"), ("cpp", "C++"), ("cxx", "C++"), ("CPP", "C++"),
        ("js", "JavaScript"), ("ecmascript", "JavaScript"),
        ("JS", "JavaScript"),
        ("ts", "TypeScript"), ("typescript", "TypeScript"),
        ("webassembly", "WASM"), ("wat", "WASM"), ("WebAssembly", "WASM"),
        ("golang", "Go"), ("GoLang", "Go"), (" golang ", "Go"),
        ("asm", "Assembly"), ("ASM", "Assembly"),
        ("python", "Python"), ("  RUST  ", "Rust"), ("\tnim\n", "Nim")]:
      checkpoint(name.escape & " should resolve as " & canonical & " does")
      let direct = languageStrategy(canonical)
      require direct.isOk
      let aliased = languageStrategy(name)
      require aliased.isOk
      check aliased.value.language == direct.value.language
      check aliased.value.mechanism == direct.value.mechanism

  test "an unknown or empty language name is an error, never a guessed strategy":
    for name in ["", "   ", "\t\n", "cobol", "klingon", "pyth0n",
                 "no such language"]:
      checkpoint("language name: " & name.escape)
      check languageStrategy(name).isErr
