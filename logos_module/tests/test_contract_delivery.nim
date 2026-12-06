## delivery_module's by-path contract suite (plan §8; conditions 1-9).
##
## Drives the built module library at `DELIVERY_LIBRARY` with `logos_sdk_common/testing/bypath`
## as a Module Host drives it, one instance lifetime per child process (`childCase`).
## Every response and published event is validated against `DELIVERY_CONTRACT`.
##
## Loopback only: every node listens on 127.0.0.1 with `dns_name_servers = ["127.0.0.1"]`.

when defined(posix):
  import std/[dynlib, monotimes, os, osproc, posix, streams, strtabs, strutils, tempfiles, times]
  import unittest2
  import ./support/contract

  const
    DirVar = "DELIVERY_TEST_DIR"
    PeerAddrFileVar = "DELIVERY_PEER_ADDR_FILE"
    DoneFileVar = "DELIVERY_DONE_FILE"
    QuicVar = "DELIVERY_TEST_QUIC"
    TestTopic = "/delivery-module-test/1/chat/proto"

  # --- Child cases ------------------------------------------------------------

  childCase "identity":
    let l = lib()
    need($l.name() == Module, $l.name())
    var n: csize_t
    let p = l.callSurface(addr n)
    let bytes = @(cast[ptr UncheckedArray[uint8]](p).toOpenArray(0, int(n) - 1))
    need(
      bytes == callSurfaceDescriptor(binding()).get,
      "the call surface descriptor does not match delivery_module.cddl",
    )
    # Export list hides NimMain, bundled C libraries, and rln_stubs.
    for hidden in [
      "liblogos_delivery_moduleNimMain",
      "ffi_new",
      "logosdelivery_rln_set_plugin",
      "secp256k1_context_create",
    ]:
      need(l.handle.symAddr(cstring(hidden)) == nil, hidden & " must not be exported")

  childCase "lifecycle_and_inspection":
    var m = started(lib(), stateDirFor("lifecycle"), configuration(loopbackConfig()))
    need(m.surface == viaDeferred)
    need(m.waitRunning(), "node did not reach running state")

    let ver = callOk[DeliveryVersionResponse](m, "version", request(DeliveryVersionRequest()))
    need(ver.kind == DeliveryVersionResponseKind.Map_library_version_module_version)
    need(
      ver.arm_Map_library_version_module_version.module_version == ModuleVersion,
      ver.arm_Map_library_version_module_version.module_version,
    )

    let ids = callOk[DeliveryAvailableNodeInfoIdsResponse](
      m, "available_node_info_ids", request(DeliveryAvailableNodeInfoIdsRequest())
    )
    need(ids.kind == DeliveryAvailableNodeInfoIdsResponseKind.Map_ids)
    need(ids.arm_Map_ids.ids.len >= 13, $ids.arm_Map_ids.ids.len)

    let peerId = m.nodeInfo(DeliveryNodeInfoIdKind.Peer_id)
    need(peerId.startsWith("16Uiu2"), "unexpected peer id: " & peerId)
    let addrs = m.nodeInfo(DeliveryNodeInfoIdKind.Multiaddrs)
    need("/ip4/127.0.0.1/tcp/" in addrs, "unexpected multiaddrs: " & addrs)
    need(m.nodeInfo(DeliveryNodeInfoIdKind.Is_running) == "true")
    need(m.nodeInfo(DeliveryNodeInfoIdKind.Rln_refused_calls) == "0")
    need(m.nodeInfo(DeliveryNodeInfoIdKind.Rln_mounted) == "false")
    need(m.nodeInfo(DeliveryNodeInfoIdKind.Mix_rln_mounted) == "false")

    let cs = m.connStatus()
    need(cs.kind == DeliveryConnectionStatusResponseKind.Map_status)

    # lcn.metrics_source: collect_open_metrics_text returns non-empty OpenMetrics text.
    let om = m.collectOpenMetricsText()
    need(
      om.kind == LcnNSMetricsSourceCollectOpenMetricsTextResponseKind.Map_text,
      "collect_open_metrics_text returned failure",
    )
    need(
      "# TYPE" in om.arm_Map_text.text,
      "collect_open_metrics_text missing '# TYPE' header",
    )
    let cm = m.collectMetrics()
    need(cm.kind == LcnNSMetricsSourceCollectMetricsResponseKind.Map_failure)
    need(
      cm.arm_Map_failure.failure.code.kind ==
        LcnNSMetricsSourceFailureCodeChoiceKind.Unavailable
    )

    # Stop -> verify not-started on send, subscribe, unsubscribe, connection_status (G97 (b)).
    let stp = m.stopDelivery()
    need(stp.state.kind == DeliveryNodeStatusKind.Stopped)
    need(stp.was_running)

    let sendStopped = m.sendMessage(TestTopic, @[1'u8, 2'u8])
    need(sendStopped.kind == DeliverySendResponseKind.Map_failure)
    need(
      sendStopped.arm_Map_failure.failure.code.kind == DeliveryFailureCodeKind.Not_started,
      $sendStopped.arm_Map_failure.failure.code.kind,
    )
    let subStopped = m.subscribeTopic(TestTopic)
    need(subStopped.kind == DeliverySubscribeResponseKind.Map_failure)
    need(subStopped.arm_Map_failure.failure.code.kind == DeliveryFailureCodeKind.Not_started)
    let unsubStopped = m.unsubscribeTopic(TestTopic)
    need(unsubStopped.kind == DeliveryUnsubscribeResponseKind.Map_failure)
    need(unsubStopped.arm_Map_failure.failure.code.kind == DeliveryFailureCodeKind.Not_started)
    let csStopped = m.connStatus()
    need(csStopped.kind == DeliveryConnectionStatusResponseKind.Map_failure)
    need(csStopped.arm_Map_failure.failure.code.kind == DeliveryFailureCodeKind.Not_started)

    # Restart via `start` (G97 (b), §3.7).
    let restarted = m.startDelivery()
    need(restarted == DeliveryNodeStatusKind.Running)
    need(m.nodeInfo(DeliveryNodeInfoIdKind.Peer_id) == peerId)

    checkEventsConform()
    var sawStarting = false
    var sawRunning = false
    var sawStopped = false
    let evDeadline = getMonoTime() + initDuration(seconds = 3)
    while getMonoTime() < evDeadline and not (sawStarting and sawRunning and sawStopped):
      for ev in snapshotEvents():
        if ev.name == "delivery.node_state_changed_event":
          let decoded = DeliveryNodeStateChangedEvent.decode(ev.payload).get
          case decoded.state.kind
          of DeliveryNodeStatusKind.Starting: sawStarting = true
          of DeliveryNodeStatusKind.Running: sawRunning = true
          of DeliveryNodeStatusKind.Stopped: sawStopped = true
          else: discard
      if not (sawStarting and sawRunning and sawStopped):
        sleep(20)
    need(sawStarting and sawRunning and sawStopped, "missing lifecycle state events")
    m.stop()

  childCase "key_create":
    let dir = getEnv(DirVar)
    var m = started(lib(), dir, configuration(loopbackConfig()))
    need(m.waitRunning())
    let keyPath = dir / KeyFileName
    need(fileExists(keyPath), "node.key was not created")
    need(modeOf(keyPath) == 0o600, "node.key mode is not 0600: " & $modeOf(keyPath))
    let dataDir = dir / "data"
    need(dirExists(dataDir), "data dir was not created")
    need(modeOf(dataDir) == 0o700, "data dir mode is not 0700")
    writeFile(dir / "peer_id.txt", m.nodeInfo(DeliveryNodeInfoIdKind.Peer_id))
    m.stop()

  childCase "key_reuse":
    let dir = getEnv(DirVar)
    let prev = readFile(dir / "peer_id.txt").strip()
    var m = started(lib(), dir, configuration(loopbackConfig()))
    need(m.waitRunning())
    let cur = m.nodeInfo(DeliveryNodeInfoIdKind.Peer_id)
    need(cur == prev, "peer id changed across restart: " & prev & " vs " & cur)
    m.stop()

  childCase "key_loose_refused":
    let dir = getEnv(DirVar)
    let keyPath = dir / KeyFileName
    doAssert posix.chmod(cstring(keyPath), Mode(0o644)) == 0
    let f = refusedAt(dir, configuration(loopbackConfig()))
    need(f.code == ecInvalidParams, describe(f))

  childCase "refuse_empty_dns":
    let f = refusedAt(
      stateDirFor("empty-dns"), configuration(loopbackConfig(dnsServers = @[]))
    )
    need(f.code == ecInvalidParams, describe(f))

  childCase "refuse_onchain_rln_preset_twn":
    let f = refusedAt(
      stateDirFor("twn-preset"), configuration(loopbackConfig(preset = "twn"))
    )
    need(f.code == ecInvalidParams, describe(f))
    need("on-chain" in f.message.get("").toLowerAscii() or "rln" in f.message.get("").toLowerAscii())

  childCase "refuse_onchain_rln_cluster1":
    let f = refusedAt(
      stateDirFor("cluster1"), configuration(loopbackConfig(clusterId = 1'u16))
    )
    need(f.code == ecInvalidParams, describe(f))

  # What configures the messaging layer, with the kernel entry layer, which has none
  # (review 2026-12-02, G12): refused by name, as logos-delivery's own configuration
  # does it (`resolveCliConf`), never dropped. "kernel_entry_layer" is the control.

  proc kernelConfig(): DeliveryConfiguration =
    loopbackConfig(entryLayer = DeliveryConfigurationEntryLayerChoiceKind.Kernel)

  childCase "refuse_kernel_mode":
    var c = kernelConfig()
    c.mode = Opt.some(
      DeliveryConfigurationModeChoice(kind: DeliveryConfigurationModeChoiceKind.Edge)
    )
    let f = refusedAt(stateDirFor("kernel-mode"), configuration(c))
    need(f.code == ecInvalidParams, f.describe())
    need("mode requires" in f.message.get(""), f.describe())

  childCase "refuse_kernel_reliability":
    var c = kernelConfig()
    c.reliability = Opt.some(true)
    let f = refusedAt(stateDirFor("kernel-reliability"), configuration(c))
    need(f.code == ecInvalidParams, f.describe())
    need("reliability requires" in f.message.get(""), f.describe())

  childCase "refuse_kernel_rate_limit":
    var c = kernelConfig()
    c.rate_limit = Opt.some(DeliveryConfigRateLimit(enabled: true))
    let f = refusedAt(stateDirFor("kernel-rate-limit"), configuration(c))
    need(f.code == ecInvalidParams, f.describe())
    need("rate_limit requires" in f.message.get(""), f.describe())

  childCase "refuse_env_rln_disable_validation":
    # Addendum §10.3 / L1: setting `<EXE>_RLN_DISABLE_VALIDATION=true` must fail `_init`.
    let exeName = extractFilename(getAppFilename()).toUpperAscii().replace('-', '_')
    putEnv(exeName & "_RLN_DISABLE_VALIDATION", "true")
    let f = refusedAt(stateDirFor("env-disable-val"), configuration(loopbackConfig()))
    need(f.code == ecInvalidParams, describe(f))

  childCase "hostile_env_ignored":
    # L1 / L11: hostile non-validation env vars must not divert archive/rest/peer-persistence.
    let exeName = extractFilename(getAppFilename()).toUpperAscii().replace('-', '_')
    putEnv(exeName & "_STORE", "true")
    putEnv(exeName & "_REST", "true")
    putEnv(exeName & "_PEER_PERSISTENCE", "true")
    putEnv("LOGOS_RLN_DISABLE_AUTO_UNLOCK", "1")
    putEnv("LEZ_RLN_SEQUENCER", "http://127.0.0.1:1")
    var m = started(lib(), stateDirFor("hostile-env"), configuration(loopbackConfig()))
    need(m.waitRunning())
    need(m.nodeInfo(DeliveryNodeInfoIdKind.Is_running) == "true")
    m.stop()

  # G940: one instance per process lifetime. A second `_init` in the same process is
  # refused cleanly: a stated failure, and the first instance keeps working. The claim
  # outlives the first instance's `_destroy`.
  childCase "second_instance_refused":
    var m = started(lib(), stateDirFor("first"), configuration(loopbackConfig()))
    need(m.waitRunning(), "the first instance did not reach running state")
    let f = refusedAt(stateDirFor("second"), configuration(loopbackConfig()))
    need(f.code == ecModule, describe(f))
    need("one instance per process lifetime" in f.message.get(""), describe(f))
    need(m.nodeInfo(DeliveryNodeInfoIdKind.Is_running) == "true")
    need(m.nodeState().state.kind == DeliveryNodeStatusKind.Running)
    let om = m.collectOpenMetricsText()
    need(om.kind == LcnNSMetricsSourceCollectOpenMetricsTextResponseKind.Map_text)
    m.stop()
    let g = refusedAt(stateDirFor("third"), configuration(loopbackConfig()))
    need(g.code == ecModule, describe(g))
    need("one instance per process lifetime" in g.message.get(""), describe(g))

  # The control: a refusal of the configuration comes before the claim is kept, so the
  # same process can still start its one instance after it.
  childCase "refusal_keeps_process_free":
    let f = refusedAt(
      stateDirFor("refused-first"), configuration(loopbackConfig(dnsServers = @[]))
    )
    need(f.code == ecInvalidParams, describe(f))
    var m = started(lib(), stateDirFor("after-refusal"), configuration(loopbackConfig()))
    need(m.waitRunning(), "the instance after a refusal did not reach running state")
    m.stop()

  childCase "two_node_receiver":
    ## Node B: starts, subscribes, publishes its multiaddr to `DELIVERY_PEER_ADDR_FILE`,
    ## then waits until it receives both payloads (correlated + empty-correlation) from Node A.
    let addrFile = getEnv(PeerAddrFileVar)
    let doneFile = getEnv(DoneFileVar)
    ## With `DELIVERY_TEST_QUIC=1` both nodes run QUIC and B publishes its QUIC address
    ## alone, so the exchange goes through delivery's own BoringSSL (G941).
    let quic = getEnv(QuicVar) == "1"
    var m = started(
      lib(),
      stateDirFor(if quic: "node-b-quic" else: "node-b"),
      configuration(loopbackConfig(quic = quic)),
    )
    need(m.waitRunning())
    let sub = m.subscribeTopic(TestTopic)
    need(sub.kind == DeliverySubscribeResponseKind.Map)
    let addrs = m.nodeInfo(DeliveryNodeInfoIdKind.Multiaddrs).split(",")
    var peerAddr = ""
    for a in addrs:
      let wanted =
        if quic:
          "/ip4/127.0.0.1/udp/" in a and "/quic-v1" in a
        else:
          "/ip4/127.0.0.1/tcp/" in a and "/quic" notin a
      if wanted:
        peerAddr = a
        break
    need(
      peerAddr.len > 0,
      "no loopback " & (if quic: "quic" else: "tcp") & " multiaddr: " & addrs.join(","),
    )
    writeFile(addrFile, peerAddr)

    let deadline = getMonoTime() + initDuration(seconds = 25)
    var got1 = false
    var got2 = false
    while getMonoTime() < deadline and not (got1 and got2):
      for ev in snapshotEvents():
        if ev.name == "delivery.message_received_event":
          let decoded = DeliveryMessageReceivedEvent.decode(ev.payload).get
          if decoded.content_topic == TestTopic:
            let txt = cast[string](decoded.payload)
            if txt == "hello-correlated":
              got1 = true
            elif txt == "hello-uncorrelated":
              got2 = true
      if not (got1 and got2):
        sleep(50)
    need(got1, "receiver did not receive correlated message")
    need(got2, "receiver did not receive uncorrelated message")
    checkEventsConform()
    let unsub = m.unsubscribeTopic(TestTopic)
    need(unsub.kind == DeliveryUnsubscribeResponseKind.Map)
    writeFile(doneFile, "ok")
    m.stop()

  childCase "two_node_sender":
    ## Node A: dials Node B via `static_nodes`, sends two messages (one with 16-byte
    ## correlation, one with empty correlation), verifies `message_propagated_event`
    ## echoes correlation + request_id (T l.833, F13).
    let addrFile = getEnv(PeerAddrFileVar)
    let doneFile = getEnv(DoneFileVar)
    let peerAddr = readFile(addrFile).strip()
    let quic = getEnv(QuicVar) == "1"
    need(not quic or "/quic-v1" in peerAddr, "not a QUIC address: " & peerAddr)
    var m = started(
      lib(),
      stateDirFor(if quic: "node-a-quic" else: "node-a"),
      configuration(loopbackConfig(staticNodes = @[peerAddr], quic = quic)),
    )
    need(m.waitRunning())
    let sub = m.subscribeTopic(TestTopic)
    need(sub.kind == DeliverySubscribeResponseKind.Map)
    # Wait briefly for gossipsub mesh to form with Node B.
    let meshDeadline = getMonoTime() + initDuration(seconds = 10)
    while getMonoTime() < meshDeadline:
      let cs = m.connStatus()
      if cs.kind == DeliveryConnectionStatusResponseKind.Map_status and
          cs.arm_Map_status.status.kind != DeliveryConnectivityStatusKind.Disconnected:
        break
      sleep(100)
    sleep(500)

    let corr = @[
      0x10'u8, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80,
      0x90, 0xa0, 0xb0, 0xc0, 0xd0, 0xe0, 0xf0, 0x01,
    ]
    let s1 = m.sendMessage(TestTopic, cast[seq[byte]]("hello-correlated"), corr)
    need(s1.kind == DeliverySendResponseKind.Map_request_id, "send 1 failed")
    let rid1 = s1.arm_Map_request_id.request_id

    let s2 = m.sendMessage(TestTopic, cast[seq[byte]]("hello-uncorrelated"), @[])
    need(s2.kind == DeliverySendResponseKind.Map_request_id, "send 2 failed")
    let rid2 = s2.arm_Map_request_id.request_id

    let propDeadline = getMonoTime() + initDuration(seconds = 15)
    var sawProp1 = false
    var sawProp2 = false
    while getMonoTime() < propDeadline and not (sawProp1 and sawProp2):
      for ev in snapshotEvents():
        if ev.name == "delivery.message_propagated_event":
          let decoded = DeliveryMessagePropagatedEvent.decode(ev.payload).get
          if decoded.request_id == rid1 and decoded.correlation == corr:
            sawProp1 = true
          if decoded.request_id == rid2 and decoded.correlation.len == 0:
            sawProp2 = true
      if not (sawProp1 and sawProp2):
        sleep(50)
    need(sawProp1, "missing message_propagated_event with matching correlation")
    need(sawProp2, "missing message_propagated_event with empty correlation")

    let rxDeadline = getMonoTime() + initDuration(seconds = 15)
    while getMonoTime() < rxDeadline and not fileExists(doneFile):
      sleep(50)
    need(fileExists(doneFile), "receiver did not finish")
    checkEventsConform()
    m.stop()

  childCase "kernel_entry_layer":
    ## Testnet v0.4 kernel-only relay mode: starts cleanly with no messaging layer,
    ## node_info and metrics_source work, messaging RPCs return typed `unavailable`.
    var m = started(
      lib(),
      stateDirFor("kernel-layer"),
      configuration(
        loopbackConfig(entryLayer = DeliveryConfigurationEntryLayerChoiceKind.Kernel)
      ),
    )
    need(m.waitRunning(), "kernel-mode node did not reach running state")
    let peerId = m.nodeInfo(DeliveryNodeInfoIdKind.Peer_id)
    need(peerId.startsWith("16Uiu2"), "unexpected peer id in kernel mode: " & peerId)
    need(m.nodeInfo(DeliveryNodeInfoIdKind.Is_running) == "true")
    let cs = m.connStatus()
    need(cs.kind == DeliveryConnectionStatusResponseKind.Map_status)

    let sendRes = m.sendMessage(TestTopic, @[1'u8, 2'u8])
    need(sendRes.kind == DeliverySendResponseKind.Map_failure)
    need(
      sendRes.arm_Map_failure.failure.code.kind == DeliveryFailureCodeKind.Unavailable,
      $sendRes.arm_Map_failure.failure.code.kind,
    )
    let subRes = m.subscribeTopic(TestTopic)
    need(subRes.kind == DeliverySubscribeResponseKind.Map_failure)
    need(
      subRes.arm_Map_failure.failure.code.kind == DeliveryFailureCodeKind.Unavailable,
      $subRes.arm_Map_failure.failure.code.kind,
    )
    let unsubRes = m.unsubscribeTopic(TestTopic)
    need(unsubRes.kind == DeliveryUnsubscribeResponseKind.Map_failure)
    need(
      unsubRes.arm_Map_failure.failure.code.kind == DeliveryFailureCodeKind.Unavailable,
      $unsubRes.arm_Map_failure.failure.code.kind,
    )

    let om = m.collectOpenMetricsText()
    need(om.kind == LcnNSMetricsSourceCollectOpenMetricsTextResponseKind.Map_text)
    need("# TYPE" in om.arm_Map_text.text)

    let stp = m.stopDelivery()
    need(stp.state.kind == DeliveryNodeStatusKind.Stopped)
    need(stp.was_running)
    checkEventsConform()
    m.stop()

  # --- Parent suite -----------------------------------------------------------

  proc run(name: string, env: openArray[(string, string)] = @[]): ChildEnd =
    let r = runChild(name, env)
    check r.passed
    if not r.passed:
      echo "child ", name, " failed: ", r.describe()
    r

  proc twoNode(work: string, quic: bool) =
    let tag = if quic: "-quic" else: ""
    let addrFile = work / ("peer_addr" & tag & ".txt")
    let doneFile = work / ("rx_done" & tag & ".txt")
    let exe = getAppFilename()
    var rxEnv = newStringTable(modeCaseSensitive)
    for k, v in envPairs():
      rxEnv[k] = v
    rxEnv[CaseVar] = "two_node_receiver"
    rxEnv[PeerAddrFileVar] = addrFile
    rxEnv[DoneFileVar] = doneFile
    rxEnv[QuicVar] = if quic: "1" else: "0"
    let p = startProcess(exe, args = @[], env = rxEnv, options = {poStdErrToStdOut})
    let addrDeadline = getMonoTime() + initDuration(seconds = 15)
    while getMonoTime() < addrDeadline and not fileExists(addrFile):
      sleep(50)
    check fileExists(addrFile)
    if fileExists(addrFile):
      discard run(
        "two_node_sender",
        [
          (PeerAddrFileVar, addrFile),
          (DoneFileVar, doneFile),
          (QuicVar, if quic: "1" else: "0"),
        ],
      )
    let rxCode = p.waitForExit(15_000)
    if rxCode != 0:
      echo "receiver output:\n", p.outputStream.readAll()
    p.close()
    check rxCode == 0

  proc main() =
    if caseName().len > 0:
      failCase("unknown case: " & caseName())
    let work = createTempDir("delivery_contract_", "")
    defer:
      removeDir(work)
    putEnv(StateVar, work)

    suite "delivery_module contract (" & hostSide() & ")":
      test "identity, call surface, and export hiding":
        discard run("identity")

      test "lifecycle, version, node_info, not-started, and restart":
        discard run("lifecycle_and_inspection")

      test "kernel entry_layer starts cleanly, guards messaging RPCs, serves metrics_source":
        discard run("kernel_entry_layer")

      test "node.key created 0600, reused across restart, loose perms refused":
        let keyDir = work / "key-persist"
        createDir(keyDir)
        doAssert posix.chmod(cstring(keyDir), Mode(0o700)) == 0
        discard run("key_create", [(DirVar, keyDir)])
        discard run("key_reuse", [(DirVar, keyDir)])
        discard run("key_loose_refused", [(DirVar, keyDir)])

      test "refuses empty dns_name_servers and on-chain RLN presets":
        discard run("refuse_empty_dns")
        discard run("refuse_onchain_rln_preset_twn")
        discard run("refuse_onchain_rln_cluster1")

      test "refuses mode, reliability and rate_limit with the kernel entry layer":
        discard run("refuse_kernel_mode")
        discard run("refuse_kernel_reliability")
        discard run("refuse_kernel_rate_limit")

      test "refuses env rlnDisableValidation and ignores hostile env vars":
        discard run("refuse_env_rln_disable_validation")
        discard run("hostile_env_ignored")

      test "a second instance in one process is refused cleanly (G940)":
        discard run("second_instance_refused")
        discard run("refusal_keeps_process_free")

      test "two-node loopback send/receive with correlation":
        twoNode(work, quic = false)

      test "two-node loopback over QUIC, through delivery's BoringSSL (G941)":
        twoNode(work, quic = true)

  when isMainModule:
    main()
