## An OIDC ID token: structure, key selection and claims — everything except
## the signature primitive.
##
## ## Why the primitive is not here
##
## RS256 is verified differently on each target and neither belongs in a
## parsing module. In the browser it is `crypto.subtle` with
## `RSASSA-PKCS1-v1_5`; on the desktop it is `ring`'s
## `RSA_PKCS1_2048_8192_SHA256`, which is already in
## `codetracer-native-backend`'s dependency graph through rustls. This module
## produces the three things such a primitive needs — the signing input, the
## signature bytes, and the selected key — and takes the verdict back.
##
## ## The refusals here are the security content
##
## A JWT parser's defaults are where tokens get forged, so each refusal below
## is deliberate rather than defensive:
##
## **`alg` comes from the ISSUER, never from the token.** A token naming its
## own algorithm is the classic forgery: `none` strips the signature check
## outright, and swapping RS256 for HS256 invites a verifier into treating the
## RSA *public* key as an HMAC secret — which the attacker also has. So
## `allowedAlgs` is passed in, sourced from the issuer's
## `id_token_signing_alg_values_supported`, and a header naming anything else
## is refused before a key is even looked up.
##
## **`kid` is required and must match.** Without it, key selection degenerates
## into "try every key", which turns a rotated-out key into an accepted one for
## as long as it remains published.
##
## **base64url, not base64 — and exactly one spelling of it.** They differ in
## two characters (`-_` against `+/`) and in padding. A decoder that accepts
## standard base64 for a JWT segment accepts tokens the issuer never produced.
## Refusing `+`, `/` and `=` is not enough, though: `std/base64` also skips
## spaces and line breaks between groups and drops the unused low bits of a
## final character, so several different strings decode to the same bytes.
## `decodeSegment` therefore accepts a segment only when it is in RFC 4648 §5's
## alphabet, unpadded (RFC 7515 §2), non-empty, and the canonical encoding of
## what it decodes to. `parseJwt` splits the token exactly as received, with
## nothing trimmed from its ends, so whitespace around the token is a character
## of its first or last segment and is refused there like any other.

import std/[base64, json, strutils]

const
  MaxCompactJwsLen* = 16 * 1024
    ## A bound BEFORE anything decodes. An ID token is a handful of claims; a
    ## conformant one from this issuer is under 2 KiB. Without a limit,
    ## `decodeSegment` and `parseJson` will happily work through a segment of
    ## any size, and this parser runs on every admission over input that
    ## arrives from an attacker's direction — an unbounded parser there is a
    ## denial-of-service surface no legitimate token needs.
    ##
    ## `token.nim` had this reasoning as `MaxPayloadLen` and it did not survive
    ## the move to a compact JWS, which is how a bound gets lost: the code it
    ## guarded was replaced and the guard was not part of the replacement.

  Base64UrlAlphabet* = {'A'..'Z', 'a'..'z', '0'..'9', '-', '_'}
    ## RFC 4648 §5 (https://www.rfc-editor.org/rfc/rfc4648#section-5), the
    ## only characters a compact JWS segment may contain: RFC 7515 §2
    ## (https://www.rfc-editor.org/rfc/rfc7515#section-2) defines its
    ## "Base64url Encoding" with every trailing `=` omitted and "without the
    ## inclusion of any line breaks, whitespace, or other additional
    ## characters".

type
  JwtError* = object of CatchableError
    ## Every failure here means the token is not usable. Raised rather than
    ## returned so a caller cannot forget to look.

  JwtParts* = object
    ## A compact JWS, split and decoded, with the signing input kept exactly as
    ## it appeared — the signature covers those bytes, so re-encoding the
    ## decoded halves would verify something subtly different.
    signingInput*: string   ## `header.payload`, ASCII, as received
    signature*: seq[byte]
    header*: JsonNode
    claims*: JsonNode
    alg*: string
    kid*: string

  JwkKey* = object
    kid*: string
    alg*: string
    kty*: string
    n*: string              ## base64url modulus, as the JWKS published it
    e*: string              ## base64url exponent
    raw*: JsonNode          ## the whole entry — WebCrypto imports it directly

