## RLN and Mix-RLN bridge from logos-delivery to `rln_module` (plan §3.2, §7.2c, §7.2g;
## DECISIONS G532, G533, F4, F6, L14, Q2 (c), addendum §10.3-§10.5).
##
## - Compiles delivery's `rln_stubs.c` in place (no copy, no `-d:disable_rln`, no zerokit).
## - Relay RLN plugin (`logosdelivery_rln_set_plugin`) and Mix RLN callback
##   (`logosdelivery_mix_rln_set_callback`) both fire on the confined module thread,
##   so no foreign thread crossing is needed.
## - Never invents a verdict: timeout, refusal, lost route, or unreadable reply always
##   answers an error in the call's dialect (`tstr` for `get_membership_state`, `result`
##   envelope for `get_epoch_quota`, `generate_proof`, `validate_proof`, and Mix's 3 calls).
## - No busy refusal for validation under normal load: holds up to `MaxPendingPluginCalls`
##   (512, far above 64) up to just under delivery's timeout, and counts any refusals for
##   `node_info("rln-refused-calls")` (F4, L14).
## - On provider restart (`onRlnRouteEnd`), answers all pending calls as transient errors
##   and re-establishes the route on the next call (F6).

{.push raises: [], gcsafe.}

{.compile: "../../../logos_delivery/waku/rln/rln_evm/rln_stubs.c".}

import std/[json, strutils, tables]
import pkg/chronos
import pkg/results

import logos_sdk_common/base/entry
import logos_sdk_common/cbor
import logos_sdk_common/iface/[accept, surface]
import logos_sdk/kit/routes

import logos_delivery/waku/rln/rln_lez/transport

import ../../generated/[delivery_module_kit, rln_module_calls]
import ./config

const
  RlnContractText* = staticRead("../../contracts/rln_module.cddl")
  ## Deadlines: delivery's own timeouts minus a margin so our answer arrives first (G533).
  ## Delivery waits 100 s for registry/proof calls and 15 s for local calls (plugin & Mix).
  RlnRegistryCallTimeoutMs* = 95_000'u64
  RlnLocalCallTimeoutMs* = 13_000'u64
  DefaultMaxPendingPluginCalls* = 512

type
  RlnDialect* {.pure.} = enum
    rdTstr
    rdResultEnvelope

  RlnBackendOp* {.pure.} = enum
    roGetMembershipState
    roGetEpochQuota
    roGenerateProof
    roValidateProof
    roGetRegistryParameters

  RlnBackendResult* = object
    ok*: bool
    value*: string ## JSON text on success (wire-binding.md dialect)
    errClass*: string
    errKind*: string
    errMessage*: string

  ## Optional in-process stand-in backend for implementation tests (`nil` in production).
  RlnStandinBackend* = ref object of RootObj
    call*: proc(
      op: RlnBackendOp,
      registryId, rlnIdentifier, signalHex, timestamp, proofJson: string,
      timeoutMs: uint64,
    ): Future[RlnBackendResult] {.async: (raises: [CancelledError]), gcsafe.}

  PendingCall = object
    reqId: uint64
    dialect: RlnDialect
    task: Future[void]

  EstablishState = ref object
    fut: Future[Result[LogosNSRuntimeControlEstablishRouteResponse, InvocationFailure]].Raising(
      []
    )

  RlnBridgeState = object
    installed: bool
    closed: bool
    rlnSettings: RlnSettings
    mixSettings: MixRlnSettings
    routeSet: RouteSet
    rlnRoute: RouteHandle
    endedRoute: RouteHandle
    opening: Future[Result[RouteHandle, InvocationFailure]].Raising([])
    rlnRoot: ContractRoot
    rlnSchema: seq[byte]
    standin: RlnStandinBackend
    plugin: LogosDeliveryRlnPlugin
    pending: Table[uint64, PendingCall]
    maxPending: int
    refusedCount: uint64
    localTimeoutMs: uint64
    registryTimeoutMs: uint64
    logFn: proc(msg: string) {.gcsafe, raises: [].}

