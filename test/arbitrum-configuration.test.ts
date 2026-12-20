// Copyright 2026 Karim Akacem
// SPDX-License-Identifier: Apache-2.0
//
// Runs inside an aws-blockchain-node-runners checkout with this blueprint
// installed (see .github/workflows/ci.yml): copy this file to test/integration/.

import * as fs from 'fs';
import * as path from 'path';
import { ConfigurationLoader } from '../../lib/core/configuration-loader';
import { DeploymentMode } from '../../lib/interfaces/enums';

const BLUEPRINT = path.join(process.cwd(), 'node_modules', 'aws-bnr-blueprint-arbitrum');
const CONFIG = 'nitro-v3.13.0-full.yml';
// minDataGiB: a snapshot restore holds the downloaded archive and the extracted
// database at once (~2x the pruned snapshot), so each network's volume must
// cover that peak.
const SAMPLES: Array<{ file: string; network: string; mode: DeploymentMode; minDataGiB: number; l1: 'mainnet' | 'sepolia' }> = [
    { file: '.env-mainnet-nitro-full', network: 'mainnet', mode: DeploymentMode.SINGLE_NODE, minDataGiB: 5400, l1: 'mainnet' },
    { file: '.env-mainnet-nitro-full-ha', network: 'mainnet', mode: DeploymentMode.HA_NODES, minDataGiB: 5400, l1: 'mainnet' },
    // Nova settles to Ethereum mainnet too.
    { file: '.env-nova-nitro-full', network: 'nova', mode: DeploymentMode.SINGLE_NODE, minDataGiB: 1200, l1: 'mainnet' },
    { file: '.env-testnet-nitro-full', network: 'testnet', mode: DeploymentMode.SINGLE_NODE, minDataGiB: 4000, l1: 'sepolia' },
];

