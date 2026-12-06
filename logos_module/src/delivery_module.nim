## delivery_module v1: logos-delivery (Waku + Messaging layers) as a confined Logos Core
## module (plan §3.2, §3.3, §3.6, §3.7; DECISIONS G531-G537; owner Q4 (a), Q5 (a)).
##
## - One instance per process (`hosted_dynamic`, G111, G531), for the process's whole life:
##   `_init` claims the process and refuses a second instance cleanly (G940).
## - `_init` validates configuration (refusing on-chain RLN including presets and
##   `rlnDisableValidation`), installs the RLN bridge when `rln`/`mix_rln` is configured,
##   builds `LogosDelivery`, verifies that the external RLN backend mounted (addendum §10.3),
##   installs the discovery bridge when `discovery == "libp2p-module"`, registers event
##   forwarders, starts the node asynchronously on the module thread, and returns without
##   awaiting `start` (Q5 (a), G537).
## - `node_state` and `node_state_changed_event` report `starting` -> `running` (or
##   `failed` with reason). `ready` in the Runtime is not `running` (F16).
## - `stop` is the declared preparation method: wakes waiting discovery verbs first (F7),
##   then stops the node so `stop` finishes well inside 15 s.

{.push raises: [], gcsafe.}

import std/[atomics, strutils]
import pkg/chronos
import pkg/metrics
import pkg/results
import pkg/libp2p/crypto/crypto

import logos_sdk/kit/routes
import brokers/broker_context
import logos_delivery
import logos_delivery/api/types as dtypes
import logos_delivery/waku/node/waku_node
import logos_delivery/waku/factory/waku_state_info
import logos_delivery/waku/discovery/plugin/service_discovery_accessor

import ../generated/delivery_module_kit
import ./module/[config, disco_bridge, events, rln_bridge]

export delivery_module_kit

const ModuleVersion* = "0.1.0"

type DeliveryModule* = ref object
  services: ModuleServices
  routeSet: RouteSet
  node: LogosDelivery
  stateInfo: WakuStateInfo
  hasStateInfo: bool
  eventBridge: EventBridge
  resolved: ResolvedDeliveryConfig
  state: DeliveryNodeStatusKind
  failReason: string
  startTask: Future[void]
  destroying: bool
  discoInstalled: bool

# --- Response constructors ----------------------------------------------------

func fail(code: DeliveryFailureCodeKind, detail = ""): DeliveryFailure =
  DeliveryFailure(
    code: DeliveryFailureCode(kind: code),
    detail: clipDetail(detail),
  )

func statusObj(s: DeliveryNodeStatusKind): DeliveryNodeStatus =
  case s
  of DeliveryNodeStatusKind.Starting:
    DeliveryNodeStatus(kind: DeliveryNodeStatusKind.Starting)
  of DeliveryNodeStatusKind.Running:
    DeliveryNodeStatus(kind: DeliveryNodeStatusKind.Running)
  of DeliveryNodeStatusKind.Stopping:
    DeliveryNodeStatus(kind: DeliveryNodeStatusKind.Stopping)
  of DeliveryNodeStatusKind.Stopped:
    DeliveryNodeStatus(kind: DeliveryNodeStatusKind.Stopped)
  of DeliveryNodeStatusKind.Failed:
    DeliveryNodeStatus(kind: DeliveryNodeStatusKind.Failed)

proc emitState(m: DeliveryModule, s: DeliveryNodeStatusKind, reason = "") =
  m.state = s
  m.failReason = reason
  discard m.services.publish(
    DeliveryNodeStateChangedEvent(
      state: statusObj(s),
      reason: if s == DeliveryNodeStatusKind.Failed: clipDetail(reason) else: Opt.none(string),
    )
  )

proc logLine(msg: string) {.gcsafe, raises: [].} =
  try:
    stderr.writeLine("[delivery_module] " & msg)
  except CatchableError:
    discard

proc startNodeAsync(m: DeliveryModule) {.async: (raises: []).} =
  if m.destroying or m.node.isNil:
    return
  try:
    let res = await m.node.start()
    if m.destroying:
      return
    if res.isOk:
      m.emitState(DeliveryNodeStatusKind.Running)
    else:
      m.emitState(DeliveryNodeStatusKind.Failed, res.error)
  except CancelledError:
    return
  except CatchableError as e:
    if not m.destroying:
      m.emitState(DeliveryNodeStatusKind.Failed, e.msg)

