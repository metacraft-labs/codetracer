## log_scrubber.nim — a deterministic scrubber for text that leaves the machine
## or reaches an agent.
##
## `scrubText` replaces, in this order, each of the following with a typed
## placeholder, and leaves everything else byte for byte:
##
## ===================================  =====================================
## What                                 Placeholder
## ===================================  =====================================
## PEM private-key blocks               `<private-key>`
## the value of a credential-named key  `<secret>` (`password=…`, `"token": "…"`,
##                                      `api_key: …`; the key itself is kept)
## an `Authorization` scheme's value    `<token>` (`Bearer …`, `Basic …`)
## user:password in a URL               `<credentials>`
## known token shapes                   `<token>` (AWS access key ids, GitHub,
##                                      Slack and Stripe-style keys, JWTs)
## e-mail addresses                     `<email>`
## IBANs (ISO 13616 checksum valid)     `<iban>`
## card numbers (Luhn valid, 13–19)     `<card>`
## IPv6 and IPv4 addresses              `<ipv6>`, `<ipv4>`
## high-entropy strings                 `<high-entropy>`
## ===================================  =====================================
##
## It is code with tests, not a prompt: the same input always gives the same
## output (`log_scrubber_test.nim` has a positive and a near-miss case for each
## class). It is the scrubber Homeostate's HS-M17a specifies (credential and
## token patterns, e-mail addresses, IP addresses, card-number and IBAN shapes,
## and high-entropy strings, replaced by typed placeholders), built first for
## the desktop's diagnostic report, whose failure log excerpt passes it, and
## meant to be reused there rather than written twice.
##
## A check is a shape, so a scrubber errs on one side or the other. This one
## errs towards keeping what a log needs to be read: identifiers, paths,
## UUIDs, commit hashes, versions, times and `module::paths` are kept, and a
## number is a card only when its Luhn digit is right.

import std/[math, net, sequtils, strutils, tables]
import regex

const
  PrivateKeyPlaceholder* = "<private-key>"
  SecretPlaceholder* = "<secret>"
  TokenPlaceholder* = "<token>"
  CredentialsPlaceholder* = "<credentials>"
  EmailPlaceholder* = "<email>"
  IbanPlaceholder* = "<iban>"
  CardPlaceholder* = "<card>"
  Ipv6Placeholder* = "<ipv6>"
  Ipv4Placeholder* = "<ipv4>"
  HighEntropyPlaceholder* = "<high-entropy>"

let
  privateKeyBlock = re2(
    r"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----")
  # A key whose name says it holds a credential, then `=` or `:` (JSON's
  # `"key": "value"` too), then the value up to the next separator.
  credentialValue = re2(
    r"(?i)(\b[A-Za-z0-9_.-]*(?:password|passwd|pwd|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|client[_-]?secret|credentials?)[A-Za-z0-9_.-]*""?\s*[:=]\s*""?)([^\s""',;&<>]+)")
  authorizationValue = re2(
    r"(?i)\b(?:bearer|basic|digest)\s+([A-Za-z0-9._~+/=-]{8,})")
  urlUserinfo = re2(r"(?i)(\b[a-z][a-z0-9+.-]*://)[^/\s:@]+:[^/\s@]+@")
  knownTokens = re2(
    r"\b(?:AKIA[0-9A-Z]{16}|gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,}|xox[abprs]-[A-Za-z0-9-]{10,}|[sr]k_(?:live|test)_[A-Za-z0-9]{16,}|sk-[A-Za-z0-9_-]{20,}|eyJ[A-Za-z0-9_-]{5,}\.eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,})\b")
  email = re2(
    r"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}\b")
  ibanShape = re2(r"\b[A-Z]{2}[0-9]{2}(?: ?[A-Z0-9]){11,30}\b")
  cardShape = re2(r"\b[0-9](?:[ -]?[0-9]){12,18}\b")
  ipv4 = re2(
    r"\b(?:(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.){3}(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\b")

proc ibanChecksumValid*(candidate: string): bool =
  ## ISO 13616: move the first four characters to the end, read letters as
  ## 10..35, and the number is 1 modulo 97.
  let compact = candidate.replace(" ", "")
  if compact.len < 15 or compact.len > 34:
    return false
  let rearranged = compact[4 .. ^1] & compact[0 .. 3]
  var remainder = 0
  for c in rearranged:
    case c
    of '0' .. '9':
      remainder = (remainder * 10 + (ord(c) - ord('0'))) mod 97
    of 'A' .. 'Z':
      remainder = (remainder * 100 + (ord(c) - ord('A') + 10)) mod 97
    else:
      return false
  remainder == 1

proc luhnValid*(candidate: string): bool =
  var digits: seq[int]
  for c in candidate:
    if c in Digits:
      digits.add(ord(c) - ord('0'))
  if digits.len < 13 or digits.len > 19:
    return false
  var sum = 0
  for i in 0 ..< digits.len:
    var d = digits[digits.len - 1 - i]
    if i mod 2 == 1:
      d *= 2
      if d > 9: d -= 9
    sum += d
  sum mod 10 == 0

proc shannonEntropy*(s: string): float =
  ## Bits per character.
  if s.len == 0:
    return 0.0
  var counts = initCountTable[char]()
  for c in s:
    counts.inc(c)
  for _, n in counts:
    let p = n / s.len
    result -= p * log2(p)

