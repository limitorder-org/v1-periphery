# Deploying OloBook

OloBook (the core: limitorder-org/v1-core, the submodule `lib/v1-core`) is two contracts: `OloBookExt` (the cold
entries: listing, admin, pre-warming, run by delegatecall) and `OloBook(feeRecipient, ext, globalFeeFloor)`, born with
its global fee floor. Its owner in production is `OloSentinel(book, admin, guardian, delay)` (the core's `sentinel/`):
every owner call is then an op of the sentinel's, announced a delay before it can run. Optional beside them:
`OloRouter(book, weth)`, wallet swaps over the book ([OLO_ROUTER.md](OLO_ROUTER.md)), the book's `BrokerFactory(book)`
and `FlipStrategyFactory(book, brokerFactory)` ([BROKER_HOSTING.md](BROKER_HOSTING.md)), none of which has an owner.
OloFlashUncross is retired: an uncross is the book's own multicall ([OLO_UNCROSS.md](OLO_UNCROSS.md)), so the script
deploys none (`UNCROSS` is refused) and carries a recorded one over. `script/DeployOlo.s.sol` deploys them, lists
markets (paying the book's listing fee), warms pool positions, sets the listing fee, then either proposes the next owner
of the book or hands the book to a new sentinel, and writes `deployments/<env>/<chainId>.json`, the record of the
environment `DEPLOY_ENV` names (`staging` or `production`, section 7); run again with `BOOK` and `EXT` it resumes on
that book, doing only what is left (section 4). With no key on disk, a dry run with `DEPLOYER` records the transactions
as the deployer's for a wallet to sign (section 3, "Deploy from a wallet"). The local devnet is section 8; the events
and encodings every indexer follows are [OLO_INDEXING.md](OLO_INDEXING.md).

Requirements: a checkout with its submodules (`git clone --recurse-submodules`, or `git submodule update --init
--recursive`), Foundry 1.8.5 (solc 0.8.38, fetched by forge), a chain with Cancun opcodes (EIP-1153 transient storage:
Ethereum, BSC, Base, Arbitrum), and for the devnet Node 18+.

**Never on a chain whose native currency is also an ERC-20 token** (Celo's CELO, Metis's METIS). There the token's
`balanceOf(x)` is `x.balance` and its `transfer` moves native currency, so anyone may list it, a deposit of it is native
balance of the book, and `collectFees(address(0))`, which anyone may call and which pays the book's whole native balance
to the fee recipient, would pay those deposits out with the listing fees. Ethereum, BSC, Base and Arbitrum have no such
token that the core knows of (ETH is no token; WBNB and WETH are wrappers with balances of their own). The script runs
on Ethereum (1, Sepolia 11155111), BSC (56, 97), Base (8453, 84532), Arbitrum (42161, 421614) and a local chain (31337)
alone; on any other chain, a run with `BOOK` included, it is refused before anything is sent until
`NATIVE_TOKEN_CHECKED` is that chain's id: set it once the chain's documentation shows no token address for its native
currency, and if it shows one, do not deploy there.

## 1. Build the shipping artifacts

The book, its extension and the sentinel ship from the core's own builds: the core's project in `lib/v1-core`
builds its `src` alone at its `hirun` profile (20,000 optimizer runs, via-IR) and its `sentinel` alone at its `sentinel`
profile (120 runs), so the artifacts are the core's bytecode byte for byte. The router ships from this repo's build
at the `hirun` profile, of its own source and interface alone (OloFlashUncross's build there is kept for its tests;
it is not deployed). Under via-IR a contract's
bytecode can depend on every source in the compilation unit, so no production build takes in `test/` or `script/`, and
the core's contracts are never compiled from this project (their sources' paths, and so their metadata and bytecode,
would differ).
`script/build.sh` runs the four builds:

```shell
script/build.sh   # -> lib/v1-core/out-hirun/ (book, ext), lib/v1-core/out-sentinel/, out-hirun/
```

Their sizes and hashes are the README's table ("The shipping builds"), which `python3 script/check-artifacts.py` prints.
The book's, the extension's and the sentinel's are the core's at the submodule's commit. The router's metadata records
this repo's source paths and remappings (foundry.toml lists them explicitly so that they do not vary with the checkout)
and the core's sources it imports (`IOloBook`, `MarketWord`, `Owned2Step`).

The scripts compile at the default profile; build them into their own directories so `out-hirun/` stays the shipping
build: `export FOUNDRY_OUT=out-scripts FOUNDRY_CACHE_PATH=cache-scripts`. `DeployOlo` deploys the artifacts with
`vm.deployCode` (`fs_permissions` reads `./lib/v1-core/out-hirun`, `./lib/v1-core/out-sentinel`,
`./out-hirun` and `./out-broker`). It refuses to run when they are missing, and when one is stale: a source it was compiled from has
changed since (the keccak256 its metadata records against the file: the book's and the extension's under
`./lib/v1-core/src`; the sentinel's under `./lib/v1-core/sentinel` and the two interfaces it
imports, `src/interfaces/IOloBookExt.sol` and `IOwned2Step.sol`; the router's and the factories'
under `./src` and the core's sources they import; `script/olo/Artifacts.sol`'s check, the tests' too), so a deployment
never ships the build from before an edit. Each refusal names `script/build.sh`; the sentinel's is checked only on a
run with `SENTINEL_ADMIN`, the factories' with `FACTORIES`.

## 2. Configure

Secrets go in a local `.env` (git-ignored); never check one in or print the key. The script reads the key and never
logs it. Paths it reads (the artifacts, `MARKETS_FILE`) must lie under the directories foundry.toml's `fs_permissions`
grants: `./lib/v1-core/out-hirun`, `./lib/v1-core/out-sentinel`, `./out-hirun` and `./out` (read),
`./lib/v1-core/src`, `./lib/v1-core/sentinel` and `./src` (read, for the stale check) and
`./deployments` (another directory needs its own entry there, or forge stops at the first read: `the path ... is not
allowed to be accessed`).

| Variable | Default | Meaning |
| --- | --- | --- |
| `DEPLOYER_PRIVATE_KEY` | required, or `DEPLOYER` | deployer: the book's first owner |
| `DEPLOYER` | the key's address | the deployer's address in place of the key: a dry run (no `--broadcast`, which is refused without a key) records its transactions as this account's, for its wallet to sign (section 3, "Deploy from a wallet"), and writes its JSON as the candidate `<record>.pending.json`. With the key, it must be the key's address |
| `FEE_RECIPIENT` | the deployer | receives `collectFees`, and the router's sweeps (`sweepToFees`, anyone's) |
| `NEW_OWNER` | none | proposed as the book's owner (two-step: it must accept); skipped where it is the owner or the pending owner already. Not with `SENTINEL_ADMIN`: a direct owner, whose calls take effect at once |
| `SENTINEL_ADMIN` | none | hands the book to a new `OloSentinel` as the run's last step (section 3): from then on every owner call is an op of the sentinel's, scheduled a delay ahead (section 5). This is its admin, a multisig (the sentinel's ops reach the book and itself only). A rerun finds the sentinel (the book's owner, or its proposed owner: it accepts) and stops before any transaction unless its admin, guardian and delay are these three. On any chain but a local one (31337) it must have code there; an account without code, a hardware wallet's included, only with `SENTINEL_EOA`, and only the deployer's own |
| `SENTINEL_GUARDIAN` | required with `SENTINEL_ADMIN` | the sentinel's guardian: another multisig, of other signers, which cancels any op but a guardian change; the zero address for none (given, not left out). Not `SENTINEL_ADMIN`; with code on any chain but a local one, unless `SENTINEL_EOA` |
| `SENTINEL_DELAY` | required with `SENTINEL_ADMIN` | the sentinel's delay in seconds, 86,400 .. 2,592,000 (1 to 30 days); no default |
| `SENTINEL_EOA` | none | the id of the chain the run is on: the sentinel's admin may then be an account without code, the deployer's own alone (it signs the run, so its key exists; any other is refused still), and so may its guardian, any account: check its address, which nothing on chain can. For a book that starts on keys, before its multisigs (section 5 moves it to them); an id of another chain does not pass. A later run by another account (a listing, say) leaves the sentinel's variables out: with them it is refused, its deployer not being the admin |
| `ALLOW_LOOKALIKE` | `false` | `true`: list a configured market even when the book has a market of its pair, spacing and minQuote at another fee (a look-alike, section 4); otherwise the run stops before any transaction |
| `ROUTER` | `0` | `1`: deploy the router from `out-hirun/OloRouter.sol/OloRouter.json` with `(book, WETH)` |
| `UNCROSS` | `0` | refused at `1` (`UNCROSS_RETIRED`): OloFlashUncross is retired, an uncross being the book's multicall ([OLO_UNCROSS.md](OLO_UNCROSS.md)). A record that names an OloFlashUncross keeps it as recorded (`promote()` checks it still has its recorded code) |
| `FACTORIES` | `0` | `1`: deploy the BrokerFactory and the FlipStrategyFactory from `out-broker/` with `(book)`, each making its implementation (a Broker, a FlipStrategy) in its constructor; with `BOOK`, the record's are kept when each, and its implementation, is this build's of this book (section 4). They have no owner |
| `ROUTER_ARTIFACT` | none | deploy the router from this `.json` artifact instead, a shipping build's (`File.sol:Name` is refused: it names this run's own build, the default profile's, not the shipping bytecode of the hashes above) |
| `WETH` | `0` | the router's wrapped native token (0: the router takes no native ETH); with `BOOK` and `ROUTER`, the record's `weth` to keep its router, whose code is built with it. A router with WETH keeps WETH's registry id from its construction (`WethNotListed` before any market of WETH is listed), so the run deploys it after its listings, and WETH must be a token of a market the run lists or, with `BOOK`, on the book already: otherwise the run stops before anything is sent (`WETH has no registry id and no market this run lists has it: ...`) |
| `BOOK`, `EXT` | none | together: resume on this deployed book and its extension (`ext()` must be `EXT`), deploying neither; every step the book shows done is skipped (section 4); the JSON continues the deployment's record. The script checks their wiring, not their build: they must be a deployment of this checkout's core build (compare their code first, section 6). A book of an older build is resumed from the checkout at its pin, since this build's router, wired to it, would call entries it does not have |
| `START_BLOCK` | none | with `BOOK`: a block at or before the book's deployment, for a run with no record of it (the least of it and the record's startBlock is kept) |
| `GLOBAL_MAKER_BPS` | required for a new book | the global maker share, 0 .. 10,000 bps of each fill's fee: `setGlobalMakerShare` before listing, when the book's differs. The book deploys at 0 (the protocol takes the whole fee of every market listed), so a new book takes it only given, 0 included. A market found listed is brought to the share a listing of its pair gets: the pair's own when the owner set one (`setPairMakerShare`, 0 included), else this (`setMarketMakerShare`: the market's next version, which the run warms). With `BOOK` and `EXT` it is optional: unset, the run touches neither the global share nor any market's |
| `GLOBAL_FEE_FLOOR` | required for a new book | the global fee floor, 0 .. 1,000,000 ppm (10 bps = 1,000): a new book is born with it, its constructor's third argument (0 is taken when given: none), so no market lists below it from the book's first block. With `BOOK` and `EXT` it is optional: `setGlobalFeeFloor` before listing (after `setGlobalMakerShare`) when the book's differs, by at most 10,000 ppm from the book's, the most one call moves it (further is refused before any transaction); unset, the book's floor is left as it is. Every market the run lists carries at least the floor it lists under (its pair's own when the owner set one, else the global floor as the run leaves it), checked before any transaction |
| `NATIVE_TOKEN_CHECKED` | none | the id of the chain the run is on, once its native currency is checked not to be also an ERC-20 token (above): required on any chain but BSC, Base, Arbitrum and a local one, a run with `BOOK` too; an id of another chain does not pass |
| `LISTING_FEE` | none | wei of the native currency every later listing pays (at most 2^80 - 1): `setCurrentListingFee` after this run's own listings, which pay the fee in force (0 on a new book), and only if it differs; not given: the fee is left as it is (on a run with `BOOK` too) |
| `MARKETS_FILE` | none | markets to list, JSON (below), a path under `deployments/` (`fs_permissions`) |
| `MARKETS` | none | markets to list: `base,quote,feePpm,sigFigs,minQuote[,warm]`, `;` between markets |
| `OLO_ARTIFACTS` | `lib/v1-core/out-hirun` | the directory of the book's and the extension's shipping artifacts (the core's build, or a copy of it in a directory `fs_permissions` grants; checked against the core's sources) |
| `DEPLOY_ENV` | none | the environment the run deploys or continues, `staging` or `production`: its record is `deployments/<env>/<chainId>.json` (section 7). Required on any chain but a local one (31337) unless `DEPLOYMENTS_OUT` names the record, so that a record never lands outside both environments; any other value is refused |
| `DEPLOYMENTS_OUT` | `deployments/<env>/<chainId>.json` (`deployments/<chainId>.json` on a local chain) | where the JSON goes; with `BOOK` also the record it continues (by default the environment's record, for a dry run too; with `DEPLOY_ENV` it must lie in `deployments/<env>/`). A dry run never writes the record: it writes the record's path with `.json` replaced by `.dry-run.json`; a live run writes `.pending.json` there, which `promote()` moves over the record once the chain shows it (section 3) |
| `PUBLIC_RPC_URL` | none | recorded as the JSON's `rpcUrl` (null without it). The file of a real chain is the deployment's record, to keep and share, so a URL without a key: `--rpc-url $RPC_URL`, which often carries one, is never recorded |

`SENTINEL_GUARDIAN` and `SENTINEL_DELAY` are given when set and not empty: a `SENTINEL_GUARDIAN` of the zero address is
a sentinel with no guardian; an empty or missing one, beside `SENTINEL_ADMIN`, stops the run.

`MARKETS_FILE` (`base`, `quote`, `feePpm` and `minQuote` required; `sigFigs` 6 and `positionsToWarm` 0 when left out;
`minQuote` a number or, past what a JSON number holds exactly, a decimal string):

```json
{ "markets": [
  { "base": "0x…WETH", "quote": "0x…USDC", "feePpm": 300, "sigFigs": 6, "minQuote": "1000000", "positionsToWarm": 256 },
  { "base": "0x…WBTC", "quote": "0x…USDC", "feePpm": 500, "sigFigs": 4, "minQuote": 1000000 },
  { "base": "0x…MEME", "quote": "0x…USDT18", "feePpm": 300, "minQuote": "1000000000000000000" }
] }
```

A market's `feePpm` is the fee it is listed at: one of the listing parameters a rerun finds it by (section 4). After the
owner changes a market's fee, the file keeps the fee it was listed at (the deployments JSON's `listedFeePpm`, section
7), not its current one: a file that followed the change names parameters no listing has, and the run stops at the
market's look-alike. Every market carries at least the floor it lists under (the global floor, or its pair's own), or
the run is refused before anything is sent (below). The example set of section 4 is such a file, which
`test_the_example_market_set` lists through the script and prices at its example ticks. `MARKETS` takes listMarketQuote's
parameters in its order; the sixth field, the positions to warm, may be left out (0). A listing warms at most 512 of
them; a rerun with `BOOK` and `EXT` warms the rest (section 3).