proc stopNodeInner(m: DeliveryModule): Future[Result[bool, string]] {.async: (raises: []).} =
  ## Shared stop sequence for `stop` and `destroyModule` (F7, S3):
  ## 1. Wake any waiting discovery verbs so delivery's worker is free immediately.
  ## 2. Wait for or cancel an in-progress `start` task.
  ## 3. Run `m.node.stop()` while the discovery bridge still accepts `PluginStop`.
  let wasRunning =
    m.state in {DeliveryNodeStatusKind.Starting, DeliveryNodeStatusKind.Running}
  if m.discoInstalled:
    discard wakeWaitingDiscoVerbs("delivery_module is stopping")
  if not m.startTask.isNil and not m.startTask.finished():
    m.startTask.cancelSoon()
    try:
      await m.startTask
    except CatchableError:
      discard
  m.startTask = nil
  if m.node.isNil:
    m.emitState(DeliveryNodeStatusKind.Stopped)
    return ok(wasRunning)
  m.emitState(DeliveryNodeStatusKind.Stopping)
  try:
    let res = await m.node.stop()
    if res.isErr:
      m.emitState(DeliveryNodeStatusKind.Failed, res.error)
      return err(res.error)
  except CatchableError as e:
    m.emitState(DeliveryNodeStatusKind.Failed, e.msg)
    return err(e.msg)
  m.emitState(DeliveryNodeStatusKind.Stopped)
  ok(wasRunning)

# --- One instance per process lifetime (G531, G940) ------------------------------
#
# Delivery keeps process-wide state (the RLN plugin's callback table, the logging settings,
# the metrics registry, the broker timeouts), and threads that can outlive `_destroy` (G531).
# On a desktop the placement gives one instance per process (`hosted_dynamic`). In a phone's
# one process (`direct_static`, mobile plan §6) nothing else does, so `_init` claims the
# process. A refusal before anything process-wide is touched gives the claim back; from the
# RLN bridge on it is kept, after `_destroy` too.

var processClaimed: Atomic[bool]

proc claimProcess(): bool =
  var expected = false
  processClaimed.compareExchange(expected, true)

proc releaseProcess() =
  processClaimed.store(false)

const SecondInstance* =
  "delivery_module runs one instance per process lifetime (G531): this process has one already"

# --- Kit lifecycle: initModule / destroyModule --------------------------------

