## Refusals in the ID-token parser (`jwt.nim`) and in the issuer's discovery
## document (`issuer.nim`) that a mutation of either module once got past
## without any suite noticing.
##
## Each case pairs a refusal with the nearest input that must still be
## accepted, so the refusal is shown to be about the one thing it names and not
## the work of a parser that rejects everything:
##
##   * a token segment one character longer than whole base64url is refused,
##     instead of being decoded with that character silently dropped — which
##     would let a string the issuer never produced read as one it did;
##   * a token with more than three dot-separated segments is refused,
##     instead of being read from its first three;
##   * a published key that carries only one of its RSA modulus and exponent
##     is refused when the token names it;
##   * expiry is inclusive: a token is refused at exactly its expiry plus the
##     allowed clock skew, and accepted one second earlier;
##   * a discovery document that is well-formed JSON but not an object is
##     refused with this module's own reason;
##   * a discovery document with no usable token endpoint is refused, because
##     renewal and the device grant's exchange would have nowhere to go.
##
## No network, no clock and no signature: every input is written out here,
## with its own base64url, rather than produced by the code under test.

import std/[base64, json, strutils, unittest]
import ../../identity/jwt
import ../../identity/issuer

const
  Issuer = "https://login.metacraft-labs.com"
  Aud = "codetracer-ide"
  Header = """{"alg":"RS256","kid":"key-1","typ":"JWT"}"""
  Claims = """{"iss":"https://login.metacraft-labs.com","aud":"codetracer-ide","sub":"u-1","exp":2000000000}"""
  Signature = "signature-bytes"
    ## Fifteen bytes, so its base64url is exactly twenty characters: a whole
    ## number of four-character groups, which is what lets one appended
    ## character make the segment impossible to decode.

  LiveDocument = """
{
  "issuer": "https://login.metacraft-labs.com",
  "authorization_endpoint": "https://login.metacraft-labs.com/oauth/v2/authorize",
  "token_endpoint": "https://login.metacraft-labs.com/oauth/v2/token",
  "device_authorization_endpoint": "https://login.metacraft-labs.com/oauth/v2/device_authorization",
  "jwks_uri": "https://login.metacraft-labs.com/oauth/v2/keys",
  "id_token_signing_alg_values_supported": ["RS256"],
  "grant_types_supported": [
    "authorization_code", "refresh_token",
    "urn:ietf:params:oauth:grant-type:device_code"
  ]
}
"""
    ## The shared issuer's discovery document, reduced to the fields
    ## `parseDiscovery` reads.

proc b64u(s: string): string =
  encode(s).replace('+', '-').replace('/', '_').strip(chars = {'='})

proc compactToken(): string =
  ## header.payload.signature, assembled here rather than by `jwt.nim`.
  b64u(Header) & "." & b64u(Claims) & "." & b64u(Signature)

proc withoutField(doc, field: string): string =
  ## The document minus the one line that carries `field`, so a "missing
  ## field" case differs from the accepted document in exactly that.
  for line in doc.splitLines():
    if ("\"" & field & "\"") notin line: result.add(line & "\n")

# Each helper below answers with the refusal's sentence, or "" when the input
# was accepted. They only BUILD the observation; every assertion is made in a
# test body. Anything other than the module's own exception propagates and
# fails the case.

proc segmentRefusal(segment: string): string =
  try:
    discard decodeSegment(segment)
  except JwtError as e:
    result = e.msg

proc parseRefusal(compact: string): string =
  try:
    discard parseJwt(compact, ["RS256"])
  except JwtError as e:
    result = e.msg

proc selectionRefusal(jwks: string): string =
  try:
    discard selectKey(parseJwks(jwks), "key-1", "RS256")
  except JwtError as e:
    result = e.msg

proc claimsRefusal(expiresAt, nowUnix: int64; skewSeconds: int64): string =
  let claims = parseJson("""{"iss":"""" & Issuer & """","aud":"""" & Aud &
                         """","sub":"u-1","exp":""" & $expiresAt & "}")
  try:
    checkClaims(claims, Issuer, Aud, nowUnix, skewSeconds)
  except JwtError as e:
    result = e.msg

