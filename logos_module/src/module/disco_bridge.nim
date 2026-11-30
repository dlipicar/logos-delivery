## Service-discovery plugin bridge from logos-delivery's discovery worker thread to
## `libp2p_module` over a Runtime route (plan §3.2, §7.2d; DECISIONS G534, F5, F6, F7;
## owner Q4 (a)).
##
## Satisfies all six of Fable's conditions (F5):
## 1. One C shared-memory slot (`allocShared0`) per call, with three states under
##    `gDiscoLock`: `ssWaiting`, `ssAnswered`, `ssAbandoned`. Never on the worker's
##    stack. Whoever sees the other side gone frees the slot.
## 2. No Nim heap value crosses threads: arguments, JSON output, and error strings use
##    C shared memory (`allocShared0`/`deallocShared`); `epFreeString` frees with the
##    same allocator.
## 3. Waiting slots sit in an intrusive linked list (`gWaitingHead`) under `gDiscoLock`,
##    woken via `pthread_cond_signal`. `wakeWaitingDiscoVerbs` wakes all waiting verbs
##    with an error before `node.stop()`, and `closeDiscoBridge` marks `gClosed = true`
##    so any verb arriving after returns an error immediately.
## 4. Declared `requestTimeoutMs = 30_000`; worker waits `25_000` ms for regular verbs,
##    `18_000` ms for `start` (< delivery's 20 s), and `5_000` ms for `stop` /
##    `stopAdvertising` (F7).
## 5. Static bridge state is never freed (safe if an abandoned worker calls after destroy).
## 6. `start` is idempotent: calling it twice without an intervening `stop` succeeds.
##
## Provider restart & leases (F6):
## - Advertisements and interests handed to the bridge are recorded on the module thread
##   and replayed on the new route if `libp2p_module` restarts.
## - Active advertisements have a lease (`DefaultAdLeaseMs = 120_000`) renewed every
##   `leaseMs div 2` while the route lives.

{.push raises: [], gcsafe.}

import std/[base64, json, locks, posix, sets, tables]
import pkg/chronos
import pkg/results

import logos_sdk_common/base/entry
import logos_sdk_common/cbor
import logos_sdk_common/iface/[accept, surface]
import logos_sdk/kit/routes

import logos_delivery/waku/discovery/plugin/service_discovery_accessor

import ../../generated/[delivery_module_kit, libp2p_module_calls]

const
  Libp2pContractText* = staticRead("../../contracts/libp2p_module.cddl")
  DeclaredRequestTimeoutMs* = 30_000'u32
  DefaultVerbWaitMs* = 25_000'u64
  StartVerbWaitMs* = 18_000'u64
  StopVerbWaitMs* = 5_000'u64
  DefaultAdLeaseMs* = 120_000'u32
  MaxErrTextLen = 511

type
  DiscoVerb* {.pure.} = enum
    dvStart
    dvStop
    dvLookup
    dvRandomLookup
    dvStartAdvertising
    dvStopAdvertising
    dvRegisterInterest
    dvUnregisterInterest

  SlotState {.pure.} = enum
    ssWaiting
    ssAnswered
    ssAbandoned

  DiscoSlot = object
    state: SlotState
    verb: DiscoVerb
    keyBuf: cstring
    dataBuf: ptr UncheckedArray[uint8]
    dataLen: csize_t
    recordBuf: ptr UncheckedArray[uint8]
    recordLen: csize_t
    limit: int64
    rc: cint
    outJson: cstring
    errBuf: array[MaxErrTextLen + 1, char]
    cond: PthreadCond
    inWaitingList: bool
    prevWaiting: ptr DiscoSlot
    nextWaiting: ptr DiscoSlot

  AdEntry = object
    data: seq[byte]
    record: seq[byte]
    leaseMs: uint32

  ## Optional test-only poster hook (`nil` in production, where `Poster.post` is used).
  DiscoPostOverride* = proc(
    fn: PostFn, payload: pointer
  ) {.cdecl, gcsafe, raises: [].}

  ## Optional in-process stand-in backend for implementation tests (`nil` in production).
  DiscoStandinBackend* = ref object of RootObj
    onStart*: proc(): Future[Result[void, string]] {.async: (raises: [CancelledError]), gcsafe.}
    onStop*: proc(): Future[Result[void, string]] {.async: (raises: [CancelledError]), gcsafe.}
    onLookup*: proc(
      serviceId: string, limit: uint32, deadlineMs: uint32
    ): Future[Result[seq[Libp2pPeerRecord], string]] {.
      async: (raises: [CancelledError]), gcsafe
    .}
    onRandomLookup*: proc(
      deadlineMs: uint32
    ): Future[Result[seq[Libp2pPeerRecord], string]] {.
      async: (raises: [CancelledError]), gcsafe
    .}
    onStartAdvertising*: proc(
      serviceId: string, data, record: seq[byte], leaseMs: uint32
    ): Future[Result[uint32, string]] {.async: (raises: [CancelledError]), gcsafe.}
    onRenewAdvertising*: proc(
      serviceId: string, leaseMs: uint32
    ): Future[Result[uint32, string]] {.async: (raises: [CancelledError]), gcsafe.}
    onStopAdvertising*: proc(
      serviceId: string
    ): Future[Result[bool, string]] {.async: (raises: [CancelledError]), gcsafe.}
    onRegisterInterest*: proc(
      serviceId: string
    ): Future[Result[void, string]] {.async: (raises: [CancelledError]), gcsafe.}
    onUnregisterInterest*: proc(
      serviceId: string
    ): Future[Result[void, string]] {.async: (raises: [CancelledError]), gcsafe.}

  EstablishState = ref object
    fut: Future[Result[LogosNSRuntimeControlEstablishRouteResponse, InvocationFailure]].Raising(
      []
    )

  DiscoModuleState = object
    routeSet: RouteSet
    libp2pRoute: RouteHandle
    endedRoute: RouteHandle
    opening: Future[Result[RouteHandle, InvocationFailure]].Raising([])
    libp2pRoot: ContractRoot
    libp2pSchema: seq[byte]
    started: bool
    needsReplay: bool
    ads: Table[string, AdEntry]
    interests: HashSet[string]
    renewLoop: Future[void]
    adLeaseMs: uint32
    standin: DiscoStandinBackend
    logFn: proc(msg: string) {.gcsafe, raises: [].}

