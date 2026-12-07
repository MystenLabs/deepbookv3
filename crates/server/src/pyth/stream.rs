// Copyright (c) Mysten Labs, Inc.
// SPDX-License-Identifier: Apache-2.0

//! Parsed-only Pyth relay. A single hub per process fans redundant upstreams out
//! to browsers; it never verifies or submits an on-chain update.
use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
};
use futures::{SinkExt, StreamExt};
use prometheus::{GaugeVec, IntCounter, IntCounterVec, IntGauge, IntGaugeVec, Opts, Registry};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{
    sync::broadcast,
    time::{timeout, Instant},
};
use tokio_tungstenite::tungstenite::{client::IntoClientRequest, Message as UpstreamMessage};
use tokio_util::sync::CancellationToken;

const QUEUE_SIZE: usize = 128;
const STALE_THRESHOLD: Duration = Duration::from_secs(2);
/// An accepted future timestamp would advance the watermark past real time and
/// block every healthy endpoint until restart, so one faulty upstream must not
/// get an envelope dated further than this ahead of local time accepted.
const MAX_AHEAD: Duration = Duration::from_secs(10);
const WRITE_TIMEOUT: Duration = Duration::from_secs(5);
/// Clients must hold at least one subscription within this long of connecting,
/// or of emptying their subscriptions, or be disconnected. Shortened under
/// test so the deadline paths run in test time.
const SUBSCRIBE_DEADLINE: Duration = Duration::from_millis(if cfg!(test) { 200 } else { 10_000 });
const MAX_FEEDS: usize = 16;
const MAX_CONNECTIONS: usize = 4096;
const ENDPOINTS: [&str; 3] = [
    "wss://pyth-lazer-0.dourolabs.app/v1/stream",
    "wss://pyth-lazer-1.dourolabs.app/v1/stream",
    "wss://pyth-lazer-2.dourolabs.app/v1/stream",
];

#[derive(Clone, Debug)]
pub struct PythStreamConfig {
    pub allowed_origins: Vec<String>,
    /// At most this many concurrent sockets per client address. Requires the
    /// GCP load balancer in front, which appends the client IP and its own IP
    /// as the final two `X-Forwarded-For` entries; with a cap set, requests
    /// without that trusted pair are rejected. Unset means no per-client cap
    /// (local development, no trusted proxy).
    pub per_ip_cap: Option<usize>,
    /// Feeds relayed over the socket. Kept a subset of the HTTP allowlist so a
    /// missed expiry frame stays recoverable through the historical route.
    pub feed_ids: Vec<u32>,
}

#[derive(Clone, Debug, Serialize)]
struct Price {
    #[serde(rename = "type")]
    kind: &'static str,
    feed_id: u32,
    price: String,
    exponent: i16,
    // Browsers lose precision on large JSON numbers, so the wire carries
    // microsecond timestamps as strings while the hub keeps them numeric.
    #[serde(serialize_with = "as_string")]
    timestamp_us: u64,
    #[serde(serialize_with = "as_string")]
    feed_update_us: u64,
}

fn as_string<S: serde::Serializer>(value: &u64, serializer: S) -> Result<S::Ok, S::Error> {
    serializer.collect_str(value)
}

struct Feed {
    latest: Option<Price>,
    received: Instant,
    stale: bool,
    revision: u64,
}
struct Inner {
    feeds: HashMap<u32, Feed>,
    connections: usize,
    per_ip: HashMap<std::net::IpAddr, usize>,
}

#[derive(Clone)]
pub(super) struct Hub {
    inner: Arc<Mutex<Inner>>,
    events: broadcast::Sender<(u32, u64, Value)>,
    config: PythStreamConfig,
    shutdown: CancellationToken,
    metrics: Arc<StreamMetrics>,
}

