## Implementation suite for `delivery_module`'s service-discovery bridge (plan §8;
## DECISIONS G534, F5's 6 conditions, F6, F7, S3).
##
## Tests the worker-thread <-> module-thread discovery bridge directly and with a real
## `LogosDelivery` node in `pluginKadDiscovery` mode against an in-process stand-in
## `DiscoStandinBackend`:
## - F5 #1/#2: C shared-memory slots, no Nim heap values across threads, lookup JSON.
## - F5 #3: waiting slots woken on stop/destroy; verb after close returns error at once.
## - F5 #4: wait deadline ends before declared `requestTimeoutMs`; late answer after
##   abandoned slot is freed cleanly with no crash.
## - F5 #5: static bridge state safe when an abandoned worker calls after destroy.
## - F5 #6: `start` is idempotent (second `start` without `stop` succeeds).
## - F6: provider drop replays active advertisements and interests on next call;
##   advertisement lease renews automatically while the route lives.
## - F7: `stop` with a hung discovery verb finishes well inside 15 s (S3 drain-first).

{.warning[UnusedImport]: off.}

import std/[monotimes, os, strutils, tempfiles, times]
import unittest2
import pkg/chronos
import pkg/results
import pkg/libp2p/crypto/crypto

import logos_sdk_common/base/entry
import logos_sdk/codegen/confinedrt
import brokers/broker_context
import logos_delivery
import logos_delivery/waku/discovery/plugin/service_discovery_accessor

import ../generated/[delivery_module_configuration_types, libp2p_module_types]
import ../src/module/[config, disco_bridge, rln_bridge]

type
  WorkerCallArg = object
    plugin: ServiceDiscoveryPlugin
    verb: DiscoVerb
    key: cstring
    rc: cint
    outLen: int
    errText: array[256, char]
    elapsedMs: int64

