#!/bin/bash
# Copyright 2026 Karim Akacem
# SPDX-License-Identifier: Apache-2.0

# Arbitrum sync checker: reports c1_block_height and c1_blocks_behind to the
# CWAgent namespace for the Node Runners dashboard.
#
# The framework runs this file from a systemd timer (every 60 s by default)
# when it exists in user-data/. Follows the core repo's blueprints/dummy
# reference implementation.
#
#   c1_block_height   the node's own eth_blockNumber (0 while its RPC is down,
#                     for example during a snapshot restore)
#   c1_blocks_behind  the sequencer's eth_blockNumber minus ours, floored at 0
#
# The chain tip comes from the network's public sequencer RPC, the same URL
# node.sh passes as --execution.forwarding-target. If the sequencer can't be
# reached, c1_blocks_behind is not reported for that run rather than reported
# as a false 0.

set -euo pipefail

source /etc/cdk_environment 2>/dev/null || true

RPC_PORT=8547
CONFIG_FILE="/opt/blueprints/configurations/${CLIENT_CONFIG:-}"

log() {
    echo "[$(date -u '+%Y-%m-%dT%H:%M:%SZ')] [syncchecker] $1"
}

if [ ! -f "$CONFIG_FILE" ]; then
    log "Configuration file $CONFIG_FILE not found, skipping"
    exit 0
fi

cfg() {
    grep -E "^$1:" "$CONFIG_FILE" | head -n1 | sed -E "s/^$1:[[:space:]]*\"?([^\"]+)\"?.*/\1/"
}

case "${BC_NETWORK:-}" in
    mainnet|nova|testnet) SEQUENCER_URL="$(cfg "${BC_NETWORK}_sequencer_url")" ;;
    *) log "Unsupported BC_NETWORK '${BC_NETWORK:-}', skipping"; exit 0 ;;
esac

# ─── Instance metadata ───────────────────────────────────────────────────────
TOKEN=$(curl -s -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 300" 2>/dev/null || echo "")
if [ -n "$TOKEN" ]; then
    INSTANCE_ID=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/instance-id 2>/dev/null || echo "i-unknown")
    EC2_INTERNAL_IP=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/local-ipv4 2>/dev/null || echo "127.0.0.1")
    REGION=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/placement/region 2>/dev/null || echo "${AWS_REGION:-}")
else
    INSTANCE_ID="i-unknown"
    EC2_INTERNAL_IP="127.0.0.1"
    REGION="${AWS_REGION:-}"
fi
TIMESTAMP=$(date +"%Y-%m-%dT%H:%M:%S%:z")

# ─── Helpers ─────────────────────────────────────────────────────────────────
safe_hex_to_dec() {
    local hex_val="${1#0x}"
    if [[ "$hex_val" =~ ^[0-9a-fA-F]{1,15}$ ]]; then
        echo $((16#${hex_val}))
    else
        echo 0
    fi
}

# block_number <url>: eth_blockNumber as a decimal, or 0 if unavailable.
block_number() {
    local response hex
    response=$(curl -s --max-time 10 -X POST -H "Content-Type: application/json" \
        --data '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' "$1" 2>/dev/null || echo "")
    hex=$(printf '%s' "$response" | grep -oE '"result"[[:space:]]*:[[:space:]]*"0x[0-9a-fA-F]+"' | grep -oE '0x[0-9a-fA-F]+' || echo "")
    safe_hex_to_dec "$hex"
}

# ─── Sync status ─────────────────────────────────────────────────────────────
c1_block_height=$(block_number "http://${EC2_INTERNAL_IP}:${RPC_PORT}")
chain_tip=$(block_number "$SEQUENCER_URL")

c1_blocks_behind=""
if [ "$chain_tip" -gt 0 ]; then
    c1_blocks_behind=$((chain_tip - c1_block_height))
    if [ "$c1_blocks_behind" -lt 0 ]; then c1_blocks_behind=0; fi
fi

log "Sync status: block_height=$c1_block_height, chain_tip=$chain_tip, blocks_behind=${c1_blocks_behind:-unknown}"

# ─── Report metrics ──────────────────────────────────────────────────────────
if ! command -v aws &> /dev/null || [ -z "$REGION" ]; then
    log "AWS CLI not available or region unknown, skipping CloudWatch metrics"
    exit 0
fi

put_metric() {
    aws cloudwatch put-metric-data \
        --namespace "CWAgent" \
        --metric-name "$1" \
        --value "$2" \
        --timestamp "$TIMESTAMP" \
        --dimensions "InstanceId=$INSTANCE_ID" \
        --region "$REGION" 2>/dev/null || log "Failed to send $1 metric"
}

put_metric c1_block_height "$c1_block_height"
if [ -n "$c1_blocks_behind" ]; then
    put_metric c1_blocks_behind "$c1_blocks_behind"
else
    log "Chain tip unavailable from $SEQUENCER_URL, c1_blocks_behind not reported"
fi

log "Sync check complete"
exit 0
