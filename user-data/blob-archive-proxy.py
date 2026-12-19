#!/usr/bin/env python3
# Copyright 2026 Karim Akacem
# SPDX-License-Identifier: Apache-2.0

# Blob archive proxy: Nitro's SECONDARY beacon URL.
#
# Beacon nodes keep blobs for about 18 days (4096 epochs). A node restored from
# an older snapshot (Nova's published snapshot is often months old) replays
# batches whose blobs every regular beacon has pruned, and Nitro stops with
# "an archive endpoint is required". Nitro tries its primary beacon first and
# calls this proxy only when that fails
# (--parent-chain.blob-client.secondary-beacon-url).
#
# The proxy answers Nitro's getBlobs request
#
#     GET /eth/v1/beacon/blobs/{slot}?versioned_hashes=0x..&versioned_hashes=..
#
# with {"data": ["0x<blob>", ...]}: one blob per requested versioned hash, in
# request order (OffchainLabs/nitro util/headerreader/blob_client.go,
# getBlobs -> beaconRequest[[]hexutil.Bytes]). It looks each blob up by
# versioned hash in free, keyless blob archives (Blockscout, then Blobscan).
# Nitro recomputes every blob's KZG commitment and rejects any blob whose
# versioned hash does not match, so a wrong answer from an archive cannot be
# accepted, only cause a retry.
#
# Every other beacon path (genesis, spec) is forwarded to the real beacon in
# ARBITRUM_L1_BEACON_URL. Listens on 127.0.0.1 only.

from concurrent.futures import ThreadPoolExecutor
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
from urllib.request import urlopen, Request
import json
import os
import re
import sys

PARENT_CHAIN_ID = os.environ.get("PARENT_CHAIN_ID", "")
ARCHIVES = {
    # Ethereum mainnet (Arbitrum One, Nova)
    "1": [
        ("blobscan", "https://api.blobscan.com/blobs/{vh}/data", None),
        ("blockscout", "https://eth.blockscout.com/api/v2/blobs/{vh}", "blob_data"),
    ],
    # Ethereum Sepolia (Arbitrum Sepolia)
    "11155111": [
        ("blobscan", "https://api.sepolia.blobscan.com/blobs/{vh}/data", None),
        ("blockscout", "https://eth-sepolia.blockscout.com/api/v2/blobs/{vh}", "blob_data"),
    ],
}.get(PARENT_CHAIN_ID, [])

REAL_BEACON = os.environ.get("ARBITRUM_L1_BEACON_URL", "").rstrip("/")
if not re.match(r'^https?://', REAL_BEACON):
    REAL_BEACON = ""

VERSIONED_HASH = re.compile(r'^0x01[0-9a-f]{62}$')
BLOB_HEX = re.compile(r'^0x[0-9a-f]{262144}$')
ALLOWED_PATH = re.compile(r'^/eth/[A-Za-z0-9_/-]*(\?[A-Za-z0-9_=&.-]*)?$')
_UA = "Mozilla/5.0 (compatible; arbitrum-blob-archive-proxy/1.0)"


def log(msg):
    print(f"[blob-archive-proxy] {msg}", file=sys.stderr, flush=True)


def is_allowed_path(raw_path):
    """A beacon API path (/eth/...) with a plain query: no '..', scheme, host
    or percent-encoding, so it is safe to append to the beacon URL."""
    return bool(ALLOWED_PATH.match(raw_path or "")) and ".." not in raw_path


def fetch_json(url, timeout=20):
    with urlopen(Request(url, headers={"User-Agent": _UA}), timeout=timeout) as r:
        return json.loads(r.read())


def archive_blob(vh):
    """Return the blob for a versioned hash from the first archive that has
    its bytes, or None."""
    for name, template, field in ARCHIVES:
        try:
            body = fetch_json(template.format(vh=vh))
        except Exception as e:
            log(f"{name} error for {vh[:20]}: {e}")
            continue
        blob = body.get(field) if field else body
        if isinstance(blob, str) and BLOB_HEX.match(blob.lower()):
            return blob.lower(), name
        log(f"{name} has no bytes for {vh[:20]}")
    return None, None


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        log(fmt % args)

    def _send(self, status, body):
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if not is_allowed_path(self.path):
            self.send_error(400, "only /eth/ beacon API paths are served")
            return
        parsed = urlparse(self.path)
        m = re.match(r'^/eth/v1/beacon/blobs/(\d+)$', parsed.path)
        if not m:
            self.forward()
            return
        slot = m.group(1)
        hashes = [h.lower() for h in parse_qs(parsed.query).get("versioned_hashes", [])]
        if not hashes:
            self.send_error(400, "versioned_hashes is required (archives are keyed by versioned hash)")
            return
        bad = [h for h in hashes if not VERSIONED_HASH.match(h)]
        if bad:
            self.send_error(400, f"invalid versioned_hash: {bad[0][:80]}")
            return
        # A batch can span many blobs; look them up in parallel, keep order.
        with ThreadPoolExecutor(max_workers=min(8, len(hashes))) as pool:
            results = list(pool.map(archive_blob, hashes))
        blobs, sources = [], set()
        for vh, (blob, source) in zip(hashes, results):
            if blob is None:
                self.send_error(502, f"no archive has blob {vh} (slot {slot})")
                return
            blobs.append(blob)
            sources.add(source)
        log(f"slot={slot} served {len(blobs)} blob(s) from {','.join(sorted(sources))}")
        self._send(200, json.dumps({"data": blobs}).encode())

    def forward(self):
        if not REAL_BEACON:
            self.send_error(502, "ARBITRUM_L1_BEACON_URL not configured")
            return
        try:
            with urlopen(Request(REAL_BEACON + self.path, headers={"User-Agent": _UA}), timeout=30) as r:
                self._send(r.status, r.read())
        except Exception as e:
            self.send_error(502, f"beacon error: {e}")


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 3500
    if not ARCHIVES:
        log(f"no blob archive known for parent chain '{PARENT_CHAIN_ID}'; every blob request will fail")
    log(f"listening on 127.0.0.1:{port} (parent chain {PARENT_CHAIN_ID})")
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