proc initModule*(
    _: type DeliveryModule, init: ModuleInit, cfg: DeliveryConfiguration
): Future[Result[DeliveryModule, InvocationFailure]] {.async: (raises: []).} =
  if not claimProcess():
    return err(failure(ecModule, SecondInstance))

  let rng = crypto.newRng()
  if rng.isNil:
    releaseProcess()
    return err(failure(ecModule, "failed to initialize cryptographic RNG"))

  let stateDir = init.stateDir.get("")
  if stateDir.len == 0:
    releaseProcess()
    return err(failure(ecInvalidParams, "state directory is required"))

  let resolved = resolveDeliveryConfig(cfg, stateDir, rng).valueOr:
    releaseProcess()
    return err(failure(ecInvalidParams, error))

  let rs = newRouteSet(init.services).valueOr:
    releaseProcess()
    return err(error)

  # From here on the process is delivery's for good: the RLN bridge's table is process-wide.

  # Install RLN bridge BEFORE `LogosDelivery.new` so `node_factory` selects `rln_lez`.
  var rlnInstalled = false
  if resolved.rln.enabled or resolved.mixRln.enabled:
    installRlnBridge(rs, resolved.rln, resolved.mixRln, logLine)
    rlnInstalled = true
  else:
    uninstallRlnBridge()

  proc cleanupOnFail() {.async: (raises: []).} =
    if rlnInstalled:
      uninstallRlnBridge()
    discard closeDiscoBridge("init failed")
    discard rs.close()

  # Fresh broker scope on the confined module thread (plan §2.1, §3.2).
  if threadGlobalBrokerContext() == DefaultBrokerContext:
    discard initThreadBrokerContext()
  setThreadBrokerContext(newInstanceCtx(threadGlobalBrokerContext()))

  let nodeRes =
    try:
      await LogosDelivery.new(resolved.deliveryConf)
    except CatchableError as e:
      await cleanupOnFail()
      return err(failure(ecModule, "LogosDelivery.new raised: " & e.msg))

  if nodeRes.isErr:
    await cleanupOnFail()
    return err(failure(ecModule, "LogosDelivery.new failed: " & nodeRes.error))
  let node = nodeRes.get

  # Addendum §10.3: verify the external RLN backend actually mounted when `rln` was
  # configured — never silently run without RLN!
  if resolved.rln.enabled:
    if node.waku.isNil or node.waku.node.isNil or node.waku.node.rlnPlugin.isNone() or
        node.waku.node.rlnPlugin.get().name != "external":
      await cleanupOnFail()
      return err(
        failure(
          ecModule,
          "RLN was configured but the external RLN backend did not mount (addendum §10.3)",
        )
      )
  if resolved.mixRln.enabled:
    if node.waku.isNil or node.waku.node.isNil or node.waku.node.wakuMixRln.isNil:
      await cleanupOnFail()
      return err(
        failure(
          ecModule,
          "mix_rln was configured but Mix RLN adapter did not mount (addendum §10.3)",
        )
      )

  # Install service-discovery plugin when `discovery == "libp2p-module"` (Q4 (a), G534).
  var discoInstalled = false
  if resolved.discoveryMode == DiscoveryMode.dmLibp2pModule:
    let plugin = initDiscoBridge(rs, init.services.poster, logLine)
    let setRes =
      try:
        await SetServiceDiscoveryPlugin.request(node.waku.brokerCtx, plugin)
      except CatchableError as e:
        await cleanupOnFail()
        return err(failure(ecModule, "SetServiceDiscoveryPlugin raised: " & e.msg))
    if setRes.isErr:
      await cleanupOnFail()
      return err(failure(ecModule, "SetServiceDiscoveryPlugin failed: " & setRes.error))
    discoInstalled = true

  let evBridge = EventBridge(
    services: init.services,
    correlations: initCorrelationMap(maxEntries = resolved.sendQueueCapacity),
  )
  evBridge.registerEventListeners(node.waku.brokerCtx).isOkOr:
    await evBridge.dropEventListeners()
    await cleanupOnFail()
    return err(failure(ecModule, "failed to register event listeners: " & error))

  let m = DeliveryModule(
    services: init.services,
    routeSet: rs,
    node: node,
    stateInfo: WakuStateInfo.init(node.waku.node, node.waku.conf),
    hasStateInfo: true,
    eventBridge: evBridge,
    resolved: resolved,
    state: DeliveryNodeStatusKind.Starting,
    discoInstalled: discoInstalled,
  )

  # Q5 (a) / G537: start the node asynchronously on the module thread and return `_init`
  # immediately; readiness is observed via `node_state` and `node_state_changed_event`.
  m.emitState(DeliveryNodeStatusKind.Starting)
  m.startTask = startNodeAsync(m)
  ok(m)

proc destroyModule*(m: DeliveryModule): Future[void] {.async: (raises: []).} =
  if m.isNil:
    return
  m.destroying = true
  discard await m.stopNodeInner()
  if m.discoInstalled:
    discard closeDiscoBridge("delivery_module destroyed")
    m.discoInstalled = false
  if not m.eventBridge.isNil:
    await m.eventBridge.dropEventListeners()
    m.eventBridge = nil
  uninstallRlnBridge()
  m.node = nil
  m.hasStateInfo = false
  if not m.routeSet.isNil:
    discard m.routeSet.close()
    m.routeSet = nil

# --- Contract methods (v1, §3.3) ----------------------------------------------

