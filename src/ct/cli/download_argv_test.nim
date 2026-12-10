## download_argv_test.nim
##
## How `ct download` reads its command line: ONE link (or key), with the
## options that steer the download written before it.
##
## * Option parsing stops after the link. A word after the link that looks
##   like an option — `--base-url=…`, `--token=…`, a root option such as
##   `--tmp-env-file=…` — is refused with a message, never applied. The text
##   handed to `ct download` is often pasted, and a pasted line can carry
##   more than the link; reading the rest as options would change how the
##   download runs (its server, its account, the files `ct` loads first).
## * `--` ends option parsing: the one word after it is the link, even when it
##   starts with dashes, and no option is read from it.
## * `--url=<link>` names the link as one option value. It is how the desktop
##   app passes the download box's text, so the text is one value whatever it
##   contains.
## * Options written before the link keep working (the control).
##
## The suite parses through the production declaration, `CodetracerConf`,
## with the same `load` call `ct` makes; no mocks.
##
## Lane: `ct-cli-units` (discovered by `src/ct/**/*_test.nim`).

import
  std/[options, strutils, unittest],
  confutils/defs,
  ../codetracerconf

const
  Link = "https://ide.codetracer.com/acme/0194a000-1111-7abc-8def-000000000001/download"
  OtherBase = "https://other.example.test"

proc parseCt(args: openArray[string]): CodetracerConf =
  ## Parse `ct <args>` exactly as `ct` does, but raise a `ConfigurationError`
  ## instead of quitting, so a refusal is a test failure rather than the end
  ## of the test process.
  CodetracerConf.load(
    cmdLine = @args,
    printUsage = false,
    quitOnFailure = false)

proc refusalOf(args: openArray[string]): ref ConfigurationError =
  ## The error `ct <args>` is refused with, or nil when it parses.
  try:
    discard parseCt(args)
  except ConfigurationError as e:
    return e
  nil

proc describeParse(args: openArray[string]): string =
  ## What `ct <args>` became, for a failure message.
  try:
    let conf = parseCt(args)
    "parsed: link=" & conf.traceDownloadUrl & " base-url=" &
      $conf.downloadBaseUrl & " token=" & $conf.downloadToken &
      " tmp-env-files=" & $conf.tmpEnvFiles
  except ConfigurationError as e:
    "refused: " & e.msg

suite "ct download: options are written before the link":
  test "options before the link are read (control)":
    let conf = parseCt(["download", "--base-url=" & OtherBase,
      "--token=t0", "--password-stdin", Link])
    check conf.cmd == StartUpCommand.download
    check conf.traceDownloadUrl == Link
    check conf.downloadBaseUrl == some(OtherBase)
    check conf.downloadToken == some("t0")
    check conf.downloadPasswordStdin

  test "a bare link parses (control)":
    let conf = parseCt(["download", Link])
    check conf.traceDownloadUrl == Link
    check conf.downloadBaseUrl.isNone
    check conf.downloadToken.isNone
    check conf.tmpEnvFiles.len == 0

  test "--base-url after the link is refused":
    let args = ["download", Link, "--base-url=" & OtherBase]
    checkpoint describeParse(args)
    let refusal = refusalOf(args)
    check refusal != nil
    if refusal != nil:
      check "--base-url" in refusal.msg
      check "before the link" in refusal.msg

  test "--tmp-env-file after the link is refused":
    let args = ["download", Link, "--tmp-env-file=/tmp/ct-download-argv-x"]
    checkpoint describeParse(args)
    check refusalOf(args) != nil

  test "--tmp-env0-file, --env-file and --cwd after the link are refused":
    for option in ["--tmp-env0-file=/tmp/ct-download-argv-y",
                   "--env-file=/tmp/ct-download-argv-z", "--cwd=/"]:
      let args = ["download", Link, option]
      checkpoint describeParse(args)
      check refusalOf(args) != nil

  test "--token after the link is refused":
    let args = ["download", Link, "--token=t1"]
    checkpoint describeParse(args)
    check refusalOf(args) != nil

  test "an option between two words of pasted text is refused":
    # The shape a pasted line takes when text after the link is split on
    # spaces: the link, an option, another word.
    let args = ["download", Link, "--base-url", OtherBase]
    checkpoint describeParse(args)
    check refusalOf(args) != nil

suite "ct download: `--` ends option parsing":
  test "the word after `--` is the link":
    let args = ["download", "--", Link]
    checkpoint describeParse(args)
    let conf = parseCt(args)
    check conf.traceDownloadUrl == Link

  test "a word after `--` that looks like an option is the link, not an option":
    let args = ["download", "--", "--base-url=" & OtherBase]
    checkpoint describeParse(args)
    let conf = parseCt(args)
    check conf.traceDownloadUrl == "--base-url=" & OtherBase
    check conf.downloadBaseUrl.isNone

  test "options before `--` still apply":
    let args = ["download", "--token=t2", "--", Link]
    checkpoint describeParse(args)
    let conf = parseCt(args)
    check conf.traceDownloadUrl == Link
    check conf.downloadToken == some("t2")

  test "a second word after `--` is refused":
    let args = ["download", "--", Link, "--base-url=" & OtherBase]
    checkpoint describeParse(args)
    check refusalOf(args) != nil

  test "a link before `--` and another after it is refused":
    let args = ["download", Link, "--", Link]
    checkpoint describeParse(args)
    check refusalOf(args) != nil

suite "ct download: --url names the link as one value":
  test "--url=<link> is the link":
    let args = ["download", "--url=" & Link]
    checkpoint describeParse(args)
    let conf = parseCt(args)
    check conf.traceDownloadUrl == Link
    check conf.downloadBaseUrl.isNone

  test "--url keeps a value with spaces and dashes as one value":
    let pasted = Link & " --base-url=" & OtherBase
    let args = ["download", "--url=" & pasted]
    checkpoint describeParse(args)
    let conf = parseCt(args)
    check conf.traceDownloadUrl == pasted
    check conf.downloadBaseUrl.isNone

  test "--url and a link word together are refused":
    check refusalOf(["download", "--url=" & Link, Link]) != nil

  test "no link at all is refused with the same words as before":
    let refusal = refusalOf(["download"])
    check refusal != nil
    if refusal != nil:
      check "traceDownloadUrl" in refusal.msg