func describeSegmentChar(c: char): string =
  ## A refused character, written so the sentence stays one printable line:
  ## quoted when it is printable ASCII, as its byte value otherwise.
  if c in {' '..'~'}: "'" & c & "'"
  else: "byte 0x" & toHex(ord(c), 2)

proc decodeSegment*(seg: string): string =
  ## Strict base64url: four refusals, then the decode. Each refusal names its
  ## own reason, because "does not decode" would send whoever reads it to the
  ## wrong one.
  ##
  ## 1. Empty. Every segment of a signed token encodes at least one byte, and
  ##    an empty signature is the unsigned `alg: none` shape.
  ## 2. A character outside `Base64UrlAlphabet`: standard base64's `+` and
  ##    `/`, padding, and the spaces and line breaks `std/base64` would skip.
  ## 3. A length that leaves one character over (`len mod 4 == 1`). Six bits
  ##    are not a byte, and `std/base64` drops such a character silently.
  ## 4. A spelling that is not canonical: a final character whose unused low
  ##    bits are not zero. `std/base64` discards those bits, so `YQ` and `YR`
  ##    both decode to `a`. Re-encoding the result and comparing it with the
  ##    input accepts only the spelling an encoder produces.
  ##
  ## The comparison in 4 would also refuse everything 2 and 3 refuse — an
  ## encoder emits neither a foreign character nor a dangling one — so those
  ## two are there for the sentence, and 4 is the backstop.
  if seg.len == 0:
    raise newException(JwtError,
      "an empty token segment. Every segment of a signed token encodes at " &
      "least one byte, and an empty signature is the unsigned 'none' shape")
  for i, c in seg:
    if c notin Base64UrlAlphabet:
      raise newException(JwtError,
        "the token segment has " & describeSegmentChar(c) & " at offset " &
        $i & ", which is not in the base64url alphabet (A-Z, a-z, 0-9, '-', " &
        "'_', unpadded). Standard base64, padding and whitespace are all " &
        "refused: a decoder that accepts them accepts tokens the issuer " &
        "never produced")
  if seg.len mod 4 == 1:
    raise newException(JwtError,
      "the token segment is not valid base64url: its " & $seg.len &
      " characters leave one dangling character, which encodes no whole byte")
  # `std/base64` documents the standard alphabet with padding, so the segment
  # is given to it in that form rather than relying on what else it accepts.
  var standard = seg.replace('-', '+').replace('_', '/')
  standard.add("=".repeat((4 - standard.len mod 4) mod 4))
  try:
    result = decode(standard)
  except CatchableError as e:
    raise newException(JwtError, "the token segment does not decode: " & e.msg)
  if encode(result, safe = true).strip(leading = false, chars = {'='}) != seg:
    raise newException(JwtError,
      "the token segment is not canonical base64url: its last character " &
      "carries bits that decoding discards, so it is one of several " &
      "spellings of the same bytes and not the one an encoder produces")