var gRln {.threadvar.}: RlnBridgeState

proc note(msg: string) =
  if not gRln.logFn.isNil:
    gRln.logFn(msg)

func jsonEscape(s: string): string =
  $(%s)

func formatErrorReply*(dialect: RlnDialect, cls, kind, msg: string): string =
  ## Formats a refusal/error in the exact dialect of the answered call (G533;
  ## `liblogosdelivery_rln.h:23-30`, `transport.nim:355-386`). Never invents a verdict.
  let errObj =
    """{"class":""" & jsonEscape(cls) & ""","kind":""" & jsonEscape(kind) &
    ""","message":""" & jsonEscape(msg) & "}"
  case dialect
  of RlnDialect.rdTstr:
    """{"error":""" & errObj & "}"
  of RlnDialect.rdResultEnvelope:
    """{"error":""" & jsonEscape(errObj) & ""","success":false,"value":null}"""

func mapFailureClass(c: RlnFailureClassKind): string =
  case c
  of RlnFailureClassKind.Not_ready: "not_ready"
  of RlnFailureClassKind.Transient: "transient"
  of RlnFailureClassKind.Budget_exhausted: "budget_exhausted"
  of RlnFailureClassKind.Permanent: "permanent"

func mapFailureKind(k: RlnFailureKindKind): string =
  case k
  of RlnFailureKindKind.Unknown_registry: "unknown_registry"
  of RlnFailureKindKind.Unknown_membership: "unknown_membership"
  of RlnFailureKindKind.Provider_failure: "provider_failure"
  of RlnFailureKindKind.Locked: "locked"
  of RlnFailureKindKind.Bad_password: "bad_password"
  of RlnFailureKindKind.No_usable_membership: "no_usable_membership"
  of RlnFailureKindKind.Ambiguous_selection: "ambiguous_selection"
  of RlnFailureKindKind.Invalid_argument: "invalid_argument"
  of RlnFailureKindKind.Keychain_unavailable: "keychain_unavailable"
  of RlnFailureKindKind.Internal: "internal"
  of RlnFailureKindKind.Not_ready: "not_ready"
  of RlnFailureKindKind.Transient: "transient"
  of RlnFailureKindKind.Budget_exhausted: "budget_exhausted"
  of RlnFailureKindKind.Permanent: "permanent"
  of RlnFailureKindKind.Stopping: "stopping"
  of RlnFailureKindKind.Too_large: "too_large"
  of RlnFailureKindKind.Malformed_reply: "malformed_reply"

proc validateJsonObject(text: string): bool =
  ## Checks that a provider reply is a valid JSON object (addendum §10.3: unreadable
  ## replies become errors, never verdicts).
  try:
    let node = parseJson(text)
    if node.kind == JObject:
      return true
    if node.kind == JString:
      let inner = parseJson(node.getStr())
      return inner.kind == JObject
    false
  except CatchableError:
    false

proc validateReplyPayload*(dialect: RlnDialect, text: string): Result[string, string] =
  ## Verifies that a provider success value is well-formed for `dialect`.
  ## Never turns an unreadable or malformed payload into a verdict.
  if text.len == 0 or not validateJsonObject(text):
    return err("rln_module returned unreadable JSON reply")
  case dialect
  of RlnDialect.rdTstr:
    ok(text)
  of RlnDialect.rdResultEnvelope:
    try:
      var node = parseJson(text)
      if node.kind == JString:
        node = parseJson(node.getStr())
      if node.kind != JObject or not node.hasKey("success"):
        return err("rln_module reply missing result envelope 'success' field")
      ok(text)
    except CatchableError as e:
      err("rln_module reply JSON error: " & e.msg)

