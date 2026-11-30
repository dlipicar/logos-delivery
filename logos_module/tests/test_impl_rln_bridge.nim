## Implementation suite for `delivery_module`: RLN bridge, Mix RLN, correlation map,
## typed RLN error classification, shipped preset checks, unvalidated acceptance guards,
## load > 64 concurrent validations, provider restart recovery, and Mix cap of 64
## (plan §8; DECISIONS G532, G533, F2, F4, F6, F13, L14, addendum §10.3-§10.5).

{.warning[UnusedImport]: off.}

import std/[json, monotimes, os, strutils, tempfiles, times]
import unittest2
import pkg/chronos
import pkg/results
import pkg/stew/[byteutils, endians2]
import pkg/libp2p/crypto/crypto

import brokers/broker_context
import logos_delivery
import logos_delivery/waku/factory/waku_conf
import logos_delivery/waku/rln/[types as rtypes, rln_plugin]
import logos_delivery/waku/rln/rln_lez/[rln_lez, transport]
import logos_delivery/waku/waku_core/message/message
import mix_rln_spam_protection/module_api

import ../generated/[delivery_module_types, delivery_module_configuration_types]
import ../src/module/[config, events, rln_bridge]

const
  TestRegistry = "logos:devnet:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  TestRlnId = "6d69782d726c6e2d7370616d2d70726f74656374696f6e2f7631000000000000"
  TestMemberHash = "11".repeat(32)
  TestProofHex = "ab".repeat(RlnProofSize)

