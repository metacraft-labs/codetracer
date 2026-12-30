## tls_peer_name.nim — THE NAME A TLS SERVER'S CERTIFICATE MUST CARRY, CHECKED
## BY OPENSSL DURING THE HANDSHAKE.
##
## A TLS client verifies that the server's certificate chains to a trusted CA
## and that it names the host the client meant. OpenSSL checks the name as
## part of verification: the expected name is set on the verification
## parameters before the handshake, so a certificate that does not carry it
## fails the handshake and no byte of a request is sent. The check is the
## same for every client, blocking or asynchronous.
##
## How a host is matched:
##   - a DNS name against the certificate's DNS names (the subject's common
##     name only when it has none); a wildcard matches one whole left-most
##     label (`*.example.com` matches `a.example.com`, not `example.com`,
##     `a.b.example.com`, and no partial label such as `f*.example.com`);
##   - an address literal (`127.0.0.1`, `::1`, also written `[::1]`) against
##     the certificate's IP address entries only, never against a DNS name or
##     the subject's common name;
##   - one trailing dot of a name (the DNS root, `example.com.`) is dropped
##     (a client that also checks the name itself, with the host as the URL
##     writes it, may still refuse such a URL);
##   - refused: a name the resolver could read as an address without it
##     being a full address literal (a numeric last label, such as `127.1` or
##     `0x7f.1`), an address with a trailing dot, a name that starts with a
##     dot, ends in two or has an empty label, and any character but
##     letters, digits, `-`, `_` and `.`.
##
## Two ways to use it:
##   - `hostBoundContext(host, caFile)`: a context that verifies peers against
##     the system's store (or the CA file) and accepts only a certificate for
##     `host`. One per host and CA file in each thread, kept for the
##     thread's life (at most `MaxBoundHosts`); it belongs to that thread.
##     Give it to a client that talks to that host only; a connection to any
##     other host with it fails its handshake. `contextForUrl(url, caFile)` is
##     the same for the host of an `https` URL. `bindPeerName(ctx, host)` binds
##     a context of the caller's own the same way.
##   - `expectPeerName(socket, host)`: the same check set on one connection
##     whose handshake has not run yet, made with a context that is not bound.
##
## A context is bound once: a context that carries a name (in any thread) is
## not bound again, and a connection made with it takes no other name.
##
## When OpenSSL lacks a function this needs, or refuses the name, no context
## or connection is handed out (`PeerNameError`, or `false`): the check is
## never left out.
##
## Built with `-d:ssl`. It imports no module of the program, so the file can
## be used by itself.

