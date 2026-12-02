## Typed configuration translation and validation for delivery_module (plan §3.6;
## DECISIONS G532, G536, F2, L1, L2, L3, L4, L5, L13, addendum §10.3).
##
## Guarantees enforced before `LogosDelivery.new`:
## - `dns_name_servers` has at least one valid IP address (L5, L13 / Nim draft 226).
## - On-chain RLN (`rlnEvmConf`, including any preset such as `twn` or `cluster_id: 1`)
##   is refused (F2, Q2 (c): `rln_stubs.c` aborts if on-chain RLN ever runs).
## - `rlnDisableValidation` is never exposed and is refused if set anywhere in the
##   resolved configuration (including via `<EXE>_RLN_DISABLE_VALIDATION`, L1, §10.3).
## - Archive server, peer persistence, REST, and metrics HTTP server are always off.
## - `localStoragePath` is always `<state_dir>/data` (mode 0700) and the node key is
##   `<state_dir>/node.key` (mode 0600, F19).

{.push raises: [], gcsafe.}

import std/[net, os, strutils]
import pkg/results
import pkg/chronicles
import pkg/libp2p/crypto/crypto

import logos_delivery
import logos_delivery/waku/common/logging
import logos_delivery/waku/factory/[waku_conf, networks_config]
import tools/confutils/cli_args

import ../../generated/delivery_module_configuration_types
import ./keyfile

const
  DefaultClusterId* = 3'u16
  DefaultNumShards* = 1'u16
  DefaultListenIp* = "127.0.0.1"
  DefaultSendQueueCapacity* = 1000'u

type
  DiscoveryMode* {.pure.} = enum
    dmNone
    dmBuiltinKad
    dmLibp2pModule

  RlnSettings* = object
    enabled*: bool
    registryId*: string
    rlnIdentifier*: string
    epochSizeSec*: uint64
    maxEpochGap*: uint64
    providerInstance*: string

  MixRlnSettings* = object
    enabled*: bool
    registryId*: string
    rlnIdentifier*: string
    metadataTopic*: string

  ResolvedDeliveryConfig* = object
    deliveryConf*: LogosDeliveryConf
    discoveryMode*: DiscoveryMode
    rln*: RlnSettings
    mixRln*: MixRlnSettings
    sendQueueCapacity*: int

proc parseIpChecked(raw: string, fieldName: string): Result[IpAddress, string] =
  let trimmed = raw.strip()
  if trimmed.len == 0:
    return err(fieldName & " must not be empty")
  try:
    ok(parseIpAddress(trimmed))
  except CatchableError as e:
    err(fieldName & " is not a valid IP address ('" & raw & "'): " & e.msg)

proc mapLogLevel(lvl: DeliveryConfigLogLevel): logging.LogLevel =
  case lvl.kind
  of DeliveryConfigLogLevelKind.Trace: logging.LogLevel.TRACE
  of DeliveryConfigLogLevelKind.Debug: logging.LogLevel.DEBUG
  of DeliveryConfigLogLevelKind.Info: logging.LogLevel.INFO
  of DeliveryConfigLogLevelKind.Notice: logging.LogLevel.NOTICE
  of DeliveryConfigLogLevelKind.Warn: logging.LogLevel.WARN
  of DeliveryConfigLogLevelKind.Error: logging.LogLevel.ERROR
  of DeliveryConfigLogLevelKind.Fatal: logging.LogLevel.FATAL

proc applyChroniclesLevel(lvl: logging.LogLevel) =
  let cl =
    case lvl
    of logging.LogLevel.TRACE: chronicles.LogLevel.TRACE
    of logging.LogLevel.DEBUG: chronicles.LogLevel.DEBUG
    of logging.LogLevel.INFO: chronicles.LogLevel.INFO
    of logging.LogLevel.NOTICE: chronicles.LogLevel.NOTICE
    of logging.LogLevel.WARN: chronicles.LogLevel.WARN
    of logging.LogLevel.ERROR: chronicles.LogLevel.ERROR
    of logging.LogLevel.FATAL: chronicles.LogLevel.FATAL
    of logging.LogLevel.NONE: chronicles.LogLevel.NONE
  setLogLevel(cl)

proc checkNoOnChainRlnPreset(preset: string, clusterId: Opt[uint16]): Result[void, string] =
  ## Refuses any preset (or `cluster_id == 1`, which maps to `twn`) that enables
  ## on-chain RLN (F2, Q2 (c)).
  let npcOpt = toNetworkPresetConf(preset, clusterId).valueOr:
    return err("invalid preset: " & error)
  if npcOpt.isSome():
    let npc = npcOpt.get()
    if npc.rlnRelay or npc.rlnRelayEthContractAddress.len > 0:
      return err(
        "preset '" & (if preset.len > 0: preset else: "cluster_id=1 (twn)") &
          "' enables on-chain RLN (rln_evm), which delivery_module refuses (Q2 (c), F2)"
      )
  ok()