proc discoveryRefusal(doc: string): string =
  try:
    discard parseDiscovery(doc)
  except DiscoveryError as e:
    result = e.msg

suite "a token segment is whole base64url or it is refused":
  test "one character past a whole segment is refused, not dropped":
    # base64url carries six bits per character, so a segment one character
    # past a whole number of four-character groups cannot describe any bytes.
    # Decoding it anyway, minus that character, reads a string the issuer
    # never produced as one it did.
    let whole = b64u(Signature)
    check whole.len mod 4 == 0
    check segmentRefusal(whole) == ""
    check "base64url" in segmentRefusal(whole & "A")

    # The same thing inside a token: one character appended to the signature
    # segment of a token that otherwise parses.
    check parseRefusal(compactToken()) == ""
    check "base64url" in parseRefusal(compactToken() & "A")

suite "a compact token has exactly three segments":
  test "segments beyond the third are refused, not ignored":
    # A compact JWS is header.payload.signature. Reading the first three
    # segments of a longer string would accept anything appended to a real
    # token, and five segments is the shape of an encrypted token, which this
    # client does not read.
    check parseRefusal(compactToken()) == ""
    check "three" in parseRefusal(compactToken() & "." & b64u("appended"))
    check "three" in parseRefusal(compactToken() & "." & b64u("fourth") & "." &
                                  b64u("fifth"))

suite "a published key needs both RSA halves":
  test "a key with no exponent, or no modulus, is refused when selected":
    # Either half alone is not a public key. Handing it on would leave the
    # signature check to fail later for a reason nobody can read.
    const
      BothHalves = """{"keys":[{"kty":"RSA","use":"sig","kid":"key-1","alg":"RS256","n":"modulus-1","e":"AQAB"}]}"""
      NoExponent = """{"keys":[{"kty":"RSA","use":"sig","kid":"key-1","alg":"RS256","n":"modulus-1"}]}"""
      NoModulus = """{"keys":[{"kty":"RSA","use":"sig","kid":"key-1","alg":"RS256","e":"AQAB"}]}"""
    check selectionRefusal(BothHalves) == ""
    check "modulus or exponent" in selectionRefusal(NoExponent)
    check "modulus or exponent" in selectionRefusal(NoModulus)

suite "expiry is inclusive, after the allowed clock skew":
  test "a token is refused at exactly its expiry plus the skew":
    # A token is not valid AT the second it expires. The skew moves that
    # second later by the allowance; it does not turn the boundary into one
    # more second of validity.
    const Exp = 1_000_000_000'i64
    check claimsRefusal(Exp, Exp + 59, skewSeconds = 60) == ""
    check "expired" in claimsRefusal(Exp, Exp + 60, skewSeconds = 60)

    # With no allowance the boundary is the expiry itself.
    check claimsRefusal(Exp, Exp - 1, skewSeconds = 0) == ""
    check "expired" in claimsRefusal(Exp, Exp, skewSeconds = 0)

suite "a discovery document is a JSON object":
  test "well-formed JSON that is not an object is refused with that reason":
    # These all parse as JSON, so the parse guard lets them through; what
    # stops them is the object check. Without it the field lookups would run
    # against an array or a number, and the caller would get the JSON
    # library's failure instead of a refusal it can name.
    check discoveryRefusal(LiveDocument) == ""
    for doc in ["[]", "[\"issuer\"]", "\"https://login.metacraft-labs.com\"",
                "42", "true", "null"]:
      checkpoint("document: " & doc)
      check "not a JSON object" in discoveryRefusal(doc)

suite "a discovery document names a token endpoint":
  test "a document with no token endpoint, or an empty one, is refused":
    # Renewal and the device grant both end at the token endpoint. A document
    # without a usable one would parse into a configuration that has nowhere
    # to send either.
    check discoveryRefusal(LiveDocument) == ""
    check "token_endpoint" in discoveryRefusal(
      LiveDocument.withoutField("token_endpoint"))
    check "token_endpoint" in discoveryRefusal(LiveDocument.replace(
      "\"https://login.metacraft-labs.com/oauth/v2/token\"", "\"\""))
