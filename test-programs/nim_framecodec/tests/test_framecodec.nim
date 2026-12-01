import std/unittest
import framecodec

proc packFrames(frames: openArray[array[FrameBytes, byte]]): seq[byte] =
  result = newSeqOfCap[byte](frames.len * FrameBytes)
  for f in frames:
    result.add f[0]
    result.add f[1]

suite "framecodec":
  test "decodes positive sensor deltas":
    let wire = packFrames([
      encodeReset(100),
      encodeDelta(5),
      encodeDelta(7)
    ])
    let summary = decodeBatch(wire)
    check summary.frames == 3
    check summary.lastValue == 112
    check summary.peakValue == 112

  test "reconstructs mixed telemetry batch":
    let wire = packFrames([
      encodeReset(120),
      encodeDelta(5),
      encodeDelta(3),
      encodePing(1),
      encodeDelta(-4),
      encodeDelta(6),
      encodeDelta(2)
    ])
    let summary = decodeBatch(wire)
    echo "batch frames=", summary.frames, " last=", summary.lastValue
    check summary.frames == 7
    check summary.pings == 1
    check summary.lastValue == 132