# --- Static cross-thread state (F5 condition 5: never freed) ------------------

var
  gDiscoLock: Lock
  gDiscoClosed: bool = true
  gDiscoPoster: Poster
  gDiscoPostOverride: DiscoPostOverride = nil
  gWaitingHead: ptr DiscoSlot = nil
  gDiscoPlugin: ServiceDiscoveryPlugin
  gVerbWaitMs: uint64 = DefaultVerbWaitMs
  gStartWaitMs: uint64 = StartVerbWaitMs
  gStopWaitMs: uint64 = StopVerbWaitMs

initLock(gDiscoLock)

# Module-thread-only state (never touched by the discovery worker thread).
var gDisco {.threadvar.}: DiscoModuleState

proc note(msg: string) =
  if not gDisco.logFn.isNil:
    gDisco.logFn(msg)

# --- Low-level C helpers (F5 condition 2: no Nim heap) ------------------------

proc cPthreadCondInit(
    cond: ptr PthreadCond, attr: pointer
): cint {.importc: "pthread_cond_init", header: "<pthread.h>".}

proc cPthreadCondDestroy(
    cond: ptr PthreadCond
): cint {.importc: "pthread_cond_destroy", header: "<pthread.h>".}

proc cPthreadCondSignal(
    cond: ptr PthreadCond
): cint {.importc: "pthread_cond_signal", header: "<pthread.h>".}

proc cPthreadCondTimedwait(
    cond: ptr PthreadCond, mutex: ptr Lock, abstime: ptr Timespec
): cint {.importc: "pthread_cond_timedwait", header: "<pthread.h>".}

proc cClockGettime(
    clkId: ClockId, tp: ptr Timespec
): cint {.importc: "clock_gettime", header: "<time.h>".}

proc copyCStrInto(dst: var openArray[char], src: cstring) =
  var i = 0
  if not src.isNil:
    while i < dst.len - 1 and src[i] != '\0':
      dst[i] = src[i]
      inc i
  dst[i] = '\0'

proc writeErrBuf(errBuf: cstring, errBufLen: csize_t, msg: cstring) =
  if errBuf.isNil or errBufLen == 0:
    return
  let dst = cast[ptr UncheckedArray[char]](errBuf)
  var i = 0
  let maxLen = int(errBufLen) - 1
  if not msg.isNil:
    while i < maxLen and msg[i] != '\0':
      dst[i] = msg[i]
      inc i
  dst[i] = '\0'

proc dupSharedCStr(s: cstring): cstring =
  if s.isNil:
    return nil
  let n = s.len
  let p = cast[ptr UncheckedArray[char]](allocShared0(n + 1))
  if n > 0:
    copyMem(p, s, n)
  cast[cstring](p)

proc dupSharedBytes(src: ptr UncheckedArray[uint8], n: csize_t): ptr UncheckedArray[uint8] =
  if src.isNil or n == 0:
    return nil
  let p = cast[ptr UncheckedArray[uint8]](allocShared0(int(n)))
  copyMem(p, src, int(n))
  p

proc freeSlotLocked(slot: ptr DiscoSlot) =
  ## Frees a slot once both sides have finished with it. Must be called outside lock
  ## or after unlinking; destroys condvar and frees all C shared buffers.
  if not slot.keyBuf.isNil:
    deallocShared(slot.keyBuf)
    slot.keyBuf = nil
  if not slot.dataBuf.isNil:
    deallocShared(slot.dataBuf)
    slot.dataBuf = nil
  if not slot.recordBuf.isNil:
    deallocShared(slot.recordBuf)
    slot.recordBuf = nil
  if not slot.outJson.isNil:
    deallocShared(slot.outJson)
    slot.outJson = nil
  discard cPthreadCondDestroy(addr slot.cond)
  deallocShared(slot)

proc linkWaiting(slot: ptr DiscoSlot) =
  ## Caller holds gDiscoLock.
  slot.prevWaiting = nil
  slot.nextWaiting = gWaitingHead
  if not gWaitingHead.isNil:
    gWaitingHead.prevWaiting = slot
  gWaitingHead = slot
  slot.inWaitingList = true

proc unlinkWaiting(slot: ptr DiscoSlot) =
  ## Caller holds gDiscoLock.
  if not slot.inWaitingList:
    return
  if not slot.prevWaiting.isNil:
    slot.prevWaiting.nextWaiting = slot.nextWaiting
  else:
    gWaitingHead = slot.nextWaiting
  if not slot.nextWaiting.isNil:
    slot.nextWaiting.prevWaiting = slot.prevWaiting
  slot.prevWaiting = nil
  slot.nextWaiting = nil
  slot.inWaitingList = false

