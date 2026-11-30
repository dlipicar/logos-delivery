## Q2 (c) sources check (plan §8, addendum §10.4 item 2; DECISIONS G532):
## Verifies across `logos_delivery/`:
## 1. `importc` of an `ffi_` symbol appears ONLY in
##    `logos_delivery/waku/rln/rln_evm/librln_interface.nim`.
## 2. Files outside `logos_delivery/waku/rln/rln_evm/` that import `rln_evm` or the
##    re-exporting umbrella `waku/rln` match the reviewed list of 7 files.
##
## Usage:
##   nim c -r logos_module/tools/check_rln_sources.nim logos_delivery

import std/[algorithm, os, sequtils, sets, strutils]

const
  AllowedFfiImportcFile = "logos_delivery/waku/rln/rln_evm/librln_interface.nim"
  RlnEvmDirPrefix = "logos_delivery/waku/rln/rln_evm/"
  ## Reviewed list (plan §8, addendum §10.4):
  ## Direct importers of `rln_evm`:
  ##   - logos_delivery/waku/rln.nim
  ##   - logos_delivery/waku/factory/waku_conf.nim
  ## Importers of `waku/rln` (which re-exports `rln_evm`):
  ##   - logos_delivery/waku/waku.nim
  ##   - logos_delivery/waku/api/publish.nim
  ##   - logos_delivery/waku/node/waku_node/lightpush.nim
  ##   - logos_delivery/waku/factory/node_factory.nim
  ##   - logos_delivery/waku/node/health_monitor/node_health_monitor.nim
  ReviewedImporters = toHashSet([
    "logos_delivery/waku/rln.nim",
    "logos_delivery/waku/factory/waku_conf.nim",
    "logos_delivery/waku/waku.nim",
    "logos_delivery/waku/api/publish.nim",
    "logos_delivery/waku/node/waku_node/lightpush.nim",
    "logos_delivery/waku/factory/node_factory.nim",
    "logos_delivery/waku/node/health_monitor/node_health_monitor.nim",
  ])

proc stripComment(line: string): string =
  let i = line.find('#')
  if i >= 0:
    return line[0 ..< i]
  line

proc hasFfiImportc(content: string): bool =
  for raw in content.splitLines():
    let line = stripComment(raw)
    if "importc" in line and "ffi_" in line:
      return true
  false

proc importsRlnEvmOrUmbrella(relPath, content: string): bool =
  ## Detects imports of `rln_evm` or the umbrella `waku/rln` module (excluding
  ## specific sub-modules such as `rln/types`, `rln/rln_plugin`, `rln/rln_lez/...`,
  ## `rln/rln_api`, `rln/markers`, `rln/signal`).
  var inImportBlock = false
  for raw in content.splitLines():
    let code = stripComment(raw).strip()
    if code.len == 0:
      continue
    if raw.len > 0 and raw[0] notin {' ', '\t'}:
      inImportBlock = code.startsWith("import ") or code == "import" or
        code.startsWith("from ")
    if not inImportBlock:
      continue
    if "rln_evm" in code:
      return true
    # Check for umbrella `rln` import (e.g. `../rln`, `../../rln`, `waku/rln`, `./rln`)
    # without a trailing `/` into a submodule, or `[..., rln, ...]`.
    for tok in code.split({',', ' ', '\t', '[', ']', '(', ')'}):
      let t = tok.strip()
      if t == "rln" or t.endsWith("/rln"):
        # Make sure it's not `waku/rln.nim` itself or something unrelated
        if relPath != "logos_delivery/waku/rln.nim":
          return true
  false

proc main() =
  if paramCount() != 1:
    quit("usage: check_rln_sources <logos_delivery dir>", 2)
  let root = paramStr(1)
  var nimFiles: seq[string]
  for path in walkDirRec(root):
    if path.endsWith(".nim"):
      nimFiles.add(path.replace('\\', '/'))
  nimFiles.sort()

  var failed = false
  var ffiFiles: seq[string]
  var importers: HashSet[string]

  for path in nimFiles:
    let content = readFile(path)
    if hasFfiImportc(content):
      ffiFiles.add(path)
      if path != AllowedFfiImportcFile:
        echo "FAIL: unexpected importc of ffi_ symbol in ", path
        failed = true
    if not path.startsWith(RlnEvmDirPrefix):
      if importsRlnEvmOrUmbrella(path, content):
        importers.incl(path)

  if AllowedFfiImportcFile notin ffiFiles:
    echo "FAIL: expected ffi_ importc in ", AllowedFfiImportcFile, " was not found"
    failed = true

  for imp in importers:
    if imp notin ReviewedImporters:
      echo "FAIL: unreviewed importer of rln_evm / waku/rln: ", imp
      failed = true

  var foundSorted = toSeq(importers)
  foundSorted.sort()
  echo "rln sources check: ffi_ importc files=", ffiFiles.len,
    ", reviewed importers found=", foundSorted.len
  for imp in foundSorted:
    echo "  importer: ", imp

  if failed:
    quit(1)

main()