proc rlnContract(): Result[(ContractRoot, seq[byte]), string] =
  if gRln.rlnSchema.len > 0:
    return ok((gRln.rlnRoot, gRln.rlnSchema))
  let set = ?acceptContractSet(RlnContractText)
  let schema = encodeCbor(?schemaResponse(set, set.primary.root))
  gRln.rlnRoot = set.primary.root
  gRln.rlnSchema = schema
  ok((gRln.rlnRoot, gRln.rlnSchema))

proc failPendingTransient(reason: string) =
  ## Answers all currently pending RLN calls as transient failures (F6: provider went
  ## away). Cancels their route futures and clears the pending table.
  var items: seq[PendingCall]
  for _, v in gRln.pending:
    items.add(v)
  gRln.pending.clear()
  for item in items:
    if not item.task.isNil and not item.task.finished():
      item.task.cancelSoon()
    let reply = formatErrorReply(item.dialect, "transient", "provider_failure", reason)
    discard logosdelivery_rln_response(item.reqId, reply.cstring)

proc onRlnRouteEnd(code: ErrorCode, user: pointer) {.nimcall, gcsafe, raises: [].} =
  ## The `rln_module` route ended (provider stopped or crashed): mark the handle for
  ## release outside this callback, answer every pending call as a transient failure
  ## (never a verdict!), and re-establish on the next call (F6, G533).
  if not gRln.rlnRoute.isNil:
    gRln.endedRoute = gRln.rlnRoute
  gRln.rlnRoute = nil
  note("the route to rln_module ended (" & $code & ")")
  failPendingTransient("rln_module route ended (" & $code & ")")

proc onEstablished(
    outcome: Result[LogosNSRuntimeControlEstablishRouteResponse, InvocationFailure],
    user: pointer,
) {.nimcall, gcsafe, raises: [].} =
  let s {.cursor.} = cast[EstablishState](user)
  if not s.fut.finished():
    s.fut.complete(outcome)

proc openRlnRoute(): Future[Result[RouteHandle, InvocationFailure]] {.async: (raises: []).} =
  if gRln.routeSet.isNil:
    return err(failure(ecNotReady, "rln_module route set is not open"))
  let (root, schema) = rlnContract().valueOr:
    return err(failure(ecModule, "rln_module contract: " & error))
  let providerAddr =
    if gRln.rlnSettings.providerInstance.len > 0:
      Opt.some(
        LogosNSRuntimeModuleProviderAddress(
          provider: gRln.rlnSettings.providerInstance,
          runtime_instance_id: Opt.none(string),
        )
      )
    else:
      Opt.none(LogosNSRuntimeModuleProviderAddress)
  let req = LogosNSRuntimeControlEstablishRouteRequest(
    request_key: freshKey(),
    contract: SchemaCommitment(schema_root: @root),
    cardinality: LogosNSRuntimeControlProviderRequirementCardinality(
      kind: Cardinality.Single
    ),
    provider: providerAddr,
    access: LogosNSRuntimeControlRouteAccess(),
  )
  let s = EstablishState(
    fut: Future[Result[LogosNSRuntimeControlEstablishRouteResponse, InvocationFailure]].Raising(
      []
    ).init("delivery_module.rln.establish", {FutureFlag.OwnCancelSchedule})
  )
  GC_ref(s)
  let c = gRln.routeSet.prepareRc(
    "establish_route",
    req,
    LogosNSRuntimeControlEstablishRouteResponse,
    onEstablished,
    cast[pointer](s),
  ).valueOr:
    GC_unref(s)
    return err(error)
  c.submit()
  let resp = await s.fut
  discard gRln.routeSet.release(c)
  GC_unref(s)
  let r = ?resp
  if r.continuations.len > 0 or r.routes.len != 1:
    return err(
      failure(
        ecModule,
        "establish_route answered " & $r.routes.len & " routes and " &
          $r.continuations.len & " continuations for rln_module",
      )
    )
  let rec = r.routes[0]
  if rec.state.kind != LogosNSRuntimeControlRouteStateKind.Ready:
    return err(failure(ecNotReady, "the route to rln_module is " & $rec.state.kind))
  gRln.routeSet.materialize(rec.route, root, schema, onRlnRouteEnd, nil)

