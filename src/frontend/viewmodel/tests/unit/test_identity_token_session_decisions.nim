## Identity token decisions (`token.nim`) and the session that holds them
## (`session.nim`): behaviours that a mutation of either module once got past
## without any suite noticing.
##
##   * a token whose `nbf` is still in the future is not in force, whether it
##     is decided directly or admitted by a session;
##   * a token whose `iat` equals its `exp` has no lifetime and is refused at
##     inspection, while one second of lifetime is accepted;
##   * the claims a product reads back name the issuer the token states;
##   * a session counts the token fetches it asks for, so a refresh that did
##     reach for a new token can be told from one that did not;
##   * a refresh refused with `invalid_grant` marks the session revoked
##     whichever error kind carried the refusal, an access-denied refusal does
##     too, and a refresh that cannot reach the network does not;
##   * a session checks tokens against the issuer it was built with, not
##     against a default.
##
## The tokens are assembled here from literal OIDC field names, and signed
## with a stand-in function that is not cryptography: it only has to change
## when any signed byte changes. It sits behind the session's own signature
## seam, so these cases run the path a product runs; the real RS256 primitive
## is exercised by its own suite.

import std/[base64, strutils, unittest]

import ../../platform/outcome
import ../../identity/session

const
  TestKeyId = "ct-identity-2026-08"
  Subject = "acct_01HQ8Z3K"
  Issuer = "https://login.metacraft-labs.com"
  OtherIssuer = "https://issuer.example.test"
  Aud = "codetracer-desktop"
  # A fixed instant, so no case reads a clock. 2026-08-31T00:00:00Z.
  T0 = 1_787_875_200'i64
  Hour = 3600'i64

proc b64u(s: string): string =
  encode(s).replace("+", "-").replace("/", "_").replace("=", "")

proc bytesOf(s: string): seq[byte] =
  result = newSeq[byte](s.len)
  for i, c in s:
    result[i] = byte(c)

