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

## Building & testing (Nix)

From `logos-delivery/logos_module/`:

```bash
nix build .#delivery-module
nix flake check
```
