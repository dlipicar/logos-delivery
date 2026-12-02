## test_contract_freeze (the owner, 2026-12-02; review 2026-12-02, G1): delivery_module's
## contract and configuration schema against their frozen v1 in `contracts/`.
##
## `v1.cddl` and `v1_configuration.cddl` are the two texts, and `v1.freeze` names, one line
## for each in that order, `<commit> <path> <schema root>`: where the text was frozen, and
## its root. The roots are recomputed here from the frozen copies, so the record in the
## file is data that this suite checks, never a constant it trusts:
## - each copy has the root its record names, and is the text at its commit (read from
##   git when the tree is a checkout);
## - the live documents have v1's declarations, kind by kind, name by name and body by
##   body, and so v1's roots. Comments stay free (COMMITMENT l.196).
##
## A failure here means a frozen document was edited in place: write a new version instead.
## Beside them, `contracts/rln_module.cddl` and `contracts/libp2p_module.cddl` are the
## contracts delivery_module calls, not its own.

import std/[os, osproc, sequtils, strutils]

import unittest2
import results

import logos_sdk_common/base/hex
import logos_sdk_common/commitment/[construct, schema]
import logos_sdk_common/iface/[accept, provider]

const
  moduleDir = currentSourcePath().parentDir.parentDir
  contractsDir = moduleDir / "contracts"
  # The interface's document, from the SDK the suite is compiled against (a search path).
  metricsDoc = staticRead("logos_sdk_common/contracts/lcn_metrics_source.cddl")
  ConfigurationRoot = "delivery.configuration"

type Frozen = object ## One line of a `.freeze` file, and the copy beside it.
  copy, commit, path, root: string

proc frozen(version: string, copies: openArray[string]): seq[Frozen] =
  let lines = readFile(contractsDir / version & ".freeze").strip.splitLines
  doAssert lines.len == copies.len, version & ".freeze: a line for each copy"
  for i, line in lines:
    let parts = line.split(' ')
    doAssert parts.len == 3 and parts[0].len == 40 and parts[2].len == 64, line
    result.add Frozen(copy: copies[i], commit: parts[0], path: parts[1], root: parts[2])

proc differences(a, b: SchemaModel): seq[string] =
  ## How `b` differs from `a`: the declarations it omits, adds or changes, and the
  ## interfaces it implements or not. Empty exactly when the two have one root.
  for d in a.declarations:
    let e = b.find(d.name)
    if e.isNone:
      result.add "omits " & d.name
    elif e.get.kind != d.kind or declarationRoot(b, e.get) != declarationRoot(a, d):
      result.add "changes " & d.name
  for d in b.declarations:
    if a.find(d.name).isNone:
      result.add "adds " & d.name
  for r in a.implemented:
    if r notin b.implemented:
      result.add "does not implement " & toHex(r)
  for r in b.implemented:
    if r notin a.implemented:
      result.add "implements " & toHex(r)

let
  records = frozen("v1", ["v1.cddl", "v1_configuration.cddl"])
  v1Text = readFile(contractsDir / "v1.cddl")
  liveText = readFile(moduleDir / "delivery_module.cddl")
  v1 = acceptContractSet(v1Text, [metricsDoc]).expect("v1").primary
  live = acceptContractSet(liveText, [metricsDoc]).expect("the contract").primary
  v1Config = acceptContractSet(readFile(contractsDir / "v1_configuration.cddl"))
    .expect("v1's schema").primary
  liveConfig = acceptContractSet(
      readFile(moduleDir / "delivery_module_configuration.cddl")
    )
    .expect("the schema").primary

suite "delivery_module's contract and its frozen v1":
  test "the frozen copies have the roots their records name":
    for (contract, record) in zip(@[v1, v1Config], records):
      checkpoint record.copy
      check schemaRoot(contract.model) == contract.root
      check toHex(contract.root) == record.root
      echo record.copy, " root ", toHex(contract.root)

  test "the frozen copies are the texts at their commits":
    proc git(args: varargs[string]): (string, int) =
      execCmdEx(
        quoteShellCommand(@["git", "-C", moduleDir] & @args), options = {poUsePath}
      )

    let (shallow, code) = git("rev-parse", "--is-shallow-repository")
    if code != 0 or shallow.strip != "false":
      # A tree without its history (a Nix source, a copy, a shallow clone).
      echo "no git history here: the commits are not read"
      skip()
    else:
      for record in records:
        checkpoint record.copy & " at " & record.commit
        let (text, found) = git("show", record.commit & ":" & record.path)
        check found == 0
        check text == readFile(contractsDir / record.copy)

  test "the live contract's declarations are v1's":
    check differences(v1.model, live.model).len == 0
    for d in differences(v1.model, live.model):
      echo "delivery_module.cddl ", d
    check live.root == v1.root
    # What a Runtime accepts: v1's root, lcn.metrics_source, and no earlier contract.
    let binding = acceptBinding(
        "delivery_module", Opt.some(liveText), interfaces = [metricsDoc]
      )
      .expect("the binding")
    check matchesContracts(binding, Opt.some(v1.root), v1.model.implemented, [])

  test "the live configuration schema's declarations are v1's":
    check differences(v1Config.model, liveConfig.model).len == 0
    for d in differences(v1Config.model, liveConfig.model):
      echo "delivery_module_configuration.cddl ", d
    check liveConfig.root == v1Config.root
    let frozenRoot = v1Config.model.find(ConfigurationRoot)
    let liveRoot = liveConfig.model.find(ConfigurationRoot)
    check frozenRoot.isSome and liveRoot.isSome
    check declarationRoot(liveConfig.model, liveRoot.get) ==
      declarationRoot(v1Config.model, frozenRoot.get)
    echo ConfigurationRoot,
      " subtree root ", toHex(declarationRoot(v1Config.model, frozenRoot.get))

  test "a changed, added or omitted declaration is seen; a comment is not":
    proc edited(old, new: string): seq[string] =
      let text = v1Text.replace(old, new)
      check text != v1Text
      let edit = acceptContractSet(text, [metricsDoc]).expect("the edit").primary
      check (edit.root == v1.root) == (differences(v1.model, edit.model).len == 0)
      differences(v1.model, edit.model)

    check edited(
      "delivery.request_id = tstr .size (1..128)",
      "delivery.request_id = tstr .size (1..127)",
    ) == @["changes delivery.request_id"]
    check edited(
      "delivery.version_request = {}",
      "delivery.one_more_request = {}\ndelivery.one_more_response = {}\n" &
        "delivery.version_request = {}",
    ) ==
      @[
        "adds delivery.one_more", "adds delivery.one_more_request",
        "adds delivery.one_more_response",
      ]
    check edited(
      "delivery.node_state_changed_event = {", "delivery.node_state_event = {"
    ) == @["omits delivery.node_state_changed_event", "adds delivery.node_state_event"]
    check edited("; -- common types --", "; -- the common types --").len == 0