proc `start`*(
    m: DeliveryModule, request: DeliveryStartRequest, inv: Invocation
): Future[Result[DeliveryStartResponse, InvocationFailure]] {.async: (raises: []).} =
  if m.destroying:
    return ok(
      DeliveryStartResponse(
        kind: DeliveryStartResponseKind.Map_failure,
        arm_Map_failure: DeliveryStartResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Stopping, "module is being destroyed")
        ),
      )
    )
  case m.state
  of DeliveryNodeStatusKind.Running:
    return ok(
      DeliveryStartResponse(
        kind: DeliveryStartResponseKind.Map_state,
        arm_Map_state: DeliveryStartResponseARMapStateMap(
          state: statusObj(DeliveryNodeStatusKind.Running)
        ),
      )
    )
  of DeliveryNodeStatusKind.Starting:
    return ok(
      DeliveryStartResponse(
        kind: DeliveryStartResponseKind.Map_state,
        arm_Map_state: DeliveryStartResponseARMapStateMap(
          state: statusObj(DeliveryNodeStatusKind.Starting)
        ),
      )
    )
  of DeliveryNodeStatusKind.Stopping:
    return ok(
      DeliveryStartResponse(
        kind: DeliveryStartResponseKind.Map_failure,
        arm_Map_failure: DeliveryStartResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Stopping, "stop is in progress")
        ),
      )
    )
  of DeliveryNodeStatusKind.Stopped, DeliveryNodeStatusKind.Failed:
    m.emitState(DeliveryNodeStatusKind.Starting)
    try:
      let res = await m.node.start()
      if res.isErr:
        m.emitState(DeliveryNodeStatusKind.Failed, res.error)
        return ok(
          DeliveryStartResponse(
            kind: DeliveryStartResponseKind.Map_failure,
            arm_Map_failure: DeliveryStartResponseARMapFailureMap(
              failure: fail(DeliveryFailureCodeKind.Failed, res.error)
            ),
          )
        )
    except CatchableError as e:
      m.emitState(DeliveryNodeStatusKind.Failed, e.msg)
      return ok(
        DeliveryStartResponse(
          kind: DeliveryStartResponseKind.Map_failure,
          arm_Map_failure: DeliveryStartResponseARMapFailureMap(
            failure: fail(DeliveryFailureCodeKind.Failed, e.msg)
          ),
        )
      )
    m.emitState(DeliveryNodeStatusKind.Running)
    return ok(
      DeliveryStartResponse(
        kind: DeliveryStartResponseKind.Map_state,
        arm_Map_state: DeliveryStartResponseARMapStateMap(
          state: statusObj(DeliveryNodeStatusKind.Running)
        ),
      )
    )

proc `stop`*(
    m: DeliveryModule, request: DeliveryStopRequest, inv: Invocation
): Future[Result[DeliveryStopResponse, InvocationFailure]] {.async: (raises: []).} =
  let res = await m.stopNodeInner()
  if res.isErr:
    return ok(
      DeliveryStopResponse(
        kind: DeliveryStopResponseKind.Map_failure,
        arm_Map_failure: DeliveryStopResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Failed, res.error)
        ),
      )
    )
  ok(
    DeliveryStopResponse(
      kind: DeliveryStopResponseKind.Map_state_was_running,
      arm_Map_state_was_running: DeliveryStopResponseARMapStateWasRunningMap(
        state: statusObj(m.state), was_running: res.get
      ),
    )
  )

proc `node_state`*(
    m: DeliveryModule, request: DeliveryNodeStateRequest
): Result[DeliveryNodeStateResponse, InvocationFailure] =
  ok(
    DeliveryNodeStateResponse(
      kind: DeliveryNodeStateResponseKind.Map_state,
      arm_Map_state: DeliveryNodeStateResponseARMapStateMap(
        state: statusObj(m.state),
        reason:
          if m.state == DeliveryNodeStatusKind.Failed:
            clipDetail(m.failReason)
          else:
            Opt.none(string),
      ),
    )
  )