proc ensureRlnRoute(): Future[Result[RouteHandle, InvocationFailure]] {.async: (raises: []).} =
  if gRln.closed:
    return err(failure(ecNotReady, "delivery_module is stopping"))
  if not gRln.endedRoute.isNil:
    discard gRln.routeSet.release(gRln.endedRoute)
    gRln.endedRoute = nil
  if not gRln.rlnRoute.isNil:
    return ok(gRln.rlnRoute)
  if gRln.opening.isNil or gRln.opening.finished():
    gRln.opening = openRlnRoute()
  let fut = gRln.opening
  let r = await fut
  if r.isOk and gRln.rlnRoute.isNil and not gRln.closed:
    gRln.rlnRoute = r.get
  if gRln.rlnRoute.isNil:
    return err(
      if r.isErr: r.error else: failure(ecNotReady, "the route to rln_module ended")
    )
  ok(gRln.rlnRoute)

proc toReply(
    dialect: RlnDialect,
    outcome: Result[RlnBackendResult, string],
): string =
  if outcome.isErr:
    return formatErrorReply(dialect, "transient", "provider_failure", outcome.error)
  let r = outcome.get
  if not r.ok:
    let cls = if r.errClass.len > 0: r.errClass else: "transient"
    let kind = if r.errKind.len > 0: r.errKind else: "provider_failure"
    let msg = if r.errMessage.len > 0: r.errMessage else: "rln_module call failed"
    return formatErrorReply(dialect, cls, kind, msg)
  let valid = validateReplyPayload(dialect, r.value)
  if valid.isErr:
    return formatErrorReply(dialect, "transient", "malformed_reply", valid.error)
  valid.get

proc invokeRlnBackend(
    op: RlnBackendOp,
    registryId, rlnIdentifier, signalHex, timestamp, proofJson: string,
    timeoutMs: uint64,
): Future[Result[RlnBackendResult, string]] {.async: (raises: [CancelledError]).} =
  if not gRln.standin.isNil:
    let fut = gRln.standin.call(
      op, registryId, rlnIdentifier, signalHex, timestamp, proofJson, timeoutMs
    )
    if not await withTimeout(fut, chronos.milliseconds(int64(timeoutMs))):
      fut.cancelSoon()
      return err("rln_module call timed out after " & $timeoutMs & " ms")
    return ok(await fut)

  let h = (await ensureRlnRoute()).valueOr:
    return err("no route to rln_module: " & error.message.get($error.code))

  template unpack(respFut: untyped): Result[RlnBackendResult, string] =
    let res = await respFut
    if res.isErr:
      let e = res.error
      let msg = e.message.get($e.code)
      err(msg)
    else:
      let v = res.get
      case v.kind
      of typeof(v.kind).Map_value:
        ok(RlnBackendResult(ok: true, value: v.arm_Map_value.value))
      of typeof(v.kind).Map_failure:
        let f = v.arm_Map_failure.failure
        ok(
          RlnBackendResult(
            ok: false,
            errClass: mapFailureClass(f.class.kind),
            errKind: mapFailureKind(f.kind.kind),
            errMessage: f.message.get(""),
          )
        )

  case op
  of RlnBackendOp.roGetMembershipState:
    return unpack(
      invokeAsync(
        h,
        RlnGetMembershipStateRequest(
          registry_id: registryId, rln_identifier_hex: rlnIdentifier
        ),
        timeoutMs,
      )
    )
  of RlnBackendOp.roGetEpochQuota:
    return unpack(
      invokeAsync(
        h,
        RlnGetEpochQuotaRequest(
          registry_id: registryId,
          rln_identifier_hex: rlnIdentifier,
          timestamp: timestamp,
        ),
        timeoutMs,
      )
    )
  of RlnBackendOp.roGenerateProof:
    return unpack(
      invokeAsync(
        h,
        RlnGenerateProofRequest(
          registry_id: registryId,
          rln_identifier_hex: rlnIdentifier,
          signal_hex: signalHex,
          timestamp: timestamp,
        ),
        timeoutMs,
      )
    )
  of RlnBackendOp.roValidateProof:
    return unpack(
      invokeAsync(
        h,
        RlnValidateProofRequest(
          registry_id: registryId,
          rln_identifier_hex: rlnIdentifier,
          signal_hex: signalHex,
          timestamp: timestamp,
          proof_json: proofJson,
        ),
        timeoutMs,
      )
    )
  of RlnBackendOp.roGetRegistryParameters:
    return unpack(
      invokeAsync(
        h,
        RlnGetRegistryParametersRequest(
          registry_id: registryId, rln_identifier_hex: rlnIdentifier
        ),
        timeoutMs,
      )
    )