const
  EntropyTokenChars = {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '+', '=', '_', '-'}
  MinEntropyTokenLen* = 20

type CharClass = enum ccLower, ccUpper, ccDigit, ccOther

proc classOf(c: char): CharClass =
  case c
  of 'a' .. 'z': ccLower
  of 'A' .. 'Z': ccUpper
  of '0' .. '9': ccDigit
  else: ccOther

proc isHighEntropy*(token: string): bool =
  ## A string at least 20 characters long that
  ##
  ## * mixes upper case, lower case and at least two digits — hex (commit
  ##   hashes, UUIDs) and Nix-style base32 have one letter case;
  ## * changes character class between at least half of its neighbouring
  ##   characters — an identifier such as `Utf8ToUtf16ConverterForWindows`
  ##   runs in words, a random string changes class about three times in five;
  ## * has at least 0.8 of the entropy a random string of its length can have.
  if token.len < MinEntropyTokenLen:
    return false
  var counts: array[CharClass, int]
  var transitions = 0
  for i, c in token:
    inc counts[classOf(c)]
    if i > 0 and classOf(c) != classOf(token[i - 1]):
      inc transitions
  if counts[ccLower] == 0 or counts[ccUpper] == 0 or counts[ccDigit] < 2:
    return false
  if transitions * 2 < token.len - 1:
    return false
  shannonEntropy(token) >= 0.8 * log2(float(min(token.len, 64)))

proc replaceChecked(text: string; pattern: Regex2; placeholder: string;
                    accept: proc (s: string): bool): string =
  result = newStringOfCap(text.len)
  var last = 0
  for m in findAll(text, pattern):
    let span = m.boundaries
    let found = text[span]
    if accept(found):
      result.add text[last ..< span.a]
      result.add placeholder
      last = span.b + 1
  result.add text[last .. ^1]

proc scrubAuthorization(text: string): string =
  ## `Bearer`, `Basic` or `Digest` followed by a credential: eight characters
  ## or more with a digit or one of `+/=._~-` in them, so that prose such as
  ## "basic authentication" is kept.
  result = newStringOfCap(text.len)
  var last = 0
  for m in findAll(text, authorizationValue):
    let value = m.group(0)
    let found = text[value]
    if found.anyIt(it in Digits + {'+', '/', '=', '.', '_', '~', '-'}):
      result.add text[last ..< value.a]
      result.add TokenPlaceholder
      last = value.b + 1
  result.add text[last .. ^1]

proc scrubIpv6(text: string): string =
  ## A run of hex digits, colons and dots with a word boundary on both sides,
  ## at least two colons and one hex digit, that `std/net` reads as an IPv6
  ## address. `std::fs`, `12:01:02` and a MAC address are none of these.
  const RunChars = HexDigits + {':', '.'}
  const WordChars = {'A' .. 'Z', 'a' .. 'z', '0' .. '9', '_'}
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    if text[i] in RunChars and (i == 0 or text[i - 1] notin WordChars + {':'}):
      var j = i
      while j < text.len and text[j] in RunChars:
        inc j
      var run = text[i ..< j]
      # A trailing '.' or ':' is punctuation, not part of the address.
      var stop = j
      while run.len > 0 and run[^1] in {'.'}:
        run.setLen(run.len - 1)
        dec stop
      let boundaryAfter = stop >= text.len or text[stop] notin WordChars
      if boundaryAfter and run.count(':') >= 2 and
          run.anyIt(it in HexDigits) and isIpAddress(run) and
          parseIpAddress(run).family == IpAddressFamily.IPv6:
        result.add Ipv6Placeholder
        i = stop
        continue
      result.add text[i ..< j]
      i = j
    else:
      result.add text[i]
      inc i

proc scrubHighEntropy(text: string): string =
  result = newStringOfCap(text.len)
  var i = 0
  while i < text.len:
    if text[i] in EntropyTokenChars:
      var j = i
      while j < text.len and text[j] in EntropyTokenChars:
        inc j
      let token = text[i ..< j]
      result.add(if isHighEntropy(token): HighEntropyPlaceholder else: token)
      i = j
    else:
      result.add text[i]
      inc i

proc scrubText*(text: string): string =
  ## `text` with every class in the module's table replaced by its
  ## placeholder.
  result = text.replace(privateKeyBlock, PrivateKeyPlaceholder)
  result = result.replace(credentialValue, "$1" & SecretPlaceholder)
  result = scrubAuthorization(result)
  result = result.replace(urlUserinfo, "$1" & CredentialsPlaceholder & "@")
  result = result.replace(knownTokens, TokenPlaceholder)
  result = result.replace(email, EmailPlaceholder)
  result = replaceChecked(result, ibanShape, IbanPlaceholder, ibanChecksumValid)
  result = replaceChecked(result, cardShape, CardPlaceholder, luhnValid)
  result = scrubIpv6(result)
  result = result.replace(ipv4, Ipv4Placeholder)
  result = scrubHighEntropy(result)

proc scrubLines*(lines: openArray[string]): seq[string] =
  ## Each line scrubbed on its own (a private-key block spans lines, so a
  ## caller holding a whole log should scrub the joined text instead).
  for line in lines:
    result.add scrubText(line)