struct StreamMetrics {
    clients: IntGauge,
    duplicates: IntCounter,
    slow_clients: IntCounter,
    reconnects: IntCounterVec,
    lag: GaugeVec,
    subscriptions: IntGaugeVec,
}
impl StreamMetrics {
    /// Creates the full metric set, not yet registered with any registry.
    fn new() -> Self {
        Self {
            subscriptions: IntGaugeVec::new(
                Opts::new("pyth_ws_subscriptions", "Browser subscriptions by feed"),
                &["feed_id"],
            )
            .unwrap(),
            clients: IntGauge::new("pyth_ws_clients", "Connected browser sockets").unwrap(),
            duplicates: IntCounter::new(
                "pyth_ws_duplicate_frames_total",
                "Duplicate or late feed frames discarded",
            )
            .unwrap(),
            slow_clients: IntCounter::new(
                "pyth_ws_slow_clients_total",
                "Clients disconnected for queue overflow or write timeout",
            )
            .unwrap(),
            reconnects: IntCounterVec::new(
                Opts::new(
                    "pyth_ws_upstream_disconnects_total",
                    "Upstream disconnections",
                ),
                &["endpoint"],
            )
            .unwrap(),
            lag: GaugeVec::new(
                Opts::new(
                    "pyth_ws_upstream_lag_seconds",
                    "Seconds since the last accepted Pyth envelope; absent before the first price",
                ),
                &["feed_id"],
            )
            .unwrap(),
        }
    }
    /// Registers every stream metric with the server's Prometheus registry.
    fn register(&self, registry: &Registry) -> anyhow::Result<()> {
        registry.register(Box::new(self.clients.clone()))?;
        registry.register(Box::new(self.subscriptions.clone()))?;
        registry.register(Box::new(self.duplicates.clone()))?;
        registry.register(Box::new(self.slow_clients.clone()))?;
        registry.register(Box::new(self.reconnects.clone()))?;
        registry.register(Box::new(self.lag.clone()))?;
        Ok(())
    }
}

impl Hub {
    /// Creates a hub tracking the allowlisted feeds, each initially stale with
    /// no cached price, and no browser connections.
    pub(super) fn new(config: PythStreamConfig) -> Self {
        let (events, _) = broadcast::channel(QUEUE_SIZE);
        Self {
            inner: Arc::new(Mutex::new(Inner {
                feeds: config
                    .feed_ids
                    .iter()
                    .map(|id| {
                        (
                            *id,
                            Feed {
                                latest: None,
                                received: Instant::now(),
                                stale: true,
                                revision: 0,
                            },
                        )
                    })
                    .collect(),
                connections: 0,
                per_ip: HashMap::new(),
            })),
            events,
            config,
            shutdown: CancellationToken::new(),
            metrics: Arc::new(StreamMetrics::new()),
        }
    }

