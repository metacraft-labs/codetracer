## test_desktop_web3_monarch_lexers.nim — Regression suite verifying that
## CodeTracer's desktop SharedEditor Monarch definitions
## (`src/frontend/view_vocabulary/monarch_desktop_languages.json`) resolve and
## tokenize all 10 Web3/ZK languages (`.sol`, `.cairo`, `.move`, `.circom`,
## `.leo`, `.masm`, `.sw`, `.ak`, `.cdc`, `.tolk`) without perturbing the
## terminal's `LexerExtensions` or `GrammarExtensions`.

import std/[json, unittest]

import ../../viewmodel/syntax/[lexical, monarch, token_class]
import ../app/theme/editor_theme
import ../../view_vocabulary/editor_frame_view

const DesktopMonarchJson =
  staticRead("../../view_vocabulary/monarch_desktop_languages.json")

proc hasClass(runs: seq[TokenRun]; cls: TokenClass): bool =
  for r in runs:
    if r.class == cls:
      return true
  false

suite "desktop SharedEditor Monarch lexers for Web3/ZK languages":
  addMonarchDefinitions(DesktopMonarchJson)

  test "every Web3/ZK extension and language id resolves to its desktop LexerId":
    const Cases = [
      ("Vault.sol", "solidity", lxSolidity, "solidity"),
      ("vault.cairo", "cairo", lxCairo, "cairo"),
      ("coin.move", "move", lxMove, "move"),
      ("mixer.circom", "circom", lxCircom, "circom"),
      ("main.leo", "leo", lxLeo, "leo"),
      ("program.masm", "masm", lxMasm, "masm"),
      ("main.sw", "sway", lxSway, "sway"),
      ("escrow.ak", "aiken", lxAiken, "aiken"),
      ("token.cdc", "cadence", lxCadence, "cadence"),
      ("wallet.tolk", "tolk", lxTolk, "tolk"),
      ("index.php", "php", lxPhp, "php"),
      ("order.ex", "elixir", lxElixir, "elixir"),
      ("mix.exs", "exs", lxElixir, "elixir"),
    ]
    for (fileName, langId, expectedLexer, expectedMonarch) in Cases:
      check desktopLexerForLanguage("/src/" & fileName, "") == expectedLexer
      check desktopLexerForLanguage("/src/unknown", langId) == expectedLexer
      check editorLexerFor("/src/" & fileName, "") == expectedLexer
      check monacoLanguageOf(expectedLexer) == expectedMonarch
      check not monarchLanguage(expectedMonarch).isNil

  test "each Web3/ZK Monarch grammar tokenizes keywords, functions, numbers, and comments":
    const Samples = [
      (lxSolidity, "function transfer(address to, uint256 amt) public { return 42; } // ok"),
      (lxCairo, "fn compute_reward(stake: u128) -> felt252 { let x = 0xff; x } // ok"),
      (lxMove, "public fun mint(amount: u64): bool { let x = 10; true } // ok"),
      (lxCircom, "template Multiplier() { signal input a; a <== 123; } // ok"),
      (lxLeo, "transition transfer(amount: u64) -> u64 { return 10u64; } // ok"),
      (lxMasm, "export.compute push.42 u32add assert end # ok"),
      (lxSway, "fn deposit(amount: u64) -> bool { require(amount > 0); true } // ok"),
      (lxAiken, "pub fn validate(datum: Int) -> Bool { datum == 42 } // ok"),
      (lxCadence, "access(all) fun balance(): UFix64 { return 10.0 } // ok"),
      (lxTolk, "fun onInternalMessage(msgValue: coins) { val x = 0x10; return; } // ok"),
      (lxPhp, "<?php function total(int $n): int { return $n + 42; } // ok"),
      (lxElixir, "defmodule App do def calc(x), do: x + 42 end # ok"),
    ]
    for (lexer, line) in Samples:
      var ctx = initialContext(lexer)
      let runs = tokenRuns(lexer, line, ctx)
      checkpoint($lexer & ": " & $runs)
      check runs.len > 4
      check hasClass(runs, tcKeyword)
      check hasClass(runs, tcNumber)
      check hasClass(runs, tcComment)

  test "desktop Monarch definitions stay separate from TUI LexerExtensions":
    for ext in [".ak", ".cairo", ".cdc", ".circom", ".leo", ".masm", ".move", ".sw", ".tolk"]:
      check lexerForPath("sample" & ext) == lxNone
      check grammarForPath("sample" & ext) != giNone
    for ext in [".php", ".ex", ".exs"]:
      check lexerForPath("sample" & ext) == lxNone
    check parseJson(DesktopMonarchJson)["languages"].len == 13
