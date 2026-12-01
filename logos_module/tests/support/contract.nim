## Shared by-path contract harness for `delivery_module` (plan §8; conditions 1-9).
## Drives the built module library at `DELIVERY_LIBRARY` with `logos_sdk_common/testing/bypath`,
## checking every response and published event against `DELIVERY_CONTRACT` (`delivery_module.cddl`).
## Nothing of the module's or kit's Nim implementation is linked here.

import std/[locks, monotimes, os, posix, strutils, times]
import results
import logos_sdk_common/cbor
import logos_sdk_common/commitment
import logos_sdk_common/abi/[cstatus, types]
import logos_sdk_common/base/entry
import logos_sdk_common/iface/[accept, payload, provider]
import logos_sdk_common/contracts/rc_types
import logos_sdk_common/testing/[bypath, kitruntime]

import ../../generated/[delivery_module_types, delivery_module_configuration_types]

export
  results, cbor, accept, payload, provider, bypath, kitruntime,
  delivery_module_types, delivery_module_configuration_types

const
  LibraryVar* = "DELIVERY_LIBRARY"
  ContractVar* = "DELIVERY_CONTRACT"
  MetricsSourceContractVar* = "DELIVERY_METRICS_SOURCE_CONTRACT"
  StateVar* = "DELIVERY_TEST_STATE"
  Module* = "delivery_module"
  KeyFileName* = "node.key"
  ModuleVersion* = "0.1.0"

type RecordedEvent* = object
  name*: string
  payload*: seq[byte]

var
  evLock: Lock
  recordedEvents: seq[RecordedEvent]

initLock(evLock)

proc resetEvents*() =
  {.cast(gcsafe).}:
    acquire(evLock)
    recordedEvents.setLen(0)
    release(evLock)

proc snapshotEvents*(): seq[RecordedEvent] =
  {.cast(gcsafe).}:
    acquire(evLock)
    result = recordedEvents
    release(evLock)

proc recordPublish(
    userData: pointer,
    eventName: cstring,
    cborData: ptr UncheckedArray[uint8],
    cborDataLen: csize_t,
): CErrorCode {.cdecl, gcsafe, raises: [].} =
  bindingEnter()
  {.cast(gcsafe).}:
    let name = if eventName.isNil: "" else: $eventName
    var data = newSeq[byte](int(cborDataLen))
    if cborDataLen > 0 and not cborData.isNil:
      copyMem(addr data[0], cborData, int(cborDataLen))
    acquire(evLock)
    recordedEvents.add(RecordedEvent(name: name, payload: data))
    release(evLock)
  CErrorCode(0)

proc lib*(): Library =
  let path = getEnv(LibraryVar)
  need(path.len > 0, LibraryVar & " is not set")
  load(path, Module)

proc stateDirFor*(name: string): string =
  result = getEnv(StateVar) / name
  createDir(result)
  doAssert posix.chmod(result.cstring, Mode(0o700)) == 0

proc modeOf*(path: string): int =
  var st: Stat
  doAssert lstat(cstring(path), st) == 0, path
  st.st_mode.int and 0o777

proc configurationInput*(value: seq[byte]): seq[byte] =
  let document =
    readFile(getEnv(ContractVar).parentDir / "delivery_module_configuration.cddl")
  let m = acceptContractSet(document).get.primary.model
  let commitment = LogosNSModuleConfigurationSchemaCommitment(
    schema_root: @(schemaRoot(m)),
    schema_subtree_root: @(declarationRoot(m, m.find("delivery.configuration").get)),
  )
  encode(
    LogosNSModuleConfigurationConfigurationInput(
      schema_commitment: commitment, value: value, value_revision: 1
    )
  ).get

proc configuration*(c: DeliveryConfiguration): seq[byte] =
  configurationInput(encode(c).get)