    /// Registers metrics and spawns one reconnecting task per Pyth endpoint
    /// plus the staleness ticker; the returned token stops them all.
    pub(super) fn start(
        &self,
        key: String,
        registry: &Registry,
    ) -> anyhow::Result<CancellationToken> {
        self.metrics.register(registry)?;
        for endpoint in ENDPOINTS {
            let hub = self.clone();
            let key = key.clone();
            tokio::spawn(async move {
                let mut delay = Duration::from_millis(500);
                loop {
                    let started = Instant::now();
                    tokio::select! {
                        _ = hub.shutdown.cancelled() => break,
                        result = hub.upstream(endpoint, &key) => {
                            // Do not log upstream errors: handshake errors can contain credentials.
                            hub.metrics.reconnects.with_label_values(&[endpoint]).inc();
                            tracing::warn!(endpoint, failed = result.is_err(), "Pyth stream disconnected");
                        }
                    }
                    if started.elapsed() > Duration::from_secs(30) {
                        delay = Duration::from_millis(500);
                    }
                    let jitter = rand::random::<u64>() % 250;
                    tokio::select! {
                        _ = hub.shutdown.cancelled() => break,
                        _ = tokio::time::sleep(delay + Duration::from_millis(jitter)) => {}
                    }
                    delay = (delay * 2).min(Duration::from_secs(10));
                }
            });
        }
        let hub = self.clone();
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_millis(100));
            loop {
                tokio::select! {
                    _ = hub.shutdown.cancelled() => break,
                    _ = tick.tick() => hub.mark_stale(),
                }
            }
        });
        Ok(self.shutdown.clone())
    }

    /// Connects to one Pyth endpoint, subscribes to the allowlisted feeds on
    /// the 200 ms channel, and feeds every `streamUpdated` envelope to
    /// [`Hub::accept`] until the connection errors, closes, or idles out.
    async fn upstream(&self, endpoint: &str, key: &str) -> anyhow::Result<()> {
        let mut request = endpoint.into_client_request()?;
        request
            .headers_mut()
            .insert("Authorization", format!("Bearer {key}").parse()?);
        let (mut socket, _) = timeout(
            Duration::from_secs(15),
            tokio_tungstenite::connect_async_with_config(
                request,
                Some(
                    tokio_tungstenite::tungstenite::protocol::WebSocketConfig::default()
                        .max_message_size(Some(1_048_576))
                        .max_frame_size(Some(1_048_576)),
                ),
                false,
            ),
        )
        .await??;
        let ids: Vec<_> = self.inner.lock().unwrap().feeds.keys().copied().collect();
        timeout(
            WRITE_TIMEOUT,
            socket.send(UpstreamMessage::Text(
                json!({
                    "type":"subscribe", "subscriptionId":1, "priceFeedIds":ids,
                    "properties":["price","exponent","feedUpdateTimestamp"],
                    "formats":[], "deliveryFormat":"json", "parsed":true,
                    "channel":"fixed_rate@200ms", "ignoreInvalidFeeds":true
                })
                .to_string()
                .into(),
            )),
        )
        .await??;
        loop {
            let message = timeout(Duration::from_secs(10), socket.next())
                .await?
                .ok_or_else(|| anyhow::anyhow!("upstream closed"))??;
            match message {
                UpstreamMessage::Text(text) => {
                    let value: Value = serde_json::from_str(&text)?;
                    match value["type"].as_str() {
                        Some("streamUpdated") => self.accept(&value)?,
                        Some("error" | "subscriptionError") => {
                            anyhow::bail!("subscription rejected")
                        }
                        // `ignoreInvalidFeeds` keeps the stream alive, so an
                        // unsupported configured feed would otherwise stay dark
                        // silently.
                        Some("subscribedWithInvalidFeedIdsIgnored") => {
                            tracing::warn!(
                                ignored = %value["ignoredInvalidFeedIds"],
                                "Pyth subscription ignored invalid feed ids"
                            );
                        }
                        _ => {}
                    }
                }
                UpstreamMessage::Ping(payload) => {
                    timeout(WRITE_TIMEOUT, socket.send(UpstreamMessage::Pong(payload))).await??;
                }
                UpstreamMessage::Close(_) => anyhow::bail!("upstream closed"),
                _ => {}
            }
        }
    }

    /// Validates one upstream envelope, records each allowlisted feed's latest
    /// price, and broadcasts the price plus a recovery status when a stale feed
    /// resumes. Duplicate or older envelopes from redundant endpoints only
    /// count the duplicates metric; malformed feed entries are skipped.
    fn accept(&self, value: &Value) -> anyhow::Result<()> {
        let parsed = &value["parsed"];
        let timestamp = scalar(&parsed["timestampUs"])
            .and_then(|v| v.parse::<u64>().ok())
            .ok_or_else(|| anyhow::anyhow!("missing envelope timestamp"))?;
        anyhow::ensure!(
            timestamp > 0 && timestamp % 200_000 == 0,
            "off-grid timestamp"
        );
        let now_us = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_micros() as u64;
        anyhow::ensure!(
            timestamp <= now_us + MAX_AHEAD.as_micros() as u64,
            "future timestamp"
        );
        let feeds = parsed["priceFeeds"]
            .as_array()
            .ok_or_else(|| anyhow::anyhow!("missing feeds"))?;
        let mut inner = self.inner.lock().unwrap();
        for raw in feeds {
            let Some(id) = raw["priceFeedId"]
                .as_u64()
                .and_then(|id| u32::try_from(id).ok())
            else {
                continue;
            };
            let Some(feed) = inner.feeds.get_mut(&id) else {
                continue;
            };
            let Some(price) = scalar(&raw["price"]).filter(|p| p.parse::<i64>().is_ok()) else {
                continue;
            };
            let Some(exponent) = raw["exponent"].as_i64().and_then(|v| i16::try_from(v).ok())
            else {
                continue;
            };
            let Some(generated) = scalar(&raw["feedUpdateTimestamp"])
                .and_then(|v| v.parse::<u64>().ok())
                .filter(|v| *v > 0 && *v <= timestamp)
            else {
                continue;
            };
            if feed
                .latest
                .as_ref()
                .is_some_and(|last| timestamp <= last.timestamp_us)
            {
                self.metrics.duplicates.inc();
                continue;
            }
            let price = Price {
                kind: "price",
                feed_id: id,
                price,
                exponent,
                timestamp_us: timestamp,
                feed_update_us: generated,
            };
            feed.latest = Some(price.clone());
            feed.received = Instant::now();
            feed.revision += 1;
            let _ = self
                .events
                .send((id, feed.revision, serde_json::to_value(price)?));
            if feed.stale {
                feed.stale = false;
                feed.revision += 1;
                let _ = self.events.send((id, feed.revision, status(id, feed)));
            }
        }
        Ok(())
    }

    /// Refreshes the per-feed lag metric and broadcasts a stale status for
    /// each feed without an advancing price for [`STALE_THRESHOLD`].
    fn mark_stale(&self) {
        for (id, feed) in &mut self.inner.lock().unwrap().feeds {
            if let Some(price) = &feed.latest {
                let now = std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_secs_f64();
                self.metrics
                    .lag
                    .with_label_values(&[&id.to_string()])
                    .set(now - price.timestamp_us as f64 / 1_000_000.0);
            }
            if !feed.stale && feed.received.elapsed() >= STALE_THRESHOLD {
                feed.stale = true;
                feed.revision += 1;
                let _ = self.events.send((*id, feed.revision, status(*id, feed)));
                tracing::warn!(feed_id = id, "Pyth feed stale");
            }
        }
    }
}

