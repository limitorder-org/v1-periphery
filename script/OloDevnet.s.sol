// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {DevnetScenario} from "./devnet/DevnetScenario.sol";
import {DevnetVersions} from "./devnet/DevnetVersions.sol";
import {DevnetSentinel} from "./devnet/DevnetSentinel.sol";
import {DevnetRandom} from "./devnet/DevnetRandom.sol";
import {DevnetFtm} from "./devnet/DevnetFtm.sol";
import {console2} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {IOloBook, IOloBookCore} from "olobook/src/interfaces/IOloBook.sol";
import {IERC20Minimal} from "olobook/src/interfaces/IERC20Minimal.sol";
import {OloJson} from "./olo/OloJson.sol";
import {OloIndexer} from "./olo/OloIndexer.sol";
import {Multicall3} from "./olo/Multicall3.sol";
import {MarketWord} from "olobook/src/types/Market.sol";

/// @notice The local OloBook devnet (script/devnet.sh runs it; docs/DEPLOY_OLO.md, section 7, has the JSON it writes).
///         Phases, each a separate `forge script` run against anvil:
///         - `deploy()`: the book and its extension (shipping hirun bytecode), the book born with a global fee floor of
///           50 ppm (DEVNET_FEE_FLOOR), mock tokens (WETH 18 decimals, USDC 6, WBTC 8, USDT 6, BIG 24) and the Broker's
///           and FlipStrategy's factories of the book (the shipping build's, out-broker/); every artifact, the router's
///           and the sentinel's too, checked first. The router (when ROUTER_ARTIFACT names one) comes in `scenario()`,
///           right after WETH's first listing: it reads WETH's registry id at its construction. With `--high-ids`
///           devnet.sh then stores the book's token count as 2^32 - 6, so the tokens take the registry's last five ids.
///         - `scenario()`: seven markets (two of 5 and 4 and one of 3 significant figures, minQuote from 0 to 10 USDC,
///           the last two paying a listing fee, two at the birth floor and none below it) listed at each level of
///           maker share (the deployed global share 0, a global share, a pair's share, a pair's share of 0), with
///           warmed positions; funded and approved anvil accounts; a modify keeping its order at share 0 with an
///           empty quote account (pool, stream and batch); then every event of docs/OLO_INDEXING.md 4.2 through
///           every call path of 4.3, every entry naming its market by its key K and the version it fills or settles
///           by the tag its params carry (OLO_INDEXING 1.1), router swaps of every shape of OLO_ROUTER.md (exact in
///           and out, quote mode, two hops, an absorber, native ETH in and out, a permit, refunds, sweeps, a
///           handover), the owner's fee floors and pair settings (markets 8 and 9 at a pair's floor), each fee
///           setter's step of at most 10,000 ppm and TooManyVersions (on a snapshot, the registry word stored),
///           versions of WBTC/USDC by share and by fee (600 positions warmed, the fee set back, market 10 a taker's
///           listing at the fee it moved to), what an older version allows and refuses (OLO_INDEXING 1.1: takes,
///           cancels, claims and moves across versions, two live orders on one position number), and what the book
///           refuses (tried on a snapshot, never sent); last the book handed to an OloSentinel (admin the owner, a
///           guardian, a delay of a day) and its first ops scheduled. Writes the devnet JSON (DEVNET_JSON, default
///           deployments/devnet.json).
///         - `sentinelRun()`, a day later (devnet.sh moves anvil's clock): the ops run (a share and a fee version of
///           one market in one execute, a pair's floor, the global floor, the delay, the guardian, the admin), one
///           cancelled by the admin after its target's revert, the new admin accepted and the way back scheduled.
///         - `sentinelEnd()`, past the first ops' grace: an op expired (its key scheduled again and cancelled by the
///           guardian), the way back run: the floors lifted and the book proposed to its owner, who accepts. The
///           devnet ends owned by its owner again, with no fee floor in force.
///         - `ftm()`, after the way back: Flip to Make (DevnetFtm): maker 4's Broker clone and its FlipStrategy made
///           in one `createWith` on WBTC/USDC at 3 figures, its book account funded by `depositToBook`, eight flip pairs
///           hosted in one `hostPairs`, then flips by takers' router swaps with FLIPS hops (an ask's proceeds compounded
///           into its resting bid leg, an empty leg rested past a busy position and patched into the list, two swaps
///           built from one state, a failed flip whose take falls through, a sale flipped back), each to the wei of the
///           flips done by hand and the take simulated, and by an unseated account's direct call; a pair cancelled, both
///           legs, and one amended; it leaves fills pending a flip, which the JSON's `ftm` records with the factories,
///           the clone, its strategy, its policy and its pairs.
///         - `random(n, seed)`: n seeded random valid operations by several actors on every market, maker ticks on
///           each market's spacing, amounts of q 0 to 19, base- and quote-mode takes and router swaps of any version
///           (a third of them an older one's), rests in the current version, cancels and claims in any, router swaps
///           built as the SDK builds them, and the owner's shares, floors and fees, each a version within one step
///           (ops that would revert are skipped, so the run is reproducible on a fresh anvil); it leaves no fee floor
///           in force.
///         - `finish(endBlock, n, seed)`: rewrites the JSON with endBlock, counts the events (it reverts when a 4.2
///           event or a sentinel's is missing), then replays every book and router log with the reference indexer
///           (script/olo/OloIndexer.sol, OLO_INDEXING 5; a flip's Claimed and Placed are the clone's, a maker's) and
///           compares it with the chain: every touched position
///           word and both words of every batch slot (each under its version's C), every fee pot, the native listing
///           fees against the book's balance, the registry, each market's current C, listing word and maker shares of
///           its K and of every version's C, and the settings (global and pair defaults, the owner), the router's
///           book account per token against Σ kept - Σ swept (4.5) and its wallet (empty), every call path the
///           scenario promises (all but a fills segment past 65,535 bytes, 4.4), and each transaction's flows (what
///           5.4 says each actor is owed or pays; the actors the roles and the FTM clones) against the actor's holdings
///           (wallet and book account) at the block before and after; then the FTM counts.
///         The accounts are anvil's well-known test keys (mnemonic `test ... junk`, or MNEMONIC). Ticks (OLO_INDEXING
///         1.2, P per base wei): WETH at $2,500 is P = 2.5e-9, tick 26,250,000; WBTC at $65,000 P = 650, tick
///         36,550,000; USDT at 1.0 P = 1, tick 34,200,000 (the bottom of decade 38: below it decade 37); BIG at $0.001
///         P = 1e-21, tick 15,300,000. All four are multiples of 1,000, so maker ticks on every spacing.
///
///         The phases' parts are in script/devnet/: DevnetBase (roles, markets, state, deploy, calls), DevnetRouter,
///         DevnetScenario (markets and orders), DevnetVersions (the owner's side and versions), DevnetSentinel,
///         DevnetFtm (Flip to Make) and DevnetRandom. This contract is the phases, the reference indexer's replay and the
///         flows check: it alone is an OloIndexer.
contract OloDevnet is DevnetScenario, DevnetVersions, DevnetSentinel, DevnetFtm, DevnetRandom, OloIndexer {
    function deploy() external {
        _keys();
        startBlock = block.number + 1; // the first transaction's block (anvil mines one per transaction)
        _deployContracts();
        address[N_TOKENS] memory mocks = [address(weth), address(usdc), address(wbtc), address(usdt), address(big)];
        address[] memory list = new address[](N_TOKENS);
        for (uint256 i; i < N_TOKENS; ++i) {
            list[i] = mocks[i];
        }
        // the mock tokens for the scenario phase (no listing has registered them yet)
        _write(startBlock, 0, string.concat('"mocks": ', OloJson.addrs(list), ",\n  ", _ftmJson()));
        console2.log("deploy phase done; book", address(book));
    }

    /// The scenario on the deployed book (the deploy phase's JSON). With `--high-ids` devnet.sh has stored the book's
    /// and the extension's token count as 2^32 - 1 - N_TOKENS between the two phases, so the tokens' ids are the
    /// registry's last five, 2^32 - 5 .. 2^32 - 1.
    function scenario() external {
        _keys();
        _loadMocks();
        startBlock = vm.parseJsonUint(vm.readFile(_out()), ".startBlock");
        _fundAndList();
        _keptScenario();
        _setShares();
        _decoys();
        _poolScenario();
        _modeScenario();
        _multicallScenario();
        _batchScenario();
        _bigScenario();
        _spacedScenario();
        _feesAndAdmin();
        _refusals();
        _routerScenario();
        _handover();
        _levelsScenario();
        _versionsScenario();
        _sentinelHandover();
        _write(startBlock, 0, _ftmJson());
        console2.log("scenario phase done; markets", uint256(nMarkets));
    }

    /// The sentinel's first ops run, a day after `scenario()` scheduled them (devnet.sh moves anvil's clock first).
    function sentinelRun() external {
        _keys();
        _load();
        _sentinelOps();
        console2.log("sentinel ops run; its admin", sentinel.admin());
    }

    /// Past the first ops' grace: the expired op, then the way back to the owner.
    function sentinelEnd() external {
        _keys();
        _load();
        _sentinelBack();
        console2.log("the book owned by its owner again", book.owner());
    }

    /// Flip to Make, after the way back (the book its owner's, no floor in force) and before the random phase.
    function ftm() external {
        _keys();
        _load();
        _ftmScenario();
        _write(startBlock, 0, _ftmJson());
        console2.log("FTM phase done; clone, strategy", ftmClones[0].clone, ftmClones[0].strategy);
        console2.log("  flips, FLIPS swaps", ftmFlips, ftmFlipSwaps);
    }

    struct Rnd {
        uint256 seed;
        uint256 done;
        uint256 skipped;
    }

    function random(uint256 n, uint256 seed) external {
        _keys();
        _load();
        Rnd memory r;
        r.seed = seed;
        for (uint256 i; i < n; ++i) {
            r.seed = uint256(keccak256(abi.encode(r.seed, i)));
            if (_randomOp(r.seed)) r.done++;
            else r.skipped++;
        }
        _liftFloors();
        uint256 versions;
        for (uint32 id = 1; id <= nMarkets; ++id) {
            versions += vers[id].length;
        }
        console2.log("random ops sent", r.done);
        console2.log("random ops skipped (would revert)", r.skipped);
        console2.log("markets, and their versions in all", uint256(nMarkets), versions);
    }

    /// The flows check's state: on (anvil, one transaction a block), what it checked, and the block before.
    bool internal flowCheck;
    uint256 internal flowsChecked;
    uint256 internal flowTxs;
    uint256 internal flowRouterTxs;
    uint256 internal flowRouterSwaps;
    uint256 internal flowFtmChecked;
    uint256 internal lastFlowBlock;

    function finish(uint256 endBlock, uint256 nRandom, uint256 seed) external {
        _keys();
        _load();
        _loadFtm();
        _write(
            startBlock,
            endBlock,
            string.concat(
                '"scenario": { "random": ',
                vm.toString(nRandom),
                ', "seed": ',
                vm.toString(seed),
                ', "highIds": ',
                idBase == 0 ? "false" : "true",
                ', "sentinel": ',
                OloJson.addr(address(sentinel)),
                " },\n  ",
                _versionsJson(),
                ",\n  ",
                _ftmJson()
            )
        );
        _summary(startBlock, endBlock);
        // OLO_INDEXING 5 on the devnet: the book's and the router's logs replayed, every rebuilt word, slot, pot and
        // router holding compared with the chain
        _ixSeedOwner(a[D]);
        _ixSeedTokens(idBase); // the registry's count before the first listing (1.3)
        if (router != address(0)) _ixSetRouter(router);
        flowCheck = OloJson.MULTICALL3.code.length != 0;
        _ixReplayRpc(address(book), _logs(startBlock, endBlock));
        _ixVerify();
        uint256 missing;
        uint256 promised;
        for (uint256 i; i < N_PATHS; ++i) {
            // a segment past 65,535 bytes takes 570 slots of four: test/OloReplayFull.t.sol's test, not the devnet's
            if (i == P_FILLS_LONG || (i >= N_BOOK_PATHS && router == address(0))) continue;
            promised++;
            if (ixPath[i] == 0) {
                console2.log("  a call path the scenario promises is missing:", _ixPathName(i));
                missing++;
            }
        }
        require(missing == 0, "devnet: a call path of OLO_INDEXING 4.3 the scenario promises is missing");
        if (router != address(0)) _routerEmpty();
        (uint256[6] memory pool, uint256[6] memory batch) = _ixStatusCounts();
        console2.log("replayed per OLO_INDEXING 5.2 and matched the chain: positions", ixPosKeys.length);
        console2.log("  batch slots", ixBatchKeys.length);
        console2.log("  takes / fill records", ixTakes, ixRecords);
        console2.log("  Ops streams / BatchUpdated", ixStreams, ixBatchUpdates);
        console2.log("  native listing fees held (the book's balance)", ixNativeFees, address(book).balance);
        console2.log("  call paths of 4.3 seen (all but a fills segment past 65,535 bytes)", promised);
        console2.log(
            "  pool orders (5.3): open, partially filled, filled", pool[OPEN], pool[PARTIALLY_FILLED], pool[FILLED]
        );
        console2.log("    claimed, cancelled", pool[CLAIMED_], pool[CANCELLED_]);
        console2.log(
            "  batch sub-orders (5.3): open, partially filled, filled",
            batch[OPEN],
            batch[PARTIALLY_FILLED],
            batch[FILLED]
        );
        console2.log("    settled, cancelled", batch[SETTLED], batch[CANCELLED_]);
        if (router != address(0)) {
            console2.log("  router swaps / sweeps (each sweep's Swept matched its Withdraw)", ixSwaps, ixSweeps);
        }
        if (flowCheck) {
            console2.log("  flows (5.4) matched the chain: transactions, actor-token amounts", flowTxs, flowsChecked);
            console2.log("    router sweeps among them", flowRouterTxs);
            console2.log("    router swaps left to their own balance checks", flowRouterSwaps);
            console2.log("    the FTM clone's actor-token amounts among them", flowFtmChecked);
        } else {
            console2.log("  flows (5.4) not checked: transactions share blocks, or no Multicall3");
        }
        _ftmSummary(startBlock, endBlock);
    }

    /// The book's logs and the router's, merged in (block, logIndex) order.
    function _logs(uint256 from, uint256 to) internal view returns (Vm.EthGetLogs[] memory all) {
        Vm.EthGetLogs[] memory b = vm.eth_getLogs(from, to, address(book), new bytes32[](0));
        if (router == address(0)) return b;
        Vm.EthGetLogs[] memory r = vm.eth_getLogs(from, to, router, new bytes32[](0));
        all = new Vm.EthGetLogs[](b.length + r.length);
        uint256 i;
        uint256 j;
        for (uint256 k; k < all.length; ++k) {
            bool takeB = j == r.length
                || (i < b.length
                    && (b[i].blockNumber < r[j].blockNumber
                        || (b[i].blockNumber == r[j].blockNumber && b[i].logIndex < r[j].logIndex)));
            all[k] = takeB ? b[i++] : r[j++];
        }
    }

    /// The router holds nothing in its wallet (the mis-sent token was swept) and no native ETH; its book account holds
    /// only what routes kept of their leftovers (`_ixVerify` read it from the chain).
    function _routerEmpty() internal view {
        for (uint256 id = idBase + 1; id <= book.tokenCount(); ++id) {
            require(IERC20Minimal(book.tokenAddr(id)).balanceOf(router) == 0, "devnet: the router's wallet is empty");
        }
        require(router.balance == 0, "devnet: the router holds no native ETH");
    }

    /// 5.4 against the chain, per transaction: what the indexer says it moved for each actor (the devnet's roles and
    /// the FTM clones: a clone's book account holds its orders' escrow and what its claims and flips settle) is the
    /// change of the actor's holdings from the block before to its block. A router swap moves its payer's and
    /// its recipient's tokens by transfers no book or router log names (the book's pull by the router's callback, its
    /// push to the recipient: 4.5), so it is not checked here: each swap the scenario makes is checked to the wei by
    /// its own balance check (`_swapCall`). A native ETH delivery or refund moves no holdings of a token. Nothing is
    /// checked once transactions share blocks.
    function _ixOnTx(uint256 blk) internal override {
        if (!flowCheck) return;
        if (ixTxRouterTakes != 0) {
            flowRouterSwaps++;
            lastFlowBlock = blk;
            return;
        }
        if (ixFlows.length == 0) return;
        if (blk == lastFlowBlock) {
            flowCheck = false; // two transactions in one block: the block deltas mix them
            return;
        }
        lastFlowBlock = blk;
        if (ixTxRouter) flowRouterTxs++;
        Multicall3.Call[] memory calls = new Multicall3.Call[](2 * ixFlows.length);
        uint256 n;
        for (uint256 i; i < ixFlows.length; ++i) {
            address who = ixFlows[i].actor;
            uint256 id = ixFlows[i].tokenId;
            calls[n++] = Multicall3.Call(book.tokenAddr(id), abi.encodeCall(IERC20Minimal.balanceOf, (who)));
            calls[n++] = Multicall3.Call(address(book), abi.encodeCall(IOloBookCore.balanceOf, (id, who)));
        }
        uint256[] memory before = _sums(calls, blk - 1);
        uint256[] memory afterTx = _sums(calls, blk);
        for (uint256 i; i < ixFlows.length; ++i) {
            if (!_isActor(ixFlows[i].actor)) continue;
            if (_isFtmClone(ixFlows[i].actor)) flowFtmChecked++;
            int256 moved = int256(afterTx[i]) - int256(before[i]);
            if (moved != ixFlows[i].amount) {
                revert(
                    string.concat(
                        "5.4: block ",
                        vm.toString(blk),
                        " moved ",
                        vm.toString(moved),
                        " of token ",
                        vm.toString(ixFlows[i].tokenId),
                        " for ",
                        vm.toString(ixFlows[i].actor),
                        "; the indexer says ",
                        vm.toString(ixFlows[i].amount)
                    )
                );
            }
            flowsChecked++;
        }
        flowTxs++;
    }

    /// The calls' results at block `blk` (one eth_call of Multicall3.aggregate), summed two by two.
    function _sums(Multicall3.Call[] memory calls, uint256 blk) internal returns (uint256[] memory s) {
        string memory params = string.concat(
            '[{"to":"',
            vm.toString(OloJson.MULTICALL3),
            '","data":"',
            vm.toString(abi.encodeCall(Multicall3.aggregate, (calls))),
            '"},"',
            OloJson.quantity(blk),
            '"]'
        );
        (, bytes[] memory ret) = abi.decode(vm.rpc("eth_call", params), (uint256, bytes[]));
        s = new uint256[](calls.length / 2);
        for (uint256 i; i < ret.length; ++i) {
            s[i / 2] += abi.decode(ret[i], (uint256));
        }
    }

    /// A role, or an FTM clone (DevnetFtm).
    function _isActor(address who) internal view returns (bool) {
        for (uint256 i; i < N_ROLES; ++i) {
            if (a[i] == who) return true;
        }
        return _isFtmClone(who);
    }

    /// Counts every book and router event in the devnet's blocks, the extension's own (the decoys) and the sentinel's
    /// (OLO_INDEXING 4.6: no indexer here reads them); reverts when a 4.2 event (or, with a router, a 4.5 one) or one
    /// of the sentinel's is missing.
    function _summary(uint256 from, uint256 to) internal view {
        string[23] memory bookEvents = [
            "MarketListed(uint32,address,address,uint256)",
            "MarketConfigSet(uint32,uint16,uint256)",
            "GlobalFeeFloorSet(uint24)",
            "PairFeeFloorSet(address,address,uint24)",
            "PairFeeFloorLifted(address,address)",
            "GlobalMakerShareSet(uint16)",
            "PairMakerShareSet(address,address,uint16)",
            "PairMakerShareLifted(address,address)",
            "PoolWarmed(uint48,uint32,uint256)",
            "Placed(address,uint256)",
            "Modified(address,uint256)",
            "Cancelled(address,uint256)",
            "Claimed(address,uint256,uint256)",
            "Ops(address,bytes)",
            "Take(uint48,address,uint256,uint256,uint256,uint256,bytes)",
            "BatchUpdated(address,uint256,uint256,uint256)",
            "Deposit(address,address,uint256)",
            "Withdraw(address,address,address,uint256)",
            "FeesCollected(address,address,uint256)",
            "ListingFeeSet(uint80)",
            "FeeRecipientSet(address)",
            "OwnerProposed(address)",
            "OwnerSet(address)"
        ];
        console2.log("blocks", from, to);
        uint256 missing;
        uint256 total;
        console2.log("-- OloBook", address(book));
        for (uint256 i; i < bookEvents.length; ++i) {
            uint256 n = _count(from, to, address(book), bookEvents[i]);
            total += n;
            if (n == 0) missing++;
            console2.log(string.concat("  ", bookEvents[i], " ", vm.toString(n)));
        }
        uint256 all = vm.eth_getLogs(from, to, address(book), new bytes32[](0)).length;
        require(all == total, "devnet: the book logged an event OLO_INDEXING 4.2 does not list");
        console2.log("-- OloBookExt called directly (decoys: not the book's)", ext);
        uint256 decoys = vm.eth_getLogs(from, to, ext, new bytes32[](0)).length;
        console2.log("  logs", decoys);
        if (decoys == 0) missing++;
        bytes32[] memory listed = new bytes32[](1);
        listed[0] = keccak256("MarketListed(uint32,address,address,uint256)");
        Vm.EthGetLogs[] memory extListed = vm.eth_getLogs(from, to, ext, listed);
        require(extListed.length == 1, "devnet: the extension's own listing");
        (,, uint256 decoyC) = abi.decode(extListed[0].data, (address, address, uint256));
        require(
            uint256(extListed[0].topics[1]) == WETH_USDC && decoyC == MarketWord.unwrap(vers[WETH_USDC][0]),
            "devnet: the extension's listing logs the book's market 1, its id and its very C at version 1"
        );
        if (router != address(0)) {
            console2.log("-- OloRouter", router);
            // the router has no owner: Swept is its one event
            string[1] memory routerEvents = ["Swept(address,address,uint256,uint256)"];
            uint256 rtotal;
            for (uint256 i; i < routerEvents.length; ++i) {
                uint256 n = _count(from, to, router, routerEvents[i]);
                rtotal += n;
                if (n == 0) missing++;
                console2.log(string.concat("  ", routerEvents[i], " ", vm.toString(n)));
            }
            uint256 rall = vm.eth_getLogs(from, to, router, new bytes32[](0)).length;
            require(rall == rtotal, "devnet: the router logged an event OLO_INDEXING 4.5 does not list");
        }
        console2.log("-- OloSentinel (the round trip's; not indexed)", address(sentinel));
        string[7] memory sentinelEvents = [
            "Scheduled(bytes32,uint256,bytes)",
            "Executed(bytes32,bytes)",
            "Cancelled(bytes32,address)",
            "DelaySet(uint256)",
            "GuardianSet(address)",
            "AdminProposed(address)",
            "AdminSet(address)"
        ];
        uint256 stotal;
        for (uint256 i; i < sentinelEvents.length; ++i) {
            uint256 n = _count(from, to, address(sentinel), sentinelEvents[i]);
            stotal += n;
            if (n == 0) missing++;
            console2.log(string.concat("  ", sentinelEvents[i], " ", vm.toString(n)));
        }
        uint256 sall = vm.eth_getLogs(from, to, address(sentinel), new bytes32[](0)).length;
        require(sall == stotal, "devnet: the sentinel logged an event OLO_INDEXING 4.6 does not list");
        console2.log("book logs", total);
        require(missing == 0, "devnet: an event the scenario promises is missing");
        console2.log("every OLO_INDEXING 4.2 event emitted, and every sentinel event of 4.6");
    }

    function _count(uint256 from, uint256 to, address emitter, string memory sig) internal view returns (uint256) {
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = keccak256(bytes(sig));
        return vm.eth_getLogs(from, to, emitter, topics).length;
    }
}