proc parseJwt*(compact: string; allowedAlgs: openArray[string]): JwtParts =
  ## Split and decode, and refuse anything whose header does not name an
  ## algorithm the ISSUER advertised. See the module header for why `alg` is
  ## not the token's to choose.
  if compact.len > MaxCompactJwsLen:
    raise newException(JwtError,
      "the token is " & $compact.len & " bytes and this client accepts at most " &
      $MaxCompactJwsLen & ". Refused before decoding: an unbounded parser on " &
      "every admission is a denial-of-service surface")
  # Split exactly as received, with nothing trimmed. The signing input is built
  # from these parts, so a trimmed token would still verify, and a string the
  # token endpoint never sent (the token wrapped in a space or a line break)
  # would be accepted as another spelling of it. Untrimmed, the whitespace is a
  # character of the first or last segment, and `decodeSegment` refuses it by
  # name.
  let parts = compact.split('.')
  if parts.len != 3:
    raise newException(JwtError,
      "a compact JWS has three dot-separated segments; this has " & $parts.len)

  result.signingInput = parts[0] & "." & parts[1]
  for b in decodeSegment(parts[2]): result.signature.add(byte(b))

  # `decodeSegment` raises `JwtError`, which must propagate with its own
  # sentence rather than be re-wrapped as "not JSON" — so it is done OUTSIDE
  # the guard below. A bare `except:` cannot re-raise selectively, and putting
  # the decode inside would report a base64url problem as a JSON one.
  let headerText = decodeSegment(parts[0])
  let claimsText = decodeSegment(parts[1])
  try:
    result.header = parseJson(headerText)
    result.claims = parseJson(claimsText)
  except:
    # THE BARE `except:` IS DELIBERATE, AND IT IS NOT STYLE. On the C backend
    # `parseJson` raises `JsonParsingError`, a `CatchableError`. On the JS
    # backend it defers to V8's `JSON.parse` (see `std/json`'s `when
    # defined(js)` branch and its `importjs: "JSON.parse(#)"`), which throws a
    # raw `SyntaxError` that NO Nim exception type matches — so
    # `except CatchableError` catches NOTHING there and the exception escapes
    # into the renderer.
    #
    # Measured on this checkout's Nim rather than argued: a `try/except
    # CatchableError` around `parseJson("{not json")` answers "caught" under
    # `nim c` and lets the exception ESCAPE under `nim js -d:nodejs`. The bare
    # form catches it on both.
    #
    # This module runs on both backends by design and parses input that
    # arrives over the network from an attacker's direction, so the narrow form
    # is a crash on the backend the renderer ships on. `token.nim:405` and
    # `device_grant.nim:176` already carry this comment's ancestor;
    # `identity-token-mutation.sh`'s M17 and G9 arms exist to keep it.
    raise newException(JwtError, "a token segment is not JSON")

  result.alg = result.header{"alg"}.getStr()
  result.kid = result.header{"kid"}.getStr()

  if result.alg.len == 0:
    raise newException(JwtError, "the token header names no algorithm")
  if result.alg notin allowedAlgs:
    raise newException(JwtError,
      "the token is signed with '" & result.alg & "' and the issuer advertises " &
      allowedAlgs.join(", ") & ". The algorithm is the issuer's to state, not " &
      "the token's to choose — 'none' removes the check entirely, and HS256 " &
      "invites verifying an RSA public key as an HMAC secret")
  if result.kid.len == 0:
    raise newException(JwtError,
      "the token header names no key id. Without one, selection becomes 'try " &
      "every key', which keeps a rotated-out key working while it is published")

proc parseJwks*(doc: string): seq[JwkKey] =
  ## The issuer's published keys. Entries that are not RSA signing keys are
  ## skipped rather than refused: a JWKS legitimately carries encryption keys
  ## and future algorithms, and a client that broke on them would break on the
  ## issuer adding something unrelated.
  var j: JsonNode
  try:
    j = parseJson(doc)
  except:
    # THE BARE `except:` IS DELIBERATE, AND IT IS NOT STYLE. On the C backend
    # `parseJson` raises `JsonParsingError`, a `CatchableError`. On the JS
    # backend it defers to V8's `JSON.parse` (see `std/json`'s `when
    # defined(js)` branch and its `importjs: "JSON.parse(#)"`), which throws a
    # raw `SyntaxError` that NO Nim exception type matches — so
    # `except CatchableError` catches NOTHING there and the exception escapes
    # into the renderer.
    #
    # Measured on this checkout's Nim rather than argued: a `try/except
    # CatchableError` around `parseJson("{not json")` answers "caught" under
    # `nim c` and lets the exception ESCAPE under `nim js -d:nodejs`. The bare
    # form catches it on both.
    #
    # This module runs on both backends by design and parses input that
    # arrives over the network from an attacker's direction, so the narrow form
    # is a crash on the backend the renderer ships on. `token.nim:405` and
    # `device_grant.nim:176` already carry this comment's ancestor;
    # `identity-token-mutation.sh`'s M17 and G9 arms exist to keep it.
    raise newException(JwtError, "the JWKS is not JSON")
  for k in j{"keys"}.getElems():
    if k{"kty"}.getStr() != "RSA": continue
    if k.hasKey("use") and k{"use"}.getStr() != "sig": continue
    result.add(JwkKey(
      kid: k{"kid"}.getStr(), alg: k{"alg"}.getStr(),
      kty: k{"kty"}.getStr(), n: k{"n"}.getStr(), e: k{"e"}.getStr(),
      raw: k))

