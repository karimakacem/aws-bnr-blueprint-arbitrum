#!/bin/bash
# Copyright 2026 Karim Akacem
# SPDX-License-Identifier: Apache-2.0

# Arbitrum node initialization (Arbitrum Nitro, single Docker container).
#
# Protocol-level setup only — no client version/flags live here. The Nitro
# image tag and the per-network chain id / feed / sequencer / parent-chain
# values come from the configuration marker
# (/opt/blueprints/configurations/$CLIENT_CONFIG), read below as the single
# source of truth. node.sh branches on BC_NETWORK:
#   mainnet : Arbitrum One     chainId 42161,  L1 = Ethereum mainnet
#   nova    : Arbitrum Nova    chainId 42170,  L1 = Ethereum mainnet (AnyTrust)
#   testnet : Arbitrum Sepolia chainId 421614, L1 = Ethereum Sepolia
# All three chains are built into Nitro, so --chain.id loads their chain
# config; no chain-info or genesis file is downloaded.
#
# Host layout: /data/nitro holds the chain data only, mounted at /data in the
# container and owned by the image's non-root user (mode 750). Nitro's
# database is /data/nitro/nitro.

set -euo pipefail

echo "Starting Arbitrum node setup..."

# Source environment variables written by the framework
source /etc/cdk_environment

# --- Validate required variables (fail closed) ---
if [ -z "${BC_NETWORK:-}" ]; then
    echo "ERROR: BC_NETWORK is not set" >&2
    exit 1
fi
if [ -z "${CLIENT_CONFIG:-}" ]; then
    echo "ERROR: CLIENT_CONFIG is not set" >&2
    exit 1
fi
if [ -z "${ARBITRUM_L1_RPC_URL:-}" ] || [ "${ARBITRUM_L1_RPC_URL}" = "https://your-ethereum-l1-rpc-url" ]; then
    echo "ERROR: ARBITRUM_L1_RPC_URL is not set or still has the placeholder value" >&2
    exit 1
fi
if [ -z "${ARBITRUM_L1_BEACON_URL:-}" ] || [ "${ARBITRUM_L1_BEACON_URL}" = "https://your-ethereum-l1-beacon-url" ]; then
    echo "ERROR: ARBITRUM_L1_BEACON_URL is not set or still has the placeholder value" >&2
    exit 1
fi

case "$BC_NETWORK" in
    mainnet|nova|testnet) ;;
    *) echo "ERROR: unsupported BC_NETWORK '$BC_NETWORK' (expected 'mainnet', 'nova' or 'testnet')" >&2; exit 1 ;;
esac

# Ports are fixed: the security group and the HA health check take them from
# package.json, so they are not configurable here.
RPC_PORT=8547
WS_PORT=8548
METRICS_PORT=6070

DATA_DIR=/data/nitro
# Nitro's database lives in <persistent.chain>/nitro, i.e. /data/nitro/nitro
# on the host (the container mounts /data/nitro at /data).
NITRO_INSTANCE_DIR="$DATA_DIR/nitro"

# --- Get EC2 internal IP (RPC/WS bind here, never 0.0.0.0) ---
TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600")
EC2_INTERNAL_IP=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/local-ipv4)
if [ -z "$EC2_INTERNAL_IP" ]; then
    echo "ERROR: could not resolve EC2 internal IP from IMDS" >&2
    exit 1
fi
echo "EC2 Internal IP: $EC2_INTERNAL_IP"
echo "Network: $BC_NETWORK"
echo "Client Configuration: $CLIENT_CONFIG"

# --- Read the configuration marker (single source of truth) ---
CONFIG_FILE="/opt/blueprints/configurations/${CLIENT_CONFIG}"
if [ ! -f "$CONFIG_FILE" ]; then
    echo "ERROR: configuration marker not found: $CONFIG_FILE" >&2
    exit 1
fi

cfg() {
    # Read a "key: value" scalar from the YAML marker (quotes optional).
    grep -E "^$1:" "$CONFIG_FILE" | head -n1 | sed -E "s/^$1:[[:space:]]*\"?([^\"]+)\"?.*/\1/"
}

NITRO_IMAGE="$(cfg nitro_image)"
HTTP_API="$(cfg http_api)"
WS_API="$(cfg ws_api)"
if [ -z "$NITRO_IMAGE" ] || [ "$NITRO_IMAGE" = "latest" ] || printf '%s' "$NITRO_IMAGE" | grep -q ':latest$' || ! printf '%s' "$NITRO_IMAGE" | grep -q ':'; then
    echo "ERROR: nitro_image must be a pinned immutable tag (got '$NITRO_IMAGE')" >&2
    exit 1
