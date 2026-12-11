import std/[jsffi, asyncjs]

# Lightweight Nim bindings for @agentclientprotocol/sdk (To be used as part of the main index process)

# Where the SDK comes from: CodeTracer's own install, never the working folder.
#
# The package is resolved the way Node resolves a dependency of THIS file
# (https://nodejs.org/api/modules.html#all-together): the `node_modules`
# folders from the directory this file was loaded from upwards (`__dirname`),
# then the module search path the launchers set to the install's
# `node_modules` (`NODE_PATH`: `ct/launch/electron.nim`, `ct/trace/host.nim`),
# then Node's global folders. `require.resolve` with `paths` searches exactly
# that list, and nothing relative to `process.cwd()`. `ct` is started from
# inside whatever checkout the user is looking at, and a package found under
# that folder is the checkout's code, not CodeTracer's: it is never loaded.
#
# The package is an ES module (`"type": "module"`). A runtime that can
# `require()` an ES module loads it here, synchronously. One that cannot
# (`ERR_REQUIRE_ESM`) loads the same resolved file through a dynamic
# `import()` (https://nodejs.org/api/esm.html#import-expressions), which
# settles later. `__acpSdkReady` resolves to `true` once `__acpSdk` is the
# SDK, and to `false` when the SDK cannot be found or loaded; until then, and
# after such a failure, `__acpSdk` is an inert stand-in so the main process
# still boots. `__acpSdkLoadError` keeps the reason, which the first ACP
# connection reports (`acp_ipc.ensureAcpConnection`).
{.emit: """
function __ctAcpSdkStandIn() {
  const noop = () => {};
  return { PROTOCOL_VERSION: 0, ndJsonStream: noop };
}

function __ctLoadAcpSdk(fromDir) {
  // { sdk, ready }: sdk is the module when it loaded synchronously, else
  // null; ready is a promise of the module that rejects with the reason it
  // could not be found or loaded.
  if (typeof fromDir !== 'string' || fromDir.length === 0) {
    return { sdk: null, ready: Promise.reject(new Error(
      'the directory CodeTracer was loaded from is unknown, so its own ' +
      '@agentclientprotocol/sdk cannot be located')) };
  }
  let file;
  try {
    file = require.resolve('@agentclientprotocol/sdk', { paths: [fromDir] });
  } catch (e) {
    return { sdk: null, ready: Promise.reject(e) };
  }
  try {
    const sdk = require(file);
    return { sdk: sdk, ready: Promise.resolve(sdk) };
  } catch (e) {
    if (e && (e.code === 'ERR_REQUIRE_ESM' || e.code === 'ERR_REQUIRE_ASYNC_MODULE')) {
      return { sdk: null, ready: import(require('url').pathToFileURL(file).href) };
    }
    return { sdk: null, ready: Promise.reject(e) };
  }
}

let __acpSdk = __ctAcpSdkStandIn();
let __acpSdkLoadError = null;
const __acpSdkReady = (function () {
  const loaded = __ctLoadAcpSdk(typeof __dirname === 'string' ? __dirname : '');
  if (loaded.sdk !== null) __acpSdk = loaded.sdk;
  return loaded.ready.then(
    (sdk) => { __acpSdk = sdk; return true; },
    (e) => { __acpSdkLoadError = e; return false; });
})();
""".}

type
  AcpStream* = JsObject
  WebReadableStream* = JsObject
  WebWritableStream* = JsObject

  ## Client-side connection (editor) view of ACP.
  ClientSideConnection* = ref object of js
    initialize*:       proc(params: JsObject): Future[JsObject]
    newSession*:       proc(params: JsObject): Future[JsObject]
    loadSession*:      proc(params: JsObject): Future[JsObject]
    setSessionMode*:   proc(params: JsObject): Future[JsObject]
    setSessionModel*:  proc(params: JsObject): Future[JsObject]
    authenticate*:     proc(params: JsObject): Future[JsObject]
    prompt*:           proc(params: JsObject): Future[JsObject]
    cancel*:           proc(params: JsObject): Future[void]
    extMethod*:        proc(methodName: cstring, params: JsObject): Future[JsObject]
    extNotification*:  proc(methodName: cstring, params: JsObject): Future[void]
    signal*:           JsObject
    closed*:           Future[void]

  ## Agent-side connection (LLM agent) view of ACP.
  AgentSideConnection* = ref object of js
    sessionUpdate*:     proc(params: JsObject): Future[void]
    requestPermission*: proc(params: JsObject): Future[JsObject]
    readTextFile*:      proc(params: JsObject): Future[JsObject]
    writeTextFile*:     proc(params: JsObject): Future[JsObject]
    createTerminal*:    proc(params: JsObject): Future[JsObject]
    extMethod*:         proc(methodName: cstring, params: JsObject): Future[JsObject]
    extNotification*:   proc(methodName: cstring, params: JsObject): Future[void]
    signal*:            JsObject
    closed*:            Future[void]

  TerminalHandle* = ref object of js
    currentOutput*: proc(): Future[JsObject]
    waitForExit*:   proc(): Future[JsObject]
    kill*:          proc(): Future[JsObject]
    release*:       proc(): Future[JsObject]

