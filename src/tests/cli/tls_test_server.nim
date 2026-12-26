## src/tests/cli/tls_test_server.nim
##
## A real TLS server on loopback for the TLS client suites, with certificates
## minted for each run by the `openssl` command (`OPENSSL_BIN`, else the one
## on PATH): a test CA, a second CA nobody trusts, and leaf certificates with
## the subject alternative names a suite asks for. The server is `python3`'s
## `ssl` module over a real socket. It reads each request whole (its head,
## then as many body bytes as its `Content-Length` says), answers it with
## `200 ok`, and closes. Reading the body first matters: a socket closed with
## request bytes still unread is reset rather than closed, and the reset can
## discard an answer the server has not finished sending. It writes one line
## per connection to its log:
##
## * `request <request line>` when a request head arrived;
## * `no-request` when the connection ended before one did;
## * `handshake-failed` or `error` when the TLS handshake or the exchange
##   failed.
##
## A suite counts the connections it makes to each server (`connected`);
## `lastServed` waits until the log holds exactly that many lines and returns
## the last, so each case reads its own connection's line, never one left
## over from the case before.

import std/[monotimes, os, osproc, streams, strutils, tables, tempfiles, times]

const ServerSource = """
import os, socket, ssl, sys

cert, key, portfile, logfile = sys.argv[1:5]
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
srv = socket.socket()
srv.bind(("127.0.0.1", 0))
srv.listen(16)

def log(line):
    with open(logfile, "a") as f:
        f.write(line + "\n")

with open(portfile + ".tmp", "w") as f:
    f.write(str(srv.getsockname()[1]))
os.rename(portfile + ".tmp", portfile)
while True:
    raw, _ = srv.accept()
    raw.settimeout(20)
    try:
        conn = ctx.wrap_socket(raw, server_side=True)
    except (ssl.SSLError, OSError):
        log("handshake-failed")
        raw.close()
        continue
    try:
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = conn.recv(4096)
            if not chunk:
                break
            data += chunk
        if b"\r\n\r\n" in data:
            head, body = data.split(b"\r\n\r\n", 1)
            length = 0
            for line in head.split(b"\r\n")[1:]:
                name, _, value = line.partition(b":")
                if name.strip().lower() == b"content-length":
                    length = int(value.strip())
            while len(body) < length:
                chunk = conn.recv(min(4096, length - len(body)))
                if not chunk:
                    break
                body += chunk
            log("request " + head.split(b"\r\n", 1)[0].decode("latin-1"))
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
        else:
            log("no-request")
    except (ssl.SSLError, OSError, ValueError):
        log("error")
    try:
        conn.close()
    except OSError:
        pass
"""

type
  Pki* = object
    dir*: string
    ca*: string        ## the test CA's certificate: the CA file a client trusts
    otherCa*: string   ## a CA nobody trusts
    leaves: Table[string, (string, string)]

  TlsServer* = ref object
    process: Process
    port*: int
    log: string
    connections: int

proc findOpenssl(): string =
  result = getEnv("OPENSSL_BIN")
  if result.len == 0:
    result = findExe("openssl")
  doAssert result.len > 0, "the TLS suites need the `openssl` command"

proc run(cmd: seq[string]) =
  let p = startProcess(cmd[0], args = cmd[1 .. ^1], options = {poStdErrToStdOut})
  let output = p.outputStream.readAll()
  let rc = p.waitForExit()
  p.close()
  doAssert rc == 0, cmd.join(" ") & " failed:\n" & output

proc mintPki*(leaves: openArray[(string, string, bool)]): Pki =
  ## A test CA, a second CA, and one leaf per `(name, subjectAltName, byOther)`:
  ## signed by the second CA when `byOther`, else by the test CA. A
  ## subjectAltName written `CN:<value>` makes a leaf with no subjectAltName
  ## and that subject common name.
  let openssl = findOpenssl()
  let d = createTempDir("ct-tls-pki-", "")
  result = Pki(dir: d, ca: d / "ca.pem", otherCa: d / "other-ca.pem")
  for ca in ["ca", "other-ca"]:
    run(@[openssl, "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
          "-nodes", "-days", "2", "-subj", "/CN=" & ca,
          "-addext", "basicConstraints=critical,CA:TRUE",
          "-addext", "keyUsage=critical,keyCertSign,cRLSign",
          "-keyout", d / (ca & ".key"), "-out", d / (ca & ".pem")])
  var serial = 100
  for (name, san, byOther) in leaves:
    inc serial
    let ca = if byOther: "other-ca" else: "ca"
    let cnOnly = san.startsWith("CN:")
    writeFile(d / (name & ".ext"), (if cnOnly: "" else: "subjectAltName=" & san & "\n") &
      "basicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n")
    run(@[openssl, "req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
          "-nodes", "-subj", "/CN=" & (if cnOnly: san[3 .. ^1] else: "leaf-" & name),
          "-keyout", d / (name & ".key"), "-out", d / (name & ".csr")])
    run(@[openssl, "x509", "-req", "-in", d / (name & ".csr"),
          "-CA", d / (ca & ".pem"), "-CAkey", d / (ca & ".key"), "-set_serial", $serial,
          "-days", "2", "-extfile", d / (name & ".ext"), "-out", d / (name & ".pem")])
    result.leaves[name] = (d / (name & ".pem"), d / (name & ".key"))

proc startServer*(pki: Pki; leaf: string): TlsServer =
  ## A server presenting `leaf`'s certificate, on a free loopback port.
  result = TlsServer()
  let (cert, key) = pki.leaves[leaf]
  let dir = createTempDir("ct-tls-srv-", "", pki.dir)
  writeFile(dir / "server.py", ServerSource)
  let portFile = dir / "port"
  result.log = dir / "log"
  writeFile(result.log, "")
  result.process = startProcess("python3", args = ["-I", dir / "server.py",
    cert, key, portFile, result.log], options = {poUsePath, poStdErrToStdOut, poParentStreams})
  let start = getMonoTime()
  while not fileExists(portFile):
    doAssert getMonoTime() - start < initDuration(seconds = 60), "the TLS server did not start"
    sleep(20)
  result.port = parseInt(readFile(portFile).strip)

proc served*(s: TlsServer): seq[string] =
  ## The log lines so far, one per connection.
  for line in readFile(s.log).splitLines():
    if line.len > 0:
      result.add line

proc settled(s: TlsServer): seq[string] =
  ## The log once it holds one line per connection counted (at most 20 s);
  ## more lines than connections is a failure.
  let start = getMonoTime()
  result = s.served()
  while result.len < s.connections:
    doAssert getMonoTime() - start < initDuration(seconds = 20),
      "the TLS server logged " & $result.len & " of " & $s.connections & " connections"
    sleep(20)
    result = s.served()
  doAssert result.len == s.connections,
    "the TLS server logged " & $result.len & " lines for " & $s.connections & " connections"

proc connected*(s: TlsServer) =
  ## Counts one connection about to be made to `s`, after the earlier ones
  ## are all logged.
  discard s.settled()
  inc s.connections

proc lastServed*(s: TlsServer): string =
  ## The line of the last connection counted.
  s.settled()[^1]

proc sawRequest*(line: string): bool =
  line.startsWith("request ")

proc stop*(s: TlsServer) =
  s.process.terminate()
  discard s.process.waitForExit()
  s.process.close()