proc `send`*(
    m: DeliveryModule, request: DeliverySendRequest, inv: Invocation
): Future[Result[DeliverySendResponse, InvocationFailure]] {.async: (raises: []).} =
  if m.destroying:
    return ok(
      DeliverySendResponse(
        kind: DeliverySendResponseKind.Map_failure,
        arm_Map_failure: DeliverySendResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Stopping, "module is being destroyed")
        ),
      )
    )
  if m.state != DeliveryNodeStatusKind.Running:
    return ok(
      DeliverySendResponse(
        kind: DeliverySendResponseKind.Map_failure,
        arm_Map_failure: DeliverySendResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Not_started, "node is " & $m.state)
        ),
      )
    )
  if m.node.isNil or m.node.messagingClient.isNil:
    return ok(
      DeliverySendResponse(
        kind: DeliverySendResponseKind.Map_failure,
        arm_Map_failure: DeliverySendResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Unavailable, "messaging layer not mounted")
        ),
      )
    )
  let envelope = MessageEnvelope.init(
    contentTopic = ContentTopic(request.content_topic),
    payload = request.payload,
    ephemeral = request.ephemeral.get(false),
  )
  let sendRes =
    try:
      await m.node.messagingClient.send(envelope)
    except CatchableError as e:
      return ok(
        DeliverySendResponse(
          kind: DeliverySendResponseKind.Map_failure,
          arm_Map_failure: DeliverySendResponseARMapFailureMap(
            failure: fail(DeliveryFailureCodeKind.Unavailable, e.msg)
          ),
        )
      )
  if sendRes.isErr:
    let err = sendRes.error
    let code =
      case err.kind
      of dtypes.SendErrorKind.NotStarted:
        DeliveryFailureCodeKind.Not_started
      of dtypes.SendErrorKind.QueueFull:
        DeliveryFailureCodeKind.Queue_full
      of dtypes.SendErrorKind.NoShardMapsContentTopic, dtypes.SendErrorKind.TooLarge:
        DeliveryFailureCodeKind.Invalid_argument
      of dtypes.SendErrorKind.NotConnected, dtypes.SendErrorKind.RateLimited:
        DeliveryFailureCodeKind.Unavailable
    return ok(
      DeliverySendResponse(
        kind: DeliverySendResponseKind.Map_failure,
        arm_Map_failure: DeliverySendResponseARMapFailureMap(
          failure: fail(code, $err)
        ),
      )
    )
  let rid = sendRes.get.to0xHex()
  # T l.833 / F13: `enqueue` never emits synchronously, so recording here guarantees
  # every subsequent message event for `rid` carries the caller's correlation token.
  let corr = request.correlation.get(@[])
  m.eventBridge.correlations.record(rid, corr)
  ok(
    DeliverySendResponse(
      kind: DeliverySendResponseKind.Map_request_id,
      arm_Map_request_id: DeliverySendResponseARMapRequestIdMap(request_id: rid),
    )
  )

proc `subscribe`*(
    m: DeliveryModule, request: DeliverySubscribeRequest, inv: Invocation
): Future[Result[DeliverySubscribeResponse, InvocationFailure]] {.async: (raises: []).} =
  if m.destroying:
    return ok(
      DeliverySubscribeResponse(
        kind: DeliverySubscribeResponseKind.Map_failure,
        arm_Map_failure: DeliverySubscribeResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Stopping, "module is being destroyed")
        ),
      )
    )
  if m.state != DeliveryNodeStatusKind.Running:
    return ok(
      DeliverySubscribeResponse(
        kind: DeliverySubscribeResponseKind.Map_failure,
        arm_Map_failure: DeliverySubscribeResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Not_started, "node is " & $m.state)
        ),
      )
    )
  if m.node.isNil or m.node.messagingClient.isNil:
    return ok(
      DeliverySubscribeResponse(
        kind: DeliverySubscribeResponseKind.Map_failure,
        arm_Map_failure: DeliverySubscribeResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Unavailable, "messaging layer not mounted")
        ),
      )
    )
  let res =
    try:
      await m.node.messagingClient.subscribe(ContentTopic(request.content_topic))
    except CatchableError as e:
      return ok(
        DeliverySubscribeResponse(
          kind: DeliverySubscribeResponseKind.Map_failure,
          arm_Map_failure: DeliverySubscribeResponseARMapFailureMap(
            failure: fail(DeliveryFailureCodeKind.Unavailable, e.msg)
          ),
        )
      )
  if res.isErr:
    let lower = res.error.toLowerAscii()
    let code =
      if "invalid" in lower or "topic" in lower:
        DeliveryFailureCodeKind.Invalid_argument
      else:
        DeliveryFailureCodeKind.Unavailable
    return ok(
      DeliverySubscribeResponse(
        kind: DeliverySubscribeResponseKind.Map_failure,
        arm_Map_failure: DeliverySubscribeResponseARMapFailureMap(
          failure: fail(code, res.error)
        ),
      )
    )
  ok(
    DeliverySubscribeResponse(
      kind: DeliverySubscribeResponseKind.Map,
      arm_Map: DeliverySubscribeResponseARMapMap(),
    )
  )