proc fakeSign(message: seq[byte]): seq[byte] =
  ## A deterministic function of every message byte, standing in for RS256.
  result = newSeq[byte](32)
  var acc: uint32 = 0x9E37_79B9'u32
  for b in message:
    acc = (acc xor uint32(b)) * 16_777_619'u32
  for i in 0 ..< 32:
    acc = (acc xor uint32(i)) * 16_777_619'u32
    result[i] = byte((acc shr 13) and 0xFF'u32)

proc token(issuedAt = T0; expiresAt = T0 + Hour; notBefore = 0'i64;
           issuer = Issuer): string =
  ## header.payload.signature, with every claim written out here rather than
  ## produced by the parser under test.
  let header = "{\"alg\":\"RS256\",\"kid\":\"" & TestKeyId & "\",\"typ\":\"JWT\"}"
  var payload = "{\"sub\":\"" & Subject & "\",\"iss\":\"" & issuer &
    "\",\"aud\":\"" & Aud & "\",\"iat\":" & $issuedAt &
    ",\"exp\":" & $expiresAt
  if notBefore != 0:
    payload.add(",\"nbf\":" & $notBefore)
  payload.add("}")
  let input = b64u(header) & "." & b64u(payload)
  let sig = fakeSign(bytesOf(input))
  var sigText = newString(sig.len)
  for i, b in sig:
    sigText[i] = char(b)
  input & "." & b64u(sigText)

proc keys(): seq[JwkKey] =
  ## What the issuer publishes. `selectKey` refuses a key without both RSA
  ## halves, so they are present even though nothing here uses them.
  @[JwkKey(kid: TestKeyId, alg: "RS256", kty: "RSA", n: "AQAB", e: "AQAB")]

proc inspect(compact: string): TokenInspection =
  inspectJws(compact, keys(), Issuer, Aud)

type
  TransportLog = ref object
    ## What the session actually asked its transport for.
    tokenFetches: int
    signatureChecks: int

proc fakeTransport(log: TransportLog; renewal: string;
                   refusalKind: PlatformErrorKind;
                   refusalMessage: string): IdentityTransport =
  ## `fetchToken` answers with `renewal`, or, when `refusalKind` is not
  ## `pkNone`, fails with that kind and message. `verifySignature` accepts
  ## exactly what `fakeSign` produced under the published key id.
  IdentityTransport(
    fetchToken: proc(): auto =
      log.tokenFetches = log.tokenFetches + 1
      if refusalKind != pkNone:
        resolvedErr[string](refusalKind, refusalMessage)
      else:
        resolvedOk(renewal),
    fetchJwks: proc(): auto =
      resolvedOk(keys()),
    verifySignature: proc(keyId: string; message: seq[byte];
                          signature: seq[byte]): auto =
      log.signatureChecks = log.signatureChecks + 1
      resolvedOk(keyId == TestKeyId and signature == fakeSign(message)))

proc newSession(log: TransportLog; issuer = Issuer; renewal = "";
                refusalKind = pkNone; refusalMessage = ""): IdentitySession =
  newIdentitySession(fakeTransport(log, renewal, refusalKind, refusalMessage),
                     keys(), issuer, Aud)

proc awaitOutcome[T](future: PlatformFuture[PlatformOutcome[T]]
                    ): PlatformOutcome[T] =
  ## The `onComplete` + `drainPlatformCallbacks` shape every asynchronous
  ## ViewModel suite uses. A future that never settles aborts the case rather
  ## than leaving it to assert over a default-constructed value.
  var captured: PlatformOutcome[T]
  var settled = false
  proc onValue(value: PlatformOutcome[T]) =
    captured = value
    settled = true
  proc onFailure(message: string) =
    captured = failed[T](pkTransport, "the future failed", message)
    settled = true
  future.onComplete(onValue, onFailure)
  drainPlatformCallbacks()
  doAssert settled, "an identity future never settled"
  captured

suite "a token is decided within its own window":
  test "a token whose nbf is still ahead is not in force until then":
    # A token issued for the future is a verification failure, not a working
    # session that starts early.
    let i = inspect(token(notBefore = T0 + 600))
    require i.inspectionOk()
    let early = decideVerified(i.inspectionClaims(), T0)
    check early.kind() == dkMalformed
    check early.band() == ibNotYetValid
    check not early.identityIsInForce()
    check "not valid yet" in early.detail()

    # The same claims are in force from their nbf on, so the refusal above is
    # about the time and not about the token.
    check decideVerified(i.inspectionClaims(), T0 + 600).identityIsInForce()

  test "a session that admits a token before its nbf does not treat it as in force":
    let log = TransportLog()
    let s = newSession(log)
    let d = awaitOutcome(s.admit(token(notBefore = T0 + 600), T0))
    require d.isOk
    check d.value.kind() == dkMalformed
    check not d.value.identityIsInForce()
    check not s.decide(T0).identityIsInForce()

  test "a token whose iat equals its exp has no lifetime and is refused":
    let zero = inspect(token(issuedAt = T0, expiresAt = T0))
    check not zero.inspectionOk()
    check zero.inspectionKind() == dkMalformed
    check "lifetime" in zero.inspectionDetail()

    # One second of lifetime is a lifetime.
    check inspect(token(issuedAt = T0, expiresAt = T0 + 1)).inspectionOk()

  test "the claims read back name the issuer the token states":
    let i = inspect(token())
    require i.inspectionOk()
    check i.inspectionClaims().issuer() == Issuer

suite "an identity session":
  test "it counts the token fetches it asks for":
    # The count is what makes "this refresh made a call" observable from
    # outside; a counter that never moved would make every refresh look like
    # the one that needed nothing.
    let renewAt = T0 + Hour div 2
    let log = TransportLog()
    let s = newSession(log,
                       renewal = token(issuedAt = renewAt,
                                       expiresAt = renewAt + Hour))
    discard awaitOutcome(s.admit(token(), T0))
    check s.tokenFetches() == 0
    check awaitOutcome(s.refresh(renewAt)).isOk
    check log.tokenFetches == 1
    check s.tokenFetches() == 1

    # A fetch that failed was still asked for.
    let log2 = TransportLog()
    let s2 = newSession(log2, refusalKind = pkTransport,
                        refusalMessage = "no network")
    discard awaitOutcome(s2.admit(token(), T0))
    check awaitOutcome(s2.refresh(renewAt)).isErr
    check log2.tokenFetches == 1
    check s2.tokenFetches() == 1

  test "a refresh refused with invalid_grant revokes it, whatever kind carried the refusal":
    # RFC 6749 section 5.2 answers a refresh with a revoked grant as HTTP 400
    # with the error code `invalid_grant`, which a transport may report as an
    # invalid argument rather than as access denied. It is the same news.
    let renewAt = T0 + Hour div 2
    let log = TransportLog()
    let s = newSession(log, refusalKind = pkInvalidArgument,
                       refusalMessage = "invalid_grant")
    discard awaitOutcome(s.admit(token(), T0))
    check not s.isRevoked()
    check awaitOutcome(s.refresh(renewAt)).isErr
    check s.isRevoked()
    check s.decide(renewAt).kind() == dkRevoked

    # A refresh that cannot reach the network is not a revocation: the token
    # already held stays in force.
    let log2 = TransportLog()
    let s2 = newSession(log2, refusalKind = pkTransport,
                        refusalMessage = "no network")
    discard awaitOutcome(s2.admit(token(), T0))
    check awaitOutcome(s2.refresh(renewAt)).isErr
    check not s2.isRevoked()
    check s2.decide(renewAt).kind() == dkAccepted

  test "an access-denied refusal revokes it even without the error code":
    let renewAt = T0 + Hour div 2
    let log = TransportLog()
    let s = newSession(log, refusalKind = pkAccessDenied,
                       refusalMessage = "the issuer refused the refresh")
    discard awaitOutcome(s.admit(token(), T0))
    check not s.isRevoked()
    check awaitOutcome(s.refresh(renewAt)).isErr
    check s.isRevoked()
    check s.decide(renewAt).kind() == dkRevoked

  test "it checks tokens against the issuer it was built with":
    # The issuer is a constructor argument so that a session can be bound to
    # an issuer other than the default one.
    let log = TransportLog()
    let s = newSession(log, issuer = OtherIssuer)
    let d = awaitOutcome(s.admit(token(issuer = OtherIssuer), T0))
    require d.isOk
    check d.value.kind() == dkAccepted
    check d.value.claims().issuer() == OtherIssuer

    # To that session the default issuer's token is somebody else's, refused
    # locally before any signature check.
    let log2 = TransportLog()
    let s2 = newSession(log2, issuer = OtherIssuer)
    let d2 = awaitOutcome(s2.admit(token(), T0))
    require d2.isOk
    check d2.value.kind() == dkWrongIssuer
    check log2.signatureChecks == 0