fi

# BC_NETWORK is also the key prefix in the marker (mainnet_*, nova_*, testnet_*).
CHAIN_ID="$(cfg "${BC_NETWORK}_chain_id")"
FEED_URL="$(cfg "${BC_NETWORK}_feed_url")"
SEQUENCER_URL="$(cfg "${BC_NETWORK}_sequencer_url")"
PARENT_CHAIN_ID="$(cfg "${BC_NETWORK}_parent_chain_id")"
SEQUENCER_INBOX="$(cfg "${BC_NETWORK}_sequencer_inbox")"
if [ -z "$CHAIN_ID" ] || [ -z "$FEED_URL" ] || [ -z "$SEQUENCER_URL" ] || [ -z "$PARENT_CHAIN_ID" ] || [ -z "$SEQUENCER_INBOX" ]; then
    echo "ERROR: configuration marker is missing a ${BC_NETWORK}_* value (chain_id, feed_url, sequencer_url, parent_chain_id, sequencer_inbox)" >&2
    exit 1
fi
echo "Chain ID: $CHAIN_ID"

# Snapshot directory names on snapshot.arbitrum.foundation
case "$BC_NETWORK" in
    mainnet) SNAPSHOT_CHAIN=arb1 ;;
    nova) SNAPSHOT_CHAIN=nova ;;
    testnet) SNAPSHOT_CHAIN=sepolia-rollup ;;
esac

# --- Install Docker if not present (host is Ubuntu 24.04) ---
# Idempotent: skips the apt repo setup when docker is already on PATH, so a
# re-run (or a boot where the AMI already ships docker) is a no-op.
if ! command -v docker &> /dev/null; then
    echo "Installing Docker (Ubuntu)..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y ca-certificates curl
    install -m 0755 -d /etc/apt/keyrings
    if [ ! -f /etc/apt/keyrings/docker.asc ]; then
        curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
        chmod a+r /etc/apt/keyrings/docker.asc
    fi
    echo \
      "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \
      $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -y
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
else
    echo "Docker is already installed"
fi
mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<'DOCKER_EOF'
{
  "log-driver": "syslog",
  "log-opts": {
    "syslog-address": "unixgram:///dev/log",
    "tag": "{{.Name}}"
  }
}
DOCKER_EOF
systemctl enable docker
systemctl restart docker

# bcuser starts the container through systemd. Docker group membership is
# root-equivalent on this host; the node process itself runs as the image's
# own non-root user (see below).
usermod -aG docker bcuser
chown bcuser:bcuser /data
chown -R bcuser:bcuser /home/bcuser
mkdir -p "$DATA_DIR"

# --- Pull the pinned image (with retries) ---
# Pulled before the data directory is set up: its ownership comes from the
# user the image runs as.
echo "Pulling ${NITRO_IMAGE} ..."
pulled=""
for attempt in 1 2 3 4 5; do
    if docker pull "${NITRO_IMAGE}"; then
        pulled=1
        break
    fi
    echo "Pull attempt ${attempt} failed; retrying in 15s..."
    sleep 15
done
if [ -z "$pulled" ]; then
    echo "ERROR: could not pull ${NITRO_IMAGE}" >&2
    exit 1
fi
NITRO_UID="$(docker run --rm --entrypoint id "${NITRO_IMAGE}" -u)"
NITRO_GID="$(docker run --rm --entrypoint id "${NITRO_IMAGE}" -g)"
if ! [[ "$NITRO_UID" =~ ^[0-9]+$ ]] || [ "$NITRO_UID" -eq 0 ]; then
    echo "ERROR: ${NITRO_IMAGE} must run as a non-root user (got uid '${NITRO_UID}')" >&2
    exit 1
fi
echo "Nitro image runs as uid ${NITRO_UID}, gid ${NITRO_GID}"

