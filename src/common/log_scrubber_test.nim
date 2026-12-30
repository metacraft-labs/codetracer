## log_scrubber_test.nim — every class the scrubber removes, with a near miss
## it must keep.
##
## Subject: `src/common/log_scrubber.nim`. Each suite is one class from the
## module's table. Its first case is a positive: a real-shaped value, and the
## exact line the scrubber must produce. The rest are near misses, a value
## that looks like that class and is not, which must come back byte for byte.
## A scrubber that replaced everything would pass the positives, and one that
## replaced nothing would pass the near misses, so each class needs both.

import std/unittest
import log_scrubber

template keeps(line: string) =
  check scrubText(line) == line

suite "secrets and tokens":
  test "a credential-named key keeps its name and loses its value":
    check scrubText("login password=hunter2 user=ada") ==
      "login password=<secret> user=ada"
    check scrubText("""{"api_key": "abc123", "n": 1}""") ==
      """{"api_key": "<secret>", "n": 1}"""
    check scrubText("CLIENT_SECRET: s3cr3t-value") ==
      "CLIENT_SECRET: <secret>"

  test "an Authorization scheme's credential is a token":
    check scrubText("Authorization: Bearer abc.def-123_456") ==
      "Authorization: Bearer <token>"
    check scrubText("auth Basic dXNlcjpwYXNz0w==") == "auth Basic <token>"

  test "a URL's user and password":
    check scrubText("cloning https://ada:pa55word@git.example.com/repo.git") ==
      "cloning https://<credentials>@git.example.com/repo.git"

  test "known token shapes":
    check scrubText("key AKIA" & "IOSFODNN7EXAMPLE in use") == "key <token> in use"
    check scrubText("gh ghp_" & "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8") ==
      "gh <token>"
    check scrubText("jwt eyJ" & "hbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.c2lnbmF0dXJl") ==
      "jwt <token>"
    check scrubText("stripe sk_" & "live_abcdefghijklmnopqrstuvwx") ==
      "stripe <token>"

  test "a private-key block, across lines":
    check scrubText("x\n-----BEGIN RSA PRIVATE " & "KEY-----\nMIIabc\n" &
                    "-----END RSA PRIVATE KEY-----\ny") == "x\n<private-key>\ny"

  test "near misses: the words alone, a public key, prose, a short id":
    keeps "password prompt shown; enter your token when asked"
    keeps "basic authentication failed for bearer of bad news"
    keeps "-----BEGIN PUBLIC KEY-----"
    keeps "https://example.com:8080/path?q=1"
    keeps "key AKIA1234 is too short"

suite "e-mail":
  test "an address":
    check scrubText("sent to jane.doe+ct@mail.example.org, ok") ==
      "sent to <email>, ok"

  test "near misses: no domain suffix, a version pin":
    keeps "ssh user@localhost"
    keeps "git@github"
    keeps "requires pkg@1.2.3"

suite "IP addresses":
  test "IPv4, with a port":
    check scrubText("connect 192.168.1.20:8080 failed") ==
      "connect <ipv4>:8080 failed"

  test "IPv6, bare and bracketed":
    check scrubText("from fe80::1ff:fe23:4567:890a now") == "from <ipv6> now"
    check scrubText("listen [2001:db8::1]:443") == "listen [<ipv6>]:443"
    check scrubText("loopback ::1.") == "loopback <ipv6>."

  test "near misses: a version, an octet out of range, a time, a path, a MAC":
    keeps "ct 1.2.3 built"
    keeps "bad 300.1.1.1 value"
    keeps "at 12:01:02.345 started"
    keeps "in backend_manager::replay_supervision::decide"
    keeps "use std::fs::read"
    keeps "nic aa:bb:cc:dd:ee:ff up"

suite "card numbers and IBANs":
  test "a Luhn-valid card number, grouped or not":
    check scrubText("card 4111 1111 1111 1111 declined") ==
      "card <card> declined"
    check scrubText("card 5500-0000-0000-0004") == "card <card>"

  test "an IBAN with a valid checksum":
    check scrubText("pay DE89370400440532013000 today") == "pay <iban> today"
    check scrubText("pay GB82 WEST 1234 5698 7654 32") == "pay <iban>"

  test "near misses: a wrong check digit, too few digits, a bad IBAN checksum":
    keeps "card 4111 1111 1111 1112 declined"
    keeps "pid 123456789012 exited"
    keeps "pay DE88370400440532013000 today"

suite "high-entropy strings":
  test "a random-looking string":
    check scrubText("session q7Rm2XvK9pL4tW8zN3bY6cH1dF5gJ0sA opened") ==
      "session <high-entropy> opened"

  test "near misses: a commit hash, a UUID, identifiers, a target triple":
    keeps "at 6223e2b72453195082fca6bc06ce88d2b9037917"
    keeps "recording 0193a7f2-6c1e-7d3b-9a4f-2b8c1d0e5f6a"
    keeps "Utf8ToUtf16ConverterForWindows and Base64EncodedValue2024Ab"
    keeps "x86_64-unknown-linux-gnu-gcc12"
    keeps "/nix/store/1rgjk64lfhp1dd0hmixcnfs6qibg7wsy-gnupg-2.4.9/bin/gpg"

suite "the scrubber as a whole":
  test "it is deterministic and leaves an ordinary log line alone":
    let line = "INF 2026-12-09 12:01:02.345+00:00 replay server restarted " &
      "attempt=2 exit=\"signal 11\" pid=4242"
    keeps line
    let secret = "password=hunter2 from 10.0.0.1"
    check scrubText(secret) == scrubText(secret)
    check scrubText(secret) == "password=<secret> from <ipv4>"

  test "a placeholder is never scrubbed again":
    let once = scrubText("token=abc user jane@example.com at 10.0.0.1")
    check scrubText(once) == once

  test "lines are scrubbed one by one":
    check scrubLines(["a 10.0.0.1", "b"]) == @["a <ipv4>", "b"]