proc ndJsonStream*(output: WebWritableStream; input: WebReadableStream): AcpStream {.
  importjs: "__acpSdk.ndJsonStream(#, #)".}

proc newClientSideConnection*(toClient: js; stream: AcpStream): ClientSideConnection {.
  importjs: "(new __acpSdk.ClientSideConnection(#, #))".}

# NOTE: This will probably not be needed
proc newAgentSideConnection*(toAgent: js; stream: AcpStream): AgentSideConnection {.
  importjs: "(new __acpSdk.AgentSideConnection(#, #))".}

let PROTOCOL_VERSION* {.importjs: "__acpSdk.PROTOCOL_VERSION".}: int

let acpSdkReady* {.importjs: "__acpSdkReady".}: Future[bool]
  ## Resolves to `true` once the SDK is loaded from CodeTracer's own install
  ## and to `false` when it cannot be found or loaded there (the loader
  ## above). Await it before the first use of the SDK: on a runtime that
  ## cannot `require()` an ES module the SDK arrives through `import()`.

let acpSdkLoadError* {.importjs: "(__acpSdkLoadError === null ? '' : String((__acpSdkLoadError && __acpSdkLoadError.message) || __acpSdkLoadError))".}: cstring
  ## Why the SDK could not be loaded, once `acpSdkReady` resolved to
  ## `false`; empty otherwise.

proc settle*(request: Future[JsObject]): Future[JsObject] {.
  importjs: "(#).then((value) => ({ ok: true, value: value }), (error) => ({ ok: false, error: error }))".}
  ## Turn a request's rejection into a value: the result resolves to
  ## `{ ok: true, value }` or `{ ok: false, error }` and never rejects.
  ##
  ## The SDK rejects a request whose response carries a JSON-RPC `error`
  ## member with that member itself — a plain `{ code, message, data }`
  ## object, not an `Error` (`ClientSideConnection`'s response handler).  A
  ## Nim `try`/`except` around the `await` only offers it back as a Nim
  ## exception, whose message is at most `message` ("Internal error"); the
  ## agent's actual reason is in `data`.  Settling keeps the raw object for
  ## `describeAcpError`.

proc describeAcpError*(error: JsObject): cstring {.importjs: """
((err) => {
  // A JSON-RPC 2.0 error object (link in the doc comment below; this body
  // must not contain a hash character, which importjs reads as a parameter):
  // `message` is the generic class ("Internal error"), `data` is where an ACP
  // agent puts the specific reason, as a string or as an object.
  if (err === null || err === undefined) return '';
  if (typeof err === 'string') return err;
  const message = typeof err.message === 'string' ? err.message : '';
  const data = err.data;
  let detail = '';
  if (typeof data === 'string') {
    detail = data;
  } else if (data !== null && typeof data === 'object') {
    if (typeof data.details === 'string') detail = data.details;
    else if (typeof data.message === 'string') detail = data.message;
    else { try { detail = JSON.stringify(data); } catch (e) { detail = ''; } }
  }
  const head = message + (typeof err.code === 'number' ? ' (' + err.code + ')' : '');
  if (message.length > 0 && detail.length > 0 && detail !== message) return head + ': ' + detail;
  if (message.length > 0) return head;
  if (detail.length > 0) return detail;
  // Nothing recognisable: show the value itself, unless it is an empty
  // object, which says nothing (the caller then supplies its own wording).
  try {
    const json = JSON.stringify(err);
    if (typeof json === 'string' && json !== '{}') return json;
  } catch (e) {}
  return err instanceof Error ? String(err) : '';
})(#)
""".}
  ## A one-line, user-readable description of a rejected ACP request: the
  ## JSON-RPC message and code, then the agent's own detail from `data`.
  ## The error object: https://www.jsonrpc.org/specification#error_object
  ## For #862's refusal this is "Internal error (-32603): unexpected status
  ## 400 Bad Request: {…"The 'gpt-6.1-sol' model is not supported…"}".
  ## Empty only for a rejection that carries nothing at all.