describe('Arbitrum Protocol Configuration', () => {
    let configLoader: ConfigurationLoader;

    beforeEach(() => {
        configLoader = new ConfigurationLoader('blueprints');
    });

    describe('Protocol Configuration', () => {
        it('should load the Arbitrum protocol configuration', () => {
            const protocolConfig = configLoader.loadProtocolConfig('arbitrum');

            expect(protocolConfig.BLOCKCHAIN_PROTOCOL).toBe('arbitrum');
            expect(protocolConfig.supportedDeploymentModes).toContain(DeploymentMode.SINGLE_NODE);
            expect(protocolConfig.supportedDeploymentModes).toContain(DeploymentMode.HA_NODES);
            expect(protocolConfig.BC_NETWORKS).toEqual(['mainnet', 'nova', 'testnet']);
        });

        it('should default to the pinned client configuration', () => {
            const protocolConfig = configLoader.loadProtocolConfig('arbitrum');

            expect(protocolConfig.defaultConfiguration).toBe(CONFIG);
            expect(protocolConfig.availableConfigurations.map(c => c.name)).toContain(CONFIG);
        });

        it('should expose only VPC-internal RPC, WebSocket and metrics ports', () => {
            const protocolConfig = configLoader.loadProtocolConfig('arbitrum');

            expect(protocolConfig.requiredPorts.map(p => p.port).sort()).toEqual([6070, 8547, 8548]);
            protocolConfig.requiredPorts.forEach(p => {
                expect(p.protocol).toBe('tcp');
                expect(p.public).toBe(false);
            });
        });

        it('should declare the L1 endpoints as ARBITRUM custom variables', () => {
            const protocolConfig = configLoader.loadProtocolConfig('arbitrum');

            expect(protocolConfig.customEnvVarsNamePrefix).toBe('ARBITRUM');
            const names = (protocolConfig.customEnvVars ?? []).map(v => v.split('=')[0]);
            expect(names).toContain('ARBITRUM_L1_RPC_URL');
            expect(names).toContain('ARBITRUM_L1_BEACON_URL');
        });
    });

    describe.each(SAMPLES)('Sample $file', ({ file, network, mode, minDataGiB, l1 }) => {
        const envPath = path.join(BLUEPRINT, 'samples', file);

        it('should load with the expected network, mode and client configuration', () => {
            const envConfig = configLoader.loadEnvironmentConfig(envPath);

            expect(envConfig.BLOCKCHAIN_PROTOCOL).toBe('arbitrum');
            expect(envConfig.BC_NETWORK).toBe(network);
            expect(envConfig.DEPLOYMENT_MODE).toBe(mode);
            expect(envConfig.CLIENT_CONFIG).toBe(CONFIG);
        });

        it('should pass configuration validation apart from the account ID placeholder', () => {
            // Samples ship the repo-wide AWS_ACCOUNT_ID placeholder; users set
            // their own. Every other validation rule must pass. (The stand-in ID
            // is built at runtime so git-secrets does not flag a literal.)
            const envConfig = configLoader.loadEnvironmentConfig(envPath);
            const result = configLoader.validateConfiguration({ ...envConfig, AWS_ACCOUNT_ID: '1'.repeat(12) });

            expect(result.errors).toEqual([]);
            expect(result.isValid).toBe(true);
        });

        it('should set real L1 endpoints for its parent chain', () => {
            const envConfig = configLoader.loadEnvironmentConfig(envPath);
            const rpc = envConfig.CUSTOM_VARIABLES.ARBITRUM_L1_RPC_URL;
            const beacon = envConfig.CUSTOM_VARIABLES.ARBITRUM_L1_BEACON_URL;

            expect(rpc).toMatch(/^https:\/\//);
            expect(beacon).toMatch(/^https:\/\//);
            expect(rpc).not.toContain('your-');
            expect(beacon).not.toContain('your-');
            // publicnode's free execution RPC refuses the historical eth_getLogs
            // Nitro needs after a snapshot restore.
            expect(rpc).not.toContain('publicnode');
            if (l1 === 'sepolia') {
                expect(rpc).toContain('sepolia');
                expect(beacon).toContain('sepolia');
            } else {
                expect(rpc).not.toContain('sepolia');
                expect(beacon).not.toContain('sepolia');
            }
        });

        it('should size the data volume for the snapshot restore', () => {
            const envConfig = configLoader.loadEnvironmentConfig(envPath);
            const dataVol = envConfig.DATA_VOLUMES.find(v => v.MOUNT_PATH === '/data');

            expect(dataVol).toBeDefined();
            expect(dataVol!.SIZE).toBeGreaterThanOrEqual(minDataGiB);
        });

        it('should leave the framework S3 snapshot restore disabled', () => {
            const envConfig = configLoader.loadEnvironmentConfig(envPath);

            expect(envConfig.SNAPSHOT_ENABLED).toBe(false);
        });
    });

    describe('HA sample', () => {
        it('should accept the HTTP 400 Nitro returns for a plain GET on the RPC port', () => {
            const envPath = path.join(BLUEPRINT, 'samples', '.env-mainnet-nitro-full-ha');
            const envConfig = configLoader.loadEnvironmentConfig(envPath);

            expect(configLoader.validateHAConfigVariables(envConfig).isValid).toBe(true);
            expect(envConfig.HA_CONFIG!.HA_ALB_HEALTHCHECK_PORT).toBe(8547);
            expect(envConfig.HA_CONFIG!.HA_ALB_HEALTHCHECK_HTTP_CODES.split(',')).toContain('400');
        });
    });

    describe('Hardening', () => {
        const nodeSh = fs.readFileSync(path.join(BLUEPRINT, 'user-data', 'node.sh'), 'utf8');

        it('should not make anything world-writable', () => {
            expect(nodeSh).not.toMatch(/chmod\s+(-R\s+)?[0-7]?[0-7][0-7][2367]\b/);
            expect(nodeSh).not.toMatch(/chmod\s+(-R\s+)?\S*o\+w/);
        });

        it('should give the data directory to the image user and run the container without new privileges', () => {
            expect(nodeSh).toContain('--entrypoint id "${NITRO_IMAGE}" -u');
            expect(nodeSh).toContain('chown -R "${NITRO_UID}:${NITRO_GID}" "$DATA_DIR"');
            expect(nodeSh).toContain('chmod 0750 "$DATA_DIR"');
            expect(nodeSh).toContain('--security-opt no-new-privileges:true');
        });

        it('should give Nitro time to shut down cleanly and keep needrestart away from it', () => {
            expect(nodeSh).toContain('--stop-timeout 300');
            expect(nodeSh).toContain('ExecStop=/usr/bin/docker stop --time 300 arbitrum-nitro');
            expect(Number(nodeSh.match(/^TimeoutStopSec=(\d+)$/m)![1])).toBeGreaterThan(300);
            expect(nodeSh).toContain('$nrconf{override_rc}{qr(^node\\.service$)} = 0;');
        });

        it('should check the L1 RPC chain and history before the snapshot restore', () => {
            const preflight = nodeSh.indexOf('l1_preflight true');

            expect(preflight).toBeGreaterThan(0);
            expect(preflight).toBeLessThan(nodeSh.indexOf('cat > /etc/systemd/system/node.service'));
            expect(nodeSh).toContain('"eth_getLogs", [{"address": inbox');
        });

        it.each(['mainnet', 'nova', 'testnet'])('should pin the parent chain and Sequencer Inbox for %s', network => {
            const marker = fs.readFileSync(path.join(BLUEPRINT, 'configurations', CONFIG), 'utf8');
            const parent = { mainnet: '1', nova: '1', testnet: '11155111' }[network];

            expect(marker).toMatch(new RegExp(`^${network}_parent_chain_id: "${parent}"$`, 'm'));
            expect(marker).toMatch(new RegExp(`^${network}_sequencer_inbox: "0x[0-9a-fA-F]{40}"$`, 'm'));
        });

        it('should fall back to a loopback-only blob archive proxy for pruned blobs', () => {
            const proxy = fs.readFileSync(path.join(BLUEPRINT, 'user-data', 'blob-archive-proxy.py'), 'utf8');

            expect(nodeSh).toContain('--parent-chain.blob-client.secondary-beacon-url http://127.0.0.1:3500');
            expect(nodeSh).toContain('Environment=PARENT_CHAIN_ID=${PARENT_CHAIN_ID}');
            expect(nodeSh).toContain('NoNewPrivileges=yes');
            expect(proxy).toContain('ThreadingHTTPServer(("127.0.0.1", port)');
            expect(proxy).not.toMatch(/0\.0\.0\.0|api[_-]?key/i);
            // Archives are free and keyless, one set per parent chain.
            expect(proxy).toContain('"1": [');
            expect(proxy).toContain('"11155111": [');
        });

        it('should keep fixed ports instead of overrides the security group ignores', () => {
            const files = ['user-data/node.sh', 'README.md', ...fs.readdirSync(path.join(BLUEPRINT, 'samples')).map(f => `samples/${f}`)];
            files.forEach(f => {
                expect(fs.readFileSync(path.join(BLUEPRINT, f), 'utf8')).not.toMatch(/ARBITRUM_(RPC|WS|METRICS)_PORT/);
            });
        });
    });

    describe('Sync checker', () => {
        it('should report c1 metrics to the CWAgent namespace against a public tip RPC', () => {
            const src = fs.readFileSync(path.join(BLUEPRINT, 'user-data', 'syncchecker.sh'), 'utf8');

            expect(src).toContain('--namespace "CWAgent"');
            expect(src).toContain('put_metric c1_block_height');
            expect(src).toContain('put_metric c1_blocks_behind');
            expect(src).toContain('cfg "${BC_NETWORK}_tip_rpc_url"');
            // Sequencer endpoints only accept transactions; eth_blockNumber fails there.
            expect(src).not.toContain('_sequencer_url');
        });

        it('should define a non-sequencer tip RPC for every network', () => {
            const config = fs.readFileSync(path.join(BLUEPRINT, 'configurations', CONFIG), 'utf8');
            ['mainnet', 'nova', 'testnet'].forEach(net => {
                const tip = config.match(new RegExp(`^${net}_tip_rpc_url:\\s*"([^"]+)"`, 'm'));
                expect(tip).not.toBeNull();
                expect(tip![1]).toMatch(/^https:\/\//);
                expect(tip![1]).not.toContain('-sequencer.');
            });
        });
    });

    describe('Authorship', () => {
        it('should not carry an Amazon copyright header in any shipped or test file', () => {
            const walk = (dir: string): string[] => fs.readdirSync(dir, { withFileTypes: true }).flatMap(e =>
                e.isDirectory() ? walk(path.join(dir, e.name)) : [path.join(dir, e.name)]);
            const files = ['configurations', 'samples', 'user-data'].flatMap(d => walk(path.join(BLUEPRINT, d)));

            files.push(__filename);
            // Built at runtime so this file does not match its own pattern.
            const amazonHeader = new RegExp(['Copyright', 'Amazon'].join(' '));
            files.forEach(f => {
                expect(fs.readFileSync(f, 'utf8')).not.toMatch(amazonHeader);
            });
        });
    });

    describe('Blueprint files', () => {
        it('should ship the required files', () => {
            ['package.json', 'README.md', 'user-data/node.sh', 'user-data/syncchecker.sh', 'user-data/blob-archive-proxy.py'].forEach(f => {
                expect(fs.existsSync(path.join(BLUEPRINT, f))).toBe(true);
            });
        });

        it('should have a file for every available configuration', () => {
            const protocolConfig = configLoader.loadProtocolConfig('arbitrum');

            protocolConfig.availableConfigurations.forEach(config => {
                expect(fs.existsSync(path.join(BLUEPRINT, 'configurations', config.name))).toBe(true);
            });
        });

        it('should pin the Nitro image to the configuration version with an immutable tag', () => {
            const version = CONFIG.match(/^nitro-(v\d+\.\d+\.\d+)-full\.yml$/)![1];
            const marker = fs.readFileSync(path.join(BLUEPRINT, 'configurations', CONFIG), 'utf8');

            expect(marker).toMatch(new RegExp(`^nitro_image: "offchainlabs/nitro-node:${version.replace(/\./g, '\\.')}-[0-9a-f]{7}"$`, 'm'));
            expect(marker).not.toMatch(/nitro-node:latest\b/);
        });
    });
});