# --- Database snapshot ------------------------------------------------------
# Arbitrum One cannot sync from genesis (its pre-Nitro Classic history is not
# replayable), and for every chain a snapshot avoids weeks of replay and the
# archive-grade L1 a from-genesis sync would need. Two ways in:
#
# 1. Default: --init.latest=pruned. Nitro reads
#    https://snapshot.arbitrum.foundation/<chain>/latest-pruned.txt (arb1,
#    nova, sepolia-rollup), which names the newest pruned (HashDB) snapshot
#    DIRECTORY, then reads <dir>/.manifest.txt, downloads every ~500 GB part,
#    verifies each sha256, joins and extracts them. No dated URL to maintain.
# 2. ARBITRUM_SNAPSHOT_URL: pin a specific pruned snapshot from
#    https://snapshot-explorer.arbitrum.io/. Use the snapshot DIRECTORY URL
#    with a trailing slash, e.g.
#      https://snapshot.arbitrum.foundation/arb1/2026-12-11-4db3352a/
#    Pointing --init.url at a single pruned.tar.partNNNN file is a trap: each
#    part has its own .sha256, so Nitro accepts it as a complete archive and
#    fails extracting it with "unexpected EOF". A part-file URL is therefore
#    rewritten to its directory below.
#
# Disk: Nitro holds the downloaded parts and the joined archive at the same
# time, then the archive and the extracted database, so the restore needs ~2x
# the snapshot size free on /data. Nitro ignores these flags once a database
# exists, so they are harmless on later restarts.
SNAPSHOT_URL="${ARBITRUM_SNAPSHOT_URL:-}"
if [ -n "$SNAPSHOT_URL" ]; then
    case "$SNAPSHOT_URL" in
        https://*) ;;
        *) echo "ERROR: refusing non-HTTPS ARBITRUM_SNAPSHOT_URL '$SNAPSHOT_URL'" >&2; exit 1 ;;
    esac
    case "$SNAPSHOT_URL" in
        *.tar.part[0-9][0-9][0-9][0-9])
            SNAPSHOT_URL="${SNAPSHOT_URL%/*}/"
            echo "ARBITRUM_SNAPSHOT_URL pointed at one snapshot part; using its directory: ${SNAPSHOT_URL}"
            ;;
        */) ;;
        *)
            echo "WARNING: ARBITRUM_SNAPSHOT_URL has no trailing slash; Nitro needs the directory URL for multi-part snapshots" >&2
            ;;
    esac
    echo "Snapshot: pinned ${SNAPSHOT_URL}"
    SNAPSHOT_DIR_NAME="$SNAPSHOT_URL"
    # systemd treats '%' as a specifier in unit files; escape any URL-encoded
    # characters ('%' -> '%%').
    INIT_ARG="--init.url=$(printf '%s' "$SNAPSHOT_URL" | sed 's/%/%%/g')"
else
    echo "Snapshot: latest pruned snapshot via --init.latest"
    SNAPSHOT_DIR_NAME="$(curl -fsS --retry 3 --max-time 20 "https://snapshot.arbitrum.foundation/${SNAPSHOT_CHAIN}/latest-pruned.txt" || echo "")"
    INIT_ARG="--init.latest=pruned"
fi

# --- L1 RPC preflight (fail fast, before a restore that can take many hours) ---
# 1. The endpoint must be on this network's parent chain (Ethereum mainnet for
#    One and Nova, Sepolia for Arbitrum Sepolia).
# 2. On a fresh node, it must serve eth_getLogs back to the snapshot's date:
#    after a restore Nitro replays the inbox from there, and pruned endpoints
#    refuse that ("Archive requests require a personal token", "pruned history
#    unavailable"). The probe reads the rollup's Sequencer Inbox logs over a
#    short range at that age (the date is read from the snapshot directory
#    name, YYYY-MM-DD-id; 30 days if it cannot be read). An error fails setup;
#    an empty result passes with a warning, since it can't prove the history
#    either way.
SNAPSHOT_DATE="$(printf '%s' "$SNAPSHOT_DIR_NAME" | grep -oE '20[0-9]{2}-[01][0-9]-[0-3][0-9]' | head -n1 || true)"
HISTORY_DAYS=30
if [ -n "$SNAPSHOT_DATE" ]; then
    snap_epoch="$(date -u -d "$SNAPSHOT_DATE" +%s 2>/dev/null || echo "")"
    if [ -n "$snap_epoch" ]; then
        # One extra day of margin for the time between the snapshot's block and its label.
        HISTORY_DAYS=$(( ( $(date -u +%s) - snap_epoch ) / 86400 + 1 ))
        echo "Snapshot date: $SNAPSHOT_DATE ($HISTORY_DAYS days of L1 history needed)"
    fi
