## Nim 2.2.14, --mm:refc: a const seq (from another module) chosen by an `if` expression against a
## `mapIt` branch, held across a closure iterator's yield (so the `let` is an environment field).
## The const's static payload is stored with `asgnRef`, whose `incRef` writes to read-only memory.
## Nim 2.2.6 copies it and prints 2.
import std/sequtils
import ./cdata

iterator check(ports: seq[int]): int {.closure.} =
  let servers =
    if ports.len > 0:
      ports.mapIt(mkAddr(uint16(it)))
    else:
      Fallback
  yield 0
  yield servers.len

proc main() =
  let it = check
  var last = 0
  for x in it(@[]):
    last = x
  echo last

main()
