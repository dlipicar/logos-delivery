# `delivery_module`

Logos Delivery (`Waku` + `Messaging` layers) packaged as a confined Logos Core module
(`logos_module/` on branch `logos-core-module` of `logos-delivery`, base `v0.41.1` / `afdfc7e5`).

## Design summary

- **Placement (`hosted_dynamic`, one instance per process; G531, G111):** `logos-delivery`
  keeps process-wide state (the RLN plugin callback table, logging settings, metrics
  registry, broker timeouts) and threads that can outlive `_destroy` (the discovery
  worker after its grace, `getaddrinfo` reapers). Each instance runs in its own host
  process.
- **One instance per process lifetime (G940):** the first `_init` claims the process for
  good. A second `_init` in the same process fails cleanly with `MODULE_ERROR` ("one
  instance per process lifetime"), while the first runs and after it is destroyed, and
  leaves the first untouched. Only an `_init` refused before it touches process-wide state
  (invalid parameters or configuration) leaves the process free for a later one.
- **Process-wide effects when the library loads (G923):** loading the library reseeds
  libc's `rand()` for the whole process. lsquic's `lsquic_global_init`, run by libp2p's
  QUIC transport through the library's `NimMainInit`, calls `srand` with a seed from
  BoringSSL, so a host's `rand()` sequence does not survive the load.
- **Its own BoringSSL (G923, G939):** the library carries a BoringSSL of its own (through
  lsquic), on the desktop and on phones. On ELF (Linux, Android) BoringSSL's three
  allocator hooks (`OPENSSL_memory_alloc`, `_free`, `_get_size`) are weak undefined
  symbols another library could define. `link/hidden.c`, linked beside the version script,
  makes them hidden, so they resolve to 0 at link. The build refuses a library with any
  `OPENSSL_memory_*` in its dynamic table, and shows that check failing on the same link
  without `hidden.c`. Mach-O has no such hooks.
- **Lifecycle (G537; owner Q5 (a)):** `_init` resolves and validates typed configuration
  (`delivery_module_configuration.cddl`), installs the RLN bridge (when `rln` or
  `mix_rln` is configured), builds `LogosDelivery`, checks that the external RLN backend
  actually mounted, installs the service-discovery bridge (when
  `discovery = "libp2p-module"`), starts the node asynchronously on the confined module
  thread, and returns without awaiting `start`. Observe readiness via `node_state` and
  `node_state_changed_event`, not Runtime `ready`.
- **`stop` (G537, G548):** Declared preparation method (`R l.3739`). Wakes any waiting
  discovery verbs first and bounds `stop` / `stop_advertising` at 5 s each, keeping total
  stop under 15 s.
- **No zerokit in `delivery_module` (Q2 (c); G532):** Built without `-d:disable_rln` and
  linking `logos_delivery/waku/rln/rln_evm/rln_stubs.c` in place (no copy, no LTO).
  `_init` refuses any resolved configuration that turns on the on-chain RLN backend
  (`rlnEvmConf`, including presets such as `twn` or `cluster_id: 1`) and refuses
  `rlnDisableValidation`.
- **RLN bridge (G533):** Relay RLN plugin callbacks and Mix RLN callbacks fire on the
  module thread and invoke `rln_module` over a Runtime route via `invokeAsync`.
  - Validation runs in `rln_module`'s process; a verdict is worth what the route binding
    is worth. Bind the `rln` route to the `rln_module` instance by name (`provider_instance`
    and Runtime policy).
  - An edge node mounts no relay and registers no relay validator (upstream design).
  - The bridge never invents a verdict: timeout, refusal, lost route, or unreadable reply
    always answers an error in the call's dialect, and delivery drops the message.
  - A send that fails on RLN emits `message_error_event` with a typed `rln-*` reason and
    `retryable: true` (L14). Retrying is a new `send` and spends a new message id from the
    epoch budget.
- **Service-discovery bridge (G534; owner Q4 (a)):** Bridges delivery's discovery worker
  thread to `libp2p_module` over a Runtime route using C shared-memory slots, a lock and
  POSIX condvar with deadlines shorter than `requestTimeoutMs` (30 s declared; 25 s wait,
  18 s for `start`, 5 s for `stop`/`stop_advertising`), static bridge state, idempotent
  `start`, advertisement lease renewal, and advertisement/interest replay on provider
  restart.
- **Subscriptions & correlation (G535, F13):**
  - `subscribe` and `unsubscribe` are node-wide (not reference-counted per caller).
    `message_received_event` is an ordinary event delivered to every subscriber.
  - `send` takes an optional caller-chosen `correlation` (`bstr .size (0..32)`) echoed in
    `message_queued_event`, `message_sent_event`, `message_propagated_event`, and
    `message_error_event`. Use at least 16 random bytes and match on `request_id` once the
    Response arrives.
- **Key material (F19):** `<state_dir>/node.key` is generated on first `_init` with mode
  `0600` (`O_CREAT | O_EXCL | O_CLOEXEC`) and refused if group/other bits are set.
  `<state_dir>/data` is created mode `0700`. Archive server, peer persistence, REST, and
  the metrics HTTP server are always disabled.
- **Nim 2.2.14 refc workaround (I160, L13):** `dns_name_servers` is required and must
  contain at least one IP address (pass `["127.0.0.1"]` for offline/loopback profiles) so
  delivery's `DefaultFallbackServers` const-seq closure branch is never reached. The
  build runs `tools/constscan.nim` (with positive control) and Q2 (c)'s symbol, source,
  and count checks.

## Kernel mode: `entry_layer: "kernel"`

The node runs delivery's kernel layer alone (relay and the other protocols the configuration turns on),
with no messaging client, for a dedicated relay node. `entry_layer` is `"messaging"` when absent.

- **`send`, `subscribe` and `unsubscribe` answer `unavailable`,** "messaging layer not mounted". The
  lifecycle and inspection methods and the metrics answer as in the other modes, and `rln`, `mix_rln` and
  discovery are configured the same way.
- **`mode`, `reliability` and `rate_limit` are refused at `_init`** (`LOGOS_ERR_INVALID_PARAMS`, naming
  the field): they configure the messaging layer. logos-delivery refuses its own `mode` and messaging
  options there too (`resolveCliConf`). The schema accepts the combination and the module refuses the
  value, as it does an empty `dns_name_servers`, so frozen v1 stays as it is.
- **The protocols come from the kernel's own defaults,** not from `mode`. Set `relay`, `filter` and
  `lightpush` where they matter.
- **`send_queue_capacity` has no effect:** there is no send to track.

## Metrics: `lcn.metrics_source`

The module implements the shared interface `lcn.metrics_source` (logos-sdk-common,
`contracts/lcn_metrics_source.cddl`), which `openmetrics_module` collects from over a route:
- **`collect_open_metrics_text`** answers the process's metrics registry as text, in every entry layer, and
  `too-large` when it is over 1 MiB.
- **`collect_metrics`** always answers `unavailable`, "use collect_open_metrics_text".

The metrics HTTP server stays off.

## The contract is frozen (v1)

The contract `delivery_module.cddl` and the configuration schema
`delivery_module_configuration.cddl` are v1, frozen at `c8184bf65` (the owner, 2026-12-02). Every
declaration of both is frozen. So are the defaults `src/module/config.nim` sets itself and what `_init`
refuses among the values the schema accepts, both as at `0c6d39012` (below). A change to one is a new
version, with its own record, never an edit in place. A v2 that only adds declarations can extend v1
(COMMITMENT l.966-980), and v1's consumers keep working.

`contracts/v1.cddl` and `contracts/v1_configuration.cddl` are the frozen texts, and `contracts/v1.freeze`
has a line for each, in that order: `<commit> <path> <schema root>`. `tests/test_contract_freeze`
recomputes the roots from the records, and fails when a declaration of the live documents is not the
frozen one. The other two files there, `rln_module.cddl` and `libp2p_module.cddl`, are the contracts
delivery_module calls, not its own.

**Comments.**
- **The contract's are free:** they are no part of a root (COMMITMENT l.196). The kit embeds the contract's
  text, though, so after a change to one `generated/` is written again.
- **The configuration schema's are not.** The freeze compares declarations only, but core identifies an
  instance's configuration binding by `bindingDigest` (logos-core-nim, `src/logos_core/runtime/config.nim`),
  a hash over the document's whole text. A changed comment is a changed binding, so every existing
  instance must be replaced by a new one (CONFIGURATION l.255): its state transferred, its configuration
  supplied again. Do not edit a comment there without a reason that is worth that.

### The defaults

**`src/module/config.nim` sets these itself, and they are frozen:**
- `entry_layer` messaging; `mode` Core when the entry layer is messaging or channels (kernel takes none);
- `listen_ip` 127.0.0.1, `nat` none, `tcp_port` 0, `quic` true, `discv5_udp_port` 0;
- `static_nodes`, `bootstrap_enrs` and `kad_bootstrap_nodes` empty;
- `store_client` false, `log_level` warn, `send_queue_capacity` 1000;
- `rln.epoch_size_sec` 0, `rln.max_epoch_gap` 0, `rln.provider_instance` empty;
- `mix` true when `mix_rln` is given;
- `discovery` none without a preset, the built-in Kademlia discovery with one;
- without a preset only: `cluster_id` 3, `num_shards` 1, and `discv5`, `mix` and `reliability` false.

The store server, peer persistence, the REST and metrics servers, websocket and on-chain RLN are always
off. `send_queue_capacity: 0` is read as 1000, the default, not as no queue or an unbounded one.

**The rest is logos-delivery's own, at the pin, and is not frozen:** `defaultKernelConf` and the contents of
the preset. That covers `relay`, `filter`, `lightpush`, the two `kad_` lookup intervals,
`mix_rln.rln_identifier`, the details of `rate_limit`, and, with a preset, its cluster, shards, discv5, mix
and reliability. They are read again at each bump. A preset that upstream renames, removes or moves to
on-chain RLN makes a retained value that names it fail at `_init`.

### Values the schema accepts and `_init` refuses

- an empty `dns_name_servers`, an IP address that does not parse, `num_shards` 0,
  `kad_service_lookup_interval_sec` 0;
- a preset logos-delivery does not know, or one that brings on-chain RLN; `cluster_id` 1 always does,
  whatever the preset;
- `mix_rln` with an empty `registry_id` or `metadata_topic`, or with `mix` false;
- `rln` with an empty `registry_id` or `rln_identifier`;
- `mode`, `reliability` or `rate_limit` with the kernel entry layer;
- and whatever logos-delivery's own resolution of the configuration refuses.

A refusal added to config.nim later is a new version, or the owner's call. Dropping one is free. The
kernel one, which came with `0c6d39012`, is part of v1 by the owner's decision of 2026-12-02. lcn-node
v0.4.1 locks `c8184bf65`, which accepted the three fields there and ignored them, and nobody was running
it. This is no precedent for a later refusal.

**A retained configuration that `_init` refuses stays current, and each start fails** (CONFIGURATION l.241,
l.246). Nothing falls back to another value. The operator stages a complete replacement under the same
schema (l.183-186), and the next start takes it.

### At each bump of logos-delivery

Diff its configuration: removed settings, defaults, descriptions, validation. Record here each change of
effect under the frozen schema. The baseline is every value that a released version accepted under the same
schema commitment: a change that makes one fail `_init`, or changes what an absent member does, is decided
before the bump merges.

## Building & testing (Nix)

From `logos-delivery/logos_module/`:

```bash
nix build .#delivery-module
nix flake check
```

### Phones (G941-G943)

Built as upstream's Makefile targets `liblogosdelivery-android-*` and `liblogosdelivery-ios-*`
build delivery (their Nim and Leopard-RS flags), as a shared library with the module's own
exports list and checks:

```bash
# x86_64 Linux (the NDK of logos-sdk-common, API 33):
nix build .#delivery-module-android-x86_64 .#delivery-module-android-arm64
nix run .#test-android-delivery-module -- build/test-android   # needs /dev/kvm
# aarch64-darwin (Xcode with an iOS simulator runtime; iOS 15.0, arm64 only):
nix run .#ios-delivery-module -- build/ios
```

- Android: `liblogos_delivery_module.so` per ABI, linked with `-z defs`, 16 KiB pages,
  libc++ static, `hidden.c`, and checked by logos-sdk-common's `mobile-audit` (G910): it
  needs only libc, libm, libdl and liblog, exports its list alone, and calls nothing on
  G900's list. iOS: `LogosDeliveryModule.framework` for arm64 devices and the arm64
  simulator, the same audit.
- The contract suites run on an API 35 x86_64 emulator and in an iOS simulator, against
  the phone library. arm64 Android suites are built and checked, not run.
- NAT: as on the desktop, `nat` is `none` or `extip:` only. Upstream's phone builds
  compile no miniupnpc or libnatpmp, and nothing here links them.
- RLN: the stubs, as on the desktop (G532).
- SQLite is built without loadable extensions (`SQLITE_OMIT_LOAD_EXTENSION`): they need
  `dlopen` and `dlsym`, which a phone library must not call (G900), and nothing in
  delivery loads one.
- Leopard-RS gets upstream's phone flags (no OpenMP, no `-march=native`), with one
  difference on Android x86_64: `-mssse3` in place of `-DANDROID`, since Leopard-RS's
  mobile path does not build for x86 (G941).