/// Returns a JSON string or number as a string; Pyth sends large integers in
/// both representations.
fn scalar(value: &Value) -> Option<String> {
    match value {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    }
}
/// Builds a feed's status frame: stale flag plus the last accepted timestamp.
fn status(id: u32, feed: &Feed) -> Value {
    json!({"type":"status", "feed_id":id, "stale":feed.stale,
        "last_timestamp_us":feed.latest.as_ref().map(|p| p.timestamp_us.to_string())})
}

/// One accepted browser connection; dropping it releases the client and
/// subscription metrics and this connection's slot under the cap.
struct Permit {
    hub: Hub,
    feeds: HashSet<u32>,
    ip: Option<std::net::IpAddr>,
}
impl Drop for Permit {
    fn drop(&mut self) {
        self.hub.metrics.clients.dec();
        for id in &self.feeds {
            self.hub
                .metrics
                .subscriptions
                .with_label_values(&[&id.to_string()])
                .dec();
        }
        let mut inner = self.hub.inner.lock().unwrap();
        inner.connections -= 1;
        if let Some(ip) = self.ip {
            if let Some(count) = inner.per_ip.get_mut(&ip) {
                *count -= 1;
                if *count == 0 {
                    inner.per_ip.remove(&ip);
                }
            }
        }
    }
}

/// Extracts the verified client address from `X-Forwarded-For`. The GCP load
/// balancer appends the client IP and its own IP as the final two entries, so
/// the second-from-last entry is trustworthy and everything before it is
/// client-supplied noise. Returns `None` when the trusted pair is absent, and
/// when any header value is unreadable: skipping one could drop the value the
/// load balancer appended to and leave a client-supplied entry looking
/// trusted.
fn forwarded_client_ip(headers: &HeaderMap) -> Option<std::net::IpAddr> {
    let mut entries = Vec::new();
    for value in headers.get_all("x-forwarded-for") {
        entries.extend(value.to_str().ok()?.split(',').map(str::trim));
    }
    entries[..entries.len().checked_sub(1)?]
        .last()?
        .parse()
        .ok()
}

