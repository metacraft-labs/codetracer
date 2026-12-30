#!/usr/bin/env python3
"""release-key-consistency-test.py -- every pin of the release key names one key.

The CodeTracer release key is pinned in several places:

  .github/release-signing/CodeTracer.pub.asc   the committed public key; the
                                               signing jobs and the publishers
                                               verify against it, and
                                               push-gpg-public-key serves it
  codetracer.yml, release.yml                  env RELEASE_KEY_FINGERPRINT
  release.yml                                  the fingerprint in the release notes
  install-on-distributions.sh                  RELEASE_KEY_FPR and its comment

A key rotation that misses one of them signs with one key and verifies, or
tells users to verify, with another. This suite reads the primary-key
fingerprint from the committed key itself (the OpenPGP v4 fingerprint: SHA-1
over 0x99, the two-byte length and the public-key packet) and fails if any pin
differs from it or is not a 40-digit fingerprint.

Negative controls: each pin changed in turn, and the key file replaced by
text that is not a public key, must each be named.
"""

import base64
import hashlib
import pathlib
import re
import sys

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
KEY = ".github/release-signing/CodeTracer.pub.asc"
CODETRACER = ".github/workflows/codetracer.yml"
RELEASE = ".github/workflows/release.yml"
INSTALL = "install-on-distributions.sh"
FPR = re.compile(r"^[0-9A-F]{40}$")
SPACED = r"((?:[0-9A-F]{4} ){9}[0-9A-F]{4})"


def key_fingerprint(text):
    """The v4 fingerprint of the first public-key packet of an armored key."""
    if "PRIVATE KEY" in text:
        raise ValueError("holds a private key block")
    m = re.search(r"-----BEGIN PGP PUBLIC KEY BLOCK-----\r?\n(.*?)-----END PGP PUBLIC KEY BLOCK-----", text, re.S)
    if not m:
        raise ValueError("is not an armored public key")
    body = [l for l in m.group(1).splitlines() if l and ":" not in l and not l.startswith("=")]
    data = base64.b64decode("".join(body))
    tag_byte = data[0]
    if not tag_byte & 0x80:
        raise ValueError("does not start with an OpenPGP packet")
    if tag_byte & 0x40:  # new-format header
        tag, i = tag_byte & 0x3F, 1
        o = data[i]
        if o < 192:
            length, i = o, i + 1
        elif o < 224:
            length, i = ((o - 192) << 8) + data[i + 1] + 192, i + 2
        elif o == 255:
            length, i = int.from_bytes(data[i + 1:i + 5], "big"), i + 5
        else:
            raise ValueError("uses a partial-length public-key packet")
    else:  # old-format header
        tag, lt, i = (tag_byte >> 2) & 0x0F, tag_byte & 0x03, 1
        if lt == 3:
            raise ValueError("uses an indeterminate-length packet")
        n = (1, 2, 4)[lt]
        length, i = int.from_bytes(data[i:i + n], "big"), i + n
    packet = data[i:i + length]
    if tag != 6 or len(packet) != length:
        raise ValueError("does not start with a public-key packet")
    if packet[0] != 4:
        raise ValueError("is a version %d key, not version 4" % packet[0])
    return hashlib.sha1(b"\x99" + length.to_bytes(2, "big") + packet).hexdigest().upper()


def pins(texts):
    """(where, value) for every pin of the release key."""
    out = []
    for f in (CODETRACER, RELEASE):
        env = (yaml.safe_load(texts[f]) or {}).get("env") or {}
        out.append(("%s env RELEASE_KEY_FINGERPRINT" % f, str(env.get("RELEASE_KEY_FINGERPRINT", ""))))
    notes = re.findall(r"CodeTracer release key\s*\n\s*\[\\?`" + SPACED + r"\\?`\]", texts[RELEASE])
    out.append(("%s release notes" % RELEASE, notes[0].replace(" ", "") if len(notes) == 1 else "<%d found>" % len(notes)))
    m = re.findall(r"^RELEASE_KEY_FPR='([^']*)'$", texts[INSTALL], re.M)
    out.append(("%s RELEASE_KEY_FPR" % INSTALL, m[0] if len(m) == 1 else "<%d found>" % len(m)))
    c = re.findall(r"CodeTracer release key\n#\s*" + SPACED, texts[INSTALL])
    out.append(("%s comment" % INSTALL, c[0].replace(" ", "") if len(c) == 1 else "<%d found>" % len(c)))
    return out


def check(texts):
    errs = []
    try:
        want = key_fingerprint(texts[KEY])
    except (ValueError, IndexError, base64.binascii.Error) as e:
        return ["%s %s" % (KEY, e)], None
    for where, got in pins(texts):
        if not FPR.match(got):
            errs.append("%s is %r, not a 40-digit fingerprint" % (where, got))
        elif got != want:
            errs.append("%s is %s, but %s holds %s" % (where, got, KEY, want))
    return errs, want


def main():
    texts = {f: (ROOT / f).read_text(encoding="utf-8") for f in (KEY, CODETRACER, RELEASE, INSTALL)}
    failures = 0
    errs, want = check(texts)
    for e in errs:
        print("  FAIL " + e)
    failures += len(errs)
    if not errs:
        print("  ok   the committed key is %s, and all %d pins name it" % (want, len(pins(texts))))
    if want:
        def flip(s, old):
            new = old[:-1] + ("0" if old[-1] != "0" else "1")
            return s.replace(old, new, 1)

        spaced = " ".join(want[i:i + 4] for i in range(0, 40, 4))
        controls = [
            (CODETRACER, lambda t: flip(t, want), CODETRACER + " env"),
            (RELEASE, lambda t: flip(t, want), RELEASE + " env"),
            (RELEASE, lambda t: flip(t, spaced), RELEASE + " release notes"),
            (INSTALL, lambda t: flip(t, want), INSTALL + " RELEASE_KEY_FPR"),
            (INSTALL, lambda t: flip(t, spaced), INSTALL + " comment"),
            (KEY, lambda t: "replace with the new release public key\n", KEY),
        ]
        for f, mutate, name in controls:
            m = dict(texts)
            m[f] = mutate(texts[f])
            named = [e for e in check(m)[0] if e.startswith(name)]
            if m[f] == texts[f] or not named:
                print("  FAIL negative control: a changed %s is not named" % name)
                failures += 1
            else:
                print("  ok   negative control: a changed %s is named" % name)
    print("release-key-consistency: %s" % ("ok" if not failures else "%d failure(s)" % failures))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
