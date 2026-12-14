#!/usr/bin/env node
// Sends a forge script's dry-run transactions (broadcast/<script>/<chainId>/dry-run/<fn>-latest.json) to an anvil
// node, in order, as eth_sendTransaction from impersonated senders, and checks each receipt (status, and the
// address of every contract the script expected). `forge script --broadcast` polls each receipt (~250 ms a
// transaction on anvil); this sends a devnet's few hundred in about a second. No dependencies (Node 18+).
//
//   node script/olo/send.mjs <dry-run json> <rpc url>
import { readFileSync } from 'node:fs'

const [file, rpc] = process.argv.slice(2)
if (!file || !rpc) {
  console.error('usage: send.mjs <dry-run json> <rpc url>')
  process.exit(2)
}

let id = 0
async function call(method, params) {
  const res = await fetch(rpc, {
    method: 'POST',
    headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: ++id, method, params }),
  })
  const body = await res.json()
  if (body.error) throw new Error(`${method}: ${body.error.message}${body.error.data ? ` ${JSON.stringify(body.error.data)}` : ''}`)
  return body.result
}

async function receipt(hash) {
  for (let i = 0; i < 500; i++) {
    const r = await call('eth_getTransactionReceipt', [hash])
    if (r) return r
    await new Promise((ok) => setTimeout(ok, 10))
  }
  throw new Error(`no receipt for ${hash}`)
}

const run = JSON.parse(readFileSync(file, 'utf8'))
const txs = run.transactions ?? []
const senders = [...new Set(txs.map((t) => t.transaction.from.toLowerCase()))]
for (const s of senders) await call('anvil_impersonateAccount', [s])

let gas = 0n
let first
let last
for (const [i, t] of txs.entries()) {
  const x = t.transaction
  const tx = { from: x.from, data: x.input ?? x.data, value: x.value ?? '0x0', gas: x.gas ?? '0x1c9c380' }
  if (x.to) tx.to = x.to
  if (x.nonce) tx.nonce = x.nonce
  let hash
  try {
    hash = await call('eth_sendTransaction', [tx])
  } catch (e) {
    console.error(`tx ${i} (${t.contractName ?? ''} ${t.function ?? t.transactionType}) was refused: ${e.message}`)
    process.exit(1)
  }
  const r = await receipt(hash)
  if (r.status !== '0x1') {
    console.error(`tx ${i} reverted on chain: ${t.contractName ?? ''} ${t.function ?? t.transactionType} ${hash}`)
    console.error(`  arguments: ${JSON.stringify(t.arguments ?? [])}`)
    console.error('  the chain diverged from the simulation; rerun on a fresh anvil')
    process.exit(1)
  }
  if (t.transactionType === 'CREATE' && r.contractAddress?.toLowerCase() !== t.contractAddress?.toLowerCase()) {
    console.error(`tx ${i} deployed ${r.contractAddress}, the script expected ${t.contractAddress}`)
    process.exit(1)
  }
  gas += BigInt(r.gasUsed)
  first ??= BigInt(r.blockNumber)
  last = BigInt(r.blockNumber)
}
for (const s of senders) await call('anvil_stopImpersonatingAccount', [s])
console.log(`sent ${txs.length} transactions${txs.length ? ` (blocks ${first}-${last}, ${gas} gas)` : ''}`)