proc `unsubscribe`*(
    m: DeliveryModule, request: DeliveryUnsubscribeRequest
): Result[DeliveryUnsubscribeResponse, InvocationFailure] =
  if m.destroying:
    return ok(
      DeliveryUnsubscribeResponse(
        kind: DeliveryUnsubscribeResponseKind.Map_failure,
        arm_Map_failure: DeliveryUnsubscribeResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Stopping, "module is being destroyed")
        ),
      )
    )
  if m.state != DeliveryNodeStatusKind.Running:
    return ok(
      DeliveryUnsubscribeResponse(
        kind: DeliveryUnsubscribeResponseKind.Map_failure,
        arm_Map_failure: DeliveryUnsubscribeResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Not_started, "node is " & $m.state)
        ),
      )
    )
  if m.node.isNil or m.node.messagingClient.isNil:
    return ok(
      DeliveryUnsubscribeResponse(
        kind: DeliveryUnsubscribeResponseKind.Map_failure,
        arm_Map_failure: DeliveryUnsubscribeResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Unavailable, "messaging layer not mounted")
        ),
      )
    )
  let res =
    try:
      m.node.messagingClient.unsubscribe(ContentTopic(request.content_topic))
    except CatchableError as e:
      return ok(
        DeliveryUnsubscribeResponse(
          kind: DeliveryUnsubscribeResponseKind.Map_failure,
          arm_Map_failure: DeliveryUnsubscribeResponseARMapFailureMap(
            failure: fail(DeliveryFailureCodeKind.Unavailable, e.msg)
          ),
        )
      )
  if res.isErr:
    let lower = res.error.toLowerAscii()
    let code =
      if "invalid" in lower or "topic" in lower:
        DeliveryFailureCodeKind.Invalid_argument
      else:
        DeliveryFailureCodeKind.Unavailable
    return ok(
      DeliveryUnsubscribeResponse(
        kind: DeliveryUnsubscribeResponseKind.Map_failure,
        arm_Map_failure: DeliveryUnsubscribeResponseARMapFailureMap(
          failure: fail(code, res.error)
        ),
      )
    )
  ok(
    DeliveryUnsubscribeResponse(
      kind: DeliveryUnsubscribeResponseKind.Map,
      arm_Map: DeliveryUnsubscribeResponseARMapMap(),
    )
  )

proc `connection_status`*(
    m: DeliveryModule, request: DeliveryConnectionStatusRequest, inv: Invocation
): Future[Result[DeliveryConnectionStatusResponse, InvocationFailure]] {.async: (raises: []).} =
  if m.destroying:
    return ok(
      DeliveryConnectionStatusResponse(
        kind: DeliveryConnectionStatusResponseKind.Map_failure,
        arm_Map_failure: DeliveryConnectionStatusResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Stopping, "module is being destroyed")
        ),
      )
    )
  if m.state != DeliveryNodeStatusKind.Running:
    return ok(
      DeliveryConnectionStatusResponse(
        kind: DeliveryConnectionStatusResponseKind.Map_failure,
        arm_Map_failure: DeliveryConnectionStatusResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Not_started, "node is " & $m.state)
        ),
      )
    )
  let res =
    try:
      await m.node.getConnectionStatus()
    except CatchableError as e:
      return ok(
        DeliveryConnectionStatusResponse(
          kind: DeliveryConnectionStatusResponseKind.Map_failure,
          arm_Map_failure: DeliveryConnectionStatusResponseARMapFailureMap(
            failure: fail(DeliveryFailureCodeKind.Unavailable, e.msg)
          ),
        )
      )
  if res.isErr:
    return ok(
      DeliveryConnectionStatusResponse(
        kind: DeliveryConnectionStatusResponseKind.Map_failure,
        arm_Map_failure: DeliveryConnectionStatusResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Unavailable, res.error)
        ),
      )
    )
  ok(
    DeliveryConnectionStatusResponse(
      kind: DeliveryConnectionStatusResponseKind.Map_status,
      arm_Map_status: DeliveryConnectionStatusResponseARMapStatusMap(
        status: mapConnectionStatus(res.get)
      ),
    )
  )

