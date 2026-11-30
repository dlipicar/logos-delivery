## Event forwarders and send-correlation map for delivery_module (plan §3.3, T l.833,
## F13, L14; DECISIONS G535).
##
## Correlation rules (F13):
## 1. Empty correlation (`@[]`) means the caller does not correlate.
## 2. Folded sends: two `send` calls that return the same `request_id` add their
##    correlation values to that `request_id`'s set; each message event for that
##    `request_id` is published once per correlation value in the set.
## 3. Bounded by `maxEntries` (delivery's send queue capacity) and by `maxAge`; an event
##    whose `request_id` was evicted or unknown (e.g. a channel segment) is published
##    once with empty correlation (`@[]`).
## 4. Ordinary events: every subscriber sees every send's events and correlation values.

{.push raises: [], gcsafe.}

import std/[monotimes, strutils, tables, times]
import pkg/chronos
import pkg/results

import logos_delivery
import logos_delivery/api/types as dtypes
import logos_delivery/waku/rln/markers
import brokers/broker_context

import ../../generated/delivery_module_kit

const
  DefaultCorrelationMaxAge* = initDuration(minutes = 30)
  MaxDetailLen = 512

type
  CorrelationEntry = object
    correlations: seq[seq[byte]]
    createdAt: MonoTime

  CorrelationMap* = object
    entries: OrderedTable[string, CorrelationEntry]
    maxEntries: int
    maxAge: times.Duration

proc initCorrelationMap*(
    maxEntries = 1000, maxAge = DefaultCorrelationMaxAge
): CorrelationMap =
  CorrelationMap(
    entries: initOrderedTable[string, CorrelationEntry](),
    maxEntries: max(1, maxEntries),
    maxAge: maxAge,
  )

proc prune*(m: var CorrelationMap, now = getMonoTime()) =
  ## Evicts entries older than `maxAge` and trims to `maxEntries` (FIFO by insertion).
  var expired: seq[string]
  for k, v in m.entries:
    if now - v.createdAt > m.maxAge:
      expired.add(k)
    else:
      break
  for k in expired:
    m.entries.del(k)
  while m.entries.len > m.maxEntries:
    var oldest = ""
    for k in m.entries.keys:
      oldest = k
      break
    if oldest.len == 0:
      break
    m.entries.del(oldest)

proc record*(
    m: var CorrelationMap, requestId: string, correlation: seq[byte], now = getMonoTime()
) =
  ## Records `correlation` for `requestId`. Folded sends sharing one `requestId` keep
  ## each distinct correlation value (F13 rule 2).
  m.prune(now)
  if m.entries.hasKey(requestId):
    var entry = m.entries.getOrDefault(requestId)
    if correlation notin entry.correlations:
      entry.correlations.add(correlation)
    m.entries[requestId] = entry
  else:
    if m.entries.len >= m.maxEntries:
      var oldest = ""
      for k in m.entries.keys:
        oldest = k
        break
      if oldest.len > 0:
        m.entries.del(oldest)
    m.entries[requestId] = CorrelationEntry(
      correlations: @[correlation], createdAt: now
    )

proc lookup*(m: var CorrelationMap, requestId: string, now = getMonoTime()): seq[seq[byte]] =
  ## Returns all correlation values recorded for `requestId`, or `@[@[]]` if absent or
  ## evicted (F13 rule 3).
  m.prune(now)
  if m.entries.hasKey(requestId):
    return m.entries.getOrDefault(requestId).correlations
  @[@[]]

proc clear*(m: var CorrelationMap) =
  m.entries.clear()

proc len*(m: CorrelationMap): int =
  m.entries.len

func clipDetail*(s: string): Opt[string] =
  if s.len == 0:
    return Opt.none(string)
  if s.len <= MaxDetailLen:
    return Opt.some(s)
  Opt.some(s[0 ..< MaxDetailLen])

func classifyMessageError*(
    errText: string
): tuple[reason: DeliveryMessageErrorReason, retryable: bool] =
  ## Maps delivery's `MessageErrorEvent.error` string to a typed reason and retryability
  ## flag (plan §3.3, L14).
  let lower = errText.toLowerAscii()
  if RlnValidatorErrorMsg.toLowerAscii() in lower or "rlnlocaltimeout" in lower or
      ("rln" in lower and "validat" in lower):
    return (
      DeliveryMessageErrorReason(kind: DeliveryMessageErrorReasonKind.Rln_validation_failed),
      true,
    )
  if "budget_exhausted" in lower or "budget exhausted" in lower or
      ("rate limit" in lower and "rln" in lower) or "epoch budget" in lower:
    return (
      DeliveryMessageErrorReason(kind: DeliveryMessageErrorReasonKind.Rln_budget_exhausted),
      true,
    )
  if ("rln" in lower and ("not ready" in lower or "not_ready" in lower or "notready" in lower or "membership" in lower)):
    return (
      DeliveryMessageErrorReason(kind: DeliveryMessageErrorReasonKind.Rln_not_ready),
      true,
    )
  if RlnProofRefreshScheduledMsg.toLowerAscii() in lower or
      ("rln" in lower and "proof" in lower) or "rln" in lower:
    return (
      DeliveryMessageErrorReason(kind: DeliveryMessageErrorReasonKind.Rln_proof_failed),
      true,
    )
  if "queue full" in lower or "send queue full" in lower:
    return (
      DeliveryMessageErrorReason(kind: DeliveryMessageErrorReasonKind.Queue_full),
      true,
    )
  if "expired" in lower or "parked" in lower:
    return (
      DeliveryMessageErrorReason(kind: DeliveryMessageErrorReasonKind.Expired),
      false,
    )
  if "no peers" in lower or "not connected" in lower or "no suitable peer" in lower:
    return (
      DeliveryMessageErrorReason(kind: DeliveryMessageErrorReasonKind.No_peers),
      true,
    )
  (
    DeliveryMessageErrorReason(kind: DeliveryMessageErrorReasonKind.Failed),
    false,
  )