proc runRlnCall(
    reqId: uint64,
    dialect: RlnDialect,
    op: RlnBackendOp,
    registryId, rlnIdentifier, signalHex, timestamp, proofJson: string,
    timeoutMs: uint64,
) {.async: (raises: []).} =
  var reply = ""
  try:
    let outcome = await invokeRlnBackend(
      op, registryId, rlnIdentifier, signalHex, timestamp, proofJson, timeoutMs
    )
    reply = toReply(dialect, outcome)
  except CancelledError:
    gRln.pending.del(reqId)
    return
  except CatchableError as e:
    reply = formatErrorReply(dialect, "transient", "provider_failure", e.msg)
  if not gRln.pending.hasKey(reqId):
    # Already answered (e.g., route end) or closed; drop cleanly.
    return
  gRln.pending.del(reqId)
  if gRln.closed:
    return
  discard logosdelivery_rln_response(reqId, reply.cstring)

proc dispatchRln(
    reqId: uint64,
    dialect: RlnDialect,
    op: RlnBackendOp,
    registryId, rlnIdentifier, signalHex, timestamp, proofJson: string,
    timeoutMs: uint64,
) =
  if gRln.closed or not gRln.installed:
    let reply = formatErrorReply(dialect, "not_ready", "stopping", "delivery_module is stopping")
    discard logosdelivery_rln_response(reqId, reply.cstring)
    return
  if gRln.pending.len >= gRln.maxPending:
    inc gRln.refusedCount
    let reply = formatErrorReply(
      dialect,
      "transient",
      "provider_failure",
      "RLN bridge pending call limit reached (" & $gRln.maxPending & ")",
    )
    discard logosdelivery_rln_response(reqId, reply.cstring)
    return
  let fut = runRlnCall(
    reqId, dialect, op, registryId, rlnIdentifier, signalHex, timestamp, proofJson,
    timeoutMs,
  )
  gRln.pending[reqId] = PendingCall(reqId: reqId, dialect: dialect, task: fut)

# --- C callbacks installed into logos-delivery (all run on the module thread) ---

proc onGetMembershipState(
    reqId: uint64, userData: pointer
) {.
  cdecl,
  gcsafe,
  raises: [],
  lcnOwnRuntime: "logos-delivery RLN plugin callback runs on the confined module thread (G533)"
.} =
  dispatchRln(
    reqId,
    RlnDialect.rdTstr,
    RlnBackendOp.roGetMembershipState,
    gRln.rlnSettings.registryId,
    gRln.rlnSettings.rlnIdentifier,
    "",
    "",
    "",
    gRln.registryTimeoutMs,
  )