proc selectKey*(keys: openArray[JwkKey]; kid, alg: string): JwkKey =
  ## Exactly the key the token names, or a refusal.
  for k in keys:
    if k.kid == kid:
      if k.alg.len > 0 and k.alg != alg:
        raise newException(JwtError,
          "key '" & kid & "' is published for " & k.alg & " and the token " &
          "claims " & alg)
      if k.n.len == 0 or k.e.len == 0:
        raise newException(JwtError,
          "key '" & kid & "' carries no RSA modulus or exponent")
      return k
  raise newException(JwtError,
    "the issuer publishes no key with id '" & kid & "'. A token naming an " &
    "unknown key is refused rather than tried against the others")

proc checkIssuerAndAudience*(claims: JsonNode; issuer, audience: string) =
  ## `iss`, `aud` and `azp`. **CLOCK-FREE, and that is the reason it is its own
  ## proc**: these are the checks a pure inspection can make, and `token.nim`'s
  ## inspection path takes no clock by construction. Bundling them with `exp`
  ## and `nbf` would either drag a clock in there or make expiry decided in two
  ## places that can disagree about the same instant.
  ##
  ## A verified signature only says the issuer produced this token — not that
  ## it was produced for this client.
  let iss = claims{"iss"}.getStr()
  if iss.strip(chars = {'/'}) != issuer.strip(chars = {'/'}):
    raise newException(JwtError,
      "the token was issued by '" & iss & "', not '" & issuer & "'")

  # `aud` is a string or an array of strings — both are legal, and a client
  # that handled only one would reject half of a conformant issuer's tokens.
  var audienceMatches = false
  let aud = claims{"aud"}
  if aud != nil:
    if aud.kind == JString: audienceMatches = aud.getStr() == audience
    elif aud.kind == JArray:
      for a in aud.getElems():
        if a.kind == JString and a.getStr() == audience: audienceMatches = true
  if not audienceMatches:
    raise newException(JwtError,
      "the token's audience is not '" & audience & "'. A token minted for " &
      "another client of the same issuer is a valid token and not ours")

  # OIDC Core §3.1.3.7 rule 4: when `aud` names more than one audience, `azp`
  # MUST be present and MUST be this client.
  #
  # WHY THE RULE EXISTS, because "ours is in the list" looks sufficient and is
  # not. A multi-audience token is one the issuer minted for a client to send
  # ON to another party — that other party is in the list too. Accepting it on
  # the strength of membership alone lets any co-audience replay a token at us
  # as though its holder had signed in here. `azp` is the issuer naming which
  # single client the token was actually FOR.
  if aud != nil and aud.kind == JArray and aud.getElems().len > 1:
    let azp = claims{"azp"}.getStr()
    if azp.len == 0:
      raise newException(JwtError,
        "the token names " & $aud.getElems().len & " audiences and no azp. " &
        "OIDC Core §3.1.3.7 requires one, because a multi-audience token is " &
        "meant to be passed on and every co-audience could otherwise replay " &
        "it here")
    if azp != audience:
      raise newException(JwtError,
        "the token's authorized party is '" & azp & "', not '" & audience &
        "'. It was minted for that client to use, and we are only a " &
        "co-audience")

proc checkValidityWindow*(claims: JsonNode; nowUnix: int64;
                          skewSeconds = 60'i64) =
  ## `exp` and `nbf`. The half that needs a clock, so it is separate — see
  ## `checkIssuerAndAudience`.
  let exp = claims{"exp"}.getBiggestInt(0)
  if exp == 0:
    raise newException(JwtError, "the token states no expiry")
  if nowUnix - skewSeconds >= exp:
    raise newException(JwtError, "the token expired at " & $exp)

  let nbf = claims{"nbf"}.getBiggestInt(0)
  if nbf != 0 and nowUnix + skewSeconds < nbf:
    raise newException(JwtError, "the token is not valid until " & $nbf)

proc checkClaims*(claims: JsonNode; issuer, audience: string; nowUnix: int64;
                  skewSeconds = 60'i64) =
  ## Both halves, for a caller that has a clock and wants one call. The split
  ## exists for `token.nim`'s pure inspection, not because anybody needs to skip
  ## a check: a caller that ran only one of these would have verified half a
  ## token.
  checkIssuerAndAudience(claims, issuer, audience)
  checkValidityWindow(claims, nowUnix, skewSeconds)