func mapConnectionStatus*(s: dtypes.ConnectionStatus): DeliveryConnectivityStatus =
  case s
  of dtypes.ConnectionStatus.Disconnected:
    DeliveryConnectivityStatus(kind: DeliveryConnectivityStatusKind.Disconnected)
  of dtypes.ConnectionStatus.PartiallyConnected:
    DeliveryConnectivityStatus(kind: DeliveryConnectivityStatusKind.Partially_connected)
  of dtypes.ConnectionStatus.Connected:
    DeliveryConnectivityStatus(kind: DeliveryConnectivityStatusKind.Connected)

func mapMessageSource*(s: dtypes.MessageSource): DeliveryMessageSource =
  case s
  of dtypes.MessageSource.Live:
    DeliveryMessageSource(kind: DeliveryMessageSourceKind.Live)
  of dtypes.MessageSource.History:
    DeliveryMessageSource(kind: DeliveryMessageSourceKind.History)

type EventBridge* = ref object
  services*: ModuleServices
  correlations*: CorrelationMap
  brokerCtx*: BrokerContext
  active*: bool

proc registerEventListeners*(
    bridge: EventBridge, brokerCtx: BrokerContext
): Result[void, string] =
  bridge.brokerCtx = brokerCtx
  bridge.active = true

  MessageQueuedEvent.listen(
    brokerCtx,
    proc(ev: MessageQueuedEvent) {.async: (raises: []).} =
      if not bridge.active:
        return
      let rid = $ev.requestId
      for corr in bridge.correlations.lookup(rid):
        discard bridge.services.publish(
          DeliveryMessageQueuedEvent(
            correlation: corr, request_id: rid, message_hash: ev.messageHash
          )
        ),
  ).isOkOr:
    return err("MessageQueuedEvent.listen failed: " & $error)

  MessageSentEvent.listen(
    brokerCtx,
    proc(ev: MessageSentEvent) {.async: (raises: []).} =
      if not bridge.active:
        return
      let rid = $ev.requestId
      for corr in bridge.correlations.lookup(rid):
        discard bridge.services.publish(
          DeliveryMessageSentEvent(
            correlation: corr, request_id: rid, message_hash: ev.messageHash
          )
        ),
  ).isOkOr:
    return err("MessageSentEvent.listen failed: " & $error)

  MessagePropagatedEvent.listen(
    brokerCtx,
    proc(ev: MessagePropagatedEvent) {.async: (raises: []).} =
      if not bridge.active:
        return
      let rid = $ev.requestId
      for corr in bridge.correlations.lookup(rid):
        discard bridge.services.publish(
          DeliveryMessagePropagatedEvent(
            correlation: corr, request_id: rid, message_hash: ev.messageHash
          )
        ),
  ).isOkOr:
    return err("MessagePropagatedEvent.listen failed: " & $error)

  MessageErrorEvent.listen(
    brokerCtx,
    proc(ev: MessageErrorEvent) {.async: (raises: []).} =
      if not bridge.active:
        return
      let rid = $ev.requestId
      let (reason, retryable) = classifyMessageError(ev.error)
      let det = clipDetail(ev.error)
      for corr in bridge.correlations.lookup(rid):
        discard bridge.services.publish(
          DeliveryMessageErrorEvent(
            correlation: corr,
            request_id: rid,
            message_hash: ev.messageHash,
            reason: reason,
            retryable: retryable,
            detail: det,
          )
        ),
  ).isOkOr:
    return err("MessageErrorEvent.listen failed: " & $error)

  MessageReceivedEvent.listen(
    brokerCtx,
    proc(ev: MessageReceivedEvent) {.async: (raises: []).} =
      if not bridge.active:
        return
      discard bridge.services.publish(
        DeliveryMessageReceivedEvent(
          message_hash: ev.messageHash,
          content_topic: string(ev.message.contentTopic),
          payload: ev.message.payload,
          timestamp_ns: int64(ev.message.timestamp),
          source: mapMessageSource(ev.source),
        )
      ),
  ).isOkOr:
    return err("MessageReceivedEvent.listen failed: " & $error)

  EventConnectionStatusChange.listen(
    brokerCtx,
    proc(ev: EventConnectionStatusChange) {.async: (raises: []).} =
      if not bridge.active:
        return
      discard bridge.services.publish(
        DeliveryConnectionStatusChangedEvent(status: mapConnectionStatus(ev.connectionStatus))
      ),
  ).isOkOr:
    return err("EventConnectionStatusChange.listen failed: " & $error)

  ok()

proc dropEventListeners*(bridge: EventBridge) {.async: (raises: []).} =
  if bridge.isNil:
    return
  bridge.active = false
  if bridge.brokerCtx != DefaultBrokerContext:
    await MessageQueuedEvent.dropAllListeners(bridge.brokerCtx)
    await MessageSentEvent.dropAllListeners(bridge.brokerCtx)
    await MessagePropagatedEvent.dropAllListeners(bridge.brokerCtx)
    await MessageErrorEvent.dropAllListeners(bridge.brokerCtx)
    await MessageReceivedEvent.dropAllListeners(bridge.brokerCtx)
    await EventConnectionStatusChange.dropAllListeners(bridge.brokerCtx)
  bridge.correlations.clear()