proc workerThreadProc(arg: ptr WorkerCallArg) {.thread.} =
  ## Runs one plugin vtable verb on a dedicated OS thread (like delivery's worker).
  let t0 = getMonoTime()
  var errBuf: array[256, char]
  var outJson: cstring = nil
  case arg.verb
  of DiscoVerb.dvStart:
    arg.rc = arg.plugin.start(nil, cast[cstring](addr errBuf[0]), csize_t(errBuf.len))
  of DiscoVerb.dvStop:
    arg.rc = arg.plugin.stop(nil, cast[cstring](addr errBuf[0]), csize_t(errBuf.len))
  of DiscoVerb.dvLookup:
    arg.rc = arg.plugin.lookup(
      nil, arg.key, 10, addr outJson, cast[cstring](addr errBuf[0]), csize_t(errBuf.len)
    )
    if not outJson.isNil:
      arg.outLen = outJson.len
      arg.plugin.freeString(nil, outJson)
  of DiscoVerb.dvRandomLookup:
    arg.rc = arg.plugin.randomLookup(
      nil, addr outJson, cast[cstring](addr errBuf[0]), csize_t(errBuf.len)
    )
    if not outJson.isNil:
      arg.outLen = outJson.len
      arg.plugin.freeString(nil, outJson)
  of DiscoVerb.dvStartAdvertising:
    var data = [1'u8, 2, 3]
    arg.rc = arg.plugin.startAdvertising(
      nil,
      arg.key,
      cast[ptr UncheckedArray[uint8]](addr data[0]),
      csize_t(data.len),
      nil,
      0,
      cast[cstring](addr errBuf[0]),
      csize_t(errBuf.len),
    )
  of DiscoVerb.dvStopAdvertising:
    arg.rc = arg.plugin.stopAdvertising(
      nil, arg.key, cast[cstring](addr errBuf[0]), csize_t(errBuf.len)
    )
  of DiscoVerb.dvRegisterInterest:
    arg.rc = arg.plugin.registerInterest(
      nil, arg.key, cast[cstring](addr errBuf[0]), csize_t(errBuf.len)
    )
  of DiscoVerb.dvUnregisterInterest:
    arg.rc = arg.plugin.unregisterInterest(
      nil, arg.key, cast[cstring](addr errBuf[0]), csize_t(errBuf.len)
    )
  copyMem(addr arg.errText[0], addr errBuf[0], sizeof(errBuf))
  arg.elapsedMs = (getMonoTime() - t0).inMilliseconds

proc runWorkerWhilePolling(arg: var WorkerCallArg, maxPollMs = 5000) =
  ## Spawns a worker thread to run `arg` while driving the current chronos loop
  ## (acting as the confined module thread).
  var thr: Thread[ptr WorkerCallArg]
  createThread(thr, workerThreadProc, addr arg)
  let deadline = getMonoTime() + initDuration(milliseconds = maxPollMs)
  while thr.running() and getMonoTime() < deadline:
    waitFor sleepAsync(chronos.milliseconds(5))
  joinThread(thr)

## Lightweight poster driving `callSoon` on the current chronos thread (for unit tests
## running on one chronos loop without spawning a separate confined runtime).
import chronos/threadsync
import std/locks

type
  PostedItem = object
    fn: proc(payload: pointer) {.cdecl, gcsafe, raises: [].}
    payload: pointer
    next: ptr PostedItem

var
  testPostLock: Lock
  testPostHead: ptr PostedItem
  testPostTail: ptr PostedItem
  testPostSig: ThreadSignalPtr
  testPostPump: Future[void]

initLock(testPostLock)

proc pumpTestPosts() {.async: (raises: []).} =
  try:
    while true:
      await testPostSig.wait()
      while true:
        var item: ptr PostedItem = nil
        acquire(testPostLock)
        if not testPostHead.isNil:
          item = testPostHead
          testPostHead = item.next
          if testPostHead.isNil:
            testPostTail = nil
        release(testPostLock)
        if item.isNil:
          break
        item.fn(item.payload)
        deallocShared(item)
  except CatchableError:
    return

proc testPostFn(
    fn: PostFn,
    payload: pointer,
) {.cdecl, gcsafe, raises: [].} =
  let item = cast[ptr PostedItem](allocShared0(sizeof(PostedItem)))
  item.fn = fn
  item.payload = payload
  acquire(testPostLock)
  if testPostTail.isNil:
    testPostHead = item
    testPostTail = item
  else:
    testPostTail.next = item
    testPostTail = item
  release(testPostLock)
  discard testPostSig.fireSync()

proc startTestPoster(): Poster =
  enterConfinedThread()
  testPostSig = ThreadSignalPtr.new().get
  testPostPump = pumpTestPosts()
  Poster(nil)

proc stopTestPoster() =
  if not testPostPump.isNil and not testPostPump.finished():
    testPostPump.cancelSoon()
  testPostPump = nil
  if not testPostSig.isNil:
    discard testPostSig.close()
    testPostSig = nil

suite "delivery_module implementation: discovery bridge (F5, F6, F7)":
  test "F5 #1-#6 + F6: idempotent start, lookup JSON, lease renewal, provider drop replay, abandoned slot, verb after destroy":
    let poster = startTestPoster()
    defer:
      stopTestPoster()

    var
      startCalls = 0
      adCalls = 0
      renewCalls = 0
      stopAdCalls = 0
      interestCalls = 0
      lookupDelayMs = 5
      hangLookup = false

    let standin = DiscoStandinBackend(
      onStart: proc(): Future[Result[void, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        inc startCalls
        ok(),
      onStop: proc(): Future[Result[void, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        ok(),
      onLookup: proc(
          serviceId: string, limit: uint32, deadlineMs: uint32
      ): Future[Result[seq[Libp2pPeerRecord], string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        if hangLookup:
          await sleepAsync(chronos.milliseconds(400))
        else:
          await sleepAsync(chronos.milliseconds(lookupDelayMs))
        ok(
          @[
            Libp2pPeerRecord(
              peer_id: "16Uiu2HAmTestPeer123",
              seq_no: 42'u64,
              addrs: @["/ip4/127.0.0.1/tcp/9000"],
              services: @[Libp2pService(id: serviceId, data: Opt.some(@[0xAA'u8, 0xBB]))],
            )
          ]
        ),
      onRandomLookup: proc(
          deadlineMs: uint32
      ): Future[Result[seq[Libp2pPeerRecord], string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        ok(newSeq[Libp2pPeerRecord]()),
      onStartAdvertising: proc(
          serviceId: string, data, record: seq[byte], leaseMs: uint32
      ): Future[Result[uint32, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        inc adCalls
        ok(leaseMs),
      onRenewAdvertising: proc(
          serviceId: string, leaseMs: uint32
      ): Future[Result[uint32, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        inc renewCalls
        ok(leaseMs),
      onStopAdvertising: proc(
          serviceId: string
      ): Future[Result[bool, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        inc stopAdCalls
        ok(true),
      onRegisterInterest: proc(
          serviceId: string
      ): Future[Result[void, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        inc interestCalls
        ok(),
      onUnregisterInterest: proc(
          serviceId: string
      ): Future[Result[void, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        ok(),
    )

    let plugin = initDiscoBridge(
      routeSet = nil,
      poster = poster,
      standin = standin,
      postOverride = testPostFn,
      adLeaseMs = 160'u32, # fast renewal for test (80 ms interval)
      requestTimeoutMs = 500'u32,
      verbWaitMs = 120'u64, # F5 #4: shorter than requestTimeoutMs (500 ms)
      startWaitMs = 200'u64,
      stopWaitMs = 200'u64,
    )

    # F5 #6: idempotent start (called twice with no stop between)
    var a1 = WorkerCallArg(plugin: plugin, verb: DiscoVerb.dvStart)
    runWorkerWhilePolling(a1)
    check a1.rc == LdDiscoOk
    var a2 = WorkerCallArg(plugin: plugin, verb: DiscoVerb.dvStart)
    runWorkerWhilePolling(a2)
    check a2.rc == LdDiscoOk
    check startCalls == 2

    # Advertise + register interest
    var aAd = WorkerCallArg(
      plugin: plugin, verb: DiscoVerb.dvStartAdvertising, key: "service:/logos/delivery"
    )
    runWorkerWhilePolling(aAd)
    check aAd.rc == LdDiscoOk
    check adCalls == 1
    check discoTrackedAds() == 1

    var aInt = WorkerCallArg(
      plugin: plugin, verb: DiscoVerb.dvRegisterInterest, key: "topic:/test/1"
    )
    runWorkerWhilePolling(aInt)
    check aInt.rc == LdDiscoOk
    check interestCalls == 1
    check discoTrackedInterests() == 1

    # F6: wait for automatic lease renewal (interval = 80 ms)
    waitFor sleepAsync(chronos.milliseconds(200))
    check renewCalls >= 1

    # F5 #1/#2: lookup returns encoded JSON records
    var aLk = WorkerCallArg(
      plugin: plugin, verb: DiscoVerb.dvLookup, key: "service:/logos/delivery"
    )
    runWorkerWhilePolling(aLk)
    check aLk.rc == LdDiscoOk
    check aLk.outLen > 10

    # F6: simulate provider drop -> next lookup replays ad + interest!
    let prevAds = adCalls
    let prevInterests = interestCalls
    simulateLibp2pRouteDrop()
    var aLk2 = WorkerCallArg(
      plugin: plugin, verb: DiscoVerb.dvLookup, key: "service:/logos/delivery"
    )
    runWorkerWhilePolling(aLk2)
    check aLk2.rc == LdDiscoOk
    check adCalls == prevAds + 1
    check interestCalls == prevInterests + 1

    # F5 #4 + #1: wait deadline (120 ms) ends BEFORE requestTimeoutMs (500 ms);
    # abandoned slot is freed cleanly when late answer arrives at 400 ms!
    hangLookup = true
    var aAbandon = WorkerCallArg(
      plugin: plugin, verb: DiscoVerb.dvLookup, key: "service:/logos/delivery"
    )
    runWorkerWhilePolling(aAbandon)
    check aAbandon.rc == LdDiscoError
    check aAbandon.elapsedMs < 400
    # Let the late answer arrive at ~400 ms and free the abandoned slot safely:
    waitFor sleepAsync(chronos.milliseconds(450))
    hangLookup = false

    # Stop ends active advertisements
    var aStop = WorkerCallArg(plugin: plugin, verb: DiscoVerb.dvStop)
    runWorkerWhilePolling(aStop)
    check aStop.rc == LdDiscoOk
    check stopAdCalls >= 1
    check discoTrackedAds() == 0

    # F5 #3 + #5: after closeDiscoBridge, verb returns error immediately without crash
    discard closeDiscoBridge("destroyed")
    var aAfter = WorkerCallArg(
      plugin: plugin, verb: DiscoVerb.dvLookup, key: "service:/logos/delivery"
    )
    runWorkerWhilePolling(aAfter)
    check aAfter.rc == LdDiscoError
    check aAfter.elapsedMs < 50

  test "F7: real LogosDelivery node with pluginKadDiscovery stops in < 15 s with a hung lookup":
    let poster = startTestPoster()
    defer:
      stopTestPoster()

    let rng = crypto.newRng()
    let work = createTempDir("delivery_disco_node_", "")
    defer:
      removeDir(work)

    if threadGlobalBrokerContext() == DefaultBrokerContext:
      discard initThreadBrokerContext()
    setThreadBrokerContext(newInstanceCtx(threadGlobalBrokerContext()))

    var lookupEntered = false
    let standin = DiscoStandinBackend(
      onStart: proc(): Future[Result[void, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        ok(),
      onStop: proc(): Future[Result[void, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        ok(),
      onLookup: proc(
          serviceId: string, limit: uint32, deadlineMs: uint32
      ): Future[Result[seq[Libp2pPeerRecord], string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        lookupEntered = true
        # Hang for 20 s (simulating an unresponsive provider)
        await sleepAsync(chronos.seconds(20))
        ok(newSeq[Libp2pPeerRecord]()),
      onRandomLookup: proc(
          deadlineMs: uint32
      ): Future[Result[seq[Libp2pPeerRecord], string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        ok(newSeq[Libp2pPeerRecord]()),
      onStartAdvertising: proc(
          serviceId: string, data, record: seq[byte], leaseMs: uint32
      ): Future[Result[uint32, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        ok(leaseMs),
      onRenewAdvertising: proc(
          serviceId: string, leaseMs: uint32
      ): Future[Result[uint32, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        ok(leaseMs),
      onStopAdvertising: proc(
          serviceId: string
      ): Future[Result[bool, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        ok(true),
      onRegisterInterest: proc(
          serviceId: string
      ): Future[Result[void, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        ok(),
      onUnregisterInterest: proc(
          serviceId: string
      ): Future[Result[void, string]] {.
          async: (raises: [CancelledError]), gcsafe
      .} =
        ok(),
    )

    let cfg = DeliveryConfiguration(
      cluster_id: Opt.some(3'u16),
      num_shards: Opt.some(1'u16),
      mode: Opt.some(
        DeliveryConfigurationModeChoice(kind: DeliveryConfigurationModeChoiceKind.Core)
      ),
      entry_layer: Opt.some(
        DeliveryConfigurationEntryLayerChoice(
          kind: DeliveryConfigurationEntryLayerChoiceKind.Messaging
        )
      ),
      listen_ip: Opt.some("127.0.0.1"),
      tcp_port: Opt.some(0'u16),
      quic: Opt.some(false),
      discv5: Opt.some(true),
      discovery: Opt.some(
        DeliveryConfigurationDiscoveryChoice(
          kind: DeliveryConfigurationDiscoveryChoiceKind.Libp2p_module
        )
      ),
      kad_service_lookup_interval_sec: Opt.some(1'u32),
      dns_name_servers: @["127.0.0.1"],
      log_level: Opt.some(DeliveryConfigLogLevel(kind: DeliveryConfigLogLevelKind.Warn)),
    )
    let resolved = resolveDeliveryConfig(cfg, work, rng).get
    let node = (waitFor LogosDelivery.new(resolved.deliveryConf)).get
    let plugin = initDiscoBridge(
      routeSet = nil,
      poster = poster,
      standin = standin,
      postOverride = testPostFn,
      requestTimeoutMs = 30_000'u32,
      verbWaitMs = 25_000'u64,
    )
    defer:
      discard closeDiscoBridge("test end")

    check (waitFor SetServiceDiscoveryPlugin.request(node.waku.brokerCtx, plugin)).isOk
    check (waitFor node.start()).isOk

    # Trigger a hung lookup on delivery's discovery worker thread:
    let hungFut = PluginLookup.request(node.waku.brokerCtx, "service:/logos/delivery", 5)
    let waitDeadline = getMonoTime() + initDuration(seconds = 5)
    while not lookupEntered and getMonoTime() < waitDeadline:
      waitFor sleepAsync(chronos.milliseconds(20))
    check lookupEntered

    # F7 / S3 drain-first stop: wake waiting verbs FIRST, then node.stop().
    # Must finish well under 15 s (typically < 1 s).
    let tStop = getMonoTime()
    let woken = wakeWaitingDiscoVerbs("delivery_module is stopping")
    check woken >= 1
    let stopRes = waitFor node.stop()
    let stopMs = (getMonoTime() - tStop).inMilliseconds
    check stopRes.isOk
    check stopMs < 15_000
    echo "F7 stop with hung lookup completed in ", stopMs, " ms"
    discard waitFor hungFut