proc onGetEpochQuota(
    reqId: uint64, timestamp: uint64, userData: pointer
) {.
  cdecl,
  gcsafe,
  raises: [],
  lcnOwnRuntime: "logos-delivery RLN plugin callback runs on the confined module thread (G533)"
.} =
  dispatchRln(
    reqId,
    RlnDialect.rdResultEnvelope,
    RlnBackendOp.roGetEpochQuota,
    gRln.rlnSettings.registryId,
    gRln.rlnSettings.rlnIdentifier,
    "",
    $timestamp,
    "",
    gRln.localTimeoutMs,
  )

proc onGenerateProof(
    reqId: uint64, signalHex: cstring, timestamp: uint64, userData: pointer
) {.
  cdecl,
  gcsafe,
  raises: [],
  lcnOwnRuntime: "logos-delivery RLN plugin callback runs on the confined module thread (G533)"
.} =
  # Copy borrowed cstring before returning (liblogosdelivery_rln.h:15-16).
  let sig = if signalHex.isNil: "" else: $signalHex
  dispatchRln(
    reqId,
    RlnDialect.rdResultEnvelope,
    RlnBackendOp.roGenerateProof,
    gRln.rlnSettings.registryId,
    gRln.rlnSettings.rlnIdentifier,
    sig,
    $timestamp,
    "",
    gRln.registryTimeoutMs,
  )

proc onValidateProof(
    reqId: uint64,
    signalHex: cstring,
    timestamp: uint64,
    proofJson: cstring,
    userData: pointer,
) {.
  cdecl,
  gcsafe,
  raises: [],
  lcnOwnRuntime: "logos-delivery RLN plugin callback runs on the confined module thread (G533)"
.} =
  let sig = if signalHex.isNil: "" else: $signalHex
  let proof = if proofJson.isNil: "" else: $proofJson
  dispatchRln(
    reqId,
    RlnDialect.rdResultEnvelope,
    RlnBackendOp.roValidateProof,
    gRln.rlnSettings.registryId,
    gRln.rlnSettings.rlnIdentifier,
    sig,
    $timestamp,
    proof,
    gRln.localTimeoutMs,
  )

proc onMixRlnCall(
    reqId: uint64, methodName, argsJson: cstring, userData: pointer
) {.
  cdecl,
  gcsafe,
  raises: [],
  lcnOwnRuntime: "logos-delivery Mix RLN callback runs on the confined module thread (G533)"
.} =
  let meth = if methodName.isNil: "" else: $methodName
  let rawArgs = if argsJson.isNil: "[]" else: $argsJson
  var args: JsonNode
  try:
    args = parseJson(rawArgs)
  except CatchableError as e:
    let reply = formatErrorReply(
      RlnDialect.rdResultEnvelope, "permanent", "invalid_argument", "bad Mix RLN args: " & e.msg
    )
    discard logosdelivery_rln_response(reqId, reply.cstring)
    return

  if args.kind != JArray:
    let reply = formatErrorReply(
      RlnDialect.rdResultEnvelope,
      "permanent",
      "invalid_argument",
      "Mix RLN args must be a JSON array",
    )
    discard logosdelivery_rln_response(reqId, reply.cstring)
    return

  proc argStr(idx: int, fallback = ""): string =
    if idx < args.len:
      if args[idx].kind == JString:
        return args[idx].getStr()
      elif args[idx].kind == JInt:
        return $args[idx].getBiggestInt()
      else:
        return $args[idx]
    fallback

  case meth
  of "get_registry_parameters":
    let reg = argStr(0, gRln.mixSettings.registryId)
    let idHex = argStr(1, gRln.mixSettings.rlnIdentifier)
    dispatchRln(
      reqId,
      RlnDialect.rdResultEnvelope,
      RlnBackendOp.roGetRegistryParameters,
      reg,
      idHex,
      "",
      "",
      "",
      gRln.registryTimeoutMs,
    )
  of "generate_proof":
    # args: [registry_id, rln_identifier_hex, signal_hex, timestamp]
    let reg = argStr(0, gRln.mixSettings.registryId)
    let idHex = argStr(1, gRln.mixSettings.rlnIdentifier)
    let sig = argStr(2)
    let ts = argStr(3)
    dispatchRln(
      reqId,
      RlnDialect.rdResultEnvelope,
      RlnBackendOp.roGenerateProof,
      reg,
      idHex,
      sig,
      ts,
      "",
      gRln.registryTimeoutMs,
    )
  of "validate_proof":
    # args: [registry_id, rln_identifier_hex, signal_hex, timestamp, proof_json]
    let reg = argStr(0, gRln.mixSettings.registryId)
    let idHex = argStr(1, gRln.mixSettings.rlnIdentifier)
    let sig = argStr(2)
    let ts = argStr(3)
    let proof = argStr(4)
    dispatchRln(
      reqId,
      RlnDialect.rdResultEnvelope,
      RlnBackendOp.roValidateProof,
      reg,
      idHex,
      sig,
      ts,
      proof,
      gRln.localTimeoutMs,
    )
  else:
    let reply = formatErrorReply(
      RlnDialect.rdResultEnvelope,
      "permanent",
      "invalid_argument",
      "unknown Mix RLN method: " & meth,
    )
    discard logosdelivery_rln_response(reqId, reply.cstring)

