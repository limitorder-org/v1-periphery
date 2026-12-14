// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {DevnetRouter} from "./DevnetRouter.sol";
import {console2} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {IOloRouter} from "../../src/router/IOloRouter.sol";
import {DelegateInit, IBroker, Settlement} from "../../src/broker/IBroker.sol";
import {IBrokerFactory, ModuleSetup} from "../../src/broker/IBrokerFactory.sol";
import {FlipPair, FlipPolicy, IFlipStrategy} from "../../src/hosting/IFlipStrategy.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {OloJson} from "../olo/OloJson.sol";
import {MarketLib, MarketWord} from "olobook/src/types/Market.sol";
import {OloMath} from "olobook/src/libraries/OloMath.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";

using MarketLib for MarketWord;

/// @notice Flip to Make pairs on the devnet (docs/BROKER_HOSTING.md, FlipStrategy; docs/OLO_ROUTER.md, Flips): an
/// owner's Broker clone and its FlipStrategy made in one `createWith` on WBTC/USDC at 3 figures (market 7, spacing 1000),
/// its book account funded by `depositToBook`, eight pairs hosted in one `hostPairs` (two-sided and one-sided), then the
/// flips: by takers' router swaps with FLIPS hops (a filled ask compounded into its resting bid leg, an empty bid leg
/// rested past a busy position and patched into the list, two swaps built from one state, a flip that fails and a take
/// that falls through, a bid leg's sale flipped back into its ask leg, and after a fee change a pair of the older version
/// moved into the new one by its version's tag) and by anyone's direct call; a pair cancelled, both legs together, and
/// one amended. Each FLIPS swap is checked to the wei against the same flips done by hand and
/// the take simulated (`_flipSim`), with the router scenario's balance checks (`_swapCall`). The phase leaves pairs with
/// a pending flip, and the JSON's `ftm` (`_ftmJson`) records the factories, the clone, its strategy, its policy and each
/// pair with its legs as the chain holds them when the file is written.
abstract contract DevnetFtm is DevnetRouter {
    /// The FTM owner: maker 4 (it funds the clone's book account from its wallet).
    uint256 internal constant FTM_OWNER = M4;
    /// The market (3 figures: maker ticks every 1000th).
    uint32 internal constant FTM_MARKET = WBTC_USDC_3;
    /// The pairs' positions: pair i's bid leg at 7000 + 10 i, its ask leg one after (the scenario's are below 64 and 200
    /// to 314, the random phase's 64-191), room after each for a leg probed past a busy position.
    uint32 internal constant FTM_POS = 7_000;
    /// The anvil account (by mnemonic index) that flips by a direct call: no role, funded with ETH for its gas.
    uint32 internal constant FLIPPER_INDEX = 10;
    /// The strategy's seat: place, amend, cancel, claim.
    uint16 internal constant FTM_SEAT = 1 | 2 | 4 | 8;

    /// A route hop's take bits (OloRouter): FROM_PAYER, TO_RECIPIENT, FLIPS.
    uint256 internal constant HOP_FROM_PAYER = 1 << 198;
    uint256 internal constant HOP_TO_RECIPIENT = 1 << 199;
    uint256 internal constant HOP_FLIPS = 1 << 200;
    /// A flip's `rest` naming a leg (IFlipStrategy): bit 32 | REST_BID (bit 33) for a bid | the position.
    uint256 internal constant REST_KNOWN = 1 << 32;
    uint256 internal constant REST_BID = 1 << 33;

    /// One flip of a FLIPS hop (OLO_ROUTER.md, Flips): its strategy, the pair's id (the `pos` field), the restPos
    /// field (not read by FlipStrategy), the probes, the byte offset in the hop's list of the pool entry naming the leg
    /// (3: the first), and the pair's version tag (its C's bits 174-223; 0: the hop's own version).
    struct Flip {
        address strategy;
        uint32 pos;
        uint32 restPos;
        uint8 probes;
        uint16 entry;
        uint56 tag;
    }

    /// An FTM clone: its owner, the clone, its strategy, the market and its current version's C (where new pairs and
    /// flips rest; a pair hosted before a fee change lives in its older version until a flip moves it).
    struct FtmClone {
        address owner;
        address clone;
        address strategy;
        uint32 marketId;
        MarketWord c;
    }

    FtmClone[] internal ftmClones;
    /// Flips the FTM phase made (each one Flipped log: a flip that grows both legs logs two), and its FLIPS swaps (each a
    /// router swap with a FLIPS hop).
    uint256 internal ftmFlips;
    uint256 internal ftmFlipSwaps;

    // ------------------------------------------------------------------ the phase

    /// The FTM scenario on market 7 (WBTC/USDC, 3 figures, P 650 at tick B), takers 5-7 taking from the book and through
    /// the router, an unseated account flipping by hand.
    function _ftmScenario() internal {
        MarketWord c = cfg[FTM_MARKET];
        require(c.spacing() == 1_000, "devnet: market 7's spacing");
        (address clone, address strategy) = _ftmCreate();
        ftmClones[0].c = c;
        // the pairs, one call from the clone's account: (bid tick, bid amount, ask tick, ask amount), 0 a reserved leg
        bytes memory pairs = bytes.concat(
            _ftmPair(0, B - 2_000, 1e7, B + 1_000, 1e7), // P0: two-sided; its ask compounded into its bid, flipped back
            _ftmPair(1, B - 1_000, 0, B + 2_000, 2e7), // P1: its empty bid leg rested past a busy position
            _ftmPair(2, B, 0, B + 3_000, 3e7), // P2: two takers' swaps from one state
            _ftmPair(3, B - 1_000, 0, B + 2_000, 1e7), // P3: its flip fails (the clone paused)
            _ftmPair(4, B, 0, B + 3_000, 5e7), // P4: 0.4 bought, left pending
            _ftmPair(5, B - 2_000, 2e7, B + 1_000, 0), // P5: a bid, sold into whole, flipped by a direct call
            _ftmPair(6, B - 3_000, 1e7, B + 4_000, 1e7), // P6: cancelled, both legs together
            _ftmPair(7, B - 2_000, 1e7, B + 2_000, 1e7) // P7: amended, its legs moved
        );
        _as(FTM_OWNER);
        uint32 first = IFlipStrategy(strategy).hostPairs(c, pairs, 0);
        require(first == 0 && IFlipStrategy(strategy).nextPairId() == 8, "devnet: eight pairs, ids 0-7");
        require(book.balanceOf(wbtcId, clone) == 2e8 - 1.4e8, "devnet: the asks' escrow from the clone's account");

        if (router != address(0)) {
            _ftmLiveFlip(strategy);
            _ftmFlipBack(strategy);
            _ftmProbed(strategy);
            _ftmAlreadyFlipped(strategy);
            _ftmFailedFlip(clone, strategy);
        }
        _ftmDirectFlip(strategy);
        _ftmCancel(strategy);
        _ftmAmend(strategy);
        // P4: 0.4 of 0.5 bought, its flip left to a taker
        require(_take(T2, FTM_MARKET, true, 4e7, 0, _ids(_bidPos(4) + 1, B + 3_000)) == 4e7, "devnet: P4 filled 0.4");
        if (router != address(0)) _ftmVersionChange(strategy);
        (uint256 pending,) = _ftmPendingCount(0);
        require(pending != 0, "devnet: the FTM phase leaves a pair with a pending flip");
    }

    /// Pair i's 44 bytes (`hostPairs`): its bid leg at 7000 + 10 i, its ask leg one after.
    function _ftmPair(uint32 i, uint256 bidTick, uint256 bidAmount, uint256 askTick, uint256 askAmount)
        internal
        pure
        returns (bytes memory)
    {
        uint32 pos = _bidPos(i);
        return abi.encodePacked(pos, uint32(bidTick), uint112(bidAmount), pos + 1, uint32(askTick), uint112(askAmount));
    }

    function _bidPos(uint32 i) internal pure returns (uint32) {
        return FTM_POS + 10 * i;
    }

    /// The owner's clone and its strategy, one `createWith`: the strategy seated with place, amend, cancel and claim,
    /// every market, for ten years, its policy enabled; the clone's book account funded with 2 WBTC and 40,000 USDC by
    /// `depositToBook` (the book's DEPOSIT, the owner's tokens pulled by the clone's callback), the clone approved for
    /// exactly that.
    function _ftmCreate() internal returns (address clone, address strategy) {
        ModuleSetup[] memory modules = new ModuleSetup[](1);
        modules[0] = ModuleSetup({
            factory: flipFactory,
            init: abi.encode(FlipPolicy({enabled: true, minEligibleFilled: 0})),
            value: 0,
            expiry: uint64(block.timestamp + 3650 days),
            allMarkets: true,
            actions: FTM_SEAT
        });
        _as(FTM_OWNER);
        (address b, address[] memory made) = IBrokerFactory(brokerFactory).createWith(new DelegateInit[](0), modules);
        (clone, strategy) = (b, made[0]);
        require(
            IBroker(clone).owner() == a[FTM_OWNER] && IFlipStrategy(strategy).broker() == clone
                && IFlipStrategy(strategy).owner() == a[FTM_OWNER],
            "devnet: the FTM clone and its strategy, the owner's"
        );
        FtmClone storage f = ftmClones.push();
        (f.owner, f.clone, f.strategy, f.marketId) = (a[FTM_OWNER], clone, strategy, FTM_MARKET);
        _as(FTM_OWNER);
        wbtc.approve(clone, 2e8);
        _as(FTM_OWNER);
        usdc.approve(clone, 4e10);
        uint256 w = wbtc.balanceOf(a[FTM_OWNER]);
        _as(FTM_OWNER);
        IBroker(clone).depositToBook(address(wbtc), 2e8);
        _as(FTM_OWNER);
        IBroker(clone).depositToBook(address(usdc), 4e10);
        require(
            book.balanceOf(wbtcId, clone) == 2e8 && book.balanceOf(usdcId, clone) == 4e10
                && wbtc.balanceOf(a[FTM_OWNER]) == w - 2e8 && wbtc.balanceOf(clone) == 0,
            "devnet: depositToBook, from the owner's wallet into the clone's book account"
        );
    }

    /// The largest bid at `tick` whose escrow fits `budget` quote wei, as the book stores it: what a flip compounds an
    /// ask's proceeds into (FlipStrategy `_bidAmount`).
    function _bidFor(uint256 budget, uint256 tick) internal pure returns (uint256) {
        uint256 d = tick / PriceGrid.PER_DECADE;
        uint256 mant = PriceGrid.MANTISSA_BASE + tick % PriceGrid.PER_DECADE;
        uint256 n = d >= PriceGrid.EXP_OFFSET
            ? budget / (mant * 10 ** (d - PriceGrid.EXP_OFFSET))
            : budget * 10 ** (PriceGrid.EXP_OFFSET - d) / mant;
        (uint256 q, uint256 units) = OloMath.toUnits(n);
        return units * 10 ** q;
    }

    /// (a) P0's ask bought whole straight from the book; a taker's FLIPS swap flips the pair (the ask's proceeds, all of
    /// them, added to the bid leg resting at 7000) and sells 0.1 WBTC into the bid leg.
    function _ftmLiveFlip(address strategy) internal {
        uint32 pos = _bidPos(0);
        require(_take(T2, FTM_MARKET, true, 1e7, 0, _ids(pos + 1, B + 1_000)) == 1e7, "devnet: P0's ask filled whole");
        uint256 grown = _bidFor(PriceGrid.quoteDown(1e7, B - 2_000) + PriceGrid.quoteDown(1e7, B + 1_000), B - 2_000);
        require(grown > 2e7, "devnet: (a) the spread compounds");
        _ftmSwap(T1, false, 1e7, _ids(pos, B - 2_000), _one(Flip(strategy, 0, 0, 0, 3, 0)), "a live leg grown");
        _ftmOrderIs(pos, B - 2_000, true, grown - 1e7, 1e7, "(a): the bid leg grown, then sold into");
        ftmFlips++;
    }

    /// (e) The bid leg's sale (a) flipped back by the next taker's FLIPS buy: its base, all of it, into P0's ask leg
    /// (empty since (a): rested again at 7001), half of it bought, the other half open, its fill pending a flip.
    function _ftmFlipBack(address strategy) internal {
        uint32 pos = _bidPos(0) + 1;
        _ftmSwap(T3, true, 5e6, _ids(pos, B + 1_000), _one(Flip(strategy, 0, 0, 0, 3, 0)), "the sale flipped back");
        _ftmOrderIs(pos, B + 1_000, false, 5e6, 5e6, "(e): the ask leg rested again, half bought");
        ftmFlips++;
    }

    /// (b) P1's ask half bought; someone's bid in its reserved bid position (7010), so the flip rests the bid leg past
    /// it (7011 is the ask leg's: 7012) and the router writes 7012 into the list's entry: the sell reaches the leg, not
    /// the bid in 7010 (B - 6000, below the entry's bound). The pair follows its leg.
    function _ftmProbed(address strategy) internal {
        uint32 pos = _bidPos(1);
        require(_take(T2, FTM_MARKET, true, 1e7, 0, _ids(pos + 1, B + 2_000)) == 1e7, "devnet: P1 half filled");
        _place(T1, FTM_MARKET, true, B - 6_000, 1e6, pos, 0);
        uint256 leg = _bidFor(PriceGrid.quoteDown(1e7, B + 2_000), B - 1_000);
        _ftmSwap(T3, false, 1e7, _ids(pos, B - 1_000), _one(Flip(strategy, 1, 0, 3, 3, 0)), "a probed leg");
        _ftmOrderIs(pos + 2, B - 1_000, true, leg - 1e7, 1e7, "(b): the bid leg probed to 7012, sold into");
        _ftmOrderIs(pos + 1, B + 2_000, false, 1e7, 0, "(b): the ask leg claimed, half open");
        (,, uint256 filled,,) = book.orderOf(cfg[FTM_MARKET], pos);
        require(filled == 0, "devnet: (b) the bid in 7010 untouched");
        (FlipPair memory p,) = IFlipStrategy(strategy).pairOf(cfg[FTM_MARKET], 1);
        require(p.bidPos == pos + 2, "devnet: (b) the pair follows its leg");
        ftmFlips++;
    }

    /// (c) P2's ask two thirds bought; two takers' FLIPS swaps built from that one state, each selling 0.1 WBTC into the
    /// bid leg (7020). The first flips (the bid leg rested from the ask's proceeds) and sells into it; the second's flip
    /// finds the first one's sale to flip and moves it into the ask leg (a rest on the side a sell does not take: its
    /// entry stays), and its take sells into what is left of the bid leg, at its tick, to the wei of what it was built
    /// for.
    function _ftmAlreadyFlipped(address strategy) internal {
        uint32 pos = _bidPos(2);
        require(_take(T2, FTM_MARKET, true, 2e7, 0, _ids(pos + 1, B + 3_000)) == 2e7, "devnet: P2 two thirds filled");
        Flip[] memory flips = _one(Flip(strategy, 2, 0, 0, 3, 0));
        MarketWord c = cfg[FTM_MARKET];
        uint256 params = OloOps.fokW(false, 1e7, 0, 0);
        // the second swap, built before the first is sent: its amountOut what it would get on this state
        (uint256 sold, uint256 out) = _flipSim(c, params, _ids(pos, B), flips);
        require(sold == 1e7, "devnet: (c) the second swap's quote");
        Plan memory p2 =
            _plan(a[T3], address(wbtc), address(usdc), 1e7, out, _legs1(MarketWord.unwrap(c), params, _ids(pos, B)));
        bytes memory data2 = _flipsCall(p2, MarketWord.unwrap(c), params, _ids(pos, B), flips);
        uint256 leg = _bidFor(PriceGrid.quoteDown(2e7, B + 3_000), B);
        _ftmSwap(T1, false, 1e7, _ids(pos, B), flips, "already flipped: the first");
        _ftmOrderIs(pos, B, true, leg - 1e7, 1e7, "(c): the first's leg, half sold");
        ftmFlips++;
        // the second, now: its flip moves the first's sale into the ask leg; the same price, so the same output
        (uint256 s2, uint256 o2) = _flipSim(c, params, _ids(pos, B), flips);
        require(s2 == 1e7 && o2 == out, "devnet: (c) the second swap takes the remainder as built");
        _swapCall(T3, 0, data2, p2, s2, o2, new Kept[](0), "FTM: already flipped: the second");
        ftmFlipSwaps++;
        ftmFlips++;
        _ftmOrderIs(pos, B, true, leg - 2e7, 1e7, "(c): the leg sold into again, its new sale pending");
        _ftmOrderIs(pos + 1, B + 3_000, false, 2e7, 0, "(c): the first sale's base in the ask leg");
    }

    /// (d) P3's ask bought whole; the owner pauses the clone, so a taker's FLIPS swap's flip reverts and is skipped: its
    /// entry, the empty bid leg, fills nothing, and the sell falls through to maker 1's bid (7090, B - 4000) after it.
    /// The owner resumes the clone: P3 is left with its fill pending a flip.
    function _ftmFailedFlip(address clone, address strategy) internal {
        uint32 pos = _bidPos(3);
        require(_take(T2, FTM_MARKET, true, 1e7, 0, _ids(pos + 1, B + 2_000)) == 1e7, "devnet: P3 filled whole");
        _place(M1, FTM_MARKET, true, B - 4_000, 2e7, FTM_POS + 90, 0);
        _as(FTM_OWNER);
        IBroker(clone).setPaused(true);
        bytes memory list = _ids(pos, B - 1_000, FTM_POS + 90, B - 4_000);
        _ftmSwap(T1, false, 1e7, list, _one(Flip(strategy, 3, 0, 0, 3, 0)), "a failed flip, the take falls through");
        _ftmOrderIs(pos + 1, B + 2_000, false, 0, 1e7, "(d): P3 unflipped");
        (,, uint256 filled,,) = book.orderOf(cfg[FTM_MARKET], FTM_POS + 90);
        require(filled == 1e7, "devnet: (d) the sell filled from the next entry");
        _as(FTM_OWNER);
        IBroker(clone).setPaused(false);
    }

    /// (f) P5's bid sold into whole straight from the book, then flipped by an account that is no role (funded by the
    /// deployer for its gas), with no router: its base, all 0.2 WBTC, rests the empty ask leg at 7051.
    function _ftmDirectFlip(address strategy) internal {
        uint32 pos = _bidPos(5);
        require(_take(T2, FTM_MARKET, false, 2e7, 0, _ids(pos, B - 2_000)) == 2e7, "devnet: P5 filled whole");
        uint256 flipperKey = vm.deriveKey(vm.envOr("MNEMONIC", string(ANVIL_MNEMONIC)), FLIPPER_INDEX);
        address flipper = vm.addr(flipperKey);
        _as(D);
        (bool ok,) = flipper.call{value: 1 ether}("");
        require(ok, "devnet: the flipper funded");
        vm.broadcast(flipperKey);
        (uint256 rest, uint256 stored) = IFlipStrategy(strategy).flip(cfg[FTM_MARKET], 5, 0, 0);
        require(rest == REST_KNOWN | (pos + 1) && stored == 2e7, "devnet: (f) a direct flip into the ask leg");
        _ftmOrderIs(pos + 1, B + 1_000, false, 2e7, 0, "(f): P5's ask leg rested");
        ftmFlips++;
        console2.log("FTM: a direct flip by", flipper);
    }

    /// (g) P6's ask a quarter bought; the owner cancels the pair: both legs together, the fill and what rests settled
    /// into the clone's book account (Settlement.Internal: the devnet's flow check reads the clone's holdings, and a
    /// release paid on to the owner's wallet is a transfer no book log names). No flip re-creates it.
    function _ftmCancel(address strategy) internal {
        uint32 pos = _bidPos(6);
        require(_take(T2, FTM_MARKET, true, 25e5, 0, _ids(pos + 1, B + 4_000)) == 25e5, "devnet: P6 a quarter filled");
        address clone = ftmClones[0].clone;
        uint256 w = book.balanceOf(wbtcId, clone);
        uint32[] memory ids = new uint32[](1);
        ids[0] = 6;
        _as(FTM_OWNER);
        IFlipStrategy(strategy).cancelPairs(cfg[FTM_MARKET], ids, Settlement.Internal);
        (, uint256 o0, uint256 f0,,) = book.orderOf(cfg[FTM_MARKET], pos);
        (, uint256 o1, uint256 f1,,) = book.orderOf(cfg[FTM_MARKET], pos + 1);
        (, bool live) = IFlipStrategy(strategy).pairOf(cfg[FTM_MARKET], 6);
        require(
            o0 + f0 + o1 + f1 == 0 && !live && book.balanceOf(wbtcId, clone) == w + 75e5,
            "devnet: (g) both legs cancelled, into the clone's book account"
        );
    }

    /// (h) P7 amended: both legs moved 1000 further out, their sizes kept.
    function _ftmAmend(address strategy) internal {
        uint32 pos = _bidPos(7);
        _as(FTM_OWNER);
        IFlipStrategy(strategy).amendPair(cfg[FTM_MARKET], 7, B - 3_000, 0, B + 3_000, 0, 0);
        _ftmOrderIs(pos, B - 3_000, true, 1e7, 0, "(h): the bid leg moved");
        _ftmOrderIs(pos + 1, B + 3_000, false, 1e7, 0, "(h): the ask leg moved");
        (FlipPair memory p,) = IFlipStrategy(strategy).pairOf(cfg[FTM_MARKET], 7);
        require(p.bidTick == B - 3_000 && p.askTick == B + 3_000, "devnet: (h) the pair's ticks");
    }

    /// (i) A fee change: the owner moves market 7's fee 100 ppm up (its next version). Every pair lives on in the older
    /// version, its legs filling there; P4 (0.4 of its 0.5 ask bought) is named by its version's tag in a taker's FLIPS
    /// sell in the new version: the flip moves the pair into the new version (both legs settled in the older one, the
    /// ask's proceeds resting the bid leg at 7040, the ask's open 0.1 again at 7041) and the sell takes 0.1 of the bid
    /// leg. The other pairs' pending flips are left to move them.
    function _ftmVersionChange(address strategy) internal {
        MarketWord old = cfg[FTM_MARKET];
        _setFee(OWNER, FTM_MARKET, old.feePpm() + 100, 0);
        ftmClones[0].c = cfg[FTM_MARKET];
        uint56 tag = uint56(MarketWord.unwrap(old) >> 174);
        uint32 pos = _bidPos(4);
        _ftmSwap(
            T1,
            false,
            1e7,
            _ids(pos, B),
            _one(Flip(strategy, 4, 0, 0, 3, tag)),
            "an older version's pair moved into the current one"
        );
        (FlipPair memory p, bool live) = IFlipStrategy(strategy).pairOf(cfg[FTM_MARKET], 4);
        require(live && p.bidPos == pos && p.askPos == pos + 1, "devnet: (i) P4 the new version's, at its positions");
        (, live) = IFlipStrategy(strategy).pairOf(old, 4);
        require(!live, "devnet: (i) P4 no longer the older version's");
        _ftmOrderIs(pos + 1, B + 3_000, false, 1e7, 0, "(i): the ask's open part in the new version");
        (,, uint256 filled, bool isBid, address maker) = book.orderOf(cfg[FTM_MARKET], pos);
        require(isBid && maker == ftmClones[0].clone && filled == 1e7, "devnet: (i) the bid leg sold into");
        ftmFlips++;
    }

    // ------------------------------------------------------------------ FLIPS swaps

    /// A taker's one-hop FLIPS route (FROM_PAYER | TO_RECIPIENT | FLIPS) of an exact base amount, FOK (a sell of
    /// `amount` WBTC, or a buy of it with 1% more USDC than it costs as amountIn), `flips` before its take over `list`,
    /// to the taker; required to execute as the flips done by hand and the take simulated (`_flipSim`) say, with the
    /// router scenario's balance checks (`_swapCall`).
    function _ftmSwap(
        uint256 who,
        bool buy,
        uint256 amount,
        bytes memory list,
        Flip[] memory flips,
        string memory label
    ) internal {
        MarketWord c = cfg[FTM_MARKET];
        uint256 params = OloOps.fokW(buy, amount, 0, 0);
        (uint256 base, uint256 quote) = _flipSim(c, params, list, flips);
        require(base == amount, string.concat("devnet: FTM swap ", label, ": the simulated take fills it"));
        Plan memory p = buy
            ? _plan(
                a[who],
                address(usdc),
                address(wbtc),
                quote + quote / 100,
                amount,
                _legs1(MarketWord.unwrap(c), params, list)
            )
            : _plan(a[who], address(wbtc), address(usdc), amount, quote, _legs1(MarketWord.unwrap(c), params, list));
        bytes memory data = _flipsCall(p, MarketWord.unwrap(c), params, list, flips);
        (uint256 charged, uint256 delivered) = buy ? (quote, amount) : (amount, quote);
        _swapCall(who, 0, data, p, charged, delivered, new Kept[](0), string.concat("FTM: ", label));
        ftmFlipSwaps++;
    }

    /// `swapRoute` of `p`'s amounts and destination with one hop: C `c`, take `params` | FROM_PAYER | TO_RECIPIENT |
    /// FLIPS, no keep, `list`, then the flips' count and each flip (strategy 20 | pos 4 | restPos 4 | probes 1 | entry
    /// 2 | the pair's version tag 7).
    function _flipsCall(Plan memory p, uint256 c, uint256 params, bytes memory list, Flip[] memory flips)
        internal
        view
        returns (bytes memory)
    {
        uint256 take = params | HOP_FROM_PAYER | HOP_TO_RECIPIENT | HOP_FLIPS;
        bytes memory hop = abi.encodePacked(c, take, uint112(0), uint16(list.length), list, uint8(flips.length));
        for (uint256 i; i < flips.length; ++i) {
            Flip memory f = flips[i];
            hop = bytes.concat(hop, abi.encodePacked(f.strategy, f.pos, f.restPos, f.probes, f.entry, f.tag));
        }
        return abi.encodeCall(IOloRouter.swapRoute, (_amountsOf(p), _destOf(p), hop));
    }

    /// What a FLIPS hop's take of `params` over `list` in the version `c` names fills and pays or receives on this
    /// chain now, its flips first done by hand as the router does them: each `flip` called (by T2: anyone's call), one
    /// that reverts skipped, a `rest` naming a position written into the entry at its offset; then the take simulated
    /// as `_sim` simulates one, over the list so patched. Undone after.
    function _flipSim(MarketWord c, uint256 params, bytes memory list, Flip[] memory flips)
        internal
        returns (uint256 base, uint256 quote)
    {
        uint256 snap = vm.snapshotState();
        bytes memory patched = bytes.concat(list);
        for (uint256 i; i < flips.length; ++i) {
            Flip memory f = flips[i];
            vm.prank(a[T2]);
            try IFlipStrategy(f.strategy).flip(c, uint256(f.pos) | uint256(f.tag) << 206, f.restPos, f.probes) returns (
                uint256 rest, uint256
            ) {
                // as OloRouter: a rest on the side the take takes (a sell's bids: REST_BID set; a buy's asks)
                if (rest >> 32 == (params & 1 == 0 ? 3 : 1)) {
                    bytes4 landed = bytes4(uint32(rest));
                    for (uint256 b; b < 4; ++b) {
                        patched[f.entry + b] = landed[b];
                    }
                }
            } catch {}
        }
        vm.prank(a[T2]);
        try book.take(OloOps.key(c), patched, OloOps.tagW(c, params)) returns (uint256 b, uint256 q) {
            (base, quote) = (b, q);
        } catch {}
        vm.revertToState(snap);
    }

    function _one(Flip memory f) internal pure returns (Flip[] memory fs) {
        fs = new Flip[](1);
        fs[0] = f;
    }

    /// The clone's order in `pos` of market 7's current version: at `tick`, on that side, `open` and `filled` base wei.
    function _ftmOrderIs(uint32 pos, uint256 tick, bool bid, uint256 open, uint256 filled, string memory what)
        internal
        view
    {
        (uint256 t, uint256 o, uint256 f, bool isBid, address maker) = book.orderOf(cfg[FTM_MARKET], pos);
        require(
            maker == ftmClones[0].clone && t == tick && isBid == bid && o == open && f == filled,
            string.concat("devnet: FTM ", what)
        );
    }

    // ------------------------------------------------------------------ pending flips

    /// One leg as the book holds it in the version `c` names: the clone's order at the leg's position on its side at its
    /// tick (else all zero).
    function _ftmLeg(FtmClone storage f, MarketWord c, uint32 pos, uint256 tick, bool bid)
        internal
        view
        returns (uint256 open, uint256 filled)
    {
        (uint256 t, uint256 o, uint256 fl, bool isBid, address maker) = book.orderOf(c, pos);
        if (maker == f.clone && isBid == bid && t == tick) (open, filled) = (o, fl);
    }

    /// The version clone `i`'s pair `id` lives in: the latest of the market's versions whose `pairOf` says it is live
    /// (a flip moves a pair forward, never back), or, for a pair cancelled, none (the current C, not live).
    function _ftmPairC(uint256 i, uint32 id) internal view returns (MarketWord c, bool live) {
        FtmClone storage f = ftmClones[i];
        MarketWord[] storage vs = vers[f.marketId];
        for (uint256 v = vs.length; v > 0; --v) {
            (, live) = IFlipStrategy(f.strategy).pairOf(vs[v - 1], id);
            if (live) return (vs[v - 1], true);
        }
        return (book.configOf(f.marketId), false);
    }

    /// What a flip of clone `i`'s pair `id` would do now, tried on a snapshot (a leg rested again at its position or one
    /// of the 15 after it, in the market's current version): whether it flips anything (a fill to flip, in the pair's
    /// version, the current one or an older one the flip moves it from, named by its tag; the policy enabled and the
    /// clone not paused, the account covering it), and the legs after it, in the current version: positions and open
    /// amounts.
    function _ftmPending(uint256 i, uint32 id)
        internal
        returns (bool pending, uint32 bidPos, uint256 bidOpen, uint32 askPos, uint256 askOpen)
    {
        FtmClone storage f = ftmClones[i];
        MarketWord cur = book.configOf(f.marketId);
        (MarketWord pc, bool live) = _ftmPairC(i, id);
        if (!live) return (false, 0, 0, 0, 0);
        uint256 order = MarketWord.unwrap(pc) == MarketWord.unwrap(cur) ? id : OloOps.tagW(pc, id);
        uint256 snap = vm.snapshotState();
        try IFlipStrategy(f.strategy).flip(cur, order, 0, 15) returns (uint256 rest, uint256) {
            if (rest != 0) {
                pending = true;
                (FlipPair memory p,) = IFlipStrategy(f.strategy).pairOf(cur, id);
                (bidPos, askPos) = (p.bidPos, p.askPos);
                (bidOpen,) = _ftmLeg(f, cur, p.bidPos, p.bidTick, true);
                (askOpen,) = _ftmLeg(f, cur, p.askPos, p.askTick, false);
            }
        } catch {}
        vm.revertToState(snap);
    }

    /// Clone `i`'s pairs with a pending flip.
    function _ftmPendingCount(uint256 i) internal returns (uint256 n, uint32[] memory pend) {
        uint32 next = IFlipStrategy(ftmClones[i].strategy).nextPairId();
        pend = new uint32[](next);
        for (uint32 id; id < next; ++id) {
            (bool pending,,,,) = _ftmPending(i, id);
            if (pending) pend[n++] = id;
        }
        assembly ("memory-safe") {
            mstore(pend, n)
        }
    }

    // ------------------------------------------------------------------ the JSON

    /// The JSON's `ftm` member (docs/DEPLOY_OLO.md, section 7): the factories, the phase's counts, and each clone with
    /// its policy and its pairs as the chain holds them now.
    function _ftmJson() internal returns (string memory s) {
        s = string.concat(
            '"ftm": {\n    "brokerFactory": ',
            OloJson.addr(brokerFactory),
            ', "flipStrategyFactory": ',
            OloJson.addr(flipFactory),
            ',\n    "flips": ',
            vm.toString(ftmFlips),
            ', "flipSwaps": ',
            vm.toString(ftmFlipSwaps),
            ',\n    "clones": ['
        );
        for (uint256 i; i < ftmClones.length; ++i) {
            s = string.concat(s, i == 0 ? "\n      " : ",\n      ", _ftmCloneJson(i));
        }
        s = string.concat(s, ftmClones.length == 0 ? "]\n  }" : "\n    ]\n  }");
    }

    function _ftmCloneJson(uint256 i) internal returns (string memory s) {
        FtmClone storage f = ftmClones[i];
        FlipPolicy memory p = IFlipStrategy(f.strategy).policy();
        (, uint32[] memory pending) = _ftmPendingCount(i);
        uint32 next = IFlipStrategy(f.strategy).nextPairId();
        s = string.concat(
            '{ "owner": ',
            OloJson.addr(f.owner),
            ', "clone": ',
            OloJson.addr(f.clone),
            ', "strategy": ',
            OloJson.addr(f.strategy),
            ', "marketId": ',
            vm.toString(uint256(f.marketId)),
            ', "config": "',
            OloJson.hexOf(MarketWord.unwrap(book.configOf(f.marketId)), 32),
            '", "paused": ',
            IBroker(f.clone).paused() ? "true" : "false"
        );
        s = string.concat(
            s,
            ',\n        "policy": { "enabled": ',
            p.enabled ? "true" : "false",
            ', "minEligibleFilled": "',
            vm.toString(uint256(p.minEligibleFilled)),
            '" }, "nextPairId": ',
            vm.toString(uint256(next)),
            ', "pending": ',
            _uints(pending),
            ',\n        "pairs": ['
        );
        for (uint32 id; id < next; ++id) {
            s = string.concat(s, id == 0 ? "\n          " : ",\n          ", _ftmPairJson(i, id));
        }
        s = string.concat(s, "\n        ] }");
    }

    /// Clone `i`'s pair `id` in the version it lives in (`_ftmPairC`): that version, whether it lives, its legs'
    /// positions and ticks, each leg's open and filled base wei as the book holds it there (a leg with nothing in it:
    /// zero), and what a flip would leave in the current version (`_ftmPending`: the legs' positions and open amounts
    /// after it, or null).
    function _ftmPairJson(uint256 i, uint32 id) internal returns (string memory s) {
        FtmClone storage f = ftmClones[i];
        (MarketWord pc, bool live) = _ftmPairC(i, id);
        (FlipPair memory p,) = IFlipStrategy(f.strategy).pairOf(pc, id);
        (uint256 bo, uint256 bf) = _ftmLeg(f, pc, p.bidPos, p.bidTick, true);
        (uint256 ao, uint256 af) = _ftmLeg(f, pc, p.askPos, p.askTick, false);
        s = string.concat(
            '{ "id": ',
            vm.toString(uint256(id)),
            ', "live": ',
            live ? "true" : "false",
            ', "version": ',
            live ? vm.toString(uint256(pc.version())) : "null",
            ', "bidPos": ',
            vm.toString(uint256(p.bidPos)),
            ', "askPos": ',
            vm.toString(uint256(p.askPos)),
            ', "bidTick": ',
            vm.toString(uint256(p.bidTick)),
            ', "askTick": ',
            vm.toString(uint256(p.askTick))
        );
        s = string.concat(
            s,
            ', "bid": { "open": "',
            vm.toString(bo),
            '", "filled": "',
            vm.toString(bf),
            '" }, "ask": { "open": "',
            vm.toString(ao),
            '", "filled": "',
            vm.toString(af),
            '" }'
        );
        (bool pending, uint32 bidPos, uint256 bidOpen, uint32 askPos, uint256 askOpen) = _ftmPending(i, id);
        s = string.concat(
            s,
            ', "flip": ',
            pending
                ? string.concat(
                    '{ "bidPos": ',
                    vm.toString(uint256(bidPos)),
                    ', "bidOpen": "',
                    vm.toString(bidOpen),
                    '", "askPos": ',
                    vm.toString(uint256(askPos)),
                    ', "askOpen": "',
                    vm.toString(askOpen),
                    '" }'
                )
                : "null",
            " }"
        );
    }

    function _uints(uint32[] memory v) internal pure returns (string memory s) {
        s = "[";
        for (uint256 i; i < v.length; ++i) {
            s = string.concat(s, i == 0 ? "" : ", ", vm.toString(uint256(v[i])));
        }
        s = string.concat(s, "]");
    }

    /// The FTM phase's clones and counts back from the JSON (`ftm`), for `finish`.
    function _loadFtm() internal {
        string memory json = vm.readFile(_out());
        ftmFlips = vm.parseJsonUint(json, ".ftm.flips");
        ftmFlipSwaps = vm.parseJsonUint(json, ".ftm.flipSwaps");
        for (uint256 i; vm.keyExistsJson(json, string.concat(".ftm.clones[", vm.toString(i), "]")); ++i) {
            string memory key = string.concat(".ftm.clones[", vm.toString(i), "]");
            FtmClone storage f = ftmClones.push();
            f.owner = vm.parseJsonAddress(json, string.concat(key, ".owner"));
            f.clone = vm.parseJsonAddress(json, string.concat(key, ".clone"));
            f.strategy = vm.parseJsonAddress(json, string.concat(key, ".strategy"));
            f.marketId = uint32(vm.parseJsonUint(json, string.concat(key, ".marketId")));
            f.c = MarketWord.wrap(uint256(vm.parseJsonBytes32(json, string.concat(key, ".config"))));
        }
    }

    /// Whether `who` is an FTM clone (an actor of the flows check: its book account holds its orders' escrow and what
    /// its claims and flips settle).
    function _isFtmClone(address who) internal view returns (bool) {
        for (uint256 i; i < ftmClones.length; ++i) {
            if (ftmClones[i].clone == who) return true;
        }
        return false;
    }

    /// `finish`'s FTM lines: the clones (each one BrokerCreated of the factory and one StrategyCreated), the pairs, the
    /// flips (the Flipped logs of their strategies, the phase's count; by the router's FLIPS hops or a direct call), the
    /// FLIPS swaps, and the pairs with a flip pending.
    function _ftmSummary(uint256 from, uint256 to) internal {
        bytes32[] memory topic = new bytes32[](1);
        topic[0] = IBrokerFactory.BrokerCreated.selector;
        uint256 created = vm.eth_getLogs(from, to, brokerFactory, topic).length;
        require(created == ftmClones.length, "devnet: each FTM clone, one BrokerCreated");
        topic[0] = IFlipStrategy.Flipped.selector;
        uint256 flips;
        uint256 byRouter;
        uint256 pending;
        uint256 pairs;
        for (uint256 i; i < ftmClones.length; ++i) {
            Vm.EthGetLogs[] memory logs = vm.eth_getLogs(from, to, ftmClones[i].strategy, topic);
            flips += logs.length;
            for (uint256 j; j < logs.length; ++j) {
                if (address(uint160(uint256(logs[j].topics[1]))) == router) byRouter++;
            }
            (uint256 n,) = _ftmPendingCount(i);
            pending += n;
            pairs += IFlipStrategy(ftmClones[i].strategy).nextPairId();
        }
        require(flips == ftmFlips, "devnet: every flip of the FTM phase, and no other, logged Flipped");
        console2.log(
            "FTM (Flip to Make): clones, pairs, flips (Flipped logs), FLIPS swaps", ftmClones.length, pairs, flips
        );
        console2.log(
            "  FLIPS swaps; flips by the router's FLIPS hops, by a direct call",
            ftmFlipSwaps,
            byRouter,
            flips - byRouter
        );
        console2.log("  pairs with a flip pending (an unflipped fill)", pending);
    }
}
