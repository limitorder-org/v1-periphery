# v1-periphery

The periphery of Open Limit Order's OloBook: everything around the book that is not the book itself. The book (OloBook,
its extension OloBookExt, their types and test helpers, and the sentinel that may own the book) is the core,
[limitorder-org/v1-core](https://github.com/limitorder-org/v1-core): the submodule `lib/v1-core` here, pinned at
**8ae05c4**. The book, its extension and the sentinel deploy from this build, so their code on chain names v1-core's
sources. Whenever the pin moves, check that the book still pulls tokens from its caller alone, and with
CALLBACK asks its caller alone: the router's and the Broker's callbacks rest on it ([OLO_ROUTER.md](docs/OLO_ROUTER.md),
Tokens). This repo holds:

| Path | What it is |
| --- | --- |
| `src/uncross/OloFlashUncross.sol`, `src/uncross/IOloFlashUncross.sol` | `OloFlashUncross`: one same-book uncross paid by `flash`. Two takes of one pair, opposite sides, on one market or on two listings of that pair; the first spends the flashed token. The book's debit repays the flash. What the takes earned is withdrawn to the recipient in the same transaction. The caller brings no tokens. No external venue. Retired from the deploy (an uncross is the book's multicall); the source and its tests stay. See [OLO_UNCROSS.md](docs/OLO_UNCROSS.md) |
| `src/router/OloRouter.sol`, `src/router/IOloRouter.sol` | `OloRouter`: wallet swaps paid by callback: the book takes the input from the payer's wallet by the router's `oloPayCallback` and pays the output straight to the recipient (`takeAndPay`), so the router never holds the user's tokens. `swap` is one take (one version of a market, named by its C, and a take's params word); `swapRoute` is hops chained through the router's book account, each saying with FROM_PAYER and TO_RECIPIENT where its input comes from and its output goes (a pair without a market, splits across versions or markets, a split merged), an auto take sized from its source; a FLIPS hop first runs the Flip to Make flips it names (a pair's filled leg flipped into its other leg by its FlipStrategy) and takes from the legs they grew. The entries take packed words (amountIn and amountOut in one, the recipient, the deadline and an unwrap bit in another, a route's hops packed) and name no token: a take's C says them. Exact in and exact out, a deadline, native ETH via WETH, permit; bounded by amountIn and amountOut on the book's own amounts, as Uniswap's V3 and V4 routers take their pools' (native ETH out measured in the router's own WETH); it keeps at most a route's signed keep of an intermediate token (the protocol's: anyone may sweep it to the book's fee recipient; the router has no owner) and never spends what it holds between swaps. No swap event of its own: the book's Take and the tokens' Transfer logs say what moved |
| `src/broker/`, `src/hosting/` | Broker delegates, atomic bulk and opt-in Flip to Make hosting: a FlipStrategy (at most one per clone) hosts the clone's flip pairs (a bid and an ask linked as one entity, each the other's flip-to order; hosted in bulk, amended, cancelled both legs together) and flips a filled leg into its other leg, compounding, by anyone's call, from the clone's book account alone (a taker flips just in time through OloRouter's FLIPS hops, and a clone's own take through a Flip operation of its bulk); factories and interfaces. See [BROKER_HOSTING.md](docs/BROKER_HOSTING.md) (what a delegate can lose is owner-managed: "Exposure and emergencies") |
| `script/DeployOlo.s.sol`, `script/deploy/` | Deploys the book and its extension (the core's shipping build), the book born with its global fee floor (`GLOBAL_FEE_FLOOR`, required for a new book; a resume moves it by one step of at most 10,000 ppm), optionally the router, OloFlashUncross (`UNCROSS`) and the BrokerFactory and FlipStrategyFactory (`FACTORIES`), sets the global maker share (`GLOBAL_MAKER_BPS`, required for a new book: it deploys at 0), lists and warms markets (`listMarketQuote`: the fee, at least the floor it lists under, the significant figures and minQuote, paying the listing fee), sets the listing fee, then proposes an owner of the book, or hands the book to a new OloSentinel (`SENTINEL_ADMIN`, with `SENTINEL_GUARDIAN` and `SENTINEL_DELAY` given; off a local chain the admin, and a guardian other than none, must have code), writes `deployments/<chainId>.json`; with `BOOK` and `EXT` it resumes on a deployed book (markets found by their listing word and key K, whatever their version; a share brought to their pair's or the global share makes the market's next version, which it warms; a look-alike of another fee stops it unless `ALLOW_LOOKALIKE`; a sentinel found is checked, or accepted when proposed; on a book a sentinel owns an owner step left stops it, naming the ops; every step the book shows done skipped; the router, OloFlashUncross and the factories kept when their code is this build's of this book). With `DEPLOYER` and no key it is a dry run whose transactions a wallet sends (DEPLOY_OLO section 3). It runs on Ethereum, BSC, Base, Arbitrum and a local chain; another needs `NATIVE_TOKEN_CHECKED` (the book is never deployed where the native currency is also an ERC-20 token). `script/deploy/` holds its configuration (`DeployConfig`), its plan of what a run lists, finds and has left to do (`DeployPlan`) and their types (`DeployTypes`); `DeployOlo` sends |
| `script/devnet.sh`, `script/OloDevnet.s.sol`, `script/devnet/` | The local devnet: anvil, Multicall3, the deploy (the book born with a global fee floor of 50 ppm), a scenario emitting every event through every call path of the indexing spec (maker shares at each level, fee floors, each fee setter's `FeeStepTooLarge` refusals, versions of a market by share and by fee, what an older version allows and refuses, a listing at the fee a market moved to, `TooManyVersions` on a snapshot) and router swaps of every shape, an OloSentinel round trip across anvil clock jumps (its ops a day later, one left to expire, the book back to its owner), Flip to Make (a Broker clone and its FlipStrategy from the shipping factories, flip pairs hosted in one call, flipped by router swaps with FLIPS hops and by a direct call, one cancelled and one amended, fills left pending a flip), optional seeded random operations over every version, token ids at the registry's top (`--high-ids`), and the reference indexer's check against the chain (the router's account read from it, each router swap checked to the wei by its own balance check); writes the devnet JSON an end-to-end harness reads (each market's current C, key and every version's C; the FTM clone, its policy and its pairs; DEPLOY_OLO section 7). CI runs it (`--random 40`) |
| `script/olo/` | `OloIndexer` (the reference indexer of OLO_INDEXING 5), `OloJson` (the deployments JSON), `Artifacts` (the shipping artifacts and their stale check), `MockWETH` and `MockPermitERC20` (the devnet's mock tokens, which the tests use too), `DeployTestToken` (a testnet's test token, a MockPermitERC20 anyone mints), `send.mjs` (the devnet's fast sender), `Multicall3` (third party, MIT) |
| `script/build.sh` | The shipping builds: the core's book and extension and its sentinel (OloSentinel, the book's owner), built by the core's own project, and the router and OloFlashUncross (each its own compilation), plus Broker/Flip at 120 runs in `out-broker/` |
| `script/test-part.sh` | `forge test` in parts, as CI runs them in parallel jobs: the suites each part runs (the last, every suite the others do not name) and its id modes; a part compiles only its own test files |
| `test/` | The router's tests (unit, the docs' recipes, routes, FLIPS hops, fuzz, gas bench), OloFlashUncross's, Broker's and FlipStrategy's (`test/broker/`, `test/hosting/`), the deploy script's, the devnet deploy step's, the reference indexer's full replay (6 to 3 significant figures), and the fixtures they share (`OloBase`, the core's fixture deploying the core's build; `RouterBase`, `MockUSDT`; `UncrossBase`; `BrokerFixture`) |
| `docs/OLO_INDEXING.md` | The events, encodings and packed words, and the indexer specification every indexer follows (an SDK's, a subgraph, the reference indexer here): a market's key K and its versions, the price grid, units and q, minQuote, the two batch words, takes in base and quote mode, state, transitions, history, what a maker is owed, the fee pots and the listing fees, rounding, the router's events, and the sentinel's events, keys and pending ops (catalogued, indexed by none of them) |
| `docs/OLO_ROUTER.md` | What a swap does, exact in and exact out, the ledger, what it keeps and refunds, its events, the sweep to the fee recipient, tokens, native ETH, permit, gas against a direct take, how an SDK builds hops |
| `docs/DEPLOY_OLO.md` | Deploying the book, its extension, the sentinel and the router, listing (the price grid, significant figures, minQuote, the listing fee, an example market set), warming, versions, the sentinel's ops, verifying the wiring, the deployments JSON, the devnet |
| `docs/BROKER_HOSTING.md` | Broker clones (custody, settlement, bulks and streams, delegates and their exposure) and FlipStrategy's Flip to Make pairs |
| `docs/ASSEMBLY.md` | Every inline assembly block of this repo, the rules it follows and the mutants that check it |
| `docs/OLO_UNCROSS.md` | OloFlashUncross, retired from the deploy |
| `docs/abi/` | The ABI of each contract this repo ships, checked against its build by `script/check-artifacts.py` |
| `deployments/` | Where the deploy script, the devnet and the tests write their JSON, made when missing (DEPLOY_OLO section 7) |

v1-core carries the core's own `docs/LINT.md` and `docs/ASSEMBLY.md`. The deployed contracts and their addresses on
each network are in the developer documentation:
[Smart contracts](https://docs.limitorder.org/developers/overview/smart-contracts) and
[Supported networks](https://docs.limitorder.org/resources/supported-networks).

## Quick start

```shell
git clone --recurse-submodules https://github.com/limitorder-org/v1-periphery
cd v1-periphery
script/build.sh                                            # the shipping builds (below)
python3 script/check-artifacts.py                          # their settings, ABI pins and sizes
forge test                                                 # all periphery tests, including Broker/Flip
OLO_HIGH_IDS=true forge test                               # the same on token ids near 2^32 (the core's mode)
forge test --isolate --match-contract GasBenchRouter -vv   # the router's gas against a direct take
script/devnet.sh --random 300 --port 18645 --exit          # a local devnet, self-checked (deployments/devnet.json)
script/devnet.sh --high-ids --port 18646 --exit            # the same with token ids near 2^32
forge script script/DeployOlo.s.sol --rpc-url $RPC_URL     # deploy: a dry run; add --broadcast --slow
```

Foundry 1.8.5 (solc 0.8.38, the core's), and Node 18+ for the devnet's fast sender. In an existing checkout:
`git submodule update --init --recursive`.

## The shipping builds

The book, its extension and the sentinel are deployed from the core's own builds, never from a build of this project:
under via-IR a contract's bytecode depends on its compilation unit, and compiled from here the core's sources would
have other paths, so other metadata and bytecode. `script/build.sh` runs the core's `FOUNDRY_PROFILE=hirun forge
build src` (its foundry.toml, 20,000 optimizer runs) and `FOUNDRY_PROFILE=sentinel forge build sentinel` (its
`sentinel` profile, 120 runs) in `lib/v1-core`, and this repo's `FOUNDRY_PROFILE=hirun forge build` of the
router and of OloFlashUncross, each its own compilation unit (the book's settings), and Broker, FlipStrategy and their
factories in one 120-run compilation of `src/broker` and `src/hosting` (`FOUNDRY_PROFILE=broker`; never build Broker at
20,000 runs). `python3 script/check-artifacts.py` checks each artifact this repo ships against its compiler settings,
its ABI pin in `docs/abi/` and the EIP-170 and EIP-3860 limits, and prints this table. The core's rows are the build of
the pinned core, v1-core 8ae05c4. A Broker clone keeps the implementation its factory made it with, so a clone of an
earlier BrokerFactory runs an earlier Broker ([BROKER_HOSTING.md](docs/BROKER_HOSTING.md), "Migration").
OloFlashUncross is retired from the deploy: an uncross is the book's multicall ([OLO_UNCROSS.md](docs/OLO_UNCROSS.md)).

| Artifact | Runtime | sha256 of the deployed bytecode's hex string, first 16 |
| --- | ---: | --- |
| `lib/v1-core/out-hirun/OloBook.sol/OloBook.json` | 24,140 B | `0b89b69c0b4ff164` (the core's) |
| `lib/v1-core/out-hirun/OloBookExt.sol/OloBookExt.json` | 23,231 B | `f041ade562d25203` (the core's) |
| `lib/v1-core/out-sentinel/OloSentinel.sol/OloSentinel.json` | 4,460 B | `b7314bf60c3c4a3e` (the core's) |
| `out-hirun/OloRouter.sol/OloRouter.json` | 9,422 B | `6aa06ba60c895a2c` |
| `out-hirun/OloFlashUncross.sol/OloFlashUncross.json` | 5,648 B | `09ace11a3ff61b88` |
| `out-broker/Broker.sol/Broker.json` | 19,836 B | `369aabcdc00d1aa9` |
| `out-broker/BrokerFactory.sol/BrokerFactory.json` | 3,527 B | `76a404a78dd0c8d9` |
| `out-broker/FlipStrategy.sol/FlipStrategy.json` | 15,837 B | `eeddc5bc3eae2e36` |
| `out-broker/FlipStrategyFactory.sol/FlipStrategyFactory.json` | 2,147 B | `acf22c0a60af106f` |

The tests, the deploy script and the devnet deploy the book, the extension, the sentinel and the router from these
artifacts with `vm.deployCode`, each only if no source it was compiled from has changed since its build (the book's and
the sentinel's checked against the core's sources). The tests, the devnet and the deploy script (`FACTORIES`) deploy
the BrokerFactory and FlipStrategyFactory from `out-broker/` the same way (each factory makes its implementation), so
the Broker's gas rows measure the shipping bytecode; OloFlashUncross's tests too (the deploy script does not deploy
it: `UNCROSS` is refused).

The router, Broker, Flip and OloFlashUncross share `src/libraries/` (`TokenOps`, `OloParams`, the book's params layouts;
`MarketKey`), which declare no error and so add none to an ABI. Broker and Flip are clones made by factories of one
base, `src/base/CloneFactory` (`ICloneFactory`), each clone's owner fixed in its code (`src/base/FixedOwnerClone`,
`IClone`): a Broker clone's is the address it was made for, a Flip strategy's is its Broker clone's owner.
The core's builds import none of them.

## Who uses it

- **Indexers and SDKs** implement [OLO_INDEXING.md](docs/OLO_INDEXING.md): the events, encodings and state every
  indexer of the book follows (v1-sdk's `olobook-core` among them). The book's state never depends on the sentinel (its
  4.6), whose ops show in the book's own logs when they run (the book's owner names the sentinel while it holds the
  book); an indexer can also record a sentinel's ops and an OloFlashUncross's `Uncrossed` from optional sources of
  their own.
- **Clients that swap or host liquidity** follow [OLO_ROUTER.md](docs/OLO_ROUTER.md) ("How an SDK builds a swap") and
  [BROKER_HOSTING.md](docs/BROKER_HOSTING.md) ("Downstream"), with the ABIs in `docs/abi/` (the router's and the book's
  build: `out-hirun/OloRouter.sol/OloRouter.json`, `lib/v1-core/out-hirun/`).
- **End-to-end harnesses** run `script/devnet.sh` and read its JSON (DEPLOY_OLO section 7): a book, its router, a Broker
  clone with its FlipStrategy, and every event the indexing spec names, on a local anvil chain.

## Layout

```
src/router/            OloRouter, IOloRouter
src/uncross/           OloFlashUncross (one same-book uncross paid by the book's flash), IOloFlashUncross
src/interfaces/        IClone, ICloneFactory: the interfaces more than one module implements (a module's own
                       interface sits in its directory)
src/base/              TransientLock (the reentrancy lock), FixedOwnerClone (a clone's owner, fixed in its code),
                       CloneFactory (EIP-1167 clones of one implementation, the owner after the proxy's bytes)
src/libraries/         TokenOps (the token calls), OloParams (the book's params layouts), MarketKey (a market's key K),
                       ViewCall (a view call's words read raw: FlipStrategy's seat reads)
src/broker/            Broker (each operation), BrokerDelegates (seats, scopes), BrokerSigned (a relayed
                       bulk's EIP-712 signature), BrokerFactory, IBroker (+ IBrokerInit), IBrokerFactory,
                       IBrokerModule (the module-factory interface hosting implements)
src/hosting/           FlipStrategy, FlipStrategyFactory, IFlipStrategy, IFlipStrategyFactory
script/                DeployOlo.s.sol, OloDevnet.s.sol, devnet.sh (the local devnet), build.sh (the shipping builds),
                       check-artifacts.py, pin-guard.sh (the core's pin)
script/deploy/         DeployConfig (the environment and its checks), DeployPlan (what a run lists, finds and has
                       left to do), DeployTypes: DeployOlo's parts
script/devnet/         DevnetBase (roles, markets, state, deploy, calls), DevnetRouter, DevnetScenario, DevnetVersions,
                       DevnetSentinel, DevnetFtm (Flip to Make), DevnetRandom: OloDevnet's parts (OloDevnet alone is
                       the reference indexer)
script/olo/            OloIndexer (the reference indexer of OLO_INDEXING 5), OloJson, Artifacts, MockWETH and
                       MockPermitERC20 (the devnet's mock tokens), send.mjs, and Multicall3 (mds1/multicall's
                       contract for the devnet: third party, MIT)
test/                  the router's tests and gas bench, OloFlashUncross's (unit, legs, edge cases, invariants), the
                       deploy script's, the devnet deploy step's, the reference indexer's replay, and their fixtures
                       (OloBase, RouterBase, MockUSDT, UncrossBase)
test/broker/           Broker's and BrokerFactory's tests (unit, fuzz, invariant, gas bench) and BrokerFixture
test/hosting/          FlipStrategy's tests
deployments/           the JSON the deploy script, the devnet and the tests write (made when missing)
docs/                  OLO_INDEXING.md, OLO_ROUTER.md, OLO_UNCROSS.md, DEPLOY_OLO.md, BROKER_HOSTING.md, ASSEMBLY.md
docs/abi/              the ABI of each contract this repo ships
lib/v1-core            the core (limitorder-org/v1-core): imported as olobook/<path in v1-core>
lib/forge-std          forge-std 1.17.0 (the core's)
```

## License

Copyright (c) 2026 Limitorder Technology Pte. Ltd. Licensed under the MIT License: see [LICENSE](LICENSE). That covers
`src/`, `test/` and `script/`: each of those Solidity files is `SPDX-License-Identifier: MIT` with the copyright line
beside it, the same header as the core's interfaces, except the one third-party file below.

The submodules and the third-party file keep their own licenses, which LICENSE does not cover: the core in
`lib/v1-core` is under the Business Source License 1.1, its interfaces (`src/interfaces/`) under the MIT License (its
own LICENSE and LICENSE-MIT); `lib/forge-std` is MIT or Apache-2.0; and `script/olo/Multicall3.sol` is mds1/multicall's
Multicall3 (MIT, Copyright (c) 2023 Matt Solomon; adapted, its copyright and permission notice in the file), compiled
only for the local devnet.