# --- Public lifecycle and inspection ------------------------------------------

proc installRlnBridge*(
    routeSet: RouteSet,
    rln: RlnSettings,
    mixRln: MixRlnSettings,
    log: proc(msg: string) {.gcsafe, raises: [].} = nil,
    standin: RlnStandinBackend = nil,
    maxPending = DefaultMaxPendingPluginCalls,
    localTimeoutMs = RlnLocalCallTimeoutMs,
    registryTimeoutMs = RlnRegistryCallTimeoutMs,
) =
  gRln = RlnBridgeState(
    installed: true,
    closed: false,
    rlnSettings: rln,
    mixSettings: mixRln,
    routeSet: routeSet,
    standin: standin,
    pending: initTable[uint64, PendingCall](),
    maxPending: max(1, maxPending),
    refusedCount: 0,
    localTimeoutMs: localTimeoutMs,
    registryTimeoutMs: registryTimeoutMs,
    logFn: log,
  )
  if rln.enabled:
    gRln.plugin = LogosDeliveryRlnPlugin(
      get_membership_state: onGetMembershipState,
      get_epoch_quota: onGetEpochQuota,
      generate_proof: onGenerateProof,
      validate_proof: onValidateProof,
    )
    discard logosdelivery_rln_set_plugin(addr gRln.plugin, nil)
  else:
    discard logosdelivery_rln_set_plugin(nil, nil)

  if mixRln.enabled:
    discard logosdelivery_mix_rln_set_callback(onMixRlnCall, nil)
  else:
    discard logosdelivery_mix_rln_set_callback(nil, nil)

proc uninstallRlnBridge*() =
  gRln.closed = true
  gRln.installed = false
  discard logosdelivery_rln_set_plugin(nil, nil)
  discard logosdelivery_mix_rln_set_callback(nil, nil)
  for _, item in gRln.pending:
    if not item.task.isNil and not item.task.finished():
      item.task.cancelSoon()
  gRln.pending.clear()
  gRln.rlnRoute = nil
  gRln.endedRoute = nil
  gRln.opening = nil
  gRln.standin = nil
  gRln.routeSet = nil

proc rlnRefusedCalls*(): uint64 =
  gRln.refusedCount

proc rlnPendingCalls*(): int =
  gRln.pending.len

proc simulateRlnRouteDrop*(reason = "simulated route drop") =
  ## Implementation-test helper: triggers the exact same route-end path as
  ## `onRlnRouteEnd` (F6).
  failPendingTransient(reason)

proc setRlnStandin*(standin: RlnStandinBackend) =
  ## Implementation-test helper: swaps the stand-in provider (e.g. after simulated drop).
  gRln.standin = standin