**What the script refuses.** Before anything is sent (before the artifacts check too), every market from either input
is checked as `listMarketQuote` checks it (OLO_INDEXING 1.1, in the book's order), and the script stops at the first
refusal with the market's index (0-based, `MARKETS_FILE` first) and the reason:

| Refused | Message (`market <i>: ...`) | The book |
| --- | --- | --- |
| minQuote above 2^96 - 1 | `minQuote 79228162514264337593543950336 above 2^96 - 1` | (does not fit listMarketQuote's uint96: the script's alone) |
| positionsToWarm above 2^32 | `positionsToWarm 4294967297 above 2^32` | (the script's alone) |
| sigFigs outside 3 .. 6 | `sigFigs 7 outside 3 .. 6` | BadMarketConfig |
| feePpm above 1,000,000 | `feePpm 1000001 above 1000000` | BadMarketConfig |
| with `BOOK`, a listing word naming a market of another key (the book never writes one) | `its listing word names market 3, of another key` | (the script's alone) |
| a market to list below the floor it lists under: on a new book `GLOBAL_FEE_FLOOR`; with `BOOK` its pair's own when the owner set one, else the global floor as the run leaves it (`GLOBAL_FEE_FLOOR` when given, else the book's; `pairDefaultsOf`) | `feePpm 99 below the global fee floor 100` (or `the pair's fee floor`) | FeeTooLow |
| the base, then the quote: a token the registry does not hold without code (address(0) included) | `base has no code` (or `quote`) | BadMarketConfig |
| the base, then the quote: a token the registry does not hold past its last id (2^32 - 1) | `the token registry is full` | TokenRegistryFull |
| base is quote | `base is quote` | BadMarketConfig |
| the same listing parameters twice in the input | `the same parameters as market 0` | MarketExists |
| no market id left (the book's `marketCount()` at 2^32 - 1) | `no market id left` | an overflow panic |
| with `BOOK` and without `ALLOW_LOOKALIKE`, after every market's checks: a market to list whose pair, spacing and minQuote a listed market has at another fee (one this run's configuration finds is none) | `no market has these listing parameters, but market 1 has its pair, spacing and minQuote at another fee (set ALLOW_LOOKALIKE=true to list anyway)` | (the book lists it: a second market of them) |

The messages of the book's refusals end with `(listMarketQuote reverts <error>)`. The script computes each market's
config word C (OLO_INDEXING 1.1, the core's src/types/Market.sol). Its listing parameters are the book's own encoding
(`MarketLib.encode`): baseId bits 0-31, quoteId 32-63, spacing 64-73 (the significant figures' `PriceGrid.spacingOf`),
minQuote 74-169 and feePpm 188-207, with the token ids from the registry (OLO_INDEXING 1.3: a token keeps its id, a new
one takes the next, base then quote, in listing order). A listing adds the maker share it gets at bits 174-187 (its
pair's own when the owner set one, else the global share as the run leaves it: `GLOBAL_MAKER_BPS`, set before the
listings), version 1 at 208-223 and, in the top 4 bytes (bits 224-255), the market id it assigns: `marketCount() + 1`,
in the order of the markets this run lists. One listing per set of listing parameters (the pair, the fee, the figures
and minQuote), which is how the script finds duplicates in the input and, with `BOOK`, a market the book listed
already: the book's listing word of the parameters (OLO_INDEXING 2, read with `vm.load`: one read however many markets
the book has) holds the market's id, written once by the listing, and the market's key K (C without bits 174-223: the
tokens, the spacing, minQuote and the id) must be the parameters'. Neither moves when the owner changes the market's fee
or share, so such a market is found, not listed again, whatever its version: its C is the book's current one
(`configOf(id)`), and the ids predicted count only the markets this run lists. After the run it checks that
`configOf(id)` is the C predicted (a market it listed), or the C found (a found market's; the next version when the run
set its share: the share field the target, the version one more), its top 4 bytes the id, that `makerShareOf(C)` says
(C's share, listed, current), with `GLOBAL_MAKER_BPS` a found market at its target share, and with `GLOBAL_FEE_FLOOR`
the global floor at it. The floors bind listings only: a found market is not checked against them.

The run itself is refused, before its markets are checked and before anything is sent, in this order, when:

| Refused | Message |
| --- | --- |
| `GLOBAL_FEE_FLOOR` above 1,000,000 (as `GLOBAL_MAKER_BPS` above 10,000; the environment is read first) | `GLOBAL_FEE_FLOOR above 1000000` |
| a chain other than BSC, Base, Arbitrum or a local one, without `NATIVE_TOKEN_CHECKED` naming it | `chain 10: its native currency may also be an ERC-20 token (collectFees(address(0)) would pay its deposits out): check it (docs/DEPLOY_OLO.md), then set NATIVE_TOKEN_CHECKED=10` |
| a new book without `GLOBAL_MAKER_BPS` | `GLOBAL_MAKER_BPS is required for a new book (it deploys at 0: the protocol takes the whole fee)` |
| a new book without `GLOBAL_FEE_FLOOR` | `GLOBAL_FEE_FLOOR is required for a new book (the global fee floor it is born with; 0: none)` |
| `SENTINEL_GUARDIAN`, then `SENTINEL_DELAY`, given without `SENTINEL_ADMIN` (no sentinel, silently) | `SENTINEL_GUARDIAN is set, SENTINEL_ADMIN is not` (or `SENTINEL_DELAY`) |
| `NEW_OWNER` with `SENTINEL_ADMIN` | `set SENTINEL_ADMIN or NEW_OWNER, not both` |
| `SENTINEL_ADMIN` without `SENTINEL_GUARDIAN`, then without `SENTINEL_DELAY` | `SENTINEL_GUARDIAN is required with SENTINEL_ADMIN (the zero address: no guardian)` (or `SENTINEL_DELAY is required with SENTINEL_ADMIN (seconds, 1 to 30 days)`) |
| a delay outside 1 to 30 days (the sentinel's BadDelay) | `SENTINEL_DELAY is 1 to 30 days` |
| the guardian the admin | `SENTINEL_GUARDIAN is SENTINEL_ADMIN: the guardian cancels the admin's ops, so it is another multisig` |
| on any chain but a local one (31337): the admin, then a guardian other than none, without code there (a mistyped address, a multisig of another chain, a key or a hardware wallet), without `SENTINEL_EOA` naming the chain | `SENTINEL_ADMIN has no code on chain 56: the admin is a multisig on this chain; the deployer's own account only with SENTINEL_EOA=56 (docs/DEPLOY_OLO.md)` (or `SENTINEL_GUARDIAN has no code on chain 56: the guardian is a multisig on this chain, or the zero address for none; ...`) |
| with `SENTINEL_EOA` naming the chain: an admin without code that is not the deployer | `SENTINEL_ADMIN has no code on chain 56 and is not the deployer: with SENTINEL_EOA an admin without code is the deployer's own account (docs/DEPLOY_OLO.md)` |
| with `BOOK`, a `GLOBAL_FEE_FLOOR` more than 10,000 ppm from the book's floor | `GLOBAL_FEE_FLOOR is more than 10,000 ppm from BOOK's floor, the most one call moves it (setGlobalFeeFloor reverts FeeStepTooLarge)` |

## 3. Deploy

```shell
export DEPLOY_ENV=production   # or staging: the record is deployments/$DEPLOY_ENV/<chainId>.json
forge script script/DeployOlo.s.sol --rpc-url $RPC_URL                    # dry run: <record>.dry-run.json
forge script script/DeployOlo.s.sol --rpc-url $RPC_URL --broadcast --slow  # writes <record>.pending.json
forge script script/DeployOlo.s.sol --rpc-url $RPC_URL --sig 'promote()'  # once it landed: checked, then the record
```

In order: `OloBookExt`, `OloBook(feeRecipient, ext, GLOBAL_FEE_FLOOR)`, `setGlobalMakerShare(GLOBAL_MAKER_BPS)` (when
the book's differs), with `BOOK` `setGlobalFeeFloor(GLOBAL_FEE_FLOOR)` (when given and the book's differs), each
market's `listMarketQuote` sending `listingFeeCurrent()` as its value and warming its first `positionsToWarm` positions,
at most 512, itself (with `BOOK` a found market's `setMarketMakerShare` and `warmPool` instead, section 4), the router
(`ROUTER`, `ROUTER_ARTIFACT`; after the listings: it keeps WETH's registry id, which the first listing of a WETH market
gives), `BrokerFactory(book)` and `FlipStrategyFactory(book, brokerFactory)` (`FACTORIES`, the latter for the former's clones; each
deploys its implementation in the same transaction), `setCurrentListingFee(LISTING_FEE)` (when it differs), then
`transferOwnership(NEW_OWNER)` on the book (where it
is neither the owner nor the pending owner), or with `SENTINEL_ADMIN`, last, the handover:
`OloSentinel(book, SENTINEL_ADMIN, SENTINEL_GUARDIAN, SENTINEL_DELAY)` from the core's build, the book's
`transferOwnership(sentinel)` and the sentinel's `acceptBookOwnership()` (anyone's call), so every owner step of the run
is the deployer's and every later one an op of the sentinel's. The script then reads the wiring back (`ext()`,
`owner()`, `feeRecipient()`, `pendingOwner()`, the global share and floor (`pairDefaultsOf` of any pair),
`listingFeeCurrent()`, each market's `configOf` (the C found or predicted, the id in its top 4 bytes) and `makerShareOf`
(listed and current), the sentinel's `book()`, `admin()`, `guardian()` and `delay()` with nothing pending on the book,
the router's `book()` and `weth()`, each factory's `book()` and its implementation's) and
writes the JSON (section 7). forge runs the script before it sends anything, so
the JSON is written then: a live run writes it as a candidate, `deployments/<env>/<chainId>.pending.json` (beside
`DEPLOYMENTS_OUT`), and leaves the record as it was. `promote()`, run once the broadcast has landed (same `RPC_URL`, no
`--broadcast`; the record at `DEPLOYMENTS_OUT`, else `deployments/<env>/<chainId>.json`), checks the candidate against
the chain (the book and its extension have code and are wired; a recorded router has code and the candidate's
`routerCodeHash`; each recorded factory, and an OloFlashUncross an earlier run recorded, have code with their recorded
hashes (a factory's code holds its implementation's address); a recorded sentinel owns the book; the listing fee, the
pending owner and the fee recipient are the recorded ones; every token is at its recorded registry id; every market's C,
base and quote are the recorded ones, since C holds token ids) and only then moves it over the record; it refuses
otherwise, naming what differs, and the record keeps naming what worked (a router whose deployment never landed is never
recorded in place of the old one). A market's id in the candidate is the simulation's: the run sends nothing by it (a
listing someone else lands first shifts it), so a market with more than 512 positions to warm is warmed past them by a
rerun with `BOOK` and `EXT`, which finds it by its listing word and K (section 4). The steps are separate transactions:
a broadcast that stops part way (a dropped transaction, or someone else's listing in between: of the same parameters it
reverts the run's `MarketExists`, of others it shifts the ids) resumes with `BOOK` and `EXT` set to what it deployed
(section 4), which reads every market and id from the book. `--resume` resends the recorded transactions as simulated:
it suits a dropped transaction alone, with no listing in between. A run on a book whose owner set a listing fee pays it
for each listing it makes: the deployer needs that much native currency.

Gas (anvil receipts, measured on an earlier build of the core): the extension's creation 3.23M, the book's 5.28M (5.26M
born with a floor of 0: both log the floor, a nonzero one is also written), the router's 2.07M, the sentinel's 1.09M; a
listing about 0.09M (about 0.18M when it registers two new tokens: the registry's writes and a code check each; 0.20M
the book's first listing, its counters written from zero, 0.22M on a book born with a floor of 0, whose word of the
market count is still zero) plus about 22.3k a position it warms (256 positions: 5.79M, 5.90M the book's first with two
new tokens; 512: 11.49M), `warmPool` about 22.3k a position (256: 5.73M, 512: 11.43M), `setCurrentListingFee` 34k,
`setGlobalMakerShare` 34k, `setGlobalFeeFloor` 34k, a found market's `setMarketMakerShare` 37k (a version: its warming
is `warmPool`'s), the proposal 30k on the book, the sentinel's `acceptBookOwnership` 42k (it also counts its stretch of
ownership, in the admin's slot), the BrokerFactory 4.06M and the FlipStrategyFactory 1.38M (each with its
implementation). A whole run of one market (the extension, the book, the share, one listing with 256 positions warmed,
the router and both factories: seven transactions) uses about 21.95M. Every transaction stays under the 16,777,216 per-transaction cap of EIP-7825
and BSC (BEP-652).

**BSC** has no base fee: send legacy transactions with an explicit gas price, or an EIP-1559 transaction with a tiny
priority fee may never be mined:

```shell
forge script script/DeployOlo.s.sol --rpc-url $BSC_RPC_URL --broadcast --slow \
  --legacy --with-gas-price $(cast gas-price --rpc-url $BSC_RPC_URL)
```

### Deploy from a wallet

With no key on disk, the deployer's wallet signs every transaction. A dry run with `DEPLOYER` and no
`DEPLOYER_PRIVATE_KEY` (a run with `--broadcast` and no key is refused: it has nothing to sign with) records the
transactions as the deployer's in `broadcast/DeployOlo.s.sol/<chainId>/dry-run/run-latest.json`, and writes its JSON as
the candidate `<record>.pending.json`, since those transactions are the ones the wallet will send. Send them from the
deployer's account one at a time, in order, each exactly as recorded (its data and value, with the dry run's gas limit:
forge's estimate plus 30%):

```shell
script/build.sh
export FOUNDRY_OUT=out-scripts FOUNDRY_CACHE_PATH=cache-scripts
export DEPLOY_ENV=production DEPLOYER=0x...
GLOBAL_MAKER_BPS=5000 GLOBAL_FEE_FLOOR=1000 MARKETS=... ROUTER=1 WETH=0x... FACTORIES=1 \
  forge script script/DeployOlo.s.sol --rpc-url $RPC_URL    # the plan, and its candidate record (.pending.json)
# the wallet sends each transaction of broadcast/DeployOlo.s.sol/<chainId>/dry-run/run-latest.json, in order
forge script script/DeployOlo.s.sol --rpc-url $RPC_URL --sig 'promote()'   # once every one landed
```

Send the next transaction only while the wallet is on the plan's chain and account and the deployer's nonce is that
transaction's: every address in the plan follows from the deployer's nonce at the dry run, so a transaction sent from
the deployer in between spends the plan (make a new dry run). The dry run's report names the planned addresses (the
book, the extension, the router, each factory and its implementation); check each transaction when mined (status,
nonce, a deployment's address). Then `promote()`, with the same `DEPLOYMENTS_OUT`, checks the candidate against the
chain and moves it over the record, and a rerun with `BOOK` and `EXT` plans no transaction. A plan the wallet stopped
part way is finished the same way: a keyless dry run with `BOOK` and `EXT` plans only what is left. A whole plan (the
seven transactions of the one-market run above, say), made keyless on a local chain and sent one by one from the
deployer's account with the plan's gas limits, lands at the planned addresses, and `promote()` takes it.

**A chain whose gas schedule is not the build's.** forge simulates every transaction under this repository's EVM version
(cancun), and a plan's gas limits are its estimates plus 30%. A chain that prices state creation otherwise needs other
limits, possibly several times forge's estimates (a testnet that repriced code and fresh storage slots, say). Compare a
chain's `eth_estimateGas` of a small contract creation with its cancun cost first; where they differ, replay the plan on
an anvil fork of the chain (`cast rpc anvil_impersonateAccount` the deployer, `cast send --unlocked` each transaction
with a large gas limit), put each one's gas used times 1.3 in the plan, and replay the plan once more on a fresh fork
with those limits before it is signed.

**An Arbitrum Nitro chain (Arbitrum One and other Nitro chains).** A Nitro transaction's gas is its execution's, priced as on
Ethereum, plus its L1 data's, in L2 gas at the L1 fee of the moment, which forge's estimates leave out. Set each limit
to the execution's gas on an anvil fork plus the L1 data's (NodeInterface's `gasEstimateL1Component(address(0), true,
initcode)`, an `eth_call` to `0x00000000000000000000000000000000000000C8` on the chain), times 1.3: the L1 data's share
moves with the L1 fee, so it can differ from the dry run's estimate either way; leave margin. There `block.number` is
the L1 block's, and forge's fork gives the same, so the script reads the chain's own block number from its node
(`eth_blockNumber`): `START_BLOCK`'s bound, a fresh book's startBlock and the record's endBlock count in the chain's
blocks, as an indexer and an explorer do. The fork's node must serve older state (a chain's public RPC may serve logs
but not older state).

**A testnet without a market's tokens.** `script/olo/DeployTestToken.s.sol` deploys a test token anyone mints
(MockPermitERC20, with EIP-2612 permits; `TOKEN_NAME`, `TOKEN_SYMBOL`, `TOKEN_DECIMALS`), on a testnet or a local chain
alone, keyless like DeployOlo. DeployOlo's dry run needs the token's code: make it on a fork where the token's
transaction landed, and send both plans, the token's first, as one (their nonces follow on).

**License.** Every Solidity file under this repository's `src/`, `test/` and `script/` is `SPDX-License-Identifier: MIT`
with the copyright line (README, LICENSE), except `script/olo/Multicall3.sol` (mds1/multicall's, MIT, third party: the
devnet's only, never deployed by this script). The book, the extension and the sentinel this script deploys are the
core's, under the core's own license in `lib/v1-core` (the Business Source License 1.1, its interfaces MIT): its terms
govern a production deployment of them.

## 4. Markets and warming

Listing is permissionless, for the listing fee the owner sets (`setCurrentListingFee(fee)`, wei of the native currency,
0 at deploy; `listingFeeCurrent()` reads it; a listing that sends anything else reverts `BadListingFee`). A market's key
K is fixed at its listing (OLO_INDEXING 1.1): the pair, the significant figures (its spacing), minQuote and the market
id the listing assigns (`marketCount() + 1`, which C carries in its top 4 bytes and every event names). Its fee and its
maker share are its current version's: `setMarketFee` and `setMarketMakerShare` each make the market's next version in
place (the same id and K; `configOf(marketId)` returns the current version's C, K with the share, the fee and the
version in its tag), and another figure count or another minQuote is another market of the same pair. A set of listing
parameters (the pair, the fee, the figures and minQuote) is listed once (`MarketExists` after that, the listing word);
the fee a version moved to is not taken, so a listing at it is another market with another id. Its fee is at least the
floor `pairDefaultsOf(base, quote)` returns first: the pair's own when the owner set one, else the global floor, the one
the book was born with until the owner moves it (`FeeTooLow` below it). List at deploy time (`MARKETS_FILE`,
`MARKETS`), later with the script and `BOOK=<book> EXT=<ext>`, or directly (a fee of 1,200 ppm over a floor of at most
that):

```shell
cast send $BOOK "listMarketQuote(address,address,uint24,uint8,uint96,uint16)" $WETH $USDC 1200 6 1000000 64 \
  --value $(cast call $BOOK "listingFeeCurrent()(uint80)" --rpc-url $RPC_URL) --rpc-url $RPC_URL --private-key …
```

**A run with `BOOK` and `EXT` resumes** (a run that stopped part way, a market someone else listed first, a rerun to
read the ids or to warm a market past the 512 positions its listing warmed): before any transaction it checks `ext()`
is `EXT` and reads what is left, and then does only that:

- each market of the input is found by its listing parameters (its listing word and its K, section 2) or listed; a
  found market is not listed again, whatever the owner changed since (its fee or its share: its current version is the
  book's); with `GLOBAL_MAKER_BPS` its share is brought to the share a listing of its pair gets (its pair's own when the
  owner set one, 0 included, else `GLOBAL_MAKER_BPS`; `setMarketMakerShare` when it differs), so a market listed at its
  pair's share keeps it and a share set apart from that rule is set back. Each such change makes the market's next
  version: its orders resting in the version before stay there (they fill and settle at that version's fee and share,
  and nothing rests there again), and the run reports it. Its current version's positions below `positionsToWarm` that
  were never written (`orderWord` 0) are warmed (`warmPool`, which warms the current version, 512 a call, a call only
  for a chunk with such a position): after a share change the run's or the owner's, every one of them;
- a market to list whose pair, spacing and minQuote a listed market has at another fee (a look-alike: someone else's,
  or one of the run's own after the owner changed its fee and the configuration followed) stops the run before anything
  is sent, since listing would make a second market of them; `ALLOW_LOOKALIKE=true` lists it anyway. A market of the
  pair at another spacing or minQuote is no look-alike, nor is a market this run's configuration finds (a run listing
  one pair at two fees resumes);
- a market to list needs a fee at least the floor it lists under: its pair's own when the owner set one, else the
  global floor as the run leaves it (`GLOBAL_FEE_FLOOR` when given, set before the listings; else the book's), or the
  run stops before sending anything (`FeeTooLow`, section 2);
- the global share, the global floor, the listing fee and the handover only when the book does not show it done; the global floor moves by one `setGlobalFeeFloor`, so by at most 10,000 ppm (a `GLOBAL_FEE_FLOOR`
  further from the book's is refused before anything is sent: move it in several runs or calls); with `ROUTER`, the
  record's router is kept when its runtime code is this build's with this book and `WETH` (the artifact deployed in
  the simulation with them, compared by code hash: both are immutables in the code, so no getter is called), else
  the router of this book's candidate beside the record when it is (a router that landed while the rest of its run did
  not: no second deployment), else a new one is deployed: `book()` and `weth()` can read the same on a router of
  another build whose entries differ, so a router of another build, or code whose getters answer nothing, is never
  kept; with `FACTORIES`, the record's factories (else the candidate's), each when its code and
  its implementation's are this build's of this book: the factory's code holds its implementation's address, and the
  implementation's the factory's and its own, so the run deploys the artifact in the simulation and compares the code
  with those addresses put in place (nothing at the recorded address is called). Without the flags they are carried
  over as recorded, as the router is;
- with `SENTINEL_ADMIN`: a sentinel of the book (`book()` is the book) that owns it is checked, its `admin()`,
  `guardian()` and `delay()` the configured ones, or the run stops naming the op that changes it now (`transferAdmin`,
  `setGuardian`, `setDelay`); one the book proposed (a run that stopped before the accept) is checked the same and
  accepted; otherwise a new one is deployed and handed the book. A sentinel of another book is none of this one. The
  script recognizes a sentinel by these getters, not by its code: a contract the deployer proposed that answers `book()`
  with the book and the configured `admin()`, `guardian()` and `delay()` passes as one, and a rerun accepts it (it
  becomes the book's owner) or reports the handover done. Before such a rerun, check that the owner or proposed owner is
  the OloSentinel a run of yours deployed for this book, its code the core's out-sentinel build (section 6);
- a step only the owner may do (a market's share, the global share, the global floor, the listing fee, the book's
  handover) needs the deployer to be the book's owner (the router has no owner, so it adds no such step), or the run stops
  before sending anything (`a step needs the owner, and the deployer is not BOOK's owner`). On a book its sentinel owns
  each such step is an op of the sentinel's, a delay ahead: the run stops naming the owner calls left as the admin would
  schedule them (`a step needs the owner, and BOOK's owner is its sentinel: the step is an op of the sentinel's now
  (setGlobalMakerShare(7000), setMarketMakerShare(1, 7000))`). Listings and warming are anyone's, so a rerun after the
  new owner or the sentinel took over passes when nothing is left. `BOOK` without `EXT` (or the reverse) and an `EXT`
  that is not the book's are refused; a book and an extension of another build are not (the run compares no code of
  theirs: section 6);
- the ids it prints are the chain's for a market it found (`listed before this run`), with its version, fee and share;
  a market it lists prints the simulation's id (a listing by someone else between the simulation and the inclusion
  shifts it: the receipt's `MarketListed`, or a rerun, which sends nothing once all is in place, has the chain's), and
  nothing is sent by that id: its listing warms up to 512 positions, a rerun the rest (by the id the chain has). The
  JSON reads every market back from the book.

It rewrites the deployment's file (`deployments/<env>/<chainId>.json`, or `DEPLOYMENTS_OUT`) with every market and token
the book holds, and continues that file's record: its `startBlock` (this run's chain head would make an indexer skip the
book's first events), its router and WETH (unless the run deploys a router: then that one, with this run's `WETH`), its
`accounts.deployer` (the book's first owner, not this run's lister) and its `rpcUrl` (unless `PUBLIC_RPC_URL` is given).
The file must be this book's on this chain, or the run stops before sending anything (set `DEPLOYMENTS_OUT` for another
book's record). Without a file (a book deployed elsewhere, a lost file) give `START_BLOCK`, a block at or before the
book's deployment (its creation transaction's block on an explorer, or earlier); the router and the deployer are then
unknown (null). With no record but a candidate (`promote()` not run, or refused), the run continues the candidate. A
router the run carries over without `ROUTER` keeps the code hash it was recorded with: one whose deployment never landed
is never recorded with the empty hash its address has, and `promote()` refuses it until a run with `ROUTER` deploys it.
Without `ROUTER` the run carries over this book's candidate's router when that one landed (code there with the
candidate's recorded hash: an upgrade not promoted yet), else the record's. A record that names a router but no
`routerCodeHash` (a router whose deployment may never have landed, so another contract may be there) stops a run without
`ROUTER` before anything is sent, naming the record's `weth`. Run once with `ROUTER=1` and `WETH` set to that address:
`WETH` defaults to 0, and the expected code is built with it, so a run with `ROUTER=1` alone would find even a router of
this build different (its WETH is in its code) and deploy one that takes no native ETH. That run keeps the router when
its code is this build's with that `WETH`, and deploys this build's otherwise. `WETH=0` only to drop native ETH on
purpose. A dry run reads the same record and writes `<chainId>.dry-run.json`.

**The price grid** (OLO_INDEXING 1.2). Every market prices on
one grid: tick t is P(t) = (100,000 + t % 900,000) x 10^(t / 900,000 - 43) quote wei per base wei, ticks 1 ..
66,599,999, 6 significant figures in each of 74 decades, the same in every market. The display price of a whole token
is P(t) x 10^(baseDecimals - quoteDecimals) (`PriceGrid.tickAt(mantissa, exp10)` gives the tick of
mantissa x 10^exp10 quote wei a base wei). **sigFigs** 6, 5, 4 or 3 keeps the market's makers on every 1st, 10th, 100th
or 1000th tick (`spacing`, in C); takers fill at any tick. Makers rest at tick 3,600,000 (decade 4, P = 1e-34) or above.

**Amounts** are base wei: an order stores `units x 10^q`, units below 2^30, q its own (exact below 2^30 wei, 9 or 10
significant figures above; OLO_INDEXING 1.2). **minQuote** (quote wei, below 2^96): every resting order (a pool order,
a batch sub-order, a takeThenRest's rest) is worth at least minQuote at its tick, `stored x P >= minQuote`, or it
reverts `SizeOutOfRange`; 0 accepts any order of one unit. List a minQuote worth a real order (1 USDC is 1e6): at
minQuote 0 a dust order at the top of the book costs a list builder gas for nothing, and the SDK's Lister warns at 0.

| Id | Pair (decimals) | Figures (spacing) | Fee | minQuote | Example price: tick |
| --- | --- | --- | --- | --- | --- |
| 1 | tA/tB (8/6) | 5 (10) | 2,500 ppm | 5 tB (5e6) | 100,000 tB = P 1,000: 36,900,000 |
| 2 | tA/tC (8/18) | 6 (1) | 2,500 ppm | 5 tC (5e18) | 100,000 tC = P 1e15: 47,700,000 |
| 3 | tD/tC (18/18) | 4 (100) | 3,000 ppm | 5 tC (5e18) | 0.0001 tC = P 1e-4: 30,600,000 |
| 4 | tD/tB (18/6) | 6 (1) | 3,000 ppm | 5 tB (5e6) | 0.0001 tB = P 1e-16: 19,800,000 |

That is a made-up example set (four tokens, ids tA 1, tB 2, tC 3, tD 4 in listing order), 128 positions warmed each, at
25 and 30 bps, over a global floor of 20 bps: a deployment of it gives `GLOBAL_FEE_FLOOR=2000` (a floor above 2,500
refuses tA/tB before anything is sent). `test_the_example_market_set` lists it as a `MARKETS_FILE`, on mocks with the
tokens' decimals, and rests at each example tick a bid worth exactly minQuote (5,000 base wei of tA on its markets,
50,000 tD on the others), and refuses one wei less (stored a unit less, worth less).

**Warming** writes a pool position's word once (about 22.3k gas, anyone may pay) so the first order there rewrites a
nonzero word (about 2.9k) instead of a fresh one (20k). Each version of a market has its own positions, cold until
warmed: a listing warms version 1's first `positionsToWarm`, `setMarketFee` the new version's (its third argument),
`warmPool(marketId, from, n)` the current version's (at most 512 positions a call); a version `setMarketMakerShare`
makes starts cold (the script warms a found market's after its own share change). Makers and the SDK pick warmed or dead
positions first (OLO_INDEXING 6). Batch slots and accounts are each owner's own and are not warmed.

## 5. After the deploy

1. With `NEW_OWNER`: it calls `acceptOwnership()` on the book. Until then the deployer owns it; `transferOwnership(0)`
   withdraws a proposal. With `SENTINEL_ADMIN`: the book's owner is the sentinel. The router has no owner: nothing of
   it is handed over.
2. **The sentinel** (the core's sentinel/IOloSentinel.sol; OLO_INDEXING 4.6). Every owner call of the
   book is an op: the calldata the book receives. The admin calls `schedule([op, ...])` (`Scheduled(key, eta, op)`, the
   op in full), waits the delay, and calls `execute([op, ...])` with the same calldata within 7 days of the eta (after
   that it has expired and never runs); the admin cancels any op, the guardian any but a guardian change
   (`cancel([op, ...])`, each op as scheduled: a cancel naming another op of the key stops nothing, NotScheduled). Each setting (`keyOf(op)`: a market's fee, a market's share, a pair's floor, a pair's share, each
   global setting, the book's ownership, each of the sentinel's own) has one op scheduled at a time, so a market's fee
   and the global floor move at most 1% a delay. A market's fee and share are two keys: schedule and execute them
   together, the share first. The sentinel's own settings are ops too (`setDelay`, 1 to 30 days; `setGuardian`;
   `transferAdmin`, then the new admin's `acceptAdmin`). Watch its `Scheduled` events from its deployment (an op may be
   scheduled before the handover or name a market not listed yet), keep the guardian's signers able to act within the
   delay, and treat a nonzero `book.pendingOwner()` as an alert: once a `transferOwnership` op has run, the proposed
   owner may accept at any later time, and no delay applies after.

   ```shell
   OP=$(cast calldata "setMarketMakerShare(uint256,uint48)" 1 7000)
   cast send $SENTINEL "schedule(bytes[])" "[$OP]" --rpc-url $RPC_URL …     # the admin, through its multisig
   KEY=$(cast call $SENTINEL "keyOf(bytes)(bytes32)" $OP --rpc-url $RPC_URL)
   cast call $SENTINEL "pending(bytes32)(bytes32,uint64)" $KEY --rpc-url $RPC_URL   # its hash and eta
   cast send $SENTINEL "execute(bytes[])" "[$OP]" --rpc-url $RPC_URL …      # from the eta, within 7 days of it
   ```

   A sentinel whose admin and guardian are keys (`SENTINEL_EOA`) protects less: the admin's key alone schedules and
   executes, the guardian cannot cancel its own replacement, and a lost admin key leaves the book's settings as they
   are for good. Two different people or devices hold the two keys, and the guardian's account holds gas on each chain.
   It moves to multisigs with the same sentinel and book, by its own ops: the admin schedules both changes, executes
   them after the delay, and the new admin accepts. `setGuardian` takes effect as it runs, with no accept, so check
   that the multisig has code on this chain, and its owners and threshold, before scheduling it; until `acceptAdmin`
   the old admin stays.

   ```shell
   G=$(cast calldata "setGuardian(address)" $GUARDIAN_MULTISIG)
   A=$(cast calldata "transferAdmin(address)" $ADMIN_MULTISIG)
   cast send $SENTINEL "schedule(bytes[])" "[$G,$A]" --rpc-url $RPC_URL …   # the admin's key
   cast send $SENTINEL "execute(bytes[])" "[$G,$A]" --rpc-url $RPC_URL …    # from the eta, within 7 days of it
   cast send $SENTINEL "acceptAdmin()" --rpc-url $RPC_URL …                 # the new admin, through its multisig
   ```

3. Maker shares and fee floors, the owner's calls (on a book its sentinel owns, its ops; the script sets only the
   global share and the global floor; OLO_INDEXING 1.7). A listing starts at its pair's share when the owner set one (0
   included), else at the global share; it needs a fee at least its pair's floor when set (below the global one too, 0
   included), else the global floor (`FeeTooLow`). The global and pair settings reach later listings only. A market's
   own share and fee change only by its next version: `setMarketMakerShare(marketId, bps)` and
   `setMarketFee(marketId, feePpm, positionsToWarm)` (uint256, uint24, uint64) each rewrite their field of the current
   C and add 1 to the version, in place (`MarketConfigSet`; the same id and K, so an upstream naming the market by K
   places on unchanged). Orders resting in the version before stay there: they fill at its fee and settle at its share,
   and nothing rests there again (a modify or replace there reverts `MarketFrozen`; a cancel, a claim and a take work).
   No change reaches a resting order or a fill already made. The same value is `NoChange`; a value set back is a new
   version; a market has at most 65,535 (`TooManyVersions`); a share and a fee changed together are two versions, the
   share first. `setMarketFee` warms the new version's first `positionsToWarm` positions (no 512 bound: keep it within
   a transaction's gas, about 22.3k a fresh position) and steps the fee by at most 10,000 ppm from the current
   version's: 1,200 ppm goes to 11,200 at most, and a larger change is several. It lists nothing, takes no listing fee
   and meets no floor. Each fee setter moves a fee or a floor by at most 10,000 ppm (1% of the quote), up or down
   (`FeeStepTooLarge`), and a larger change is several calls: a pair's first floor is set within 10,000 ppm of the
   global one, and a pair whose floor is further from the global one than that is stepped toward it before it is
   lifted:

   ```shell
   cast send $BOOK "setGlobalMakerShare(uint24)" 8000 --rpc-url $RPC_URL --private-key …        # later listings
   cast send $BOOK "setPairMakerShare(address,address,uint40,bool)" $WETH $USDC 6000 true …       # false, 0: lift
   cast send $BOOK "setMarketMakerShare(uint256,uint48)" 1 7000 …                                  # a version
   cast send $BOOK "setMarketFee(uint256,uint24,uint64)" 1 1300 64 …                               # another, 64 warm
   cast send $BOOK "setGlobalFeeFloor(uint32)" 100 …                                               # ppm
   cast send $BOOK "setPairFeeFloor(address,address,uint32,bool)" $WBTC $USDT 30 true …          # false, 0: lift
   cast call $BOOK "pairDefaultsOf(address,address)(uint24,uint24,bool,uint16,uint16,bool)" $WETH $USDC --rpc-url $RPC_URL
   ```

   A pair is named by its two addresses in either order (the events name them sorted).
