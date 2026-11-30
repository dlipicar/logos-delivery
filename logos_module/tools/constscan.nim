## The C scan for Nim draft 226 (DECISIONS I160; plan §8, Fable's F11): under `--mm:refc`, Nim 2.2.14
## can store a constant seq into a closure's environment with `asgnRef`, and the reference count it
## then writes lands in read-only memory. Fixed in Nim 2.4.0; the scan stays while the kit's floor is
## on the 2.2 line.
##
## It reads a nimcache's C files and finds every named constant pointer, `NIM_CONST <type>* <name> =`,
## the form a constant seq takes, and every statement that uses one:
## - a **store**: an `asgnRef` or `unsureAsgnRef` that names the constant, or a plain assignment of
##   it (`x = <constant>;`), the "local first" shape. 226 is a store;
## - any other **use**, such as an argument (the callee may store it), each one reviewed.
##
## A constant, a store or a use that is not on the reviewed list fails the check. So does a
## positive control that finds no store: the build scans 226's own repro, built by the same compiler
## with the same flags, and it must be flagged.
##
## Usage:
##   constscan check <nimcache> <list>   fails on anything the list does not name
##   constscan print <nimcache>          the findings, in the list's form, to review
##   constscan control <nimcache>        fails unless it finds a store (the positive control)
##
## The statements are compared normalized: indentation dropped, Nim's mangled module suffixes
## (`__<module>_u<n>`, which hold the build's paths) cut, the hashes in anonymous constants'
## (`TM__<hash>`) and type infos' (`NTI<type>__<hash>`) names cut, and every run of digits written
## `#`, so a list holds on every platform and build directory. Constant aggregates (objects and tables that
## hold a seq) are not covered: only named pointers, as F11 states.

import std/[algorithm, os, sets, strutils, tables]

type
  Kind = enum
    kConst = "const"
    kStore = "store"
    kUse = "use"

  Finding = object
    kind: Kind
    id: string ## the constant, `<name>@<module>`
    file: string ## the C file, its nimcache name
    text: string ## the statement, normalized; empty for a constant

const IdentChars = {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '_'}

func cutMangled(ident: string): string =
  ## `name__<module>_u<n>` as `name`; other identifiers as they are.
  let i = ident.find("__")
  if i <= 0:
    return ident
  let u = ident.rfind("_u")
  if u > i and u + 2 < ident.len and ident[u + 2 .. ^1].allCharsInSet(Digits):
    return ident[0 ..< i]
  ident

func normalized(line: string): string =
  ## The statement with mangled suffixes cut and digit runs as `#`.
  var i = 0
  let s = line.strip
  while i < s.len:
    if s[i] in IdentChars:
      var j = i
      while j < s.len and s[j] in IdentChars:
        inc j
      var word = cutMangled(s[i ..< j])
      if word.startsWith("TM__"):
        word = "TM__" # an anonymous constant's hashed name
      elif word.startsWith("NTI") and "__" in word:
        word = word[0 ..< word.find("__")] # a type's hashed name
      var k = 0
      while k < word.len:
        if word[k] in Digits:
          result.add '#'
          while k < word.len and word[k] in Digits:
            inc k
        else:
          result.add word[k]
          inc k
      i = j
    else:
      result.add s[i]
      inc i

func idOf(name, file: string): string =
  ## `CRLF__<…>Zchunkstream_u17` as `CRLF@chunkstream`; an anonymous `TM__<hash>_<n>` by its file.
  if name.startsWith("TM__"):
    return "TM@" & file
  let i = name.find("__")
  if i <= 0:
    return name
  let u = name.rfind("_u")
  let mangled =
    if u > i:
      name[i + 2 ..< u]
    else:
      name[i + 2 .. ^1]
  name[0 ..< i] & "@" & mangled.split('Z')[^1]

func definedName(line: string): string =
  ## The name a `NIM_CONST <type>* <name> =` line defines, or "".
  let i = line.find("NIM_CONST ")
  if i < 0:
    return ""
  let parts = line[i + len("NIM_CONST ") .. ^1].splitWhitespace()
  if parts.len >= 3 and parts[0].endsWith('*') and parts[2] == "=":
    return parts[1]
  ""