proc `node_info`*(
    m: DeliveryModule, request: DeliveryNodeInfoRequest
): Result[DeliveryNodeInfoResponse, InvocationFailure] =
  if not m.hasStateInfo or m.node.isNil:
    return ok(
      DeliveryNodeInfoResponse(
        kind: DeliveryNodeInfoResponseKind.Map_failure,
        arm_Map_failure: DeliveryNodeInfoResponseARMapFailureMap(
          failure: fail(DeliveryFailureCodeKind.Unavailable, "node is not initialized")
        ),
      )
    )
  let val =
    try:
      case request.field.kind
      of DeliveryNodeInfoIdKind.Version:
        m.stateInfo.getNodeInfoItem(NodeInfoId.Version)
      of DeliveryNodeInfoIdKind.Module_version:
        ModuleVersion
      of DeliveryNodeInfoIdKind.Peer_id:
        m.stateInfo.getNodeInfoItem(NodeInfoId.PeerId)
      of DeliveryNodeInfoIdKind.Enr:
        m.stateInfo.getNodeInfoItem(NodeInfoId.ENR)
      of DeliveryNodeInfoIdKind.Multiaddrs:
        m.stateInfo.getNodeInfoItem(NodeInfoId.Multiaddrs)
      of DeliveryNodeInfoIdKind.Bound_ports:
        m.stateInfo.getNodeInfoItem(NodeInfoId.MyBoundPorts)
      of DeliveryNodeInfoIdKind.Mix_pub_key:
        m.stateInfo.getNodeInfoItem(NodeInfoId.MixPubKey)
      of DeliveryNodeInfoIdKind.Max_message_size:
        m.stateInfo.getNodeInfoItem(NodeInfoId.MaxMessageSize)
      of DeliveryNodeInfoIdKind.Is_running:
        $m.node.isRunning()
      of DeliveryNodeInfoIdKind.Store_nodes:
        m.stateInfo.getNodeInfoItem(NodeInfoId.StoreNodes)
      of DeliveryNodeInfoIdKind.Rln_refused_calls:
        $rlnRefusedCalls()
      of DeliveryNodeInfoIdKind.Rln_mounted:
        $(not m.node.waku.isNil and not m.node.waku.node.isNil and
          m.node.waku.node.rlnPlugin.isSome())
      of DeliveryNodeInfoIdKind.Mix_rln_mounted:
        $(not m.node.waku.isNil and not m.node.waku.node.isNil and
          not m.node.waku.node.wakuMixRln.isNil)
    except CatchableError as e:
      return ok(
        DeliveryNodeInfoResponse(
          kind: DeliveryNodeInfoResponseKind.Map_failure,
          arm_Map_failure: DeliveryNodeInfoResponseARMapFailureMap(
            failure: fail(DeliveryFailureCodeKind.Unavailable, e.msg)
          ),
        )
      )
  ok(
    DeliveryNodeInfoResponse(
      kind: DeliveryNodeInfoResponseKind.Map_field_value,
      arm_Map_field_value: DeliveryNodeInfoResponseARMapFieldValueMap(
        field: request.field, value: val
      ),
    )
  )

proc `available_node_info_ids`*(
    m: DeliveryModule, request: DeliveryAvailableNodeInfoIdsRequest
): Result[DeliveryAvailableNodeInfoIdsResponse, InvocationFailure] =
  var ids: seq[DeliveryNodeInfoId]
  for k in DeliveryNodeInfoIdKind:
    ids.add(DeliveryNodeInfoId(kind: k))
  ok(
    DeliveryAvailableNodeInfoIdsResponse(
      kind: DeliveryAvailableNodeInfoIdsResponseKind.Map_ids,
      arm_Map_ids: DeliveryAvailableNodeInfoIdsResponseARMapIdsMap(ids: ids),
    )
  )