proc baseCfg(preset = "", clusterId = 3'u16): DeliveryConfiguration =
  DeliveryConfiguration(
    preset: if preset.len > 0: Opt.some(preset) else: Opt.none(string),
    cluster_id: if preset.len > 0: Opt.none(uint16) else: Opt.some(clusterId),
    num_shards: if preset.len > 0: Opt.none(uint16) else: Opt.some(1'u16),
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
    discv5: Opt.some(false),
    discovery: Opt.some(
      DeliveryConfigurationDiscoveryChoice(
        kind: DeliveryConfigurationDiscoveryChoiceKind.None
      )
    ),
    dns_name_servers: @["127.0.0.1"],
    log_level: Opt.some(DeliveryConfigLogLevel(kind: DeliveryConfigLogLevelKind.Warn)),
  )

proc makeHealthyStandin(
    delayMs = 2,
    verdict = "valid",
    mixFail = false,
): RlnStandinBackend =
  RlnStandinBackend(
    call: proc(
        op: RlnBackendOp,
        registryId, rlnIdentifier, signalHex, timestamp, proofJson: string,
        timeoutMs: uint64,
    ): Future[RlnBackendResult] {.async: (raises: [CancelledError]), gcsafe.} =
      if delayMs > 0:
        await sleepAsync(chronos.milliseconds(delayMs))
      case op
      of RlnBackendOp.roGetMembershipState:
        return RlnBackendResult(
          ok: true,
          value:
            """{"state":"active","membership_hash":"""" & TestMemberHash &
            """","leaf_index":0,"rate_limit":100}""",
        )
      of RlnBackendOp.roGetEpochQuota:
        return RlnBackendResult(
          ok: true,
          value:
            """{"error":null,"success":true,"value":{"epoch_index":7,"rate_limit":100,"remaining":99}}""",
        )
      of RlnBackendOp.roGenerateProof:
        if registryId == TestRegistry and rlnIdentifier == TestRlnId:
          # Mix proof format if called with Mix identifier, else canonical proof.
          var epoch = 0'u64
          try:
            epoch = uint64(parseBiggestUInt(timestamp)) div 10
          except CatchableError:
            discard
          var e = newSeq[byte](32)
          let le = toBytesLE(epoch)
          for i in 0 .. 7:
            e[i] = le[i]
          return RlnBackendResult(
            ok: true,
            value:
              """{"error":null,"success":true,"value":{"proof_canonical":"""" &
              TestProofHex & """","proof":"""" & "cd".repeat(128) & """","root":"""" &
              "11".repeat(32) & """","epoch":"""" & byteutils.toHex(e) & """","share_x":"""" &
              "22".repeat(32) & """","share_y":"""" & "33".repeat(32) &
              """","nullifier":"""" & "44".repeat(32) & """"}}""",
          )
        return RlnBackendResult(
          ok: true,
          value:
            """{"error":null,"success":true,"value":{"proof_canonical":"""" &
            TestProofHex & """"}}""",
        )
      of RlnBackendOp.roValidateProof:
        if mixFail:
          return RlnBackendResult(
            ok: false,
            errClass: "transient",
            errKind: "provider_failure",
            errMessage: "simulated backend failure",
          )
        return RlnBackendResult(
          ok: true,
          value:
            """{"error":null,"success":true,"value":{"verdict":"""" & verdict &
            """","external_nullifier":"""" & "55".repeat(32) & """"}}""",
        )
      of RlnBackendOp.roGetRegistryParameters:
        return RlnBackendResult(
          ok: true,
          value:
            """{"error":null,"success":true,"value":{"epoch_size_sec":10,"max_epoch_gap":3}}""",
        )
  )

suite "delivery_module implementation: config, correlation, and RLN bridge":
  test "correlation map: empty value, folded sends, and bounded eviction (F13)":
    var cmap = initCorrelationMap(maxEntries = 3, maxAge = initDuration(seconds = 60))
    let t0 = getMonoTime()
    # Rule 1: empty correlation
    let emptyCorr = @[newSeq[byte]()]
    cmap.record("req-empty", @[], t0)
    check cmap.lookup("req-empty", t0) == emptyCorr
    # Rule 2: folded sends sharing one request_id with two distinct correlation tokens
    let c1 = @[1'u8, 2, 3, 4]
    let c2 = @[5'u8, 6, 7, 8]
    cmap.record("req-fold", c1, t0)
    cmap.record("req-fold", c2, t0)
    cmap.record("req-fold", c1, t0) # duplicate ignored
    check cmap.lookup("req-fold", t0) == @[c1, c2]
    # Rule 3: bounded by maxEntries (3) -> inserting 2 more evicts req-empty
    cmap.record("req-3", @[9'u8], t0)
    cmap.record("req-4", @[10'u8], t0)
    check cmap.len == 3
    check cmap.lookup("req-empty", t0) == emptyCorr # evicted -> empty fallback
    check cmap.lookup("req-fold", t0) == @[c1, c2]
    # Rule 3: age eviction
    let tLater = t0 + initDuration(seconds = 120)
    check cmap.lookup("req-fold", tLater) == emptyCorr
    check cmap.len == 0

  test "message_error_event classification marks RLN failures retryable (L14)":
    let (r1, retry1) = classifyMessageError("publish error: RLN validation failed")
    check r1.kind == DeliveryMessageErrorReasonKind.Rln_validation_failed
    check retry1

    let (r2, retry2) = classifyMessageError("RLN proof generation failed: NotReady")
    check r2.kind == DeliveryMessageErrorReasonKind.Rln_not_ready
    check retry2

    let (r3, retry3) = classifyMessageError("RLN epoch budget exhausted")
    check r3.kind == DeliveryMessageErrorReasonKind.Rln_budget_exhausted
    check retry3

    let (r4, retry4) = classifyMessageError("Send queue full, retry later")
    check r4.kind == DeliveryMessageErrorReasonKind.Queue_full
    check retry4

    let (r5, retry5) = classifyMessageError("unknown transport failure")
    check r5.kind == DeliveryMessageErrorReasonKind.Failed
    check not retry5

  test "shipped presets: twn refused, non-onchain presets accepted without rln_evm (F2)":
    let rng = crypto.newRng()
    let work = createTempDir("delivery_presets_", "")
    defer:
      removeDir(work)

    # On-chain RLN presets refused:
    for bad in ["twn"]:
      let d = work / bad
      createDir(d)
      let res = resolveDeliveryConfig(baseCfg(preset = bad), d, rng)
      check res.isErr

    # cluster_id=1 maps to twn and must be refused:
    let d1 = work / "cluster1"
    createDir(d1)
    check resolveDeliveryConfig(baseCfg(clusterId = 1'u16), d1, rng).isErr

    # Shipped presets without on-chain RLN resolve cleanly with rlnEvmConf=none:
    for good in ["logos.dev", "logos.test", "status.prod", "status.staging"]:
      let d = work / good
      createDir(d)
      let res = resolveDeliveryConfig(baseCfg(preset = good), d, rng)
      check res.isOk
      if res.isOk:
        let wakuConf = WakuNodeConf(res.get.deliveryConf.kernelConf).toWakuConf()
        check wakuConf.isOk
        check wakuConf.get.rlnEvmConf.isNone()
        check not wakuConf.get.rlnDisableValidation
        check wakuConf.get.storeServiceConf.isNone()
        check not wakuConf.get.peerPersistence

  test "RLN bridge: all 4 plugin calls, bad proof rejected, never invents verdict":
    let rlnCfg = RlnSettings(
      enabled: true, registryId: TestRegistry, rlnIdentifier: TestRlnId
    )
    let mixCfg = MixRlnSettings(enabled: false)
    installRlnBridge(nil, rlnCfg, mixCfg, standin = makeHealthyStandin())
    defer:
      uninstallRlnBridge()

    let lez = RlnLez.init()

    # 1. get_membership_state
    let ms = waitFor lez.getMembershipState()
    check ms.isOk
    check ms.get.status == MembershipStatus.Active

    # 2. get_epoch_quota
    let q = waitFor lez.getEpochQuota(1700000000'u64)
    check q.isOk
    check q.get.epochIndex == 7'u64
    check q.get.remaining == 99'u64

    # 3. generate_proof
    let proof = waitFor lez.generateProof(@[1'u8, 2, 3], 1700000000'u64)
    check proof.isOk

    # 4. validate_proof (valid)
    let vOk = waitFor lez.validateProof(@[1'u8, 2, 3], 1700000000'u64, proof.get)
    check vOk.isOk
    check vOk.get.verdict == ProofVerdict.Valid

    # 5. Bad proof -> ProofVerdict.Invalid
    setRlnStandin(makeHealthyStandin(verdict = "invalid"))
    let vBad = waitFor lez.validateProof(@[1'u8, 2, 3], 1700000000'u64, proof.get)
    check vBad.isOk
    check vBad.get.verdict == ProofVerdict.Invalid

    # 6. Addendum §10.3: unreadable reply -> RlnError, NEVER ProofVerdict.Valid!
    setRlnStandin(
      RlnStandinBackend(
        call: proc(
            op: RlnBackendOp,
            registryId, rlnIdentifier, signalHex, timestamp, proofJson: string,
            timeoutMs: uint64,
        ): Future[RlnBackendResult] {.async: (raises: [CancelledError]), gcsafe.} =
          RlnBackendResult(ok: true, value: "not-valid-json{{{")
      )
    )
    let vMalformed = waitFor lez.validateProof(@[1'u8, 2, 3], 1700000000'u64, proof.get)
    check vMalformed.isErr

    # 7. Addendum §10.3: provider refusal -> RlnError, NEVER ProofVerdict.Valid!
    setRlnStandin(makeHealthyStandin(mixFail = true))
    let vRefused = waitFor lez.validateProof(@[1'u8, 2, 3], 1700000000'u64, proof.get)
    check vRefused.isErr

    # 8. Timeout + late answer dropped:
    uninstallRlnBridge()
    installRlnBridge(
      nil,
      rlnCfg,
      mixCfg,
      standin = RlnStandinBackend(
        call: proc(
            op: RlnBackendOp,
            registryId, rlnIdentifier, signalHex, timestamp, proofJson: string,
            timeoutMs: uint64,
        ): Future[RlnBackendResult] {.async: (raises: [CancelledError]), gcsafe.} =
          await sleepAsync(chronos.milliseconds(500))
          RlnBackendResult(
            ok: true,
            value: """{"error":null,"success":true,"value":{"verdict":"valid"}}""",
          )
      ),
      localTimeoutMs = 40'u64,
    )
    let vTimeout = waitFor lez.validateProof(@[1'u8, 2, 3], 1700000000'u64, proof.get)
    check vTimeout.isErr
    # Late logosdelivery_rln_response for an unknown reqId returns 1 (dropped cleanly).
    check logosdelivery_rln_response(999999'u64, """{"success":true,"value":{"verdict":"valid"}}""") == 1

  test "RLN bridge: >64 concurrent validations held (L14), refusal cap counted (F4), provider drop & recovery (F6)":
    let rlnCfg = RlnSettings(
      enabled: true, registryId: TestRegistry, rlnIdentifier: TestRlnId
    )
    let mixCfg = MixRlnSettings(enabled: false)
    installRlnBridge(
      nil,
      rlnCfg,
      mixCfg,
      standin = makeHealthyStandin(delayMs = 40),
      maxPending = 512,
    )
    defer:
      uninstallRlnBridge()

    let lez = RlnLez.init()
    let proof = waitFor lez.generateProof(@[9'u8], 1700000000'u64)
    check proof.isOk

    # Fire 80 concurrent validate_proof calls (>64): ALL 80 must be held and succeed!
    var futs: seq[Future[Result[ValidationResult, RlnError]]]
    for i in 0 ..< 80:
      futs.add(lez.validateProof(@[byte(i)], 1700000000'u64, proof.get))
    waitFor allFutures(futs)
    for f in futs:
      let r = f.read()
      check r.isOk
      check r.get.verdict == ProofVerdict.Valid
    check rlnRefusedCalls() == 0'u64

    # Test refusal bound and refusal counter (F4): maxPending = 3, fire 5 -> 2 refused.
    uninstallRlnBridge()
    installRlnBridge(
      nil,
      rlnCfg,
      mixCfg,
      standin = makeHealthyStandin(delayMs = 80),
      maxPending = 3,
    )
    var capFuts: seq[Future[Result[ValidationResult, RlnError]]]
    for i in 0 ..< 5:
      capFuts.add(lez.validateProof(@[byte(i)], 1700000000'u64, proof.get))
    waitFor allFutures(capFuts)
    var okCount = 0
    var errCount = 0
    for f in capFuts:
      if f.read().isOk: inc okCount else: inc errCount
    check okCount == 3
    check errCount == 2
    check rlnRefusedCalls() == 2'u64

    # Provider restart recovery (F6): hold calls, simulate route drop -> pending calls
    # answered immediately as transient errors; next call succeeds on recovered provider.
    uninstallRlnBridge()
    installRlnBridge(
      nil,
      rlnCfg,
      mixCfg,
      standin = RlnStandinBackend(
        call: proc(
            op: RlnBackendOp,
            registryId, rlnIdentifier, signalHex, timestamp, proofJson: string,
            timeoutMs: uint64,
        ): Future[RlnBackendResult] {.async: (raises: [CancelledError]), gcsafe.} =
          await sleepAsync(chronos.seconds(10))
          RlnBackendResult(
            ok: true,
            value: """{"error":null,"success":true,"value":{"verdict":"valid"}}""",
          )
      ),
    )
    let heldFut = lez.validateProof(@[42'u8], 1700000000'u64, proof.get)
    waitFor sleepAsync(chronos.milliseconds(20))
    simulateRlnRouteDrop("provider restarted")
    let droppedRes = waitFor heldFut
    check droppedRes.isErr
    # Swap back to healthy provider -> next call succeeds!
    setRlnStandin(makeHealthyStandin(delayMs = 2))
    let recovered = waitFor lez.validateProof(@[42'u8], 1700000000'u64, proof.get)
    check recovered.isOk
    check recovered.get.verdict == ProofVerdict.Valid

  test "RLN bridge with real LogosDelivery node: external mount check, Mix RLN (S2m), and Mix cap 64":
    let rng = crypto.newRng()
    let work = createTempDir("delivery_rln_node_", "")
    defer:
      removeDir(work)

    if threadGlobalBrokerContext() == DefaultBrokerContext:
      discard initThreadBrokerContext()

    # 1. Without plugin installed BEFORE LogosDelivery.new, rlnPlugin is none
    #    (which delivery_module._init refuses when `rln` is configured — addendum §10.3).
    uninstallRlnBridge()
    setThreadBrokerContext(newInstanceCtx(threadGlobalBrokerContext()))
    let noPluginCfg = resolveDeliveryConfig(baseCfg(), work / "no-plugin", rng).get
    let n0 = (waitFor LogosDelivery.new(noPluginCfg.deliveryConf)).get
    check n0.waku.node.rlnPlugin.isNone()
    discard waitFor n0.stop()

    # 2. With RLN + Mix RLN installed BEFORE LogosDelivery.new (S2m):
    let rlnCfg = RlnSettings(
      enabled: true, registryId: TestRegistry, rlnIdentifier: TestRlnId
    )
    let mixCfg = MixRlnSettings(
      enabled: true,
      registryId: TestRegistry,
      rlnIdentifier: TestRlnId,
      metadataTopic: "/test/1/mix-rln-metadata/proto",
    )
    installRlnBridge(nil, rlnCfg, mixCfg, standin = makeHealthyStandin(delayMs = 2))
    defer:
      uninstallRlnBridge()

    var cfg = baseCfg()
    cfg.mix = Opt.some(true)
    cfg.rln = Opt.some(
      DeliveryConfigRln(registry_id: TestRegistry, rln_identifier: TestRlnId)
    )
    cfg.mix_rln = Opt.some(
      DeliveryConfigMixRln(
        registry_id: TestRegistry,
        metadata_topic: "/test/1/mix-rln-metadata/proto",
        rln_identifier: Opt.some(TestRlnId),
      )
    )
    let resolved = resolveDeliveryConfig(cfg, work / "with-rln-mix", rng).get
    setThreadBrokerContext(newInstanceCtx(threadGlobalBrokerContext()))
    let node = (waitFor LogosDelivery.new(resolved.deliveryConf)).get
    check node.waku.node.rlnPlugin.isSome()
    check node.waku.node.rlnPlugin.get().name == "external"
    check not node.waku.node.wakuMixRln.isNil

    check (waitFor node.start()).isOk

    # Drive Mix's three calls through the bridge directly via `rlnMixCall`:
    let regParams = waitFor rlnMixCall("get_registry_parameters", %*[TestRegistry, TestRlnId])
    check regParams.isOk
    check regParams.get{"success"}.getBool(false)

    let genMix = waitFor rlnMixCall(
      "generate_proof", %*[TestRegistry, TestRlnId, "deadbeef", "1700000000"]
    )
    check genMix.isOk
    check genMix.get{"success"}.getBool(false)

    let valMix = waitFor rlnMixCall(
      "validate_proof", %*[TestRegistry, TestRlnId, "deadbeef", "1700000000", "{}"]
    )
    check valMix.isOk
    check valMix.get{"success"}.getBool(false)
    check valMix.get{"value"}{"verdict"}.getStr("") == "valid"

    # Failed Mix validation must return error (never valid):
    setRlnStandin(makeHealthyStandin(delayMs = 2, mixFail = true))
    let valMixFail = waitFor rlnMixCall(
      "validate_proof", %*[TestRegistry, TestRlnId, "deadbeef", "1700000000", "{}"]
    )
    check valMixFail.isOk
    check not valMixFail.get{"success"}.getBool(true)

    # Mix cap of 64 (transport.nim:228): hold 64 Mix calls, 65th fails immediately.
    setRlnStandin(makeHealthyStandin(delayMs = 150))
    var mixFuts: seq[Future[Result[JsonNode, string]]]
    for i in 0 ..< 65:
      mixFuts.add(
        rlnMixCall(
          "validate_proof", %*[TestRegistry, TestRlnId, "aa", "1700000000", "{}"]
        )
      )
    waitFor allFutures(mixFuts)
    let r65 = mixFuts[64].read()
    check r65.isErr
    check "Too many pending Mix RLN requests" in r65.error

    check (waitFor node.stop()).isOk