proc answerSlot(slot: ptr DiscoSlot, rc: cint, jsonStr: string, errMsg: string) =
  ## Module thread (or stop drain) delivers an answer to `slot`.
  ## If the worker already abandoned the slot, frees it here (F5 condition 1).
  var toFree: ptr DiscoSlot = nil
  var jsonBuf: cstring = nil
  if rc == LdDiscoOk and jsonStr.len > 0:
    jsonBuf = cast[cstring](allocShared0(jsonStr.len + 1))
    copyMem(jsonBuf, unsafeAddr jsonStr[0], jsonStr.len)
  acquire(gDiscoLock)
  case slot.state
  of SlotState.ssWaiting:
    unlinkWaiting(slot)
    slot.state = SlotState.ssAnswered
    slot.rc = rc
    slot.outJson = jsonBuf
    jsonBuf = nil
    if errMsg.len > 0:
      copyCStrInto(slot.errBuf, errMsg.cstring)
    else:
      slot.errBuf[0] = '\0'
    discard cPthreadCondSignal(addr slot.cond)
  of SlotState.ssAbandoned:
    unlinkWaiting(slot)
    toFree = slot
  of SlotState.ssAnswered:
    # Already answered (e.g., by wakeWaiting); ignore late answer.
    discard
  release(gDiscoLock)
  if not jsonBuf.isNil:
    deallocShared(jsonBuf)
  if not toFree.isNil:
    freeSlotLocked(toFree)

proc encodePeerRecordsJson*(records: seq[Libp2pPeerRecord]): string =
  ## Encodes libp2p_module's peer records into the JSON array `service_discovery_worker.nim`
  ## expects (`{peerId, seqNo, addrs, services:[{id, data:<base64>}]}`).
  var arr = newJArray()
  for rec in records:
    var addrs = newJArray()
    for a in rec.addrs:
      addrs.add(%a)
    var svcs = newJArray()
    for s in rec.services:
      var sObj = %*{"id": s.id}
      if s.data.isSome() and s.data.get().len > 0:
        sObj["data"] = %base64.encode(s.data.get())
      svcs.add(sObj)
    arr.add(
      %*{
        "peerId": rec.peer_id,
        "seqNo": rec.seq_no,
        "addrs": addrs,
        "services": svcs,
      }
    )
  $arr

# --- Module thread: libp2p_module route, replay, and lease renewal ------------

proc libp2pContract(): Result[(ContractRoot, seq[byte]), string] =
  if gDisco.libp2pSchema.len > 0:
    return ok((gDisco.libp2pRoot, gDisco.libp2pSchema))
  let set = ?acceptContractSet(Libp2pContractText)
  let schema = encodeCbor(?schemaResponse(set, set.primary.root))
  gDisco.libp2pRoot = set.primary.root
  gDisco.libp2pSchema = schema
  ok((gDisco.libp2pRoot, gDisco.libp2pSchema))

proc onLibp2pRouteEnd(code: ErrorCode, user: pointer) {.nimcall, gcsafe, raises: [].} =
  ## Provider went away (F6): mark handle for release outside this callback and flag
  ## active advertisements & interests for replay on the next route.
  if not gDisco.libp2pRoute.isNil:
    gDisco.endedRoute = gDisco.libp2pRoute
  gDisco.libp2pRoute = nil
  if gDisco.ads.len > 0 or gDisco.interests.len > 0:
    gDisco.needsReplay = true
  note("the route to libp2p_module ended (" & $code & ")")

proc onEstablished(
    outcome: Result[LogosNSRuntimeControlEstablishRouteResponse, InvocationFailure],
    user: pointer,
) {.nimcall, gcsafe, raises: [].} =
  let s {.cursor.} = cast[EstablishState](user)
  if not s.fut.finished():
    s.fut.complete(outcome)