proc loopbackConfig*(
    staticNodes: seq[string] = @[],
    clusterId = 3'u16,
    numShards = 1'u16,
    preset = "",
    dnsServers: seq[string] = @["127.0.0.1"],
    quic = false,
    entryLayer = DeliveryConfigurationEntryLayerChoiceKind.Messaging,
): DeliveryConfiguration =
  DeliveryConfiguration(
    preset: if preset.len > 0: Opt.some(preset) else: Opt.none(string),
    cluster_id: if preset.len > 0: Opt.none(uint16) else: Opt.some(clusterId),
    num_shards: if preset.len > 0: Opt.none(uint16) else: Opt.some(numShards),
    mode:
      if entryLayer == DeliveryConfigurationEntryLayerChoiceKind.Kernel:
        Opt.none(DeliveryConfigurationModeChoice)
      else:
        Opt.some(
          DeliveryConfigurationModeChoice(kind: DeliveryConfigurationModeChoiceKind.Core)
        ),
    entry_layer: Opt.some(
      DeliveryConfigurationEntryLayerChoice(kind: entryLayer)
    ),
    listen_ip: Opt.some("127.0.0.1"),
    tcp_port: Opt.some(0'u16),
    quic: Opt.some(quic),
    discv5: Opt.some(false),
    discovery: Opt.some(
      DeliveryConfigurationDiscoveryChoice(
        kind: DeliveryConfigurationDiscoveryChoiceKind.None
      )
    ),
    static_nodes:
      if staticNodes.len > 0:
        Opt.some(staticNodes)
      else:
        Opt.none(seq[string]),
    dns_name_servers: dnsServers,
    log_level: Opt.some(DeliveryConfigLogLevel(kind: DeliveryConfigLogLevelKind.Warn)),
  )

proc describe*(f: AbiFailure): string =
  $f.code & " " & f.message.get("") & " " & f.reason

proc started*(l: Library, dir: string, config: seq[byte]): Instance =
  resetEvents()
  var inp = input(stateDir = cstring(dir), configuration = config)
  inp.publish = recordPublish
  let s = l.start(inp)
  need(s.isOk, "init failed: " & (if s.isErr: describe(s.error) else: ""))
  s.get

proc refusedAt*(dir: string, config: seq[byte]): AbiFailure =
  var inp = input(stateDir = cstring(dir), configuration = config)
  inp.publish = recordPublish
  let s = lib().start(inp)
  need(s.isErr, "expected _init refusal, but instance started")
  s.error

proc binding*(): ModuleBinding =
  let metricsPath = getEnv(MetricsSourceContractVar)
  need(metricsPath.len > 0, MetricsSourceContractVar & " is not set")
  acceptBinding(
    Module, Opt.some(readFile(getEnv(ContractVar))), [readFile(metricsPath)], []
  ).get

proc conforms*(meth: string, o: bypath.Outcome) =
  need(o.code == ecOk, meth & ": " & $o.code & " " & o.message)
  let v = validator(binding()).checkResult(meth, o.response)
  need(
    v.isOk,
    meth & "'s response does not conform to contract: " &
      (if v.isErr: v.error.msg else: ""),
  )

proc checkEventsConform*() =
  let val = validator(binding())
  for ev in snapshotEvents():
    let v = val.checkEvent(ev.name, ev.payload)
    need(
      v.isOk,
      "event " & ev.name & " does not conform to contract: " &
        (if v.isErr: v.error.msg else: ""),
    )

proc request*[T](v: T): seq[byte] =
  encode(v).get

proc callOk*[T](m: var Instance, meth: string, params: seq[byte]): T =
  let o = m.call(meth, params)
  conforms(meth, o)
  let r = T.decode(o.response)
  need(r.isOk, "undecodable " & $T)
  r.get

proc nodeState*(m: var Instance): DeliveryNodeStateResponseARMapStateMap =
  let r = callOk[DeliveryNodeStateResponse](
    m, "node_state", request(DeliveryNodeStateRequest())
  )
  need(r.kind == DeliveryNodeStateResponseKind.Map_state, "node_state failed")
  r.arm_Map_state

proc waitRunning*(m: var Instance, withinMs = 15_000): bool =
  let deadline = getMonoTime() + initDuration(milliseconds = withinMs)
  while getMonoTime() < deadline:
    let st = m.nodeState()
    if st.state.kind == DeliveryNodeStatusKind.Running:
      return true
    if st.state.kind == DeliveryNodeStatusKind.Failed:
      need(false, "node failed to start: " & st.reason.get(""))
    sleep(50)
  false

proc nodeInfo*(m: var Instance, field: DeliveryNodeInfoIdKind): string =
  let r = callOk[DeliveryNodeInfoResponse](
    m,
    "node_info",
    request(DeliveryNodeInfoRequest(field: DeliveryNodeInfoId(kind: field))),
  )
  need(r.kind == DeliveryNodeInfoResponseKind.Map_field_value, "node_info failed")
  r.arm_Map_field_value.value

proc stopDelivery*(m: var Instance): DeliveryStopResponseARMapStateWasRunningMap =
  let r = callOk[DeliveryStopResponse](m, "stop", request(DeliveryStopRequest()))
  need(r.kind == DeliveryStopResponseKind.Map_state_was_running, "stop failed")
  r.arm_Map_state_was_running

proc startDelivery*(m: var Instance): DeliveryNodeStatusKind =
  let r = callOk[DeliveryStartResponse](m, "start", request(DeliveryStartRequest()))
  need(r.kind == DeliveryStartResponseKind.Map_state, "start failed")
  r.arm_Map_state.state.kind

proc subscribeTopic*(m: var Instance, topic: string): DeliverySubscribeResponse =
  callOk[DeliverySubscribeResponse](
    m, "subscribe", request(DeliverySubscribeRequest(content_topic: topic))
  )

proc unsubscribeTopic*(m: var Instance, topic: string): DeliveryUnsubscribeResponse =
  callOk[DeliveryUnsubscribeResponse](
    m, "unsubscribe", request(DeliveryUnsubscribeRequest(content_topic: topic))
  )

proc sendMessage*(
    m: var Instance, topic: string, payload: seq[byte], correlation: seq[byte] = @[]
): DeliverySendResponse =
  callOk[DeliverySendResponse](
    m,
    "send",
    request(
      DeliverySendRequest(
        content_topic: topic,
        payload: payload,
        correlation:
          if correlation.len > 0:
            Opt.some(correlation)
          else:
            Opt.none(DeliveryCorrelation),
        ephemeral: Opt.some(false),
      )
    ),
  )

proc connStatus*(m: var Instance): DeliveryConnectionStatusResponse =
  callOk[DeliveryConnectionStatusResponse](
    m, "connection_status", request(DeliveryConnectionStatusRequest())
  )

proc collectOpenMetricsText*(
    m: var Instance
): LcnNSMetricsSourceCollectOpenMetricsTextResponse =
  callOk[LcnNSMetricsSourceCollectOpenMetricsTextResponse](
    m,
    "collect_open_metrics_text",
    request(LcnNSMetricsSourceCollectOpenMetricsTextRequest()),
  )

proc collectMetrics*(
    m: var Instance
): LcnNSMetricsSourceCollectMetricsResponse =
  callOk[LcnNSMetricsSourceCollectMetricsResponse](
    m,
    "collect_metrics",
    request(LcnNSMetricsSourceCollectMetricsRequest()),
  )

proc hostSide*(): string =
  result =
    if compileOption("mm", "orc"): "orc"
    elif compileOption("mm", "refc"): "refc"
    else: "other"
  if defined(release):
    result.add "-release"
