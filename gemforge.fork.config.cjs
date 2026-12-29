/**
 * Gemforge configuration for rehearsing upgrades on a local Anvil fork of mainnet.
 *
 *   make fork-mainnet
 *   pnpm deploy:mainnet_fork:dry
 *   pnpm deploy:mainnet_fork
 *
 * Extends `gemforge.config.cjs`, but:
 *
 * - `mainnet_fork` is the only target. It always connects to localhost (port
 *   ANVIL_PORT, default 8545) and signs with Anvil's public test wallet.
 * - Deployment records go to a git-ignored file, seeded from the `mainnet_live`
 *   record so Gemforge upgrades the live Diamond instead of deploying a new one.
 *   `gemforge.deployments.json` is only read, never written.
 * - The post-deploy hook is off: a fork has no block explorer to verify on.
 */
const fs = require('fs')
const path = require('path')

const base = require('./gemforge.config.cjs')

const DEPLOYMENTS = 'tmp/gemforge.fork.deployments.json'

seedDeployments()

module.exports = {
  ...base,
  paths: {
    ...base.paths,
    generated: { ...base.paths.generated, deployments: DEPLOYMENTS },
  },
  hooks: { ...base.hooks, postDeploy: '' },
  wallets: { local: base.wallets.local },
  networks: {
    fork: { rpcUrl: `http://127.0.0.1:${process.env.ANVIL_PORT || 8545}` },
  },
  targets: {
    mainnet_fork: {
      network: 'fork',
      wallet: 'local',
      initArgs: [],
      // Same as mainnet_live: print the diamondCut() calldata, do not send it.
      upgrades: { manualCut: true },
    },
  },
}

function seedDeployments() {
  const file = path.join(__dirname, DEPLOYMENTS)
  if (fs.existsSync(file)) return

  const source = path.join(__dirname, base.paths.generated.deployments)
  const live = JSON.parse(fs.readFileSync(source, 'utf8')).mainnet_live
  if (!live) throw new Error(`No mainnet_live record in ${source}`)

  fs.mkdirSync(path.dirname(file), { recursive: true })
  fs.writeFileSync(file, JSON.stringify({ mainnet_fork: live }, null, 2) + '\n')
}