fi
l1_preflight() {
    local check_history=$1
    L1_URL="$ARBITRUM_L1_RPC_URL" WANT_CHAIN="$PARENT_CHAIN_ID" INBOX="$SEQUENCER_INBOX" \
    CHECK_HISTORY="$check_history" HISTORY_DAYS="$HISTORY_DAYS" python3 - <<'PREFLIGHT_EOF'
import json, os, sys, time
from urllib.error import HTTPError
from urllib.request import Request, urlopen

url = os.environ["L1_URL"]
want_chain = int(os.environ["WANT_CHAIN"])
inbox = os.environ["INBOX"]

def rpc(method, params):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    last = None
    for attempt in range(5):
        try:
            req = Request(url, data=body, headers={"Content-Type": "application/json", "User-Agent": "arbitrum-node-preflight/1.0"})
            with urlopen(req, timeout=20) as r:
                reply = json.loads(r.read())
        except HTTPError as e:
            with e:
                detail = e.read(300).decode("utf-8", "replace").strip()
            last = f"HTTP {e.code} {detail}".strip()
            if e.code != 429 and e.code < 500:
                return None, last
            # 429 and 5xx are retried: free endpoints rate-limit.
            time.sleep(2 ** attempt)
            continue
        except Exception as e:
            last = str(e)
            time.sleep(2 ** attempt)
            continue
        if "error" in reply:
            return None, reply["error"].get("message", str(reply["error"]))
        return reply.get("result"), None
    return None, f"no answer after retries: {last}"

def fail(msg):
    print(f"ERROR: L1 preflight: {msg}", file=sys.stderr)
    sys.exit(1)

chain, err = rpc("eth_chainId", [])
if err:
    fail(f"eth_chainId failed on ARBITRUM_L1_RPC_URL: {err}")
if int(chain, 16) != want_chain:
    fail(f"ARBITRUM_L1_RPC_URL is on chain {int(chain, 16)}, but this network's parent chain is {want_chain}")
print(f"L1 preflight: ARBITRUM_L1_RPC_URL is on parent chain {want_chain}")

if os.environ["CHECK_HISTORY"] != "true":
    sys.exit(0)

days = int(os.environ["HISTORY_DAYS"])
head, err = rpc("eth_blockNumber", [])
if err:
    fail(f"eth_blockNumber failed: {err}")
start = max(int(head, 16) - days * 7200, 0)
logs, err = rpc("eth_getLogs", [{"address": inbox, "fromBlock": hex(start), "toBlock": hex(start + 499)}])
if err:
    fail(f"ARBITRUM_L1_RPC_URL refused eth_getLogs for L1 blocks {start}-{start + 499} "
         f"(about {days} days back, the snapshot's age): {err}. Nitro needs this history to "
         "catch up after a snapshot restore; use an endpoint that serves older logs (see the README).")
if logs:
    print(f"L1 preflight: historical eth_getLogs OK ({len(logs)} Sequencer Inbox logs at L1 block {start}, {days} days back)")
else:
    print(f"WARNING: L1 preflight: no Sequencer Inbox logs in L1 blocks {start}-{start + 499}; "
          "history availability not proven", file=sys.stderr)
PREFLIGHT_EOF
}
if [ -z "$(find "$DATA_DIR" -maxdepth 3 -type d -name l2chaindata 2>/dev/null)" ]; then
    l1_preflight true
else
    l1_preflight false
fi

# Go runtime soft memory limit (Arbitrum docs: node tuning), 75% of RAM.
MEM_TOTAL_KB=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)
GOMEMLIMIT_MIB=$(( MEM_TOTAL_KB * 3 / 4 / 1024 ))
echo "GOMEMLIMIT: ${GOMEMLIMIT_MIB}MiB"

# --- Data directory ownership ---
# Only the image's user can read or write the chain data.
chown -R "${NITRO_UID}:${NITRO_GID}" "$DATA_DIR"
chmod 0750 "$DATA_DIR"

# --- Blob archive proxy (Nitro's secondary beacon, 127.0.0.1:3500) ---
# Beacons prune blobs after ~18 days. A restore from an older snapshot (Nova's
# is often months old) needs pruned blobs; Nitro asks this proxy only when its
# primary beacon fails, and the proxy looks the blobs up by versioned hash in
# free blob archives (Blobscan, Blockscout). Nitro verifies every blob's KZG
# commitment against the batch, so an archive cannot feed it wrong data.
echo "Installing blob archive proxy..."
install -m 0755 /opt/blueprints/user-data/blob-archive-proxy.py /usr/local/bin/blob-archive-proxy.py
cat > /etc/systemd/system/blob-archive-proxy.service <<EOF
[Unit]
Description=Arbitrum blob archive proxy (Nitro secondary beacon)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=bcuser
Group=bcuser
Restart=always
RestartSec=5
EnvironmentFile=/etc/cdk_environment
Environment=PARENT_CHAIN_ID=${PARENT_CHAIN_ID}
ExecStart=/usr/bin/python3 /usr/local/bin/blob-archive-proxy.py 3500
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable blob-archive-proxy.service
# restart, not start: a re-run must pick up a changed proxy or unit
systemctl restart blob-archive-proxy.service