proc `version`*(
    m: DeliveryModule, request: DeliveryVersionRequest
): Result[DeliveryVersionResponse, InvocationFailure] =
  let rawVer = waku_node.git_version
  let libVer = if rawVer.len > 0: rawVer else: "n/a"
  ok(
    DeliveryVersionResponse(
      kind: DeliveryVersionResponseKind.Map_library_version_module_version,
      arm_Map_library_version_module_version:
        DeliveryVersionResponseARMapLibraryVersionModuleVersionMap(
          library_version: libVer, module_version: ModuleVersion
        ),
    )
  )

const
  MaxMetricsDetailLen = 256
  MaxOpenMetricsTextBytes = 1_048_576

func metricsFail(
    code: LcnNSMetricsSourceFailureCodeChoiceKind, detail = ""
): LcnNSMetricsSourceFailure =
  let clipped =
    if detail.len == 0:
      Opt.none(string)
    elif detail.len <= MaxMetricsDetailLen:
      Opt.some(detail)
    else:
      Opt.some(detail[0 ..< MaxMetricsDetailLen])
  LcnNSMetricsSourceFailure(
    code: LcnNSMetricsSourceFailureCodeChoice(kind: code),
    detail: clipped,
  )

proc `collect_metrics`*(
    m: DeliveryModule, request: LcnNSMetricsSourceCollectMetricsRequest
): Result[LcnNSMetricsSourceCollectMetricsResponse, InvocationFailure] =
  ok(
    LcnNSMetricsSourceCollectMetricsResponse(
      kind: LcnNSMetricsSourceCollectMetricsResponseKind.Map_failure,
      arm_Map_failure: LcnNSMetricsSourceCollectMetricsResponseARMapFailureMap(
        failure: metricsFail(
          LcnNSMetricsSourceFailureCodeChoiceKind.Unavailable,
          "use collect_open_metrics_text",
        )
      ),
    )
  )

proc `collect_open_metrics_text`*(
    m: DeliveryModule, request: LcnNSMetricsSourceCollectOpenMetricsTextRequest
): Result[LcnNSMetricsSourceCollectOpenMetricsTextResponse, InvocationFailure] =
  when not defined(metrics):
    return ok(
      LcnNSMetricsSourceCollectOpenMetricsTextResponse(
        kind: LcnNSMetricsSourceCollectOpenMetricsTextResponseKind.Map_failure,
        arm_Map_failure: LcnNSMetricsSourceCollectOpenMetricsTextResponseARMapFailureMap(
          failure: metricsFail(
            LcnNSMetricsSourceFailureCodeChoiceKind.Metrics_off,
            "metrics disabled at compile time",
          )
        ),
      )
    )
  else:
    var text = ""
    {.cast(gcsafe).}:
      try:
        text = defaultRegistry.toText()
      except CatchableError as e:
        return ok(
          LcnNSMetricsSourceCollectOpenMetricsTextResponse(
            kind: LcnNSMetricsSourceCollectOpenMetricsTextResponseKind.Map_failure,
            arm_Map_failure: LcnNSMetricsSourceCollectOpenMetricsTextResponseARMapFailureMap(
              failure: metricsFail(
                LcnNSMetricsSourceFailureCodeChoiceKind.Failed,
                e.msg,
              )
            ),
          )
        )
    if text.len > MaxOpenMetricsTextBytes:
      return ok(
        LcnNSMetricsSourceCollectOpenMetricsTextResponse(
          kind: LcnNSMetricsSourceCollectOpenMetricsTextResponseKind.Map_failure,
          arm_Map_failure: LcnNSMetricsSourceCollectOpenMetricsTextResponseARMapFailureMap(
            failure: metricsFail(
              LcnNSMetricsSourceFailureCodeChoiceKind.Too_large,
              "openmetrics payload exceeds 1 MiB",
            )
          ),
        )
      )
    ok(
      LcnNSMetricsSourceCollectOpenMetricsTextResponse(
        kind: LcnNSMetricsSourceCollectOpenMetricsTextResponseKind.Map_text,
        arm_Map_text: LcnNSMetricsSourceCollectOpenMetricsTextResponseARMapTextMap(
          text: text
        ),
      )
    )

exportDeliveryModule(DeliveryModule)