4. Fees: anyone may call `collectFees(token)`, which pays the pot of a quote token to `feeRecipient()`
   (`setFeeRecipient` changes it, the owner's, refusing 0 and the book itself: `BadAddress`); a token no listing
   registered reverts `UnknownToken`. `collectFees(address(0))` pays the book's whole native balance, the listing fees,
   to `feeRecipient()` (logged also at 0): the reason the book is never deployed where the native currency is also a
   token (the requirements at the top), where that balance would hold deposits.
5. Listing fee: `setCurrentListingFee(fee)` (the owner's) sets what every later listing pays (`ListingFeeSet`), at most
   2^80 - 1 wei; `listingFeeCurrent()` reads it.
6. The router: anyone may sweep what its routes kept of their leftovers (and anything sent to it by mistake) to the
   book's `feeRecipient()`: `sweepToFees(token)`, `sweepToFees(address(0))` its native ETH (OLO_ROUTER.md). The fee
   recipient is the book's, changed only by the book's owner (on a sentinel's book, an op announced a delay ahead).

## 6. Verify the wiring

```shell
cast call $BOOK "ext()(address)" --rpc-url $RPC_URL                 # = EXT
cast call $BOOK "owner()(address)" --rpc-url $RPC_URL               # the sentinel, or the deployer / NEW_OWNER
cast call $BOOK "pendingOwner()(address)" --rpc-url $RPC_URL        # 0 (nonzero on a sentinel's book: an alert)
cast call $SENTINEL "book()(address)" --rpc-url $RPC_URL            # = BOOK; admin(), guardian(), delay() as configured
cast call $BOOK "pairDefaultsOf(address,address)(uint24,uint24,bool,uint16,uint16,bool)" $WETH $USDC --rpc-url $RPC_URL
                                                                    # floor, global floor (GLOBAL_FEE_FLOOR), set;
                                                                    # share, global share (GLOBAL_MAKER_BPS), set
cast call $BOOK "listingFeeCurrent()(uint80)" --rpc-url $RPC_URL    # LISTING_FEE, or 0
cast call $BOOK "marketCount()(uint32)" --rpc-url $RPC_URL
cast call $BOOK "configOf(uint32)(uint256)" 1 --rpc-url $RPC_URL    # = markets[0].config in the JSON (current version)
cast call $BOOK "makerShareOf(uint256)(uint16,bool,bool)" $C --rpc-url $RPC_URL   # share, listed, current
cast call $BOOK "orderWord(uint256,uint32)(uint256)" $C 0 --rpc-url $RPC_URL   # 2^94: warmed (in that version)
cast call $ROUTER "book()(address)" --rpc-url $RPC_URL               # = BOOK; weth() = WETH (no owner())
cast call $BROKER_FACTORY "book()(address)" --rpc-url $RPC_URL       # = BOOK; implementation(): its Broker,
cast call $FLIP_FACTORY "book()(address)" --rpc-url $RPC_URL         #   whose book() = BOOK (the same for the Flip's)
```

The extension has no immutables, so `cast code $EXT` equals the artifact's `deployedBytecode`; the book's, the
sentinel's, the router's and the factories' code differ from their artifacts only in their
immutables (the book's: `ext`; the sentinel's: `book`; a factory's: `book` and `implementation`;
an implementation's: `book`, `factory` and its own address), at the offsets each artifact's
`deployedBytecode.immutableReferences` lists. Compare them before a rerun with `BOOK` and `EXT`, and before trusting a
sentinel a rerun found or accepted: the script checks the router's and the factories' code (section
4) but only the book's and the extension's wiring and the sentinel's getters.
`test/DeployOlo.t.sol` runs the script and checks all of this and the JSON.

## 7. The deployments JSON

`deployments/<env>/<chainId>.json` (the environment `DEPLOY_ENV` names, section 2; `deployments/<chainId>.json` on a
local chain): chainId, rpcUrl (`PUBLIC_RPC_URL`, or null), the contract addresses (null when absent; `sentinel` the
book's owner when it is a sentinel of the book), startBlock (the chain head when the deploying run started, kept by
later `BOOK` runs: a lower bound of the deployment block, where an indexer starts), endBlock (the head of the last run;
both in the chain's own blocks, its node's `eth_blockNumber` on a fork, which a Nitro chain's `block.number` is not),
every token and market the book holds (a market's `marketId`, its current version's C as `config`, whose top 4 bytes
are the id, its key K as `key`, and C's fields: version, base, quote, feePpm (the current version's), makerBps,
spacing, sigFigs and minQuote as a decimal string; `listedFeePpm`, the fee it was listed at, for the markets the run
configures and any whose fee is its listing's, else null; a token's symbol or decimals null when it gives none),
`listingFee` (`listingFeeCurrent()`, a decimal string), `accounts` (deployer, feeRecipient, pendingOwner), `uncross`
with `uncrossCodeHash`, and `ftm` (the BrokerFactory and the FlipStrategyFactory with their code hashes, null with
neither; the devnet's file has more there). No keys: no private key, and no RPC URL but `PUBLIC_RPC_URL`. The file of
a real chain is the deployment's record, to keep; a local chain's files are throwaway. The global fee floor is not in
the JSON: the book logs it at its birth (GlobalFeeFloorSet) and `pairDefaultsOf` reads it.

The scripts and tests read and write `deployments/` through `fs_permissions` (foundry.toml), and make it when it is
missing; a `MARKETS_FILE` for the deploy script goes there too.

| File | Written by |
| --- | --- |
| `<env>/<chainId>.json` | `script/DeployOlo.s.sol` broadcasting to a chain with `DEPLOY_ENV` (`DEPLOYMENTS_OUT` overrides the path, within that environment's directory), once `promote()` took its candidate |
| `<env>/<chainId>.pending.json` | `script/DeployOlo.s.sol` broadcasting, or its keyless dry run (`DEPLOYER`) whose plan a wallet sends: the candidate `promote()` checks against the chain and moves over `<env>/<chainId>.json` |
| `<env>/<chainId>.dry-run.json` | `script/DeployOlo.s.sol` without `--broadcast`, with a key |
| `31337.json`, `<chainId>.local.json` | `script/DeployOlo.s.sol` on a local chain, which takes no `DEPLOY_ENV` |
| `devnet.json` | `script/devnet.sh` (`script/OloDevnet.s.sol`), the local anvil devnet; `--out PATH` (or `DEVNET_OUT`) writes it elsewhere |
| `devnet-<port>-<pid>.local.json` | a running devnet's work file, moved to its output when the run ends |
| `test-*.json` | `test/DeployOlo.t.sol` and `test/OloDevnet.t.sol`, removed by the test |

The format:

```json
{
  "chainId": 31337,
  "rpcUrl": "http://127.0.0.1:8545 or null",
  "book": "0x…", "ext": "0x…", "sentinel": "0x… or null", "router": "0x… or null",
  "routerCodeHash": "0x… or null", "weth": "0x… or null",
  "multicall3": "0xcA11bde05977b3631167028862bE2a173976CA11 or null",
  "startBlock": 1, "endBlock": 248, "listingFee": "10000000000000000",
  "tokens": [{ "symbol": "WETH", "address": "0x…", "decimals": 18, "tokenId": 1 }],
  "markets": [{ "marketId": 1, "config": "0x00000001<56 hex>", "key": "0x00000001<56 hex>", "version": 2,
                "base": "0x…", "quote": "0x…", "feePpm": 400, "listedFeePpm": 300, "makerBps": 8000, "spacing": 1,
                "sigFigs": 6, "minQuote": "1000000" }],
  "accounts": { "deployer": "0x…", "makers": ["0x…"], "takers": ["0x…"], "owner": "0x…", "admin": "0x…" },
  "privateKeys": { "deployer": "0x…", "makers": ["0x…"], "takers": ["0x…"], "owner": "0x…", "admin": "0x…" },
  "scenario": { "random": 300, "seed": 1, "highIds": false, "sentinel": "0x…" },
  "versions": [["0x00000001<56 hex>", "0x00000001<56 hex>"]],
  "uncross": "0x… or null", "uncrossCodeHash": "0x… or null",
  "ftm": {
    "brokerFactory": "0x…", "brokerFactoryCodeHash": "0x…", "flipStrategyFactory": "0x…",
    "flipStrategyFactoryCodeHash": "0x…",
    "flips": 7, "flipSwaps": 7,
    "clones": [
      { "owner": "0x…", "clone": "0x…", "strategy": "0x…", "marketId": 7, "config": "0x00000007<56 hex>",
        "paused": false,
        "policy": { "enabled": true, "minEligibleFilled": "0" }, "nextPairId": 8, "pending": [0, 1, 2, 3, 4],
        "pairs": [
          { "id": 0, "live": true, "version": 1, "bidPos": 7000, "askPos": 7001, "bidTick": 36548000, "askTick": 36551000,
            "bid": { "open": "10046296", "filled": "0" }, "ask": { "open": "5000000", "filled": "5000000" },
            "flip": { "bidPos": 7000, "bidOpen": "15069444", "askPos": 7001, "askOpen": "5000000" } },
          { "id": 6, "live": false, "version": null, "bidPos": 0, "askPos": 0, "bidTick": 0, "askTick": 0,
            "bid": { "open": "0", "filled": "0" }, "ask": { "open": "0", "filled": "0" }, "flip": null }
        ] }
    ]
  }
}
```

- `book` is OloBook, `ext` its OloBookExt (the book's `ext()`), `sentinel` the book's owner when it is an OloSentinel of
  the book (a contract whose `book()` is it: every owner call an op of its, a delay ahead; null for any other owner),
  `router` the OloRouter (deployed with `(book, weth)`; it has no owner), `weth` the router's
  wrapped native token, `multicall3` the canonical Multicall3 when the chain has code there. Absent contracts are
  `null`.
- `rpcUrl`: an endpoint without a key, since the file of a real chain is a record to share: a deployment's `PUBLIC_RPC_URL`
  (null without it; the RPC URL the script ran against is never recorded), the devnet's own node.
- `tokens`: every token the book has registered, by token id (OLO_INDEXING 1.3: only listings register tokens, so they
  are read from the markets; ids up to 2^32 - 1, not necessarily from 1), with
  `symbol()` and `decimals()`, each null when the token gives none: the call fails or returns something else (a symbol
  neither an ABI string nor a bytes32, which is read up to its first zero byte; decimals of fewer than 32 bytes or above
  255). Listings are permissionless, so any token anyone listed is here.
- `markets`: every listed market at its current version: its `marketId` (uint32, from 1 in listing order: the id the
  events carry, in topic 1 or, with the version, in the market key `marketId << 16 | version`), `config` (C as
  `configOf(marketId)` returns it, the current version's, 32 bytes of hex: its top 4 bytes are `marketId`), `key` (K:
  C without bits 174-223, what `place` and a takeThenRest's rest take, the same for the market's whole life) and C's
  fields at its layout (OLO_INDEXING 1.1, the core's src/types/Market.sol): base and quote (the addresses of baseId,
  bits 0-31, and quoteId, 32-63), spacing 64-73 (1, 10, 100 or 1000: the maker tick spacing) with `sigFigs` beside it
  (6, 5, 4 or 3: 6 - log10(spacing)), `minQuote` 74-169 (the least a resting order is worth at its tick, quote wei, as
  a decimal string: up to 2^96 - 1), `makerBps` 174-187 and `feePpm` 188-207 (the current version's share and fee: the
  versions before keep their own, from the book's logs, OLO_INDEXING 5.7), `version` 208-223 (1 at the listing, one
  more at each `setMarketFee` or `setMarketMakerShare`); bits 170-173 are zero and 224-255 the id. `listedFeePpm` is the
  fee the market was listed at (its listing parameters', which its listing word holds the id of: OLO_INDEXING 2), what a
  `MARKETS_FILE` names it by: the deploy script writes it for the markets it configures and for any whose current fee
  is it, null otherwise (a fee changed since, on a market the run does not configure). Every market prices on the one
  grid (OLO_INDEXING 1.2: P(t) quote wei per base wei, ticks 1 .. 66,599,999, makers from 3,600,000). Both lists are
  read from the book when the file is written, so a file rewritten later lists what the book holds then.
- `listingFee`: `listingFeeCurrent()` when the file was written, wei of the native currency a listing pays, as a
  decimal string (a uint80).
- `startBlock`: index from here. For `devnet.json` the block of the devnet's first transaction (the book is deployed
  in the next); for `<chainId>.json` the chain head when the deploying script ran, a lower bound of the deployment
  block (the transactions land after it), which a later run with `BOOK` and `EXT` keeps (or `START_BLOCK`, at or before
  the deployment, when there was no file). `endBlock`: the devnet's last block; for a deployment the chain head of the
  script's last run.
- `accounts.deployer` is the deployer (the book's first owner); null when a run with `BOOK` and `EXT`
  had no record of it. A deployment file has `deployer`, `feeRecipient` and `pendingOwner` (both read from the book;
  `pendingOwner` null unless `NEW_OWNER` proposed one, and null once a sentinel owns the book: nonzero then is an
  alert) and no `privateKeys`. A run with `BOOK` and `EXT` keeps the
  record's `deployer`, `router` and `weth` (with `ROUTER`, the record's router when it serves the book and the run's
  `WETH` with this build's runtime code, else a router it deploys, with its own `WETH`). `routerCodeHash` is the
  runtime code hash the router is recorded with (`extcodehash` of this build's router; a run that carries the router
  over keeps the recorded hash), null with no router: which build, and so which ABI, it is. A record with a router
  and no `routerCodeHash` needs a run with `ROUTER=1` and `WETH` set to the record's
  `weth` before anything else (section 4). A live run
  writes `<chainId>.pending.json`, the record as its simulation saw it, and leaves `<chainId>.json` alone;
  `promote()` (section 3) moves it over the record once the chain shows it: every address with
  code, the router's code hash, the listing fee, the pending owner and the fee recipient, every token at its id, and
  every market's C, base and quote as recorded.
- `uncross` (a deployment's file): the OloFlashUncross of the book (`OloFlashUncross(book)`, no owner), carried over
  from the record as recorded (no run deploys one); `uncrossCodeHash` its recorded runtime code hash (`promote()`
  requires that hash on chain); both null with none. The devnet's file has neither member.
- `ftm` in a deployment's file: `brokerFactory` and `flipStrategyFactory`, the book's BrokerFactory and
  FlipStrategyFactory (no owner; each made its implementation, a Broker and a FlipStrategy, in its constructor:
  `implementation()`), deployed by a run with `FACTORIES` or carried over, each with its `...CodeHash` (a run with
  `FACTORIES` keeps the record's only when it and its implementation are this build's with this book, up to their
  addresses: a factory's code holds its implementation's; `promote()` requires that hash on chain); null with
  neither. The devnet's `ftm` (below) has the factories, without the hashes, and its FTM scenario.
- The devnet's file only: `accounts.makers` (4) and `accounts.takers` (3), `accounts.owner` (the book's owner
  after the scenario's handover, and the sentinel's first admin), `accounts.admin` (the fee recipient
  after the change, and the sentinel's admin after its change), and `privateKeys` for all of them: anvil's well-known
  test keys (mnemonic `test test test test test test test test test test test junk`), never real ones; `scenario`
  (`random`, `seed`: the `--random` and `--seed` it ran with; `highIds`: whether it ran with `--high-ids`, the tokens'
  ids then 2^32 - 5 .. 2^32 - 1; `sentinel`: the OloSentinel of the scenario's round trip, which handed the book back
  to `accounts.owner`, so the top-level `sentinel` is null; its admin, guardian and delay are its own views); `versions`
  (every version's C of every market, read from the book's MarketListed and MarketConfigSet logs: `versions[i]` is
  market i + 1's, version 1 first, so its last is the market's `config` and its length the market's `version`).
- `ftm` (the devnet's file only; Flip to Make, BROKER_HOSTING.md "FlipStrategy" and OLO_ROUTER.md "Flips"):
  `brokerFactory` and `flipStrategyFactory`, the BrokerFactory and FlipStrategyFactory of the book (this repo's
  shipping build, `out-broker/`), deployed by the deploy phase, so present from the first phase on; `flips` (number: the
  flips the FTM phase made, each a `Flipped` log of the clone's strategy) and `flipSwaps` (number: its router swaps
  with a FLIPS hop, the ones whose flip found nothing or failed among them), both 0 before that phase; `clones`, one
  object per FTM clone (empty before the FTM phase; the devnet makes one): `owner` (the clone's and the strategy's
  owner: maker 4, `accounts.makers[3]`, whose key is `privateKeys.makers[3]`), `clone` (its Broker clone: the maker
  of its legs' orders in the book's logs, and the book account that holds their escrow and what their claims and flips
  settle), `strategy` (its FlipStrategy, seated on the clone with place, amend, cancel and claim, every market, ten
  years), `marketId` (number) and `config` (the C, 32 bytes of hex, of the market's current version when the file is
  written: where new pairs and every flip rest), `paused` (the clone's `paused()`), `policy` (the strategy's
  `policy()`: `enabled` boolean, `minEligibleFilled` a decimal string of base wei), `nextPairId` (number: the
  strategy's `nextPairId()`, so its pairs are ids 0 to `nextPairId` - 1), `pending` (numbers: the ids of the pairs a
  taker's FLIPS hop or anyone's `flip` would flip now, a pair of an older version named by its version's tag) and
  `pairs`, one per id: `id`, `live` (boolean: hosted and not cancelled), `version` (number: the version of the market
  the pair lives in, the latest whose `pairOf` says it is live; an older one than `config`'s after the phase's fee
  change, or a later `--random` one, until a flip moves it; null when not live), `bidPos`, `askPos`, `bidTick` and
  `askTick` (numbers: `pairOf` of that version's C, the legs' positions and ticks; all zero for a pair cancelled), `bid`
  and `ask` (each leg as the book holds it in that version: `open` and `filled`, base wei, decimal strings, of the
  clone's order at the leg's position on the leg's side at its tick; both zero when the leg holds nothing) and `flip`
  (what a flip of the pair would leave in the current version, tried on a snapshot of the chain when the file is written
  with 15 probes: the legs' `bidPos` and `askPos` (numbers) and their `bidOpen` and `askOpen` (decimal strings); null
  when there is nothing to flip or the flip would revert). Every field is read from the chain when the file is written
  (`finish` rewrites it).

Consumers ignore keys they do not know.

## 8. The devnet

```shell
script/devnet.sh [--random N] [--seed S] [--high-ids] [--port 8545] [--out PATH] [--exit] [--forge]
```

It starts anvil (chain 31337, or uses `RPC_URL`), writes Multicall3's code to its canonical address
`0xcA11bde05977b3631167028862bE2a173976CA11` (`anvil_setCode`), runs `script/build.sh` when the book's, the extension's,
the sentinel's, the default router's or the Broker's and FlipStrategy's factories' artifact is missing (a stale one
stops the deploy phase with the build command), and runs `script/OloDevnet.s.sol` in phases: `deploy()` (the contracts
but the router, which `scenario()` deploys right after WETH's first listing: it keeps WETH's registry id), `scenario()`,
`sentinelRun()`, `sentinelEnd()`, `ftm()` (Flip to Make), `random(N, S)` with `--random`, and `finish(endBlock, N, S)`.
Between `scenario()` and `sentinelRun()` it moves anvil's clock a day and a minute (`evm_increaseTime`, then
`evm_mine`), and between `sentinelRun()` and `sentinelEnd()` seven days and an hour: the sentinel's ops wait their delay
and one outlives its grace. The devnet's chain time ends about 8 days past the wall clock: a consumer's deadlines come
from the chain's time, never the wall clock's. With `--high-ids` it stores the book's and the extension's token count
(storage slot 3, `anvil_setStorageAt`) as 2^32 - 6 between the first two phases, so the five tokens take the registry's
last five ids, 2^32 - 5 .. 2^32 - 1 (every C, account key and DEPOSIT/WITHDRAW op uses all 32 bits; a sixth token is
TokenRegistryFull); the JSON's `scenario.highIds` says so. It writes the devnet JSON to `--out` (or `DEVNET_OUT`;
default `deployments/devnet.json`) once, at the end, and leaves anvil running (pid printed) unless `--exit`. A run takes
about 20 s with `--random 200` and its checks (the first run builds the scripts, a minute or two more). `RPC_URL` must
take anvil's `evm_increaseTime` and `evm_mine`.

Each phase is simulated by `forge script --isolate` (every call a transaction of its own, so gas matches the chain)
and its transactions are then sent in order by `script/olo/send.mjs` (`eth_sendTransaction` from impersonated
senders, each receipt and every expected contract address checked): `forge script --broadcast` polls each receipt,
about 0.3 s a transaction on anvil. `--forge` sends with `forge script --broadcast --slow` instead (any node). On a
fresh anvil the same `--random` and `--seed` give the same transactions and state; block timestamps follow the wall
clock and the two moves.

**Several devnets at once.** Each run picks its own port and keeps its own files: the phases' work file
(`deployments/devnet-<port>-<pid>.local.json`, git-ignored, moved to the output at the end), its logs and its forge
broadcast directory (`cache-scripts/devnet/<port>-<pid>/`); the shared script build is taken under a lock. A consumer
that runs its own devnet passes its own port and `--out` (for example `--port 18645 --out /tmp/my-devnet.json`), so no
two consumers write the same file.

What it deploys: OloBookExt and OloBook (the core's shipping bytecode, `lib/v1-core/out-hirun/`; the book born
with a global fee floor of 50 ppm, logged by its constructor, GlobalFeeFloorSet after FeeRecipientSet), the router
from `ROUTER_ARTIFACT` (a `.json` artifact of a shipping build, as for the deploy script: devnet.sh's default is
`out-hirun/OloRouter.sol/OloRouter.json`; `ROUTER_ARTIFACT=none` leaves the router out; it has no owner), the
sentinel at the scenario's end (`lib/v1-core/out-sentinel/`, checked in the deploy phase with the others),
the BrokerFactory and FlipStrategyFactory of the book (this repo's broker build, `out-broker/`, deployed last, by the
deployer; the JSON's `ftm`), and mock tokens: WETH (WETH9-like, `script/olo/MockWETH.sol`, 18 decimals, id 1), USDC (6, id 2; with EIP-2612 permit,
`script/olo/MockPermitERC20.sol`), WBTC (8, id 3), USDT (6, id 4) and BIG (24, id 5) (the core's
`test/utils/MockERC20.sol`; with `--high-ids` the ids 2^32 - 5 .. 2^32 - 1 in that order). Markets, each at its
versions (OLO_INDEXING 1.1: version 1 the listing's, each `setMarketFee` or `setMarketMakerShare` the next):

| Id | Market | Figures (spacing) | minQuote | Versions: share, fee (ppm) and warmed positions |
| --- | --- | --- | --- | --- |
| 1 | WETH/USDC | 6 (1) | 1 USDC (1e6) | 1: 0 (global, as deployed), 300, 0-63; 2: 7,000, 64-127 (warmPool); 3: 6,500 |
| 2 | WBTC/USDC | 6 (1) | 1 USDC | 1: 0 (global), 500, 0-31; 2: 5,000; 3: 600, 0-607; 4: 500, 0-7; 5: 3,000; 6: 510, 0-3 |
| 3 | USDT/USDC | 6 (1) | 1 wei | 1: 0 (global), 50 (the birth floor), 0-31; 2: 8,000 |
| 4 | WETH/USDC | 5 (10) | 10 USDC | 1: 9,000 (global), 1,000, 0-63 (warmPool) |
| 5 | BIG/USDC | 6 (1) | 0 | 1: 9,000 (global), 50, 0-31; 2: 7,500 |
| 6 | WETH/USDC | 4 (100) | 1 USDC | 1: 6,000 (its pair's), 300, 0-15 |
| 7 | WBTC/USDC | 3 (1000) | 1 USDC | 1: 0 (its pair's, set), 500, 0-15 |
| 8 | WBTC/USDT | 6 (1) | 1 USDT | 1: 8,000 (global), 30 (its pair's floor), 0-15 |
| 9 | WETH/USDT | 6 (1) | 1 USDT | 1: 3,000 (its pair's), 0 (its pair's floor of 0), 0-15 |
| 10 | WBTC/USDC | 6 (1) | 1 USDC | 1: 8,000 (global), 600 (the fee market 2 moved to: a taker's listing), 0-15 |

The global share is 0 for markets 1-3, 9,000 from market 4 on and 8,000 after the handover; the WETH/USDC pair's share
of 6,000 stays set, the WBTC/USDC pair's 0 and the WETH/USDT pair's 3,000 are lifted later. Markets 6 to 10 are listed
after `setCurrentListingFee(0.01 ether)` and pay it (6, 8, 9 and 10 by taker 7: anyone lists); the JSON's `listingFee`
is 10000000000000000, and the book holds the three last listings' fees (`collectFees(address(0))` took 6's and 7's).
Market 2's fee changed to 600 (its version 3, 600 positions warmed: no 512 bound), its orders resting on in version 2;
WBTC/USDC at 600 was then free to list (market 10) while 500 stays market 2's (MarketExists); its fee set back to 500 is
version 4, and the sentinel's share and fee ops are versions 5 and 6. Markets 1-7 meet the floor the book was born with,
3 and 5 at it (a listing at 49 ppm is refused, `FeeTooLow`, before any setter); the scenario moves the global floor to
100 and back to 0, the sentinel's ops to 20 and back to 0 (and WBTC/USDC's pair floor to 40 and lifted), and the
devnet leaves no fee floor in force. Prices (P quote wei per base wei, its tick): WETH at $2,500 P = 2.5e-9, tick
26,250,000 on markets 1, 4 and 6; WBTC at $65,000 P = 650, tick 36,550,000 on markets 2, 7 and 10; USDT at 1.0 P = 1,
tick 34,200,000 (the bottom of decade 38: a take filling on both sides of it fills in two decades); BIG at $0.001 P =
1e-21, tick 15,300,000 (orders of 1,000 BIG are 1e27 wei: q 18 and up); all of them on every spacing; WBTC and WETH in
USDT on markets 8 and 9 at the same ticks. Shares and fees are as the scenario leaves them (`--random` makes further
versions). Accounts (anvil's test keys, all in the JSON): 0 deployer (the book's first owner, the
first fee recipient, the sentinel's first guardian), 1-4 makers, 5-7 takers (7 the sentinel's guardian after its
change), 8 the owner after the handover (of the book; the sentinel's first admin), 9 the admin (the
fee recipient after the change; the sentinel's admin after its change). Every maker and taker holds 10M USDC, 10M USDT,
100 WBTC, 1,000 WETH (wrapped from ETH) and 1e10 BIG, half of each deposited in its book account, and has approved the
book for every token; takers 5 and 7 have approved the router. The scenario uses positions below 64 (and a few at 200
and above, 300 to 314 on market 2) and batch slots below 100 (and 200, 300 and 301); the random phase uses positions
64-191 of every market's versions and batch slots 100-102 of markets 2, 3, 5, 6 and 7, maker ticks on each market's
spacing, and the FTM phase positions 7000-7030 of market 7: a consumer's own trades on the devnet are safest
elsewhere.

The scenario emits every event of OLO_INDEXING 4.2 through every call path of 4.3, every entry naming its market by its
key K and the version it fills or settles by the tag its params carry (a place under K returns the order id, the
version's tag over the position): places (probing, wallet- and auto-funded, warmed, dead and never-written positions),
takes with kind 0 and kind 1 segments both ways in account and wallet mode, in base and quote mode, fill-or-kill
strict and with a tolerance, a stale entry that fills nothing (no Take), partial fills, a take filling in two decades,
orders of q 0 beside orders of q 1 to 19 and an absorber (a q 0 order after a q 1 one takes the residual), takeThenRest
(resting after fills by account and by wallet, resting with nothing filled, filling in full, a remainder below minQuote
that does not rest), claims, cancels and modifies in every settle mode with no fills, with fills and of fully filled
orders (a filled bid's modify among them), multicall streams over two markets with every op (PLACE in both markets, a
probing PLACE logged where it landed, one with probe bits on a free position, a PLACE whose amount stores fewer wei,
CANCEL, CLAIM and MODIFY with fills, a MODIFY of a fully filled order, DEPOSIT, WITHDRAW; header words a market's K and
a version's C), batch slots through every `manageBatchSubs` operation with one to four orders (amounts 0-3 two to an
amount word) and every take path, each checked on the slot words: posts into never-written slots (asks, bids from the
wallet) and into a used one (auto-funded), a take of several sub-orders and two slots in one segment with a partial
fill, a sub-order filled again, a modify of a sub-order with fills, of an empty index and leaving one unnamed, one worse
and one better and a take naming them (the worse skipped alone, the better filled at its tick), a slot on the taker's
own side (skipped whole), claims (fully filled sub-orders emptied, their bases left over; a part filled one kept, to
the wallet), an emptied index rested again at its left-over base (the settlement word unchanged), cancels of some and of
all, replaces with fills, flipping the side and into a never-written slot, fill-or-kill over a slot, takeThenRest with
entry ticks past its limit (the limit bounds only the rest), slots of mixed q, a take mixing pool and slot segments; on
the 5-, 4- and 3-figure markets places, a take over an entry bound off the spacing, a modify, a takeThenRest resting at
a maker tick, a stream's PLACE and MODIFY, a slot of asks, its take, a modify of every sub-order two spacings up and a
cancel; listings with and without warming and paying the listing fee, at each level of maker share (the deployed global
0, a global share, a pair's share named quote first, a pair's share of 0: MarketListed's C carries it), the fee set, a
public warmPool, share changes (a market's, each its next version; the global, a pair's set and lifted), a modify
keeping its order at share 0 by a maker whose quote account is empty (pool, stream and batch: the fills paid, no escrow
moved, the account left empty; without fills each is `NoChange`; the three orders then rest on in their market's version
1), fee floors (the floor the book was born with, a listing below it refused; the global one moved to 100; a listing
below it refused with `FeeTooLow` before `base == quote` and before a token's code; a pair's floor under it named quote
first and a listing there; a pair's floor of 0 and a listing at 0 ppm; lifted, and 0 refused again; the setters' own
refusals, a market's own share and fee `NoChange`), each fee setter's step in the book's order (`FeeStepTooLarge` after
`NotOwner` and its `BadMarketConfig` cases: the global floor 10,001 up refused and 10,000 allowed; a pair's first floor
10,001 from the global one refused; WBTC/USDT's floor moved 10,000 up, then to 10,101, its lift refused until a step
back to 10,100 makes it 10,000; `setMarketFee` 10,001 up refused and 10,000 allowed), the last version on a snapshot
(WETH/USDC's registry word, slot 10 + id, stored at version 65,534: a fee change makes 65,535; stored at 65,535,
`TooManyVersions` for a fee or a share change, after `NoChange` and `FeeStepTooLarge`), WBTC/USDC's versions (a fee
change listing nothing and taking no value, its 600 positions warmed; `makerShareOf` of K the current share, of the
version before (0, true, false); a taker's listing at the moved-to fee, a market of its own, while the listing's fee is
`MarketExists`; the fee set back, the next version again) and what an older version allows (OLO_INDEXING 1.1: takes of
its pool orders and sub-orders at its own fee, a router hop naming its C, takeThenRest under its C filling all and under
K with its tag, its fills there and its rest in the current version, cancel and claim by its tag, batch claim and
cancel, a stream's CLAIM and CANCEL under its C, the move: one stream cancelling under its C and placing under K, a
position number and a slot number live in it taken again in the current version, two live orders and two slots, and
warmPool, the current version's) and refuses (in the book's order: a place, a rest or a post naming its market by a C,
older or current, `UnknownMarket` after the tick and the size; a modify, a modify keeping its order, one naming no
version and one of an empty position, a batch replace and a batch modify of a live slot, a stream's PLACE (its CANCEL
before reverted too) and MODIFY under its C, `MarketFrozen`; a batch modify of an empty slot `NoOrder` first; a CANCEL
of its order under K `NoOrder`; a tag no version has, `NoOrder` for a cancel, `FokNotFilled` for a fill-or-kill take),
fee collection (a pot with fees, an empty pot, the native listing fees and then none), a fee recipient change,
withdraw, withdrawTo another wallet and a withdrawal of 0, the extension called directly (its own owner zero, so its
admin entries revert, the book's owner's `setCurrentListingFee` on it `NotOwner`, and its own listing fee stays 0, a
listing on it sending a wei `BadListingFee`, both tried and never sent; its own listing of WETH/USDC as market 1,
sending no value, so its MarketListed carries market 1's very C at version 1 and its id, a warmPool, a collectFees of a
token and of the native currency, all logged from its own address: indexers take the book's logs only), what the book
refuses (each tried as its sender on the devnet's state and never sent: a withdrawal to the book or
to 0, and to the book of a token no listing registered, `BadAddress` first; a fee recipient of the book or of 0,
`BadAddress`; a balance read of an id of 2^32 or more, `UnknownToken` (an id below that no listing registered reads 0);
with `--high-ids` a sixth token, `TokenRegistryFull`; a sell of 1 base wei into a bid at P 1 on USDT/USDC, quote 1 and
fee 1, `SellBelowFee`, where 2 wei receive a wei), and the handover (a proposal, withdrawn, another, accepted).

Last, the sentinel round trip (OLO_INDEXING 4.6; the core's sentinel/): an OloSentinel (admin account 8, guardian
account 0, a delay of one day) takes the book (`transferOwnership(sentinel)`, then anyone's `acceptBookOwnership`,
refused before the proposal), the owner's own calls are refused (`NotOwner`), and ten ops are scheduled: WBTC/USDC's
share then its fee, WBTC/USDC's fee floor, the global floor, the sentinel's delay (two days), guardian (account 7) and
admin (account 9), the listing fee (cancelled by the guardian), a fee step past 10,000 on WETH/USDT and the global
share (left to expire). The sentinel's refusals are tried on snapshots in its order: `NotAdmin`, `UnknownOp` (a call no
owner op is, an op of fewer than 4 bytes), `MalformedOp` (a value past its type, a byte past its words), `KeyPending`,
`NotReady`, `NotScheduled`, `NotCanceller` (neither admin nor guardian; the guardian on a guardian change), `NotSelf`,
`NotPendingAdmin`. A day later (`sentinelRun()`): the share and the fee run in one execute (two versions of one market
in one transaction, the book's logs before the sentinel's `Executed`), the floors in a second; the fee step's execute is
refused with the book's `FeeStepTooLarge` and the admin cancels it; an op run is `NotScheduled`; a listing under the
pair's new floor is `FeeTooLow`; the sentinel's settings change by their ops; the former guardian is `NotCanceller`;
the new admin accepts (`acceptAdmin`) and schedules the way back with the new delay. Past the first ops' grace
(`sentinelEnd()`): the global share's op is `Expired` (its cancel `NotScheduled`), its key is scheduled again and the
new guardian cancels it; the way back runs (WBTC/USDC's floor lifted, the global floor 0, the book proposed to account
8) and account 8 accepts. The devnet ends owned by account 8, with no fee floor in force and no op pending; the
sentinel keeps its admin (9), guardian (7) and delay (two days).

With a router, swaps built as the SDK builds them (OLO_ROUTER.md), each from a simulation of its takes on the devnet and
each required to execute as simulated (what the sender is charged, what the recipient receives and what the router keeps
per token, to the wei; no router log, the router's wallet and native ETH untouched): exact in selling an inexact base
amount (the executable part paid, the residual never pulled), exact out buying an exact base amount (the next
executable amount, all of it delivered to another recipient), exact in spending quote in quote mode (the tolerance the
ask's stop bound, only what it pays charged), exact out receiving an exact quote amount (a quote-mode sell of the widest
budget that sells as the smallest sufficient one does), two hops USDT -> USDC -> WETH exact in (the second hop auto, the
USDC it leaves kept) and exact out (the first padded: the pad given back to the sender, only the rounding dust kept), an
absorber list (exact out to the wei), native ETH in (exact in, and exact out with the unused ETH given back) and out
(unwrapped to another address), a permit, then sweeps by a trader, each to the fee recipient (the router's WETH
account, a mis-sent WBTC from the wallet, the USDC routes kept, native ETH the router does not hold), and
a swap naming an older version's C (WBTC/USDC's, filling there).

`ftm()`, after the way back (BROKER_HOSTING.md "FlipStrategy", OLO_ROUTER.md "Flips"): account 4 makes a Broker clone
and its FlipStrategy in one `createWith` (the strategy seated with place, amend, cancel and claim, every market, ten
years; its policy enabled), approves the clone for exactly what it deposits and funds the clone's book account with
`depositToBook` (2 WBTC and 40,000 USDC: the book's DEPOSIT, the owner's tokens pulled by the clone's callback), and
hosts eight flip pairs on market 7 (WBTC/USDC at 3 figures, tick B = 36,550,000 at $65,000) in one `hostPairs` from
that account, pair i's bid leg at position 7000 + 10 i and its ask leg one after: P0 two-sided (a bid at B - 2000 and an
ask at B + 1000, 0.1 WBTC each), P1-P4 asks with their bid legs reserved (B + 2000 over B - 1000, B + 3000 over B), P5 a
bid with its ask leg reserved, P6 and P7 two-sided. Then, takers buying from the book and swapping through the router
(one-hop `swapRoute`s with a FLIPS hop, each checked to the wei against the same flips done by hand and the take
simulated, with the router swaps' balance checks): P0's ask bought whole and a FLIPS sell flips the pair (the ask's
proceeds, all of them, compounded into the bid leg resting at 7000) and sells 0.1 into the bid leg; a FLIPS buy flips
that sale back (its base, all of it, rests the empty ask leg at 7001 again) and buys half of it; P1's ask half bought, a
taker's bid in its reserved bid position 7010, so the flip rests the bid leg past it (7012, after the ask leg) and the
router writes 7012 into the list's entry; P2's ask two thirds bought, two FLIPS sells built from that one state, the
first flipping the pair and selling into the bid leg, the second's flip moving the first's sale into the ask leg (a
rest on the side a sell does not take: its entry stays) and its take selling into what is left of the bid leg; P3's ask
bought whole, the clone paused, a FLIPS sell whose flip reverts and is skipped, its take falling through to maker 1's
bid in 7090 (B - 4000) after the empty leg's entry, the clone resumed; P5's bid sold into whole and flipped by a direct
`flip` from account 10 (no role, funded with 1 ETH by the deployer for its gas), no router. P6's ask a quarter bought
and the pair cancelled, both legs together (`cancelPairs`, settled into the clone's account); P7 amended, both legs moved
1000 further out (`amendPair`); P4 0.4 bought. Then a fee change: the owner moves market 7's fee 100 ppm up (its next
version), every pair living on in the older version, and a FLIPS sell in the new version names P4 by its version's
tag: the flip moves the pair into the new version (both legs cancelled in the older one, the ask's proceeds resting the
bid leg at 7040 and the ask's open 0.1 again at 7041, in the new one) and the sell takes 0.1 of the bid leg. The phase
ends with five pairs whose flip is pending (P0-P3 in the older version, whose flips would move them; P4 in the new
one), which the JSON's `ftm` lists with the factories, the clone, its strategy, its policy and each of its pairs and
the version it lives in (section 7).
Without a router the phase hosts the pairs, makes the direct flip, the cancel and the amend only (no fee change). `--random N` adds
seeded places (under K, in the current version), cancels and claims of any version's orders (by its tag), modifies
(the current version's), streams (header words K or the current C, now and then an older version's C under which they
only cancel and claim), batch posts, replaces and modifies (the current version) and cancels and claims (any version
the slot holds sub-orders in), base- and quote-mode takes and takeThenRests of a version's orders (an older one's a
third of the time; a takeThenRest rests in the current version), their slot groups from the slot words, now and then
with a stale entry, an index left out or a slot of the taker's own side (a takeThenRest's pool entries within its limit
at the limit tick), router swaps over a version (exact in both ways; exact out buying base, by bisection for the
executable over-buy, and receiving quote, by the widest budget that sells as the smallest sufficient one does, raised
to the request plus the smallest stop bound of the listed bids its walk leaves units of where the raised walk still
receives the request and sells the same base or receives no more than a one-tick better price adds (OLO_INDEXING 6);
two hops USDT -> USDC -> WETH exact in), deposits, withdrawals and the owner's ops (a market's share or its fee 100 ppm
up or down, each its next version; the global and a pair's share; the global and a pair's floor, up to 60 ppm: each
within one step) on every market, and it lifts every floor it leaves set.

`finish` prints the count of every event, the book's, the router's and the sentinel's (and stops if one is missing),
then replays every book and router log with the reference indexer `script/olo/OloIndexer.sol` (OLO_INDEXING 5; it
reads no sentinel log) and compares what it rebuilt with the chain: position words and slots, both words of every batch
slot (`batchOf` and the raw slots), each under its version's C, fee pots and their account words, the native listing
fees against the book's balance (every listing paid), token ids, markets (each one's current C by `configOf` and the
registry word at slot 10 + id, its listing word holding its id, `makerShareOf` of its K, its current C and every older
version's C), the global share and floor and every pair's defaults the logs named (`pairDefaultsOf` and the pair
words), the book's settings (the listing fee and the owner among them), and the router's account words against its
balances, each sweep's Swept against the router's Withdraw it logged, and an empty wallet; every call path of 4.3 and 4.5 the indexer counts but a fills segment past 65,535 bytes
(4.4; 570 slots: `test/OloReplayFull.t.sol` takes it) must have been taken; and for each transaction (anvil mines one
a block) what 5.4 says it moved for each actor, wallet and book account together, is compared with the actor's holdings
at the block before and after (a sweep with its wallet part; a router swap, whose payer and recipient no log names, is
left to its own balance check above, the FTM phase's FLIPS swaps among them). The actors are the roles and the FTM
clone: a flip's Claimed and Placed are the clone's, a maker's like any other, and its book account (its wallet holds
nothing: `depositToBook` pulls the owner's tokens straight into the book) is checked like a role's. Last, the FTM counts:
the clones (each one BrokerCreated), the flips (the strategy's Flipped logs, which must be the phase's, by the router or
a direct call), the FLIPS swaps and the orders with a flip pending. The same indexer backs `test/OloReplayFull.t.sol`.
`test/OloDevnet.t.sol` runs the deploy step alone (no anvil): without a router, with the shipping one (it has no
owner), the router artifacts the deploy script refuses (not a `.json` artifact, missing, stale) and the sentinel
artifact's (missing, stale against any of the four core sources its metadata names), and the Broker's and
FlipStrategy's factories of the book with the JSON's `ftm` member as the deploy phase writes it.

An end-to-end harness (an indexer's, an SDK's) starts the devnet, reads the JSON (book, router, startBlock, endBlock,
tokens, markets, `versions`, keys, `ftm`) and compares its state with the chain at `endBlock`; with anvil left running
it can keep trading with the makers' and takers' keys, the owner's calls by account 8, and take the FTM orders' pending
flips with FLIPS hops of its own.