proc openLibp2pRoute(): Future[Result[RouteHandle, InvocationFailure]] {.async: (raises: []).} =
  if gDisco.routeSet.isNil:
    return err(failure(ecNotReady, "libp2p_module route set is not open"))
  let (root, schema) = libp2pContract().valueOr:
    return err(failure(ecModule, "libp2p_module contract: " & error))
  let req = LogosNSRuntimeControlEstablishRouteRequest(
    request_key: freshKey(),
    contract: SchemaCommitment(schema_root: @root),
    cardinality: LogosNSRuntimeControlProviderRequirementCardinality(
      kind: Cardinality.Single
    ),
    provider: Opt.none(LogosNSRuntimeModuleProviderAddress),
    access: LogosNSRuntimeControlRouteAccess(),
  )
  let s = EstablishState(
    fut: Future[Result[LogosNSRuntimeControlEstablishRouteResponse, InvocationFailure]].Raising(
      []
    ).init("delivery_module.libp2p.establish", {FutureFlag.OwnCancelSchedule})
  )
  GC_ref(s)
  let c = gDisco.routeSet.prepareRc(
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
  discard gDisco.routeSet.release(c)
  GC_unref(s)
  let r = ?resp
  if r.continuations.len > 0 or r.routes.len != 1:
    return err(
      failure(
        ecModule,
        "establish_route answered " & $r.routes.len & " routes and " &
          $r.continuations.len & " continuations for libp2p_module",
      )
    )
  let rec = r.routes[0]
  if rec.state.kind != LogosNSRuntimeControlRouteStateKind.Ready:
    return err(failure(ecNotReady, "the route to libp2p_module is " & $rec.state.kind))
  gDisco.routeSet.materialize(rec.route, root, schema, onLibp2pRouteEnd, nil)

proc ensureLibp2pRoute(): Future[Result[RouteHandle, InvocationFailure]] {.async: (raises: []).} =
  if not gDisco.endedRoute.isNil:
    discard gDisco.routeSet.release(gDisco.endedRoute)
    gDisco.endedRoute = nil
  if not gDisco.libp2pRoute.isNil:
    return ok(gDisco.libp2pRoute)
  if gDisco.opening.isNil or gDisco.opening.finished():
    gDisco.opening = openLibp2pRoute()
  let fut = gDisco.opening
  let r = await fut
  if r.isOk and gDisco.libp2pRoute.isNil:
    gDisco.libp2pRoute = r.get
  if gDisco.libp2pRoute.isNil:
    return err(
      if r.isErr: r.error else: failure(ecNotReady, "the route to libp2p_module ended")
    )
  ok(gDisco.libp2pRoute)

proc callStartAd(
    serviceId: string, data, record: seq[byte], leaseMs: uint32, timeoutMs: uint64
): Future[Result[uint32, string]] {.async: (raises: [CancelledError]).} =
  if not gDisco.standin.isNil:
    let fut = gDisco.standin.onStartAdvertising(serviceId, data, record, leaseMs)
    if not await withTimeout(fut, chronos.milliseconds(int64(timeoutMs))):
      fut.cancelSoon()
      return err("disco_start_advertising timed out")
    return await fut
  let h = (await ensureLibp2pRoute()).valueOr:
    return err(error.message.get($error.code))
  let req = Libp2pDiscoStartAdvertisingRequest(
    service_id: serviceId,
    data: if data.len > 0: Opt.some(data) else: Opt.none(seq[byte]),
    record: if record.len > 0: Opt.some(record) else: Opt.none(seq[byte]),
    lease_ms: Opt.some(leaseMs),
  )
  let res = (await invokeAsync(h, req, timeoutMs)).valueOr:
    return err(error.message.get($error.code))
  case res.kind
  of Libp2pDiscoStartAdvertisingResponseKind.Map_lease_ms:
    ok(res.arm_Map_lease_ms.lease_ms)
  of Libp2pDiscoStartAdvertisingResponseKind.Map_failure:
    err(res.arm_Map_failure.failure.detail.get($res.arm_Map_failure.failure.code.kind))

proc callRenewAd(
    serviceId: string, leaseMs: uint32, timeoutMs: uint64
): Future[Result[uint32, string]] {.async: (raises: [CancelledError]).} =
  if not gDisco.standin.isNil:
    let fut = gDisco.standin.onRenewAdvertising(serviceId, leaseMs)
    if not await withTimeout(fut, chronos.milliseconds(int64(timeoutMs))):
      fut.cancelSoon()
      return err("disco_renew_advertising timed out")
    return await fut
  let h = (await ensureLibp2pRoute()).valueOr:
    return err(error.message.get($error.code))
  let req = Libp2pDiscoRenewAdvertisingRequest(
    service_id: serviceId, lease_ms: Opt.some(leaseMs)
  )
  let res = (await invokeAsync(h, req, timeoutMs)).valueOr:
    return err(error.message.get($error.code))
  case res.kind
  of Libp2pDiscoRenewAdvertisingResponseKind.Map_lease_ms:
    ok(res.arm_Map_lease_ms.lease_ms)
  of Libp2pDiscoRenewAdvertisingResponseKind.Map_failure:
    err(res.arm_Map_failure.failure.detail.get($res.arm_Map_failure.failure.code.kind))

proc callStopAd(
    serviceId: string, timeoutMs: uint64
): Future[Result[bool, string]] {.async: (raises: [CancelledError]).} =
  if not gDisco.standin.isNil:
    let fut = gDisco.standin.onStopAdvertising(serviceId)
    if not await withTimeout(fut, chronos.milliseconds(int64(timeoutMs))):
      fut.cancelSoon()
      return err("disco_stop_advertising timed out")
    return await fut
  let h = (await ensureLibp2pRoute()).valueOr:
    return err(error.message.get($error.code))
  let res = (await invokeAsync(h, Libp2pDiscoStopAdvertisingRequest(service_id: serviceId), timeoutMs)).valueOr:
    return err(error.message.get($error.code))
  case res.kind
  of Libp2pDiscoStopAdvertisingResponseKind.Map_was_advertised:
    ok(res.arm_Map_was_advertised.was_advertised)
  of Libp2pDiscoStopAdvertisingResponseKind.Map_failure:
    err(res.arm_Map_failure.failure.detail.get($res.arm_Map_failure.failure.code.kind))

proc callRegisterInterest(
    serviceId: string, timeoutMs: uint64
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  if not gDisco.standin.isNil:
    let fut = gDisco.standin.onRegisterInterest(serviceId)
    if not await withTimeout(fut, chronos.milliseconds(int64(timeoutMs))):
      fut.cancelSoon()
      return err("disco_register_interest timed out")
    return await fut
  let h = (await ensureLibp2pRoute()).valueOr:
    return err(error.message.get($error.code))
  let res = (await invokeAsync(h, Libp2pDiscoRegisterInterestRequest(service_id: serviceId), timeoutMs)).valueOr:
    return err(error.message.get($error.code))
  case res.kind
  of Libp2pDiscoRegisterInterestResponseKind.Map:
    ok()
  of Libp2pDiscoRegisterInterestResponseKind.Map_failure:
    err(res.arm_Map_failure.failure.detail.get($res.arm_Map_failure.failure.code.kind))

proc callUnregisterInterest(
    serviceId: string, timeoutMs: uint64
): Future[Result[void, string]] {.async: (raises: [CancelledError]).} =
  if not gDisco.standin.isNil:
    let fut = gDisco.standin.onUnregisterInterest(serviceId)
    if not await withTimeout(fut, chronos.milliseconds(int64(timeoutMs))):
      fut.cancelSoon()
      return err("disco_unregister_interest timed out")
    return await fut
  let h = (await ensureLibp2pRoute()).valueOr:
    return err(error.message.get($error.code))
  let res = (await invokeAsync(h, Libp2pDiscoUnregisterInterestRequest(service_id: serviceId), timeoutMs)).valueOr:
    return err(error.message.get($error.code))
  case res.kind
  of Libp2pDiscoUnregisterInterestResponseKind.Map:
    ok()
  of Libp2pDiscoUnregisterInterestResponseKind.Map_failure:
    err(res.arm_Map_failure.failure.detail.get($res.arm_Map_failure.failure.code.kind))

proc callLookup(
    serviceId: string, limit: uint32, deadlineMs: uint32, timeoutMs: uint64
): Future[Result[seq[Libp2pPeerRecord], string]] {.async: (raises: [CancelledError]).} =
  if not gDisco.standin.isNil:
    let fut = gDisco.standin.onLookup(serviceId, limit, deadlineMs)
    if not await withTimeout(fut, chronos.milliseconds(int64(timeoutMs))):
      fut.cancelSoon()
      return err("disco_lookup timed out")
    return await fut
  let h = (await ensureLibp2pRoute()).valueOr:
    return err(error.message.get($error.code))
  let req = Libp2pDiscoLookupRequest(
    service_id: serviceId,
    limit: if limit > 0: Opt.some(limit) else: Opt.none(uint32),
    deadline_ms: Opt.some(deadlineMs),
  )
  let res = (await invokeAsync(h, req, timeoutMs)).valueOr:
    return err(error.message.get($error.code))
  case res.kind
  of Libp2pDiscoLookupResponseKind.Map_records_timed_out:
    ok(res.arm_Map_records_timed_out.records)
  of Libp2pDiscoLookupResponseKind.Map_failure:
    err(res.arm_Map_failure.failure.detail.get($res.arm_Map_failure.failure.code.kind))

proc callRandomLookup(
    deadlineMs: uint32, timeoutMs: uint64
): Future[Result[seq[Libp2pPeerRecord], string]] {.async: (raises: [CancelledError]).} =
  if not gDisco.standin.isNil:
    let fut = gDisco.standin.onRandomLookup(deadlineMs)
    if not await withTimeout(fut, chronos.milliseconds(int64(timeoutMs))):
      fut.cancelSoon()
      return err("disco_random_lookup timed out")
    return await fut
  let h = (await ensureLibp2pRoute()).valueOr:
    return err(error.message.get($error.code))
  let req = Libp2pDiscoRandomLookupRequest(deadline_ms: Opt.some(deadlineMs))
  let res = (await invokeAsync(h, req, timeoutMs)).valueOr:
    return err(error.message.get($error.code))
  case res.kind
  of Libp2pDiscoRandomLookupResponseKind.Map_records_timed_out:
    ok(res.arm_Map_records_timed_out.records)
  of Libp2pDiscoRandomLookupResponseKind.Map_failure:
    err(res.arm_Map_failure.failure.detail.get($res.arm_Map_failure.failure.code.kind))

proc replayStateIfNeeded() {.async: (raises: [CancelledError]).} =
  ## Replays recorded advertisements and interests after a provider restart (F6, G534).
  if not gDisco.needsReplay:
    return
  gDisco.needsReplay = false
  var adsSnapshot: seq[(string, AdEntry)]
  for k, v in gDisco.ads:
    adsSnapshot.add((k, v))
  var interestsSnapshot: seq[string]
  for k in gDisco.interests:
    interestsSnapshot.add(k)
  var allOk = true
  for (serviceId, ad) in adsSnapshot:
    let r = await callStartAd(serviceId, ad.data, ad.record, ad.leaseMs, StopVerbWaitMs)
    if r.isErr:
      allOk = false
      note("replay advertisement '" & serviceId & "' failed: " & r.error)
  for serviceId in interestsSnapshot:
    let r = await callRegisterInterest(serviceId, StopVerbWaitMs)
    if r.isErr:
      allOk = false
      note("replay interest '" & serviceId & "' failed: " & r.error)
  if not allOk:
    gDisco.needsReplay = true

proc runLeaseRenewalLoop() {.async: (raises: []).} =
  ## Periodically renews active advertisement leases while the route lives (F6, G534).
  try:
    while gDisco.started:
      let intervalMs = max(50'u64, uint64(gDisco.adLeaseMs) div 2)
      await sleepAsync(chronos.milliseconds(int64(intervalMs)))
      if not gDisco.started:
        break
      if gDisco.needsReplay:
        await replayStateIfNeeded()
      var keys: seq[(string, uint32)]
      for k, v in gDisco.ads:
        keys.add((k, v.leaseMs))
      for (serviceId, leaseMs) in keys:
        if not gDisco.started:
          break
        let r = await callRenewAd(serviceId, leaseMs, StopVerbWaitMs)
        if r.isErr:
          note("renew advertisement '" & serviceId & "' failed: " & r.error)
          # If the provider restarted and lost the ad, replay will re-register it.
          gDisco.needsReplay = true
  except CancelledError:
    return

proc startRenewLoop() =
  if gDisco.renewLoop.isNil or gDisco.renewLoop.finished():
    gDisco.renewLoop = runLeaseRenewalLoop()

proc stopRenewLoop() =
  if not gDisco.renewLoop.isNil and not gDisco.renewLoop.finished():
    gDisco.renewLoop.cancelSoon()
  gDisco.renewLoop = nil

proc serveDiscoSlot(slot: ptr DiscoSlot) {.async: (raises: []).} =
  ## Runs one discovery verb on the module thread and answers `slot`.
  var
    verb: DiscoVerb
    key = ""
    data: seq[byte]
    record: seq[byte]
    limit = 0'i64
    stillWaiting = false

  acquire(gDiscoLock)
  if slot.state == SlotState.ssWaiting:
    stillWaiting = true
    verb = slot.verb
    if not slot.keyBuf.isNil:
      key = $slot.keyBuf
    if not slot.dataBuf.isNil and slot.dataLen > 0:
      data = newSeq[byte](int(slot.dataLen))
      copyMem(addr data[0], slot.dataBuf, int(slot.dataLen))
    if not slot.recordBuf.isNil and slot.recordLen > 0:
      record = newSeq[byte](int(slot.recordLen))
      copyMem(addr record[0], slot.recordBuf, int(slot.recordLen))
    limit = slot.limit
  release(gDiscoLock)

  if not stillWaiting:
    # Already abandoned or answered before we ran; clean up if abandoned.
    answerSlot(slot, LdDiscoError, "", "abandoned")
    return

  try:
    case verb
    of DiscoVerb.dvStart:
      # F5 condition 6: idempotent start.
      if not gDisco.standin.isNil:
        if not gDisco.standin.onStart.isNil:
          let r = await gDisco.standin.onStart()
          if r.isErr:
            answerSlot(slot, LdDiscoError, "", r.error)
            return
      else:
        let h = await ensureLibp2pRoute()
        if h.isErr:
          answerSlot(slot, LdDiscoError, "", h.error.message.get($h.error.code))
          return
      gDisco.started = true
      await replayStateIfNeeded()
      startRenewLoop()
      answerSlot(slot, LdDiscoOk, "", "")

    of DiscoVerb.dvStop:
      # F7: stop ends every advertisement this instance started (bounded at 5 s total),
      # then closes the route.
      stopRenewLoop()
      gDisco.started = false
      var adKeys: seq[string]
      for k in gDisco.ads.keys:
        adKeys.add(k)
      gDisco.ads.clear()
      gDisco.interests.clear()
      gDisco.needsReplay = false
      for k in adKeys:
        discard await callStopAd(k, StopVerbWaitMs)
      if not gDisco.standin.isNil and not gDisco.standin.onStop.isNil:
        discard await gDisco.standin.onStop()
      if not gDisco.libp2pRoute.isNil and not gDisco.routeSet.isNil:
        discard gDisco.routeSet.release(gDisco.libp2pRoute)
        gDisco.libp2pRoute = nil
      answerSlot(slot, LdDiscoOk, "", "")

    of DiscoVerb.dvLookup:
      await replayStateIfNeeded()
      let lim = if limit > 0: uint32(limit) else: 0'u32
      let dl = uint32(min(gVerbWaitMs - 1000'u64, 24_000'u64))
      let res = await callLookup(key, lim, max(1'u32, dl), gVerbWaitMs)
      if res.isErr:
        answerSlot(slot, LdDiscoError, "", res.error)
      else:
        answerSlot(slot, LdDiscoOk, encodePeerRecordsJson(res.get), "")

    of DiscoVerb.dvRandomLookup:
      await replayStateIfNeeded()
      let dl = uint32(min(gVerbWaitMs - 1000'u64, 24_000'u64))
      let res = await callRandomLookup(max(1'u32, dl), gVerbWaitMs)
      if res.isErr:
        answerSlot(slot, LdDiscoError, "", res.error)
      else:
        answerSlot(slot, LdDiscoOk, encodePeerRecordsJson(res.get), "")

    of DiscoVerb.dvStartAdvertising:
      await replayStateIfNeeded()
      let lease = gDisco.adLeaseMs
      gDisco.ads[key] = AdEntry(data: data, record: record, leaseMs: lease)
      let res = await callStartAd(key, data, record, lease, gVerbWaitMs)
      if res.isErr:
        answerSlot(slot, LdDiscoError, "", res.error)
      else:
        gDisco.ads[key] = AdEntry(data: data, record: record, leaseMs: res.get)
        answerSlot(slot, LdDiscoOk, "", "")

    of DiscoVerb.dvStopAdvertising:
      gDisco.ads.del(key)
      let res = await callStopAd(key, gStopWaitMs)
      if res.isErr:
        answerSlot(slot, LdDiscoError, "", res.error)
      else:
        answerSlot(slot, LdDiscoOk, "", "")

    of DiscoVerb.dvRegisterInterest:
      await replayStateIfNeeded()
      gDisco.interests.incl(key)
      let res = await callRegisterInterest(key, gVerbWaitMs)
      if res.isErr:
        answerSlot(slot, LdDiscoError, "", res.error)
      else:
        answerSlot(slot, LdDiscoOk, "", "")

    of DiscoVerb.dvUnregisterInterest:
      gDisco.interests.excl(key)
      let res = await callUnregisterInterest(key, gVerbWaitMs)
      if res.isErr:
        answerSlot(slot, LdDiscoError, "", res.error)
      else:
        answerSlot(slot, LdDiscoOk, "", "")
  except CancelledError:
    answerSlot(slot, LdDiscoError, "", "cancelled")
  except CatchableError as e:
    answerSlot(slot, LdDiscoError, "", e.msg)

proc onDiscoRequest(payload: pointer) {.lcnModuleThread.} =
  ## Poster target on the module thread.
  let slot = cast[ptr DiscoSlot](payload)
  if slot.isNil:
    return
  asyncSpawn serveDiscoSlot(slot)

# --- Worker-thread entry points (F5: NO Nim heap allocations!) ----------------

proc waitForSlot(slot: ptr DiscoSlot, waitMs: uint64): bool =
  ## Waits on `slot.cond` under `gDiscoLock` until answered or deadline expires.
  ## Returns true if answered, false if timed out (marking slot abandoned).
  var ts: Timespec
  discard cClockGettime(CLOCK_REALTIME, addr ts)
  let addSec = int64(waitMs div 1000'u64)
  let addNsec = int64(waitMs mod 1000'u64) * 1_000_000'i64
  var nsec = int64(ts.tv_nsec) + addNsec
  ts.tv_sec = Time(int64(ts.tv_sec) + addSec + (nsec div 1_000_000_000'i64))
  ts.tv_nsec = int(nsec mod 1_000_000_000'i64)
  while slot.state == SlotState.ssWaiting:
    let rc = cPthreadCondTimedwait(addr slot.cond, addr gDiscoLock, addr ts)
    if rc == ETIMEDOUT:
      break
  slot.state == SlotState.ssAnswered

proc callBridge(
    verb: DiscoVerb,
    key: cstring,
    data: ptr UncheckedArray[uint8],
    dataLen: csize_t,
    record: ptr UncheckedArray[uint8],
    recordLen: csize_t,
    limit: int64,
    outJson: ptr cstring,
    errBuf: cstring,
    errBufLen: csize_t,
): cint =
  ## Runs on delivery's discovery worker thread. Uses ONLY C shared memory, `gDiscoLock`,
  ## `pthread_cond_timedwait`, and `gDiscoPoster.post`. Never touches Nim GC heap (F5 #2).
  acquire(gDiscoLock)
  if gDiscoClosed:
    release(gDiscoLock)
    writeErrBuf(errBuf, errBufLen, "delivery_module discovery bridge is closed")
    return LdDiscoError
  let poster = gDiscoPoster
  let postOverride = gDiscoPostOverride
  let waitMs =
    case verb
    of DiscoVerb.dvStart: gStartWaitMs
    of DiscoVerb.dvStop, DiscoVerb.dvStopAdvertising: gStopWaitMs
    else: gVerbWaitMs

  let slot = cast[ptr DiscoSlot](allocShared0(sizeof(DiscoSlot)))
  discard cPthreadCondInit(addr slot.cond, nil)
  slot.state = SlotState.ssWaiting
  slot.verb = verb
  slot.keyBuf = dupSharedCStr(key)
  slot.dataBuf = dupSharedBytes(data, dataLen)
  slot.dataLen = dataLen
  slot.recordBuf = dupSharedBytes(record, recordLen)
  slot.recordLen = recordLen
  slot.limit = limit
  linkWaiting(slot)
  release(gDiscoLock)

  if not postOverride.isNil:
    postOverride(entered(onDiscoRequest).fn, cast[pointer](slot))
  else:
    poster.post(entered(onDiscoRequest), cast[pointer](slot))

  acquire(gDiscoLock)
  let answered = waitForSlot(slot, waitMs)
  if answered:
    unlinkWaiting(slot)
    let rc = slot.rc
    let jsonPtr = slot.outJson
    slot.outJson = nil
    var errCopy: array[MaxErrTextLen + 1, char]
    copyMem(addr errCopy[0], addr slot.errBuf[0], sizeof(errCopy))
    release(gDiscoLock)
    freeSlotLocked(slot)
    if rc == LdDiscoOk:
      if not outJson.isNil:
        if not jsonPtr.isNil:
          outJson[] = jsonPtr
        else:
          let empty = cast[ptr UncheckedArray[char]](allocShared0(3))
          empty[0] = '['
          empty[1] = ']'
          outJson[] = cast[cstring](empty)
      elif not jsonPtr.isNil:
        deallocShared(jsonPtr)
    else:
      if not jsonPtr.isNil:
        deallocShared(jsonPtr)
      writeErrBuf(errBuf, errBufLen, cast[cstring](addr errCopy[0]))
    return rc
  else:
    # Timed out: transition to ssAbandoned so the module thread frees it if it answers late.
    unlinkWaiting(slot)
    slot.state = SlotState.ssAbandoned
    release(gDiscoLock)
    writeErrBuf(errBuf, errBufLen, "discovery bridge call timed out")
    return LdDiscoError

proc epStart(
    ctx: pointer, errBuf: cstring, errBufLen: csize_t
): cint {.
  cdecl,
  gcsafe,
  raises: [],
  lcnNoNimHeap: "discovery worker thread: C shared memory, POSIX condvar, and kit poster only (F5)"
.} =
  callBridge(DiscoVerb.dvStart, nil, nil, 0, nil, 0, 0, nil, errBuf, errBufLen)

proc epStop(
    ctx: pointer, errBuf: cstring, errBufLen: csize_t
): cint {.
  cdecl,
  gcsafe,
  raises: [],
  lcnNoNimHeap: "discovery worker thread: C shared memory, POSIX condvar, and kit poster only (F5)"
.} =
  callBridge(DiscoVerb.dvStop, nil, nil, 0, nil, 0, 0, nil, errBuf, errBufLen)

proc epLookup(
    ctx: pointer,
    key: cstring,
    limit: int64,
    outJson: ptr cstring,
    errBuf: cstring,
    errBufLen: csize_t,
): cint {.
  cdecl,
  gcsafe,
  raises: [],
  lcnNoNimHeap: "discovery worker thread: C shared memory, POSIX condvar, and kit poster only (F5)"
.} =
  callBridge(DiscoVerb.dvLookup, key, nil, 0, nil, 0, limit, outJson, errBuf, errBufLen)

proc epRandomLookup(
    ctx: pointer, outJson: ptr cstring, errBuf: cstring, errBufLen: csize_t
): cint {.
  cdecl,
  gcsafe,
  raises: [],
  lcnNoNimHeap: "discovery worker thread: C shared memory, POSIX condvar, and kit poster only (F5)"
.} =
  callBridge(DiscoVerb.dvRandomLookup, nil, nil, 0, nil, 0, 0, outJson, errBuf, errBufLen)

proc epFreeString(
    ctx: pointer, s: cstring
) {.
  cdecl,
  gcsafe,
  raises: [],
  lcnNoNimHeap: "discovery worker thread: deallocShared matches bridge C allocator (F5)"
.} =
  if not s.isNil:
    deallocShared(s)

proc epStartAdvertising(
    ctx: pointer,
    key: cstring,
    data: ptr UncheckedArray[uint8],
    dataLen: csize_t,
    record: ptr UncheckedArray[uint8],
    recordLen: csize_t,
    errBuf: cstring,
    errBufLen: csize_t,
): cint {.
  cdecl,
  gcsafe,
  raises: [],
  lcnNoNimHeap: "discovery worker thread: C shared memory, POSIX condvar, and kit poster only (F5)"
.} =
  callBridge(
    DiscoVerb.dvStartAdvertising,
    key,
    data,
    dataLen,
    record,
    recordLen,
    0,
    nil,
    errBuf,
    errBufLen,
  )

proc epStopAdvertising(
    ctx: pointer, key: cstring, errBuf: cstring, errBufLen: csize_t
): cint {.
  cdecl,
  gcsafe,
  raises: [],
  lcnNoNimHeap: "discovery worker thread: C shared memory, POSIX condvar, and kit poster only (F5)"
.} =
  callBridge(DiscoVerb.dvStopAdvertising, key, nil, 0, nil, 0, 0, nil, errBuf, errBufLen)

proc epRegisterInterest(
    ctx: pointer, key: cstring, errBuf: cstring, errBufLen: csize_t
): cint {.
  cdecl,
  gcsafe,
  raises: [],
  lcnNoNimHeap: "discovery worker thread: C shared memory, POSIX condvar, and kit poster only (F5)"
.} =
  callBridge(DiscoVerb.dvRegisterInterest, key, nil, 0, nil, 0, 0, nil, errBuf, errBufLen)

proc epUnregisterInterest(
    ctx: pointer, key: cstring, errBuf: cstring, errBufLen: csize_t
): cint {.
  cdecl,
  gcsafe,
  raises: [],
  lcnNoNimHeap: "discovery worker thread: C shared memory, POSIX condvar, and kit poster only (F5)"
.} =
  callBridge(
    DiscoVerb.dvUnregisterInterest, key, nil, 0, nil, 0, 0, nil, errBuf, errBufLen
  )

# --- Public module-thread lifecycle & test hooks ------------------------------

proc initDiscoBridge*(
    routeSet: RouteSet,
    poster: Poster,
    log: proc(msg: string) {.gcsafe, raises: [].} = nil,
    standin: DiscoStandinBackend = nil,
    postOverride: DiscoPostOverride = nil,
    adLeaseMs = DefaultAdLeaseMs,
    requestTimeoutMs = DeclaredRequestTimeoutMs,
    verbWaitMs = DefaultVerbWaitMs,
    startWaitMs = StartVerbWaitMs,
    stopWaitMs = StopVerbWaitMs,
): ServiceDiscoveryPlugin =
  gDisco = DiscoModuleState(
    routeSet: routeSet,
    started: false,
    needsReplay: false,
    ads: initTable[string, AdEntry](),
    interests: initHashSet[string](),
    adLeaseMs: adLeaseMs,
    standin: standin,
    logFn: log,
  )
  acquire(gDiscoLock)
  gDiscoClosed = false
  gDiscoPoster = poster
  gDiscoPostOverride = postOverride
  gVerbWaitMs = verbWaitMs
  gStartWaitMs = startWaitMs
  gStopWaitMs = stopWaitMs
  gDiscoPlugin = ServiceDiscoveryPlugin(
    abiVersion: LdDiscoAbiVersion,
    pluginCtx: nil,
    requestTimeoutMs: requestTimeoutMs,
    start: epStart,
    stop: epStop,
    lookup: epLookup,
    randomLookup: epRandomLookup,
    freeString: epFreeString,
    startAdvertising: epStartAdvertising,
    stopAdvertising: epStopAdvertising,
    registerInterest: epRegisterInterest,
    unregisterInterest: epUnregisterInterest,
  )
  result = gDiscoPlugin
  release(gDiscoLock)

proc wakeWaitingDiscoVerbs*(reason: string): int =
  ## Wakes every currently waiting discovery verb with an error, keeping the bridge
  ## open so delivery's own `PluginStop` can still reach `libp2p_module` (F7, S3).
  var woken = 0
  acquire(gDiscoLock)
  while not gWaitingHead.isNil:
    let slot = gWaitingHead
    unlinkWaiting(slot)
    if slot.state == SlotState.ssWaiting:
      slot.state = SlotState.ssAnswered
      slot.rc = LdDiscoError
      copyCStrInto(slot.errBuf, reason.cstring)
      discard cPthreadCondSignal(addr slot.cond)
      inc woken
  release(gDiscoLock)
  woken

proc closeDiscoBridge*(reason = "delivery_module is destroyed"): int =
  ## Permanently closes the discovery bridge for this instance and wakes every waiting
  ## verb (F5 condition 3). Static state remains intact for any abandoned worker (F5 #5).
  stopRenewLoop()
  gDisco.started = false
  gDisco.ads.clear()
  gDisco.interests.clear()
  gDisco.needsReplay = false
  gDisco.libp2pRoute = nil
  gDisco.endedRoute = nil
  gDisco.opening = nil
  gDisco.standin = nil
  gDisco.routeSet = nil

  var woken = 0
  acquire(gDiscoLock)
  gDiscoClosed = true
  gDiscoPostOverride = nil
  while not gWaitingHead.isNil:
    let slot = gWaitingHead
    unlinkWaiting(slot)
    if slot.state == SlotState.ssWaiting:
      slot.state = SlotState.ssAnswered
      slot.rc = LdDiscoError
      copyCStrInto(slot.errBuf, reason.cstring)
      discard cPthreadCondSignal(addr slot.cond)
      inc woken
  release(gDiscoLock)
  woken

proc simulateLibp2pRouteDrop*() =
  ## Implementation-test helper: triggers the exact same replay flag as `onLibp2pRouteEnd` (F6).
  if gDisco.ads.len > 0 or gDisco.interests.len > 0:
    gDisco.needsReplay = true

proc discoPluginVtable*(): ServiceDiscoveryPlugin =
  acquire(gDiscoLock)
  result = gDiscoPlugin
  release(gDiscoLock)

proc discoTrackedAds*(): int =
  gDisco.ads.len

proc discoTrackedInterests*(): int =
  gDisco.interests.len
