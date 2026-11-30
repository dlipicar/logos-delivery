type
  Fam* = enum
    fNone, fV4, fV6
  Addr* = object
    case family*: Fam
    of fNone: discard
    of fV4: a4*: array[4, byte]
    of fV6: a6*: array[16, byte]
    port*: uint16
proc mkAddr*(p: uint16): Addr = Addr(family: fV4, a4: [1, 1, 1, 1], port: p)
const Fallback* = @[mkAddr(53), mkAddr(54)]