when defined(ssl) and not defined(js) and not defined(wasm32):
  import std/[asyncnet, atomics, net, openssl, strutils, tables, uri]

  type
    PeerNameError* = object of CatchableError
      ## No context or connection that checks the name could be made.

    X509VerifyParamPtr = pointer
    FnCtxParam = proc (ctx: SslCtx): X509VerifyParamPtr {.cdecl, gcsafe.}
    FnSslParam = proc (ssl: SslPtr): X509VerifyParamPtr {.cdecl, gcsafe.}
    FnCtxMode = proc (ctx: SslCtx): cint {.cdecl, gcsafe.}
    FnSslMode = proc (ssl: SslPtr): cint {.cdecl, gcsafe.}
    FnFlags = proc (param: X509VerifyParamPtr; flags: cuint) {.cdecl, gcsafe.}
    FnHost = proc (param: X509VerifyParamPtr; name: cstring; namelen: csize_t): cint {.cdecl, gcsafe.}
    FnIp = proc (param: X509VerifyParamPtr; ipasc: cstring): cint {.cdecl, gcsafe.}
    FnNewIndex = proc (classIndex: cint; argl: clong; argp, newFunc, dupFunc, freeFunc: pointer): cint {.cdecl, gcsafe.}

    Functions = object
      ctxParam: FnCtxParam
      sslParam: FnSslParam
      ctxMode: FnCtxMode
      sslMode: FnSslMode
      setFlags: FnFlags
      setHost: FnHost
      setIp: FnIp
      newIndex: FnNewIndex

  const
    SslVerifyPeer = 0x01.cint
    X509CheckFlagNoPartialWildcards = 0x4.cuint

  when compileOption("dynlibOverride", "ssl") or defined(noOpenSSLHacks):
    # With OpenSSL linked into the program.
    proc SSL_CTX_get0_param(ctx: SslCtx): X509VerifyParamPtr {.cdecl, dynlib: DLLSSLName, importc, gcsafe.}
    proc SSL_get0_param(ssl: SslPtr): X509VerifyParamPtr {.cdecl, dynlib: DLLSSLName, importc, gcsafe.}
    proc SSL_CTX_get_verify_mode(ctx: SslCtx): cint {.cdecl, dynlib: DLLSSLName, importc, gcsafe.}
    proc SSL_get_verify_mode(ssl: SslPtr): cint {.cdecl, dynlib: DLLSSLName, importc, gcsafe.}
    proc X509_VERIFY_PARAM_set_hostflags(param: X509VerifyParamPtr; flags: cuint) {.cdecl, dynlib: DLLUtilName, importc, gcsafe.}
    proc X509_VERIFY_PARAM_set1_host(param: X509VerifyParamPtr; name: cstring; namelen: csize_t): cint {.cdecl, dynlib: DLLUtilName, importc, gcsafe.}
    proc X509_VERIFY_PARAM_set1_ip_asc(param: X509VerifyParamPtr; ipasc: cstring): cint {.cdecl, dynlib: DLLUtilName, importc, gcsafe.}
    proc CRYPTO_get_ex_new_index(classIndex: cint; argl: clong; argp, newFunc, dupFunc, freeFunc: pointer): cint {.cdecl, dynlib: DLLUtilName, importc, gcsafe.}

    proc functions(): Functions =
      Functions(ctxParam: SSL_CTX_get0_param, sslParam: SSL_get0_param,
                ctxMode: SSL_CTX_get_verify_mode, sslMode: SSL_get_verify_mode,
                setFlags: X509_VERIFY_PARAM_set_hostflags,
                setHost: X509_VERIFY_PARAM_set1_host, setIp: X509_VERIFY_PARAM_set1_ip_asc,
                newIndex: CRYPTO_get_ex_new_index)
  else:
    import std/dynlib

    var loaded {.threadvar.}: bool
    var fns {.threadvar.}: Functions
    var program {.threadvar.}: LibHandle

    const tlsPeerNameDrop {.strdefine.} = ""
      ## Tests only: the name of one function to treat as missing.

    proc symbol(lib: LibHandle; name: string): pointer =
      ## `name` from `lib`, else from the program; nil when neither has it.
      if name == tlsPeerNameDrop:
        return nil
      if not lib.isNil:
        result = lib.symAddr(name)
      if result.isNil and not program.isNil:
        result = program.symAddr(name)

    proc functions(): Functions =
      ## The OpenSSL functions this module calls, from the program's OpenSSL
      ## libraries. A function OpenSSL lacks stays nil, and then nothing is bound.
      if not loaded:
        loaded = true
        program = loadLib()
        let ssl = loadLibPattern(DLLSSLName)
        let crypto = loadLibPattern(DLLUtilName)
        fns = Functions(
          ctxParam: cast[FnCtxParam](symbol(ssl, "SSL_CTX_get0_param")),
          sslParam: cast[FnSslParam](symbol(ssl, "SSL_get0_param")),
          ctxMode: cast[FnCtxMode](symbol(ssl, "SSL_CTX_get_verify_mode")),
          sslMode: cast[FnSslMode](symbol(ssl, "SSL_get_verify_mode")),
          setFlags: cast[FnFlags](symbol(crypto, "X509_VERIFY_PARAM_set_hostflags")),
          setHost: cast[FnHost](symbol(crypto, "X509_VERIFY_PARAM_set1_host")),
          setIp: cast[FnIp](symbol(crypto, "X509_VERIFY_PARAM_set1_ip_asc")),
          newIndex: cast[FnNewIndex](symbol(crypto, "CRYPTO_get_ex_new_index")))
      fns

  func peerName*(host: string): string =
    ## The name to match for `host` as a URL gives it: an IPv6 literal without
    ## its brackets, anything else as it is.
    if host.len >= 2 and host[0] == '[' and host[^1] == ']':
      host[1 .. ^2]
    else:
      host

  func readableAsAddress(name: string): bool =
    ## A name that is not an address literal but that a resolver may still
    ## read as an address: its last label is a number.
    var last = name
    let dot = last.rfind('.')
    if dot >= 0:
      last = last[dot + 1 .. ^1]
    last.len > 0 and (last.allCharsInSet(Digits) or last.toLowerAscii().startsWith("0x"))

  const HostNameChars = {'a'..'z', 'A'..'Z', '0'..'9', '-', '_', '.'}

  type CheckedName = tuple[name: string; ip: bool; problem: string]

  func checkedName(host: string): CheckedName =
    ## The name to match for `host`, whether it is an address, and why it is
    ## refused ("" when it is not). One trailing dot (the DNS root) is dropped
    ## from a name; an address takes none.
    var name = peerName(host)
    if name.len == 0:
      return (name, false, "no host name")
    if isIpAddress(name):
      return (name, true, "")
    if name.endsWith('.'):
      name.setLen(name.len - 1)
    if name.len == 0 or name.endsWith('.') or ".." in name:
      return (name, false, "not a host name")
    if name[0] == '.':
      return (name, false, "a name may not start with a dot")
    if not name.allCharsInSet(HostNameChars):
      return (name, false, "not a host name")
    if readableAsAddress(name):
      return (name, false, "not a full address literal")
    (name, false, "")

  proc setName(f: Functions; param: X509VerifyParamPtr; host: string): string =
    ## Sets `host` as the expected name on `param`. "" when set, else why not.
    let (name, ip, problem) = checkedName(host)
    if problem.len > 0:
      return problem
    if param.isNil:
      return "OpenSSL gave no verification parameters"
    if ip:
      if f.setIp.isNil:
        return "OpenSSL lacks X509_VERIFY_PARAM_set1_ip_asc"
      if f.setIp(param, name.cstring) != 1:
        return "OpenSSL refused the address " & name
    else:
      if f.setFlags.isNil or f.setHost.isNil:
        return "OpenSSL lacks X509_VERIFY_PARAM_set1_host"
      f.setFlags(param, X509CheckFlagNoPartialWildcards)
      if f.setHost(param, name.cstring, name.len.csize_t) != 1:
        return "OpenSSL refused the name " & name
    ""

  const MaxBoundHosts* = 256
    ## The most host-bound contexts (one per host and CA file) one thread
    ## keeps (see `hostBoundContext`).

  var bound {.threadvar.}: Table[(string, string), SslContext]
    # Kept for the thread's life and never freed: a client may hold its
    # context and open a new connection with it at any time, so no context is
    # dropped or freed while the thread runs.

  # A bound context carries a mark in its own extra-data slot, so the mark is
  # seen from every thread and as long as the context exists. One slot for the
  # process, from OpenSSL's allocator (0 here: none taken yet).
  const CryptoExIndexSslCtx = 1.cint
  var markSlot: Atomic[int]
  var markValue: int

  proc boundMarkSlot(f: Functions): int =
    ## The slot index, or -1 when OpenSSL gives none.
    let v = markSlot.load()
    if v != 0:
      return v - 1
    if f.newIndex.isNil:
      return -1
    let i = f.newIndex(CryptoExIndexSslCtx, 0, nil, nil, nil, nil)
    if i < 0:
      return -1
    var expected = 0
    if markSlot.compareExchange(expected, int(i) + 1):
      int(i)
    else:
      expected - 1  # another thread took one first: use that one

  proc isBound(f: Functions; ctx: SslCtx): int =
    ## 1 when `ctx` carries the mark, 0 when not, -1 when that cannot be told.
    let slot = boundMarkSlot(f)
    if slot < 0:
      return -1
    if SSL_CTX_get_ex_data(ctx, slot.cint).isNil: 0 else: 1

  proc bindPeerName*(ctx: SslContext; host: string) =
    ## Makes `ctx` accept only a certificate for `host`, on every connection
    ## made with it from now on. `ctx` must verify peers and carry no name
    ## yet: a context bound once (here or by `hostBoundContext`, in any
    ## thread) is refused. Bind it before it is shared. Raises
    ## `PeerNameError` when the name cannot be bound.
    let f = functions()
    var problem = ""
    if ctx.isNil or ctx.context.isNil:
      problem = "no TLS context"
    elif f.ctxParam.isNil or f.ctxMode.isNil:
      problem = "OpenSSL lacks SSL_CTX_get0_param"
    else:
      case isBound(f, ctx.context)
      of -1: problem = "OpenSSL lacks CRYPTO_get_ex_new_index"
      of 1: problem = "the TLS context is already bound to a host"
      else:
        if (f.ctxMode(ctx.context) and SslVerifyPeer) == 0:
          problem = "the TLS context does not verify peers"
        else:
          problem = setName(f, f.ctxParam(ctx.context), host)
          if problem.len == 0 and
             SSL_CTX_set_ex_data(ctx.context, boundMarkSlot(f).cint, addr markValue) != 1:
            problem = "OpenSSL could not mark the context bound"
    if problem.len > 0:
      raise newException(PeerNameError,
        "cannot check that a TLS server's certificate names " & host & ": " & problem)

  proc expectPeerName*(ssl: SslPtr; host: string): bool =
    ## Binds `host` on one connection whose handshake has not run yet. False
    ## when there is no connection, it does not verify its peer, its context
    ## is bound to a host already, or the name cannot be bound; the caller
    ## then closes the connection unused.
    let f = functions()
    if ssl.isNil or f.sslParam.isNil or f.sslMode.isNil:
      return false
    if (f.sslMode(ssl) and SslVerifyPeer) == 0:
      return false
    if isBound(f, SSL_get_SSL_CTX(ssl)) != 0:
      return false
    setName(f, f.sslParam(ssl), host).len == 0

  proc expectPeerName*(sock: AsyncSocket; host: string): bool =
    ## `expectPeerName` for an asynchronous TLS client socket whose handshake
    ## has not run yet.
    expectPeerName(sock.sslHandle, host)

  proc hostBoundContext*(host: string; caFile = ""): SslContext =
    ## A context that verifies peers (against `caFile` when one is named, else
    ## the system's store) and accepts only a certificate for `host`.
    ##
    ## The same one for the same host and CA file within a thread, kept (with
    ## the CA certificates it loaded) for the thread's life. So a CA file is
    ## read once per host in a thread: a change to the file on disk is seen
    ## only by a thread that has not used that host with it yet, or by a new
    ## process. A thread keeps at most `MaxBoundHosts` of them; a context for
    ## one more host and CA file is refused.
    ##
    ## The context belongs to the thread that made it: give it to clients of
    ## that thread only.
    ##
    ## Raises `PeerNameError` when the name cannot be bound or the thread has
    ## `MaxBoundHosts` already, `IOError` when the CA file (or, without one,
    ## the system's store) cannot be read, `SslError` when OpenSSL cannot make
    ## the context.
    let checked = checkedName(host)
    if checked.problem.len > 0:
      raise newException(PeerNameError, "cannot check that a TLS server's certificate names " &
        host & ": " & checked.problem)
    let key = (checked.name.toLowerAscii(), caFile)
    if bound.hasKey(key):
      return bound[key]
    if bound.len >= MaxBoundHosts:
      raise newException(PeerNameError, "cannot check that a TLS server's certificate names " &
        key[0] & ": this thread has contexts for " & $MaxBoundHosts & " hosts and CA files already")
    let ctx = newContext(verifyMode = CVerifyPeer, caFile = caFile)
    try:
      bindPeerName(ctx, key[0])
    except PeerNameError:
      ctx.destroyContext()  # held by nothing else yet: a refused name keeps no context
      raise
    bound[key] = ctx
    ctx

  proc contextForUrl*(url: string; caFile = ""): SslContext =
    ## `hostBoundContext` for the host of an `https` URL; nil for any other
    ## scheme, which makes no TLS connection.
    let u = parseUri(url)
    if u.scheme.toLowerAscii() != "https":
      return nil
    hostBoundContext(u.hostname, caFile)
