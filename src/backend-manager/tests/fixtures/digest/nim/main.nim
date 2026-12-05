# Digest and Failure Path fixture: the report asks for key "d" where the
# data has "c", so mean gets an empty group and its assertion fails.  The
# cause (the key list in main) is two calls away from the symptom (mean).
import std/[os, strutils, tables, times]

proc parseRow(line: string): (string, int) =
  let parts = line.split(",")
  (parts[0], parseInt(parts[1]))

proc loadRows(text: string): seq[(string, int)] =
  for line in text.strip.splitLines:
    result.add parseRow(line)

proc splitByKey(rows: seq[(string, int)], keys: seq[string]): OrderedTable[string, seq[int]] =
  for k in keys:
    result[k] = @[]
  for (k, v) in rows:
    if k in result:
      result[k].add v

proc mean(values: seq[int]): int =
  var total = 0
  for v in values: total += v
  let n = values.len
  doAssert n > 0, "mean of an empty group"
  total div n

proc summarize(groups: OrderedTable[string, seq[int]]) =
  for key, values in groups:
    echo key, " ", mean(values)

proc main() =
  # The clock seam: a fixed time when DIGEST_FAKE_NOW is set.
  let fake = getEnv("DIGEST_FAKE_NOW")
  let now = if fake.len > 0: fromUnix(parseInt(fake)).utc else: getTime().utc
  echo "report at ", now.format("yyyy-MM-dd HH:mm")
  let rows = loadRows("a,1\na,3\nb,4\nb,6\nc,7")
  let keys = @["a", "b", "d"]
  let groups = splitByKey(rows, keys)
  summarize(groups)

main()