# --- systemd service: name MUST be "node"; container runs the pinned image ---
# RPC/WS bind to the EC2 internal IP (not 0.0.0.0); metrics bind to
# 127.0.0.1. A non-sequencing full node needs no inbound P2P port: it reads
# the sequencer feed over an outbound websocket and the parent chain over L1.
#
# ExecStartPre (+ = runs as root): if a previous start died mid-download,
# Nitro leaves <instance>/tmp behind and then refuses to start with "tmp
# directory for downloading init file already exists". Clear it only while no
# database exists yet.
#
# Shutdown: Nitro flushes its state on SIGTERM; a kill mid-write makes it
# rewind to the last persisted state (hundreds of thousands of blocks), so
# docker and systemd give it 5 minutes.
cat > /etc/systemd/system/node.service <<EOF
[Unit]
Description=Arbitrum Nitro Node (${BC_NETWORK}, chain ${CHAIN_ID})
After=docker.service network-online.target blob-archive-proxy.service
Requires=docker.service
Wants=network-online.target blob-archive-proxy.service

[Service]
Type=simple
User=bcuser
Group=bcuser
Restart=always
RestartSec=30
TimeoutStartSec=0
TimeoutStopSec=330
EnvironmentFile=/etc/cdk_environment
ExecStartPre=-/usr/bin/docker rm -f arbitrum-nitro
ExecStartPre=+/bin/sh -c 'if [ -d ${NITRO_INSTANCE_DIR}/tmp ] && [ ! -d ${NITRO_INSTANCE_DIR}/l2chaindata ]; then echo "Removing stale snapshot download dir ${NITRO_INSTANCE_DIR}/tmp"; find ${NITRO_INSTANCE_DIR}/tmp -delete; fi'
ExecStart=/usr/bin/docker run --rm --name arbitrum-nitro --network=host \\
  --stop-timeout 300 \\
  --security-opt no-new-privileges:true \\
  -e GOMEMLIMIT=${GOMEMLIMIT_MIB}MiB \\
  -v ${DATA_DIR}:/data \\
  ${NITRO_IMAGE} \\
  --persistent.chain=/data \\
  --persistent.global-config=/data \\
  --chain.id=${CHAIN_ID} \\
  ${INIT_ARG} \\
  --parent-chain.connection.url ${ARBITRUM_L1_RPC_URL} \\
  --parent-chain.blob-client.beacon-url ${ARBITRUM_L1_BEACON_URL} \\
  --parent-chain.blob-client.secondary-beacon-url http://127.0.0.1:3500 \\
  --parent-chain.connection.retries 10 \\
  --parent-chain.connection.retry-delay 2s \\
  --parent-chain.connection.retry-errors "429|Too Many Requests|connection reset|EOF|timeout" \\
  --node.inbox-reader.min-blocks-to-read 1 \\
  --node.inbox-reader.default-blocks-to-read 10 \\
  --node.inbox-reader.max-blocks-to-read 20 \\
  --node.inbox-reader.check-delay 2s \\
  --node.feed.input.url ${FEED_URL} \\
  --node.staker.enable=false \\
  --execution.forwarding-target ${SEQUENCER_URL} \\
  --http.addr ${EC2_INTERNAL_IP} \\
  --http.port ${RPC_PORT} \\
  --http.vhosts=* \\
  --http.corsdomain=* \\
  --http.api=${HTTP_API} \\
  --http.rpcprefix=/ \\
  --ws.addr ${EC2_INTERNAL_IP} \\
  --ws.port ${WS_PORT} \\
  --ws.api=${WS_API} \\
  --ws.rpcprefix=/ \\
  --metrics \\
  --metrics-server.addr 127.0.0.1 \\
  --metrics-server.port ${METRICS_PORT} \\
  --log-level info
ExecStop=/usr/bin/docker stop --time 300 arbitrum-nitro

[Install]
WantedBy=multi-user.target
EOF

# Ubuntu's needrestart restarts every service that uses an upgraded library
# after unattended-upgrades (libc6, dbus...), which restarts the node and costs
# a catch-up. Leave node.service to the operator; the container runs its own
# libraries, so a host library upgrade doesn't affect it.
if [ -d /etc/needrestart ]; then
    mkdir -p /etc/needrestart/conf.d
    cat > /etc/needrestart/conf.d/50-arbitrum-node.conf <<'NEEDRESTART_EOF'
# Written by the Arbitrum blueprint (user-data/node.sh).
$nrconf{override_rc}{qr(^node\.service$)} = 0;
NEEDRESTART_EOF
fi

systemctl daemon-reload
systemctl enable node.service
systemctl restart node.service

echo "Arbitrum node service started"

# Sentinel for the framework/health tooling
touch /data/init-completed
echo "Arbitrum node setup completed successfully"