proc resolveDeliveryConfig*(
    cfg: DeliveryConfiguration, stateDir: string, rng: Rng
): Result[ResolvedDeliveryConfig, string] =
  ## Resolves `cfg` into a validated `LogosDeliveryNodeConf` and module bridge settings.
  if stateDir.len == 0:
    return err("state directory is required")

  # L5 / L13 (Nim draft 226): dns_name_servers must contain at least one valid IP.
  if cfg.dns_name_servers.len == 0:
    return err("dns_name_servers must contain at least one IP address (L13)")
  var dnsServers: seq[IpAddress]
  for rawIp in cfg.dns_name_servers:
    dnsServers.add(?parseIpChecked(rawIp, "dns_name_servers"))

  let listenIp = ?parseIpChecked(cfg.listen_ip.get(DefaultListenIp), "listen_ip")

  let natStr =
    if cfg.nat.isNone():
      "none"
    else:
      case cfg.nat.get().kind
      of DeliveryConfigurationNatChoiceKind.None:
        "none"
      of DeliveryConfigurationNatChoiceKind.delivery_Config_extip:
        let ip = ?parseIpChecked(cfg.nat.get().arm_delivery_Config_extip.extip, "nat.extip")
        "extip:" & $ip

  let entryLayer =
    if cfg.entry_layer.isNone():
      EntryLayer.messaging
    else:
      case cfg.entry_layer.get().kind
      of DeliveryConfigurationEntryLayerChoiceKind.Kernel: EntryLayer.kernel
      of DeliveryConfigurationEntryLayerChoiceKind.Messaging: EntryLayer.messaging
      of DeliveryConfigurationEntryLayerChoiceKind.Channels: EntryLayer.channels

  # The kernel entry layer has no messaging layer to configure. logos-delivery refuses
  # these itself (`resolveCliConf`), but only when they reach it, and the code below
  # leaves them out for `kernel`: refused here by name, before anything is created.
  if entryLayer == EntryLayer.kernel:
    for (name, given) in [
      ("mode", cfg.mode.isSome()),
      ("reliability", cfg.reliability.isSome()),
      ("rate_limit", cfg.rate_limit.isSome()),
    ]:
      if given:
        return err(name & " requires the 'messaging' or 'channels' entry_layer")

  let modeOpt =
    if entryLayer == EntryLayer.kernel:
      Opt.none(LogosDeliveryMode)
    elif cfg.mode.isNone():
      Opt.some(LogosDeliveryMode.Core)
    else:
      case cfg.mode.get().kind
      of DeliveryConfigurationModeChoiceKind.Core: Opt.some(LogosDeliveryMode.Core)
      of DeliveryConfigurationModeChoiceKind.Edge: Opt.some(LogosDeliveryMode.Edge)

  let preset = cfg.preset.get("").strip()
  let effectiveCluster =
    if preset.len > 0:
      cfg.cluster_id
    else:
      Opt.some(cfg.cluster_id.get(DefaultClusterId))

  # F2 / Q2 (c): refuse any preset or cluster_id that turns on on-chain RLN.
  ?checkNoOnChainRlnPreset(preset, effectiveCluster)

  # Ensure `<state_dir>/data` and `<state_dir>/node.key` (0600, F19).
  let dataDir = stateDir / "data"
  ?ensurePrivateDir(dataDir)
  let nodeKey = ?loadOrCreateKey(stateDir, rng)

  # Build base kernel conf through confutils so we also detect if a hostile environment
  # variable (L1) tried to set `rlnDisableValidation` or on-chain RLN.
  var kernel = defaultKernelConf(modeFlags = ModeProtocolFlags()).valueOr:
    return err("failed to initialize default kernel configuration: " & error)

  # Addendum §10.3: refuse `rlnDisableValidation` explicitly, even when smuggled via
  # confutils' `<EXE>_RLN_DISABLE_VALIDATION` environment variable (L1).
  if kernel.rlnDisableValidation:
    return err("rlnDisableValidation is set in the environment and is refused (addendum §10.3)")

  # Explicitly pin every field controlled by delivery_module so hostile `<EXE>_*` env
  # vars cannot divert network, storage, or RLN settings (L1, L2, L3, L4, L5).
  kernel.preset = preset
  kernel.clusterId = effectiveCluster
  if cfg.num_shards.isSome():
    if cfg.num_shards.get() == 0:
      return err("num_shards must be greater than 0")
    kernel.numShardsInNetwork = cfg.num_shards.get()
  elif preset.len == 0:
    kernel.numShardsInNetwork = DefaultNumShards

  kernel.nodekey = Opt.some(nodeKey)
  kernel.listenAddress = listenIp
  kernel.tcpPort = Port(cfg.tcp_port.get(0'u16))
  kernel.quicSupport = cfg.quic.get(true)
  kernel.quicPort = Opt.none(Port) # QUIC shares tcpPort (plan §3.6)
  kernel.discv5UdpPort = Port(cfg.discv5_udp_port.get(0'u16))
  kernel.nat = natStr
  kernel.dnsAddrsNameServers = dnsServers

  # Always off in delivery_module (plan §3.6, L2, L3).
  kernel.localStoragePath = dataDir
  kernel.store = Opt.some(false)
  kernel.peerPersistence = false
  kernel.rest = false
  kernel.metricsServer = false
  kernel.websocketSupport = false
  kernel.rlnRelay = Opt.some(false)
  kernel.rlnRelayEthContractAddress = ""
  kernel.rlnRelayCredPath = ""
  kernel.rlnRelayCredPassword = ""
  kernel.rlnDisableValidation = false

  # Static nodes and discv5 bootstrap ENRs.
  kernel.entryNodes = @[]
  kernel.staticnodes = cfg.static_nodes.get(@[])
  kernel.discv5BootstrapNodes = cfg.bootstrap_enrs.get(@[])
  if cfg.discv5.isSome():
    kernel.discv5Discovery = cfg.discv5
  elif preset.len == 0:
    kernel.discv5Discovery = Opt.some(false)

  # Discovery mode (Q4 (a)).
  let discoMode =
    if cfg.discovery.isSome():
      case cfg.discovery.get().kind
      of DeliveryConfigurationDiscoveryChoiceKind.None: DiscoveryMode.dmNone
      of DeliveryConfigurationDiscoveryChoiceKind.Builtin_kad: DiscoveryMode.dmBuiltinKad
      of DeliveryConfigurationDiscoveryChoiceKind.Libp2p_module: DiscoveryMode.dmLibp2pModule
    elif preset.len > 0:
      # Respect preset's kademlia choice when discovery is not explicitly overridden.
      DiscoveryMode.dmBuiltinKad
    else:
      DiscoveryMode.dmNone

  case discoMode
  of DiscoveryMode.dmNone:
    kernel.enableKadDiscovery = Opt.some(false)
    kernel.pluginKadDiscovery = Opt.some(false)
  of DiscoveryMode.dmBuiltinKad:
    kernel.enableKadDiscovery = Opt.some(true)
    kernel.pluginKadDiscovery = Opt.some(false)
  of DiscoveryMode.dmLibp2pModule:
    kernel.enableKadDiscovery = Opt.some(false)
    kernel.pluginKadDiscovery = Opt.some(true)

  kernel.kadBootstrapNodes = cfg.kad_bootstrap_nodes.get(@[])
  if cfg.kad_service_lookup_interval_sec.isSome():
    if cfg.kad_service_lookup_interval_sec.get() == 0:
      return err("kad_service_lookup_interval_sec must be greater than 0")
    kernel.kadServiceLookupIntervalSec = cfg.kad_service_lookup_interval_sec.get()
  if cfg.kad_random_lookup_interval_sec.isSome():
    kernel.kadRandomLookupIntervalSec = cfg.kad_random_lookup_interval_sec.get()

  # Protocol switches.
  if cfg.relay.isSome():
    kernel.relay = cfg.relay
  if cfg.filter.isSome():
    kernel.filter = cfg.filter
  if cfg.lightpush.isSome():
    kernel.lightpush = cfg.lightpush

  if cfg.store_client.get(false):
    if cfg.store_node.isSome():
      kernel.storenode = cfg.store_node.get()
      kernel.configuredStoreNodesOnly = true
  else:
    kernel.storenode = ""
    kernel.configuredStoreNodesOnly = false

  # Mix & Mix RLN.
  var mixRln = MixRlnSettings(enabled: false)
  if cfg.mix.isSome():
    kernel.mix = cfg.mix
  elif cfg.mix_rln.isSome():
    kernel.mix = Opt.some(true)
  elif preset.len == 0:
    kernel.mix = Opt.some(false)

  if cfg.mix_rln.isSome():
    let mr = cfg.mix_rln.get()
    if mr.registry_id.strip().len == 0:
      return err("mix_rln.registry_id must not be empty")
    if mr.metadata_topic.strip().len == 0:
      return err("mix_rln.metadata_topic must not be empty")
    if kernel.mix == Opt.some(false):
      return err("mix_rln requires mix to be enabled")
    kernel.mix = Opt.some(true)
    kernel.mixRlnRegistryId = mr.registry_id
    kernel.mixRlnMetadataTopic = mr.metadata_topic
    if mr.rln_identifier.isSome():
      kernel.mixRlnIdentifierHex = mr.rln_identifier.get()
    mixRln = MixRlnSettings(
      enabled: true,
      registryId: mr.registry_id,
      rlnIdentifier: kernel.mixRlnIdentifierHex,
      metadataTopic: mr.metadata_topic,
    )
  else:
    kernel.mixRlnRegistryId = ""
    kernel.mixRlnMetadataTopic = ""

  # External RLN (over rln_module route, G533).
  var rln = RlnSettings(enabled: false)
  if cfg.rln.isSome():
    let rc = cfg.rln.get()
    if rc.registry_id.strip().len == 0:
      return err("rln.registry_id must not be empty")
    if rc.rln_identifier.strip().len == 0:
      return err("rln.rln_identifier must not be empty")
    rln = RlnSettings(
      enabled: true,
      registryId: rc.registry_id,
      rlnIdentifier: rc.rln_identifier,
      epochSizeSec: rc.epoch_size_sec.get(0'u64),
      maxEpochGap: rc.max_epoch_gap.get(0'u64),
      providerInstance: rc.provider_instance.get(""),
    )

  # Logging.
  let logLvl =
    if cfg.log_level.isSome():
      mapLogLevel(cfg.log_level.get())
    else:
      logging.LogLevel.WARN
  kernel.logLevel = logLvl
  kernel.logFormat = logging.LogFormat.TEXT
  # Empty `logOutput` keeps the host process's log destination (logging.nim):
  # a module must not redirect process-wide log output or require 2-arity
  # dynamic chronicles sinks.
  kernel.logOutput = ""
  applyChroniclesLevel(logLvl)

  # Messaging node options (left unset for kernel-only entry layer, mirroring
  # upstream `logos_delivery.nim:133-140`).
  var msgConf = MessagingNodeConf()
  if entryLayer != EntryLayer.kernel:
    if cfg.reliability.isSome():
      msgConf.reliabilityEnabled = cfg.reliability
    elif preset.len == 0:
      msgConf.reliabilityEnabled = Opt.some(false)

  let nodeConf = LogosDeliveryNodeConf(
    entryLayer: entryLayer,
    mode: modeOpt,
    kernel: kernel,
    messaging: msgConf,
  )

  # Resolve the FULL WakuConf right now (before creating the node) to enforce all
  # post-resolution safety invariants (F2, Q2 (c), addendum §10.3).
  let resolvedCli = resolveCliConf(nodeConf).valueOr:
    return err("configuration resolution failed: " & error)
  let resolvedWaku = WakuNodeConf(resolvedCli.kernelConf).toWakuConf().valueOr:
    return err("kernel configuration failed: " & error)

  if resolvedWaku.rlnEvmConf.isSome():
    return err(
      "resolved configuration enables on-chain RLN (rln_evm), which delivery_module refuses (Q2 (c), F2)"
    )
  if resolvedWaku.rlnDisableValidation:
    return err(
      "resolved configuration has rlnDisableValidation enabled, which delivery_module refuses (addendum §10.3)"
    )
  if resolvedWaku.storeServiceConf.isSome():
    return err("archive store server must remain disabled in delivery_module (L2)")
  if resolvedWaku.peerPersistence:
    return err("peer persistence must remain disabled in delivery_module (L2)")
  if resolvedWaku.dnsAddrsNameServers.len == 0:
    return err("resolved configuration has empty dnsAddrsNameServers (L13)")

  let queueCap =
    if cfg.send_queue_capacity.isSome() and cfg.send_queue_capacity.get() > 0:
      int(cfg.send_queue_capacity.get())
    else:
      int(DefaultSendQueueCapacity)

  var msgClientConf = resolvedCli.messagingConf
  if msgClientConf.isSome():
    var mc = msgClientConf.get()
    if cfg.rate_limit.isSome():
      let rl = cfg.rate_limit.get()
      mc.rateLimitEnabled = Opt.some(rl.enabled)
      if rl.epoch_period_sec.isSome():
        mc.rateLimitEpochPeriodSec = rl.epoch_period_sec
      if rl.messages_per_epoch.isSome():
        mc.rateLimitMessagesPerEpoch = rl.messages_per_epoch
    msgClientConf = Opt.some(mc)

  let deliveryConf = LogosDeliveryConf(
    kernelConf: resolvedCli.kernelConf,
    messagingConf: msgClientConf,
    channelsConf: resolvedCli.channelsConf,
  )

  ok(
    ResolvedDeliveryConfig(
      deliveryConf: deliveryConf,
      discoveryMode: discoMode,
      rln: rln,
      mixRln: mixRln,
      sendQueueCapacity: queueCap,
    )
  )
