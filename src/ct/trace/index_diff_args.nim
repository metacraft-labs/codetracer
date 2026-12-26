## The arguments of `db-backend index-diff`, kept pure so they can be
## checked on either Nim backend with no backend installed.

func indexDiffArgs*(structuredDiffPath, traceFolder: string;
                    ownRecording: bool): seq[string] =
  ## `index-diff` writes the indexed flow into the recording in
  ## `traceFolder`. It reads sources at their recorded paths on this host
  ## only for a recording `ct record` made on this machine (`ownRecording`,
  ## the trace index's own mark); any other recording is read from its own
  ## copies.
  result = @["index-diff", structuredDiffPath, traceFolder]
  if ownRecording:
    result.add "--allow-host-source-reads"
