# `delivery_module`

Logos Delivery (`Waku` + `Messaging` layers) packaged as a confined Logos Core module
(`logos_module/` on branch `logos-core-module` of `logos-delivery`, base `v0.41.1` / `afdfc7e5`).

## Design summary

- **Placement (`hosted_dynamic`, one instance per process; G531, G111):** `logos-delivery`
  keeps process-wide state (the RLN plugin callback table, logging settings, metrics
  registry, broker timeouts) and threads that can outlive `_destroy` (the discovery
  worker after its grace, `getaddrinfo` reapers). Each instance runs in its own host
  process.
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
declaration of both is frozen, and so are the defaults `src/module/config.nim` applies. A change to
one is a new version, with its own record, never an edit in place. A v2 that only adds declarations can
extend v1 (COMMITMENT l.966-980), and v1's consumers keep working. Comments stay free: they are no part of
a root (COMMITMENT l.196). The kit embeds the contract's text, though, so after a change to a comment
`generated/` is written again.

`contracts/v1.cddl` and `contracts/v1_configuration.cddl` are the frozen texts, and `contracts/v1.freeze`
has a line for each, in that order: `<commit> <path> <schema root>`. `tests/test_contract_freeze`
recomputes the roots from the records, and fails when a declaration of the live documents is not the
frozen one. The other two files there, `rln_module.cddl` and `libp2p_module.cddl`, are the contracts
delivery_module calls, not its own.

## Building & testing (Nix)

From `logos-delivery/logos_module/`:

```bash
nix build .#delivery-module
nix flake check
```