/// Handler for `GET /pyth/ws`: rejects a disabled stream (503), a missing or
/// foreign origin or an unverifiable client address (403), and a full replica
/// or client (429), then upgrades the socket and hands it to [`browser`] with
/// its connection permit.
pub(super) async fn upgrade(
    State(proxy): State<super::PythProxy>,
    headers: HeaderMap,
    ws: WebSocketUpgrade,
) -> Response {
    let Some(hub) = proxy.stream.clone() else {
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    };
    let origin = headers.get("origin").and_then(|h| h.to_str().ok());
    if !origin.is_some_and(|origin| {
        hub.config
            .allowed_origins
            .iter()
            .any(|allowed| allowed == origin)
    }) {
        return StatusCode::FORBIDDEN.into_response();
    }
    // With a cap configured every request must arrive through the load
    // balancer; one without its trusted header pair did not.
    let per_client = match hub.config.per_ip_cap {
        None => None,
        Some(cap) => match forwarded_client_ip(&headers) {
            Some(ip) => Some((cap, ip)),
            None => return StatusCode::FORBIDDEN.into_response(),
        },
    };
    {
        let mut inner = hub.inner.lock().unwrap();
        if inner.connections >= MAX_CONNECTIONS {
            return StatusCode::TOO_MANY_REQUESTS.into_response();
        }
        if let Some((cap, ip)) = per_client {
            let count = inner.per_ip.get(&ip).copied().unwrap_or(0);
            if count >= cap {
                return StatusCode::TOO_MANY_REQUESTS.into_response();
            }
            inner.per_ip.insert(ip, count + 1);
        }
        inner.connections += 1;
    }
    hub.metrics.clients.inc();
    let permit = Permit {
        hub: hub.clone(),
        feeds: HashSet::new(),
        ip: per_client.map(|(_, ip)| ip),
    };
    ws.max_message_size(4096)
        .max_frame_size(4096)
        .on_upgrade(move |socket| browser(socket, hub, permit))
        .into_response()
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
enum Command {
    Subscribe { feed_ids: Vec<u32> },
    Unsubscribe { feed_ids: Vec<u32> },
}

/// Applies one subscribe or unsubscribe command and returns the reply frames
/// to send in order: the ack, then each newly added feed's cached price (when
/// present) and current status.
fn apply_command(
    command: Command,
    hub: &Hub,
    subscriptions: &mut HashSet<u32>,
    revisions: &mut HashMap<u32, u64>,
) -> Vec<Value> {
    match command {
        Command::Unsubscribe { feed_ids } => {
            for id in &feed_ids {
                if subscriptions.remove(id) {
                    hub.metrics
                        .subscriptions
                        .with_label_values(&[&id.to_string()])
                        .dec();
                }
            }
            vec![json!({"type":"unsubscribed","feed_ids":feed_ids})]
        }
        Command::Subscribe { feed_ids } => {
            // Snapshot under the producer lock; revisions suppress events already
            // represented in the snapshot without dropping existing feeds' frames.
            let inner = hub.inner.lock().unwrap();
            let mut next = subscriptions.clone();
            let mut rejected = Vec::new();
            let mut accepted = Vec::new();
            let mut added = Vec::new();
            for id in feed_ids {
                if !inner.feeds.contains_key(&id)
                    || (!next.contains(&id) && next.len() >= MAX_FEEDS)
                {
                    rejected.push(id);
                } else if !accepted.contains(&id) {
                    if next.insert(id) {
                        added.push(id);
                    }
                    accepted.push(id);
                }
            }
            *subscriptions = next;
            for id in &added {
                hub.metrics
                    .subscriptions
                    .with_label_values(&[&id.to_string()])
                    .inc();
            }
            let mut values =
                vec![json!({"type":"subscribed","feed_ids":accepted,"rejected":rejected})];
            for id in &added {
                let feed = &inner.feeds[id];
                revisions.insert(*id, feed.revision);
                if let Some(price) = &feed.latest {
                    values.push(serde_json::to_value(price).unwrap());
                }
                values.push(status(*id, feed));
            }
            values
        }
    }
}

/// Sends one frame with a write timeout, counting a timeout as a slow client.
async fn send(socket: &mut WebSocket, hub: &Hub, value: Value) -> anyhow::Result<()> {
    let result = timeout(WRITE_TIMEOUT, socket.send(Message::Text(value.to_string()))).await;
    if result.is_err() {
        hub.metrics.slow_clients.inc();
    }
    result??;
    Ok(())
}

/// Per-client event loop: enforces the subscribe deadline, heartbeat, and
/// command rate limit, and fans hub events out to this socket until the client
/// disconnects, falls behind, or the server shuts down.
async fn browser(mut socket: WebSocket, hub: Hub, mut permit: Permit) {
    let subscriptions = &mut permit.feeds;
    let mut revisions = HashMap::new();
    let mut events = hub.events.subscribe();
    let mut ping = tokio::time::interval(Duration::from_secs(15));
    ping.tick().await;
    let deadline = tokio::time::sleep(SUBSCRIBE_DEADLINE);
    tokio::pin!(deadline);
    let mut subscribed = false;
    let mut command_window = Instant::now();
    let mut command_count = 0;
    let mut missed_pongs = 0;
    loop {
        tokio::select! {
            _ = hub.shutdown.cancelled() => break,
            // Close clients that hold no subscriptions when the deadline fires;
            // only the transition to empty re-arms it below, so repeated
            // commands cannot keep an unsubscribed socket alive.
            _ = &mut deadline, if !subscribed => break,
            // Heartbeat: a client missing two consecutive pongs is gone.
            _ = ping.tick() => {
                if missed_pongs >= 2 {
                    break;
                }
                missed_pongs += 1;
                let ping = timeout(WRITE_TIMEOUT, socket.send(Message::Ping(vec![]))).await;
                if !matches!(ping, Ok(Ok(()))) {
                    break;
                }
            }
            // Fan-out: forward subscribed feeds' frames newer than this client's snapshot.
            event = events.recv() => match event {
                Ok((id, revision, value))
                    if subscriptions.contains(&id)
                        && revision > revisions.get(&id).copied().unwrap_or_default() =>
                {
                    revisions.insert(id, revision);
                    if send(&mut socket, &hub, value).await.is_err() {
                        break;
                    }
                }
                Ok(_) => {}
                // Never silently drop a boundary frame for a slow reader.
                Err(_) => {
                    hub.metrics.slow_clients.inc();
                    break;
                }
            },
            // Client traffic: pongs, pings, and subscribe/unsubscribe commands.
            message = socket.recv() => match message {
                Some(Ok(Message::Pong(_))) => missed_pongs = 0,
                Some(Ok(Message::Ping(_))) => {}, // Axum queues the pong automatically.
                Some(Ok(Message::Text(text))) => {
                    // At most ten commands per fixed one-second window, reset a
                    // second after it opens: a burst straddling the boundary can
                    // briefly double the rate, which is fine for a cap this small.
                    if command_window.elapsed() >= Duration::from_secs(1) {
                        command_window = Instant::now();
                        command_count = 0;
                    }
                    command_count += 1;
                    if command_count > 10 {
                        break;
                    }
                    let Ok(command) = serde_json::from_str::<Command>(&text) else {
                        let error = json!({
                            "type": "error",
                            "code": "invalid_message",
                            "message": "expected subscribe or unsubscribe with feed_ids",
                        });
                        if send(&mut socket, &hub, error).await.is_err() {
                            break;
                        }
                        continue;
                    };
                    let values = apply_command(command, &hub, subscriptions, &mut revisions);
                    let was_subscribed = subscribed;
                    subscribed = !subscriptions.is_empty();
                    if was_subscribed && !subscribed {
                        deadline.as_mut().reset(Instant::now() + SUBSCRIBE_DEADLINE);
                    }
                    for value in values {
                        if send(&mut socket, &hub, value).await.is_err() {
                            return;
                        }
                    }
                }
                _ => break,
            }
        }
    }
    let _ = timeout(WRITE_TIMEOUT, socket.close()).await;
}

#[cfg(test)]
mod tests;