func mentions(line, name: string): bool =
  var at = line.find(name)
  while at >= 0:
    let before = at == 0 or line[at - 1] notin IdentChars
    let e = at + name.len
    let after = e >= line.len or line[e] notin IdentChars
    if before and after:
      return true
    at = line.find(name, at + 1)
  false

func bare(expr: string): string =
  ## `((T*) (name))` as `name`: the casts and parentheses around an expression dropped.
  result = expr.strip
  while result.startsWith('('):
    let close = result.find(')')
    if close > 0 and result[1 ..< close].strip.endsWith('*'):
      result = result[close + 1 .. ^1].strip
    elif result.endsWith(')'):
      result = result[1 ..< ^1].strip
    else:
      break

func isStore(line, name: string): bool =
  ## An `asgnRef`/`unsureAsgnRef` that names the constant, or `x = <constant>;`.
  if "sgnRef(" in line:
    return true
  let s = line.strip
  let eq = s.find(" = ")
  s.endsWith(';') and eq >= 0 and bare(s[eq + 3 .. ^2]) == name

proc scan(dir: string): seq[Finding] =
  var files: seq[string]
  for f in walkFiles(dir / "*.c"):
    files.add f
  files.sort()
  var names: Table[string, string] ## constant → its id
  var texts: Table[string, seq[string]]
  for f in files:
    let lines = readFile(f).splitLines()
    texts[f] = lines
    for line in lines:
      let n = definedName(line)
      if n.len > 0 and n notin names:
        names[n] = idOf(n, extractFilename(f))
  for n, id in names:
    result.add Finding(kind: kConst, id: id)
  for f in files:
    let base = extractFilename(f)
    for line in texts[f]:
      let s = line.strip
      if s.len == 0 or s.startsWith("extern ") or s.startsWith("//") or
          definedName(line).len > 0:
        continue
      if "NIM_CONST" in s or "__" notin s:
        continue
      for n, id in names:
        if mentions(line, n):
          let kind = if isStore(line, n): kStore else: kUse
          result.add Finding(kind: kind, id: id, file: base, text: normalized(line))

func key(f: Finding): string =
  case f.kind
  of kConst:
    "const " & f.id
  else:
    $f.kind & " " & f.id & " " & f.file & " | " & f.text

proc counted(findings: seq[Finding]): CountTable[string] =
  for f in findings:
    if f.kind == kConst:
      result[key(f)] = 1
    else:
      result.inc key(f)

func entry(k: string, n: int): string =
  ## `use <id> <file> | <text>` with its count: `use <id> <file> x<n> | <text>`.
  if k.startsWith("const "):
    return k
  let bar = k.find(" | ")
  k[0 ..< bar] & " x" & $n & k[bar .. ^1]

proc printList(dir: string) =
  var lines: seq[string]
  for k, n in counted(scan(dir)):
    lines.add entry(k, n)
  lines.sort()
  for l in lines:
    echo l

proc readList(path: string): HashSet[string] =
  for raw in readFile(path).splitLines():
    let l = raw.strip
    if l.len == 0 or l.startsWith('#'):
      continue
    result.incl l

proc check(dir, listPath: string): int =
  let listed = readList(listPath)
  var found: HashSet[string]
  var stores = 0
  for k, n in counted(scan(dir)):
    let e = entry(k, n)
    found.incl e
    if k.startsWith("store "):
      inc stores
    if e notin listed:
      echo "constscan: not on the reviewed list: ", e
      inc result
  for l in listed:
    if l notin found:
      echo "constscan: listed, not found in this build: ", l
  echo "constscan: ",
    found.len, " findings, ", stores, " stores, ", result, " not listed"

proc control(dir: string): int =
  var stores = 0
  for f in scan(dir):
    if f.kind == kStore:
      inc stores
      echo "constscan: control: ", key(f)
  if stores == 0:
    echo "constscan: the positive control found no store: the scan does not detect 226"
    return 1
  0

when isMainModule:
  let args = commandLineParams()
  if args.len == 3 and args[0] == "check":
    quit(if check(args[1], args[2]) == 0: 0 else: 1)
  elif args.len == 2 and args[0] == "print":
    printList(args[1])
  elif args.len == 2 and args[0] == "control":
    quit(control(args[1]))
  else:
    echo "usage: constscan check <nimcache> <list> | print <nimcache> | control <nimcache>"
    quit(2)
