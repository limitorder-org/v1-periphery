// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Broker} from "../../src/broker/Broker.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";
import {MarketLib} from "olobook/src/types/Market.sol";
import {BrokerFixture} from "../broker/BrokerFixture.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {IBroker, DelegateInit, Settlement} from "../../src/broker/IBroker.sol";
import {ModuleSetup} from "../../src/broker/IBrokerFactory.sol";
import {FlipPolicy, FlipPair, IFlipStrategy} from "../../src/hosting/IFlipStrategy.sol";
import {FlipStrategy} from "../../src/hosting/FlipStrategy.sol";
import {FlipStrategyFactory} from "../../src/hosting/FlipStrategyFactory.sol";
import {IFlipStrategyFactory} from "../../src/hosting/IFlipStrategyFactory.sol";
import {IClone} from "../../src/interfaces/IClone.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {OloMath} from "olobook/src/libraries/OloMath.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";
import {Acts} from "../broker/BrokerTestLib.sol";
import {Vm} from "forge-std/Vm.sol";
import {IOloPayCallback} from "olobook/src/interfaces/IOloPayCallback.sol";

using MarketLib for MarketWord;

/// Flip to Make pairs: a bid and an ask linked as one entity, each the other's flip-to order. Anyone flips; a flip
/// compounds every fill into the other leg from the clone's book account alone; the owner hosts, amends and cancels,
/// both legs together.
contract FlipStrategyTest is BrokerFixture {
    FlipStrategyFactory internal flips;
    FlipStrategy internal strategy;
    /// Anyone: not a delegate, holds nothing.
    address internal anyone = address(0xFEE);
    uint256 internal constant REST_KNOWN = 1 << 32;
    uint256 internal constant REST_BID = 1 << 33;
    /// The pair's ticks around T (a price of 1.0): the bid buys 100 steps below, the ask sells 100 above.
    uint256 internal constant TB = T - 100;
    uint256 internal constant TA = T + 100;
    uint16 internal constant SEAT = Acts.PLACE | Acts.MODIFY | Acts.CANCEL | Acts.CLAIM;
    uint8 internal constant AUTO = uint8(SettleFlags.AUTO);

    function setUp() public override {
        super.setUp();
        flips = _newFlipFactory(address(book), address(factory));
        vm.prank(account);
        strategy = FlipStrategy(flips.create(address(broker)));
        vm.startPrank(account);
        broker.addDelegate(address(strategy), true, SEAT, uint64(block.timestamp + 30 days));
        strategy.setPolicy(FlipPolicy({enabled: true, minEligibleFilled: 0}));
        vm.stopPrank();
    }

    // ------------------------------------------------------------------------------------------------ helpers

    /// One pair's 44 bytes, as `hostPairs` reads them.
    function _pair(uint32 bidPos, uint256 bidTick, uint256 bidAmount, uint32 askPos, uint256 askTick, uint256 askAmount)
        internal
        pure
        returns (bytes memory)
    {
        return
            abi.encodePacked(bidPos, uint32(bidTick), uint112(bidAmount), askPos, uint32(askTick), uint112(askAmount));
    }

    /// The owner hosts `pairs`, the legs' escrow pulled from its wallet (AUTO): the clone's account holds nothing
    /// spare, so a flip that needed more than its own claims would revert.
    function _host(bytes memory pairs) internal returns (uint32 first) {
        vm.prank(account);
        return strategy.hostPairs(c, pairs, AUTO);
    }

    function _hostOne(uint32 bidPos, uint256 bidAmount, uint32 askPos, uint256 askAmount) internal returns (uint32) {
        return _host(_pair(bidPos, TB, bidAmount, askPos, TA, askAmount));
    }

    /// The taker buys `amount` from the order at `pos`, `tick`.
    function _buy(uint32 pos, uint256 tick, uint256 amount) internal {
        vm.prank(taker);
        book.take(
            OloOps.key(c), OloOps.poolList(OloOps.poolEntry(pos, tick)), OloOps.tagW(c, OloOps.takeW(true, amount, 1))
        );
    }

    /// The taker sells `amount` into the order at `pos`, `tick`.
    function _sell(uint32 pos, uint256 tick, uint256 amount) internal {
        vm.prank(taker);
        book.take(
            OloOps.key(c), OloOps.poolList(OloOps.poolEntry(pos, tick)), OloOps.tagW(c, OloOps.takeW(false, amount, 1))
        );
    }

    function _flip(uint32 pairId, uint8 probes) internal returns (uint256 rest, uint256 stored) {
        vm.prank(anyone);
        return strategy.flip(c, pairId, 0, probes);
    }

    function _order(uint32 pos)
        internal
        view
        returns (uint256 tick, uint256 open, uint256 filled, bool isBid, address maker)
    {
        return book.orderOf(c, pos);
    }

    function _open(uint32 pos) internal view returns (uint256 open) {
        (, open,,,) = book.orderOf(c, pos);
    }

    function _openIn(MarketWord mc, uint32 pos) internal view returns (uint256 open) {
        (, open,,,) = book.orderOf(mc, pos);
    }

    /// The taker buys `amount` from the order at `pos`, `tick` of the version `mc` names.
    function _buyIn(MarketWord mc, uint32 pos, uint256 tick, uint256 amount) internal {
        vm.prank(taker);
        book.take(
            OloOps.key(mc), OloOps.poolList(OloOps.poolEntry(pos, tick)), OloOps.tagW(mc, OloOps.takeW(true, amount, 1))
        );
    }

    function _free(uint256 id) internal view returns (uint256) {
        return book.balanceOf(id, address(broker));
    }

    function _stored(uint256 amount) internal pure returns (uint256) {
        (uint256 q, uint256 units) = OloMath.toUnits(amount);
        return units * OloMath.pow10(q);
    }

    function _eq(uint256[2] memory a, uint256[2] memory b) internal pure {
        _eq(a, b, "");
    }

    function _eq(uint256[2] memory a, uint256[2] memory b, string memory err) internal pure {
        assertEq(a[0], b[0], err);
        assertEq(a[1], b[1], err);
    }

    function _eq(uint256[4] memory a, uint256[4] memory b) internal pure {
        for (uint256 i; i < 4; ++i) {
            assertEq(a[i], b[i]);
        }
    }

    /// The oracle: the largest bid at `tick` whose escrow (quoteUp) fits `budget` quote wei, found by bisection over
    /// the book's own rounding, as the book stores it.
    function _largestBid(uint256 budget, uint256 tick) internal pure returns (uint256) {
        uint256 lo;
        uint256 hi = (1 << 112) - 1;
        if (PriceGrid.quoteUp(hi, tick) <= budget) return _stored(hi);
        while (lo < hi) {
            uint256 mid = (lo + hi + 1) / 2;
            if (PriceGrid.quoteUp(mid, tick) <= budget) lo = mid;
            else hi = mid - 1;
        }
        return _stored(lo);
    }

    // ------------------------------------------------------------------------------------------------ hosting

    /// A pair is one entity: both legs placed and linked, its id given in order, its word logged; the escrow is the
    /// legs' exactly (AUTO from the wallet), so the account holds nothing spare.
    function test_hostsAPairAsOneEntity() public {
        assertEq(strategy.nextPairId(), 0);
        vm.recordLogs();
        uint32 id = _hostOne(400, LOT, 401, LOT);
        assertEq(id, 0);
        assertEq(strategy.nextPairId(), 1);
        (FlipPair memory p, bool live) = strategy.pairOf(c, id);
        assertTrue(live);
        assertEq(
            abi.encode(p), abi.encode(FlipPair({bidPos: 400, askPos: 401, bidTick: uint32(TB), askTick: uint32(TA)}))
        );
        (uint256 tick, uint256 open,, bool isBid, address maker) = _order(400);
        _eq([tick, open], [TB, LOT]);
        assertTrue(isBid);
        assertEq(maker, address(broker));
        (tick, open,, isBid, maker) = _order(401);
        _eq([tick, open], [TA, LOT]);
        assertFalse(isBid);
        assertEq(_free(baseId) + _free(quoteId), 0, "nothing spare");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(strategy)) continue;
            assertEq(logs[i].topics[0], IFlipStrategy.PairSet.selector);
            assertEq(logs[i].topics[1], bytes32(uint256(id)));
            uint256 w = abi.decode(logs[i].data, (uint256));
            assertEq(w & type(uint32).max, 400, "bidPos");
            assertEq(w >> 32 & type(uint32).max, 401, "askPos");
            assertEq(w >> 64 & ((1 << 26) - 1), TB, "bidTick");
            assertEq(w >> 90 & ((1 << 26) - 1), TA, "askTick");
            assertEq(w >> 116 & ((1 << 60) - 1), 0, "bits 116-175 clear");
            assertEq(w >> 176 & type(uint32).max, m, "market id");
            assertEq(w >> 208, c.version(), "version");
            seen = true;
        }
        assertTrue(seen);
    }

    /// Many pairs in one call, ids in order; a leg of 0 is reserved: linked, not placed.
    function test_hostsManyPairsAndReservesEmptyLegs() public {
        bytes memory pairs;
        for (uint32 i; i < 20; ++i) {
            pairs = bytes.concat(pairs, _pair(410 + i, TB - i, i % 2 == 0 ? LOT : 0, 440 + i, TA + i, LOT));
        }
        uint32 first = _host(pairs);
        assertEq(first, 0);
        assertEq(strategy.nextPairId(), 20);
        for (uint32 i; i < 20; ++i) {
            (FlipPair memory p, bool live) = strategy.pairOf(c, i);
            assertTrue(live);
            _eq([uint256(p.bidPos), p.askPos, p.bidTick, p.askTick], [uint256(410 + i), 440 + i, TB - i, TA + i]);
            assertEq(_open(410 + i), i % 2 == 0 ? LOT : 0, "a reserved bid rests nothing");
            assertEq(_open(440 + i), LOT);
        }
        // the next call goes on from 20
        assertEq(_hostOne(470, LOT, 471, 0), 20);
    }

    /// A leg lands where its probes found room, and the pair is linked there.
    function test_aHostedLegIsLinkedWhereItLanded() public {
        vm.prank(taker);
        book.place(OloOps.key(c), OloOps.placeW(true, T - 5000, LOT, 480, uint8(SettleFlags.WALLET)));
        vm.prank(account);
        uint32 id = strategy.hostPairs(c, _pair(480, TB, LOT, 482, TA, LOT), AUTO | (2 << 4));
        (FlipPair memory p,) = strategy.pairOf(c, id);
        assertEq(p.bidPos, 483, "probed past the taker's order and the ask's 482 (within the probes)");
        assertEq(p.askPos, 482);
    }

    function test_badPairs() public {
        vm.startPrank(account);
        // the bid at or above the ask
        vm.expectRevert(IFlipStrategy.BadPair.selector);
        strategy.hostPairs(c, _pair(490, TA, LOT, 491, TA, LOT), AUTO);
        vm.expectRevert(IFlipStrategy.BadPair.selector);
        strategy.hostPairs(c, _pair(490, TA + 1, LOT, 491, TA, LOT), AUTO);
        // one position
        vm.expectRevert(IFlipStrategy.BadPair.selector);
        strategy.hostPairs(c, _pair(490, TB, LOT, 490, TA, LOT), AUTO);
        // nothing in either leg
        vm.expectRevert(IFlipStrategy.BadPair.selector);
        strategy.hostPairs(c, _pair(490, TB, 0, 491, TA, 0), AUTO);
        // a reserved leg off the grid's maker part
        vm.expectRevert(IFlipStrategy.BadPair.selector);
        strategy.hostPairs(c, _pair(490, 1, 0, 491, TA, LOT), AUTO);
        // not whole pairs, or none
        vm.expectRevert(IFlipStrategy.BadPairs.selector);
        strategy.hostPairs(c, hex"00", AUTO);
        vm.expectRevert(IFlipStrategy.BadPairs.selector);
        strategy.hostPairs(c, "", AUTO);
        // a key, or no market's word
        vm.expectRevert(IFlipStrategy.UnknownMarket.selector);
        strategy.hostPairs(OloOps.key(c), _pair(490, TB, LOT, 491, TA, LOT), AUTO);
        vm.stopPrank();
        // the owner's, or an operator's (a delegate within its seat): anyone else NotOperator
        vm.prank(anyone);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.hostPairs(c, _pair(490, TB, LOT, 491, TA, LOT), AUTO);
        assertEq(strategy.nextPairId(), 0, "nothing hosted");
    }

    // --------------------------------------------------------------------------------------------- compounding

    /// A filled ask's quote proceeds, all of them, into the bid: the largest bid they escrow at its tick (the oracle's),
    /// from the account alone; the ask's position is free, the bid named in the return.
    function test_aFilledAskCompoundsIntoTheLiveBid() public {
        uint32 id = _hostOne(500, LOT, 501, LOT);
        _buy(501, TA, LOT);
        uint256 ownerQuote = quote.balanceOf(account);
        (uint256 rest, uint256 stored) = _flip(id, 0);
        uint256 expected = _largestBid(_qd(LOT, TB) + _qd(LOT, TA), TB);
        assertGt(expected, 2 * LOT, "the spread buys more base back");
        assertEq(rest, REST_KNOWN | REST_BID | 500);
        assertEq(stored, expected);
        assertEq(_open(500), expected, "the bid grown in place");
        (,, uint256 filled,,) = _order(501);
        assertEq(filled + _open(501), 0, "the ask claimed whole");
        assertEq(quote.balanceOf(account), ownerQuote, "the wallet untouched");
        assertEq(_free(baseId), 0);
        // what stays: the maker's share of the fee and what a unit of the bid more would have needed
        assertLt(_free(quoteId), _qu(1, TB) + 100, "everything else compounded");
        (FlipPair memory p, bool live) = strategy.pairOf(c, id);
        assertTrue(live, "the pair lives on with an empty ask leg");
        assertEq(p.askPos, 501);
    }

    /// A filled bid's base, all of it, into the ask.
    function test_aFilledBidMovesAllItsBaseIntoTheLiveAsk() public {
        uint32 id = _hostOne(502, LOT, 503, LOT);
        _sell(502, TB, LOT);
        (uint256 rest, uint256 stored) = _flip(id, 0);
        assertEq(rest, REST_KNOWN | 503);
        assertEq(stored, 2 * LOT);
        assertEq(_open(503), 2 * LOT);
        assertEq(_open(502), 0, "the bid claimed whole");
        assertEq(_free(baseId), 0, "all of the base");
    }

    /// A partial fill flips and the leg rests on with what is open.
    function test_aPartialFillFlipsAndTheLegRestsOn() public {
        uint32 id = _hostOne(504, LOT, 505, LOT);
        _buy(505, TA, LOT / 2);
        (, uint256 stored) = _flip(id, 0);
        assertEq(stored, _largestBid(_qd(LOT, TB) + _qd(LOT / 2, TA), TB));
        (, uint256 open, uint256 filled,,) = _order(505);
        _eq([open, filled], [LOT / 2, uint256(0)]);
    }

    /// A one-sided pair: the empty leg is rested at its position by the first flip, and a full round trip comes back
    /// with more base than it started with (sold high, bought back low, all of it).
    function test_aOneSidedPairRoundTripsAndCompounds() public {
        uint32 id = _hostOne(506, 0, 507, LOT);
        assertEq(_open(506), 0);
        _buy(507, TA, LOT);
        (uint256 rest, uint256 stored) = _flip(id, 0);
        assertEq(rest, REST_KNOWN | REST_BID | 506);
        assertEq(stored, _largestBid(_qd(LOT, TA), TB));
        _sell(506, TB, stored);
        uint256 bought = stored;
        (rest, stored) = _flip(id, 0);
        assertEq(rest, REST_KNOWN | 507);
        assertEq(stored, bought, "the base, all of it");
        assertGt(stored, LOT, "compounded");
        assertEq(_free(baseId), 0);
    }

    /// Both legs filled: the bid's base into the ask, the ask's proceeds into the bid, two Flipped, one call.
    function test_bothLegsFilledFlipBothWays() public {
        uint32 id = _hostOne(508, LOT, 509, LOT);
        _buy(509, TA, LOT / 2);
        _sell(508, TB, LOT / 4);
        vm.recordLogs();
        (uint256 rest,) = _flip(id, 0);
        uint256 flipped;
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(strategy) && logs[i].topics[0] == IFlipStrategy.Flipped.selector) ++flipped;
        }
        assertEq(flipped, 2);
        assertEq(rest, REST_KNOWN | REST_BID | 508, "the bid, grown last");
        assertEq(_open(509), LOT / 2 + LOT / 4, "the ask's open part and the bid's base");
        assertEq(_open(508), _largestBid(_qd(LOT - LOT / 4, TB) + _qd(LOT / 2, TA), TB));
        assertEq(_free(baseId), 0);
    }

    /// Nothing to flip is no revert: no pair, no fill, or a cancelled pair returns 0 and changes nothing.
    function test_nothingToFlipReturnsZero() public {
        (uint256 rest, uint256 stored) = _flip(7, 0);
        assertEq(rest + stored, 0, "no pair");
        uint32 id = _hostOne(510, LOT, 511, LOT);
        (rest, stored) = _flip(id, 0);
        assertEq(rest + stored, 0, "no fill");
    }

    /// A fill below `minEligibleFilled` of a leg still open waits; past it, it flips. A leg filled whole flips
    /// whatever its fill.
    function test_belowTheEligibleFillWaits() public {
        vm.prank(account);
        strategy.setPolicy(FlipPolicy({enabled: true, minEligibleFilled: uint112(LOT / 2)}));
        uint32 id = _hostOne(512, LOT, 513, LOT / 4);
        _sell(512, TB, LOT / 4);
        (uint256 rest,) = _flip(id, 0);
        assertEq(rest, 0, "a quarter of the bid: waits");
        _sell(512, TB, LOT / 4);
        (rest,) = _flip(id, 0);
        assertEq(rest, REST_KNOWN | 513, "half: flips");
        assertEq(_open(513), LOT / 4 + LOT / 2);
        // the ask of a quarter filled whole flips below the floor
        uint32 small = _hostOne(514, 0, 515, LOT / 4);
        _buy(515, TA, LOT / 4);
        (rest,) = _flip(small, 0);
        assertEq(rest, REST_KNOWN | REST_BID | 514);
    }

    /// A fill too small to rest on the other side (worth less than minQuote there) never reverts a flip: an open
    /// leg's waits, a filled leg's is claimed into the account and the pair lives on.
    function test_aFillTooSmallToRestNeverReverts() public {
        // one base wei at TA is worth one quote wei; its proceeds buy one base wei at TB, worth 0.9999: below minQuote 1
        uint32 id = _hostOne(516, 0, 517, 1);
        _buy(517, TA, 1);
        (uint256 rest, uint256 stored) = _flip(id, 0);
        assertEq(rest + stored, 0);
        assertEq(_open(516), 0, "no bid rested");
        (,, uint256 filled,,) = _order(517);
        assertEq(filled, 0, "the filled ask claimed into the account");
        assertEq(_free(quoteId), _qd(1, TA));
        (, bool live) = strategy.pairOf(c, id);
        assertTrue(live);
    }

    /// A market whose least resting order is worth 0.5 quote units (5e5 quote wei), for the size rules below.
    function _bigMinQuote() internal {
        m = book.listMarketQuote(address(base), address(quote), 50, 6, 5e5, 0);
        c = book.configOf(m);
    }

    /// An ask filled whole, then a small fill on its bid: the bid's base would rest the ask below the market's
    /// minimum, which the book refuses (the modify, and the flip with it, would revert). The ask is left as it is and
    /// claimed, its proceeds still flip into the bid, and the bid's own small fill goes to the account with the bid's
    /// modify. Anyone selling dust into the bid could otherwise block the pair's flip until the bid filled more.
    function test_aSmallFillIntoAFilledLegNeverReverts() public {
        _bigMinQuote();
        uint32 id = _hostOne(562, 4 * LOT, 563, 2 * LOT);
        _buy(563, TA, 2 * LOT);
        _sell(562, TB, 1e5);
        (uint256 rest, uint256 stored) = _flip(id, 0);
        assertEq(rest, REST_KNOWN | REST_BID | 562, "the ask's proceeds into the bid");
        assertEq(stored, _largestBid(_qd(4 * LOT - 1e5, TB) + _qd(2 * LOT, TA), TB));
        (, uint256 open, uint256 filled,,) = _order(563);
        assertEq(open + filled, 0, "the ask not resized: its fills claimed, nothing open");
        (, open, filled,,) = _order(562);
        _eq([open, filled], [stored, uint256(0)], "the bid grown, its own fill paid by the modify");
        assertEq(_free(baseId), 1e5, "the bid's small fill in the account");
        (, bool live) = strategy.pairOf(c, id);
        assertTrue(live);
        // the next fill that is worth the minimum flips into the empty ask as ever
        _sell(562, TB, LOT);
        (rest,) = _flip(id, 0);
        assertEq(rest, REST_KNOWN | 563, "the ask re-created from the bid's base");
    }

    /// An ask left with dust open (below the minimum) and a small fill on its bid: the sum is still below the minimum,
    /// so the ask is not modified (the book would refuse it) and the bid's fill waits; nothing reverts.
    function test_aDustLegIsNotResized() public {
        _bigMinQuote();
        uint32 id = _hostOne(564, 4 * LOT, 565, 2 * LOT);
        _buy(565, TA, 2 * LOT - 2e5);
        _sell(564, TB, 1e5);
        (uint256 rest,) = _flip(id, 0);
        assertEq(rest, REST_KNOWN | REST_BID | 564, "the ask's proceeds into the bid");
        (, uint256 open,,,) = _order(565);
        assertEq(open, 2e5, "the ask's dust left as it was");
    }

    /// The flip runs on the account alone: no allowance, and the wallet is never asked.
    function test_aFlipNeedsNoAllowance() public {
        uint32 id = _hostOne(518, LOT, 519, LOT);
        vm.startPrank(account);
        base.approve(address(broker), 0);
        quote.approve(address(broker), 0);
        vm.stopPrank();
        _buy(519, TA, LOT);
        (, uint256 stored) = _flip(id, 0);
        assertGt(stored, LOT);
        _sell(518, TB, stored);
        (, stored) = _flip(id, 0);
        assertGt(stored, LOT);
        _noResidue();
    }

    /// Anyone may flip, and the result is the pair's whoever calls; the caller's balances do not move.
    function test_anyoneFlips() public {
        uint32 id = _hostOne(520, LOT, 521, LOT);
        _sell(520, TB, LOT);
        address stranger = address(0x5EED);
        vm.deal(stranger, 1 ether);
        vm.prank(stranger);
        (uint256 rest, uint256 stored) = strategy.flip(c, id, 999, 0);
        assertEq(rest, REST_KNOWN | 521);
        assertEq(stored, 2 * LOT);
        assertEq(stranger.balance, 1 ether);
        assertEq(quote.balanceOf(stranger) + base.balanceOf(stranger), 0);
        vm.prank(stranger);
        vm.expectRevert(IBroker.NotAuthorized.selector);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 610, 0));
    }

    /// Flipped lays out the leg it grew.
    function test_flippedLaysOutTheLeg() public {
        uint32 id = _hostOne(522, LOT, 523, LOT);
        _sell(522, TB, LOT);
        vm.recordLogs();
        _flip(id, 0);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(strategy) || logs[i].topics[0] != IFlipStrategy.Flipped.selector) continue;
            assertEq(logs[i].topics[1], bytes32(uint256(uint160(anyone))), "the caller");
            assertEq(logs[i].topics[2], bytes32(uint256(id)), "the pair");
            uint256 w = abi.decode(logs[i].data, (uint256));
            assertEq(w & ((1 << 26) - 1), TA, "tick");
            assertEq(w >> 26 & 1, 0, "an ask");
            assertEq(w >> 27 & ((1 << 112) - 1), 2 * LOT, "stored");
            assertEq(w >> 139 & 31, 0, "bits 139-143 clear");
            assertEq(w >> 144 & type(uint32).max, 523, "position");
            assertEq(w >> 176 & type(uint32).max, m, "market id");
            assertEq(w >> 208 & type(uint16).max, c.version(), "version");
            assertEq(w >> 224 & type(uint16).max, c.version(), "the fills' version: the same");
            assertEq(w >> 240, 0, "bits 240-255 clear");
            seen = true;
        }
        assertTrue(seen);
    }

    // ------------------------------------------------------------------------------------------ re-create, probe

    /// A leg the owner cancelled through the clone is the pair's still: the other leg's flip rests it again.
    function test_aLegCancelledThroughTheCloneIsRecreated() public {
        uint32 id = _hostOne(524, LOT, 525, LOT);
        vm.prank(account);
        broker.cancel(OloOps.key(c), c.tagCarried() | 524, Settlement.Internal);
        assertEq(_open(524), 0);
        _buy(525, TA, LOT);
        (uint256 rest, uint256 stored) = _flip(id, 0);
        assertEq(rest, REST_KNOWN | REST_BID | 524, "re-created where it was");
        assertEq(stored, _largestBid(_qd(LOT, TA), TB), "from the proceeds alone");
    }

    /// A busy leg position: without probes the flip reverts (a router skips it), with them the leg rests past it and
    /// the pair follows.
    function test_aBusyPositionIsProbedPastAndThePairFollows() public {
        uint32 id = _hostOne(526, 0, 528, LOT);
        vm.prank(taker);
        book.place(OloOps.key(c), OloOps.placeW(true, T - 5000, LOT, 526, uint8(SettleFlags.WALLET)));
        _buy(528, TA, LOT);
        vm.prank(anyone);
        vm.expectRevert(IOloBookBase.SlotBusy.selector);
        strategy.flip(c, id, 0, 0);
        vm.recordLogs();
        (uint256 rest,) = _flip(id, 3);
        assertEq(rest, REST_KNOWN | REST_BID | 529, "past the ask's 528 (within the probes)");
        (FlipPair memory p,) = strategy.pairOf(c, id);
        assertEq(p.bidPos, 529, "linked where it landed");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool set;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(strategy) && logs[i].topics[0] == IFlipStrategy.PairSet.selector) {
                set = true;
            }
        }
        assertTrue(set, "PairSet for the move");
        // the taker's order at 526 is no leg of the pair: a later flip leaves it alone
        (,,,, address maker) = _order(526);
        assertEq(maker, taker);
    }

    /// An order of the clone at a leg's position that is not the leg (another side or tick) is not the pair's.
    function test_aForeignOrderAtALegPositionIsNotTheLeg() public {
        uint32 id = _hostOne(529, 0, 530, LOT);
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(true, TB - 1, LOT, 529, AUTO));
        _buy(530, TA, LOT);
        (uint256 rest,) = _flip(id, 2);
        // past the clone's other order, and past the ask's position too, which its claim freed: never both legs in one
        assertEq(rest, REST_KNOWN | REST_BID | 531, "rested past the clone's other order and the ask's position");
        (FlipPair memory p,) = strategy.pairOf(c, id);
        _eq([uint256(p.bidPos), p.askPos], [uint256(531), 530]);
        (uint256 tick, uint256 open,,,) = _order(529);
        _eq([tick, open], [TB - 1, LOT], "left as it was");
    }

    // ------------------------------------------------------------------------------------------------- cancel

    /// Cancel takes both legs together, fills and all, and ends the pair: no flip re-creates it.
    function test_cancelCancelsBothLegsTogether() public {
        uint32 id = _hostOne(532, LOT, 533, LOT);
        _buy(533, TA, LOT / 2);
        uint256 ownerBase = base.balanceOf(account);
        uint256 ownerQuote = quote.balanceOf(account);
        uint32[] memory ids = new uint32[](1);
        ids[0] = id;
        vm.recordLogs();
        vm.prank(account);
        strategy.cancelPairs(c, ids, Settlement.OwnerWallet);
        assertEq(_open(532) + _open(533), 0, "both legs");
        (,, uint256 filled,,) = _order(533);
        assertEq(filled, 0, "the fill settled too");
        assertEq(base.balanceOf(account), ownerBase + LOT / 2, "the ask's open base");
        assertGt(quote.balanceOf(account), ownerQuote + _qd(LOT / 2, TA), "the bid's quote and the ask's proceeds");
        (, bool live) = strategy.pairOf(c, id);
        assertFalse(live);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(strategy)) {
                assertEq(logs[i].topics[0], IFlipStrategy.PairCancelled.selector);
                assertEq(logs[i].topics[1], bytes32(uint256(id)));
                seen = true;
            }
        }
        assertTrue(seen);
        (uint256 rest, uint256 stored) = _flip(id, 0);
        assertEq(rest + stored, 0, "nothing to flip");
        vm.prank(account);
        assertEq(strategy.cancelPairs(c, ids, Settlement.Internal), 0, "an ended pair is skipped, not a revert");
    }

    /// Several pairs at once, a one-sided one among them; to the account; the owner's alone.
    function test_cancelManyPairs() public {
        _hostOne(534, LOT, 535, LOT);
        _hostOne(536, 0, 537, LOT);
        uint32[] memory ids = new uint32[](2);
        ids[0] = 0;
        ids[1] = 1;
        vm.prank(anyone);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.cancelPairs(c, ids, Settlement.Internal);
        vm.prank(account);
        strategy.cancelPairs(c, ids, Settlement.Internal);
        assertEq(_open(534) + _open(535) + _open(537), 0);
        assertEq(_free(baseId), 2 * LOT, "the asks' base in the account");
    }

    // -------------------------------------------------------------------------------------------------- amend

    /// An amend flips what is pending first (whatever the floor), then moves the legs; amount 0 keeps a leg's size.
    function test_amendFlipsFirstThenMovesTheLegs() public {
        vm.prank(account);
        strategy.setPolicy(FlipPolicy({enabled: true, minEligibleFilled: uint112(LOT)}));
        uint32 id = _hostOne(538, LOT, 539, LOT);
        _buy(539, TA, LOT / 2);
        uint256 grown = _largestBid(_qd(LOT, TB) + _qd(LOT / 2, TA), TB);
        vm.prank(account);
        strategy.amendPair(c, id, TB - 100, 0, TA + 100, 0, AUTO);
        (uint256 tick, uint256 open,,,) = _order(538);
        _eq([tick, open], [TB - 100, grown], "flipped, then moved");
        (tick, open,,,) = _order(539);
        _eq([tick, open], [TA + 100, LOT / 2]);
        (FlipPair memory p,) = strategy.pairOf(c, id);
        _eq([uint256(p.bidTick), p.askTick], [TB - 100, TA + 100]);
    }

    /// An amend resizes a leg that rests and rests one that does not.
    function test_amendResizesAndFillsAnEmptyLeg() public {
        uint32 id = _hostOne(540, 0, 541, LOT);
        vm.prank(account);
        strategy.amendPair(c, id, TB, 2 * LOT, TA, 3 * LOT, AUTO);
        assertEq(_open(540), 2 * LOT, "the empty bid rested");
        assertEq(_open(541), 3 * LOT, "the ask grown");
        vm.prank(account);
        strategy.amendPair(c, id, TB, LOT / 2, TA, 0, 0);
        assertEq(_open(540), LOT / 2, "shrunk: the refund to the account");
        assertEq(_free(quoteId), _qd(2 * LOT, TB) - _qu(LOT / 2, TB));
    }

    function test_amendRefusals() public {
        uint32 id = _hostOne(542, LOT, 543, LOT);
        vm.startPrank(account);
        vm.expectRevert(IFlipStrategy.BadPair.selector);
        strategy.amendPair(c, id, TA, 0, TA, 0, 0);
        vm.expectRevert(IFlipStrategy.NoPair.selector);
        strategy.amendPair(c, id + 1, TB, 0, TA, 0, 0);
        vm.stopPrank();
        vm.prank(anyone);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.amendPair(c, id, TB, 0, TA, 0, 0);
    }

    // ------------------------------------------------------------------------------------------------- policy

    function test_disabledBadProbesAndAKey() public {
        uint32 id = _hostOne(544, LOT, 545, LOT);
        _sell(544, TB, LOT);
        vm.prank(account);
        strategy.setPolicy(FlipPolicy({enabled: false, minEligibleFilled: 0}));
        vm.prank(anyone);
        vm.expectRevert(IFlipStrategy.FlipDisabled.selector);
        strategy.flip(c, id, 0, 0);
        vm.prank(account);
        strategy.setPolicy(FlipPolicy({enabled: true, minEligibleFilled: 0}));
        vm.prank(anyone);
        vm.expectRevert(IFlipStrategy.BadProbes.selector);
        strategy.flip(c, id, 0, 16);
        vm.prank(anyone);
        vm.expectRevert(IFlipStrategy.UnknownMarket.selector);
        strategy.flip(OloOps.key(c), id, 0, 0);
    }

    function test_thePolicyRoundTrips() public {
        FlipPolicy memory p = FlipPolicy({enabled: true, minEligibleFilled: 12_345});
        vm.prank(account);
        strategy.setPolicy(p);
        assertEq(abi.encode(strategy.policy()), abi.encode(p));
        p = FlipPolicy({enabled: false, minEligibleFilled: 0});
        vm.prank(account);
        strategy.setPolicy(p);
        assertEq(abi.encode(strategy.policy()), abi.encode(p), "a cleared floor reads back 0");
        vm.prank(anyone);
        vm.expectRevert(IClone.NotOwner.selector);
        strategy.setPolicy(p);
    }

    function test_thePauseAndAnExpiredSeatStopAFlip() public {
        uint32 id = _hostOne(546, LOT, 547, LOT);
        _sell(546, TB, LOT);
        vm.prank(account);
        broker.setPaused(true);
        vm.prank(anyone);
        vm.expectRevert(IBroker.Paused.selector);
        strategy.flip(c, id, 0, 0);
        vm.prank(account);
        broker.setPaused(false);
        vm.warp(block.timestamp + 31 days);
        vm.prank(anyone);
        vm.expectRevert(IBroker.DelegateExpired.selector);
        strategy.flip(c, id, 0, 0);
        (,, uint256 filled,,) = _order(546);
        assertEq(filled, LOT, "the pair as it was");
    }

    /// A pair hosted before a fee change moves into the current version when a flip names its version's tag: both legs
    /// settled in their version, the ask's proceeds compounded into the bid, the ask's open part rested again, both at
    /// their positions in the current version, the pair the current version's from then on. Named by its own C the flip
    /// is UnknownMarket, and without the tag it names the current version's pair id, none.
    function test_anOlderVersionsPairMovesIntoTheCurrentVersion() public {
        uint32 id = _hostOne(548, LOT, 549, LOT);
        _buy(549, TA, LOT / 2);
        MarketWord old = c;
        _setMarketFee(100);
        vm.prank(anyone);
        vm.expectRevert(IFlipStrategy.UnknownMarket.selector);
        strategy.flip(old, id, 0, 0);
        (uint256 rest, uint256 stored) = _flip(id, 0);
        assertEq(rest + stored, 0, "no such pair in the current version");
        vm.recordLogs();
        vm.prank(anyone);
        (rest, stored) = strategy.flip(c, _orderId(old, id), 0, 0);
        uint256 grown = _largestBid(_qd(LOT, TB) + _qd(LOT / 2, TA), TB);
        assertEq(rest, REST_KNOWN | REST_BID | 548, "the bid leg, grown, in the current version");
        assertEq(stored, grown);
        (, uint256 open, uint256 filled,,) = book.orderOf(old, 548);
        assertEq(open + filled, 0, "the older bid settled");
        (, open, filled,,) = book.orderOf(old, 549);
        assertEq(open + filled, 0, "the older ask settled");
        (uint256 tick, uint256 bidOpen,, bool isBid, address maker) = book.orderOf(c, 548);
        _eq([tick, bidOpen], [TB, grown], "the bid leg");
        assertTrue(isBid);
        assertEq(maker, address(broker));
        (tick, open,, isBid, maker) = book.orderOf(c, 549);
        _eq([tick, open], [TA, LOT / 2], "the ask leg's open part, rested again");
        assertFalse(isBid);
        assertEq(maker, address(broker));
        (FlipPair memory p, bool live) = strategy.pairOf(c, id);
        assertTrue(live, "the current version's pair");
        _eq([uint256(p.bidPos), p.askPos], [uint256(548), 549]);
        (, live) = strategy.pairOf(old, id);
        assertFalse(live, "no longer the older version's");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 sets;
        uint256 flips;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(strategy)) continue;
            uint256 w = abi.decode(logs[i].data, (uint256));
            assertEq(w >> 208 & type(uint16).max, c.version(), "the current version");
            if (logs[i].topics[0] == IFlipStrategy.PairSet.selector) {
                ++sets;
            } else if (logs[i].topics[0] == IFlipStrategy.Flipped.selector) {
                assertEq(w >> 224 & type(uint16).max, old.version(), "the fills' version: the older one");
                assertEq(w >> 26 & 1, 1, "the bid leg grew");
                ++flips;
            }
        }
        _eq([sets, flips], [uint256(1), 1], "one PairSet, one Flipped");
        // again with the tag: no pair there now; the current version's pair has nothing to flip yet
        vm.prank(anyone);
        (rest, stored) = strategy.flip(c, _orderId(old, id), 0, 0);
        assertEq(rest + stored, 0);
        (rest, stored) = _flip(id, 0);
        assertEq(rest + stored, 0);
        // and it flips on in the current version
        _buy(549, TA, LOT / 2);
        (rest,) = _flip(id, 0);
        assertEq(rest, REST_KNOWN | REST_BID | 548);
        assertEq(_open(548), _largestBid(_qd(grown, TB) + _qd(LOT / 2, TA), TB));
    }

    /// A one-sided pair of an older version, its ask filled whole: the bid leg rests from the proceeds in the current
    /// version, the empty ask stays the pair's (reserved) and is re-created by the next flip, there.
    function test_anOlderVersionsOneSidedPairMovesAndRoundTrips() public {
        uint32 id = _hostOne(550, 0, 551, LOT);
        _buy(551, TA, LOT);
        MarketWord old = c;
        _setMarketFee(100);
        vm.prank(anyone);
        (uint256 rest, uint256 stored) = strategy.flip(c, _orderId(old, id), 0, 0);
        assertEq(rest, REST_KNOWN | REST_BID | 550);
        assertEq(stored, _largestBid(_qd(LOT, TA), TB));
        assertEq(_open(551), 0, "nothing at the ask leg in the current version");
        (FlipPair memory p, bool live) = strategy.pairOf(c, id);
        assertTrue(live);
        _eq([uint256(p.bidPos), p.askPos], [uint256(550), 551], "the reserved leg keeps its position");
        _sell(550, TB, stored);
        (rest, stored) = _flip(id, 0);
        assertEq(rest, REST_KNOWN | 551, "the ask re-created in the current version");
        (uint256 tick,,, bool isBid,) = book.orderOf(c, 551);
        assertEq(tick, TA);
        assertFalse(isBid);
    }

    /// An older version's pair with nothing to flip stays where it is (its legs fill there); a tag no version has, or a
    /// version past the current one, names no pair; the owner cancels it in its version.
    function test_anOlderVersionsPairWithoutAFillStaysAndCancels() public {
        uint32 id = _hostOne(552, LOT, 553, LOT);
        MarketWord old = c;
        _setMarketFee(100);
        vm.prank(anyone);
        (uint256 rest, uint256 stored) = strategy.flip(c, _orderId(old, id), 0, 0);
        assertEq(rest + stored, 0, "nothing to flip: nothing moves");
        (, bool live) = strategy.pairOf(old, id);
        assertTrue(live);
        _eq([_openIn(old, 552), _openIn(old, 553)], [LOT, LOT], "its legs as they were");
        // its ask fills in its version; a forged tag (another market's id bits) and a later version name nothing
        _buyIn(old, 553, TA, LOT);
        vm.startPrank(anyone);
        (rest, stored) = strategy.flip(c, _orderId(old, id) ^ (uint256(1) << 220), 0, 0);
        assertEq(rest + stored, 0, "a forged tag");
        (rest, stored) = strategy.flip(c, uint256(id) | (uint256(MarketWord.unwrap(c) >> 174) + (1 << 34)) << 206, 0, 0);
        assertEq(rest + stored, 0, "a later version");
        vm.stopPrank();
        uint32[] memory ids = new uint32[](1);
        ids[0] = id;
        vm.prank(account);
        strategy.cancelPairs(old, ids, Settlement.Internal);
        assertEq(_openIn(old, 552) + _openIn(old, 553), 0);
        (, live) = strategy.pairOf(old, id);
        assertFalse(live);
    }

    /// A pair moves only through a seat that may cancel: a seat without it reverts the move (a router skips it), and
    /// the pair stays in its version.
    function test_aMoveNeedsTheCancelAction() public {
        uint32 id = _hostOne(554, LOT, 555, LOT);
        _buy(555, TA, LOT);
        MarketWord old = c;
        _setMarketFee(100);
        vm.prank(account);
        broker.updateDelegate(
            address(strategy), true, Acts.PLACE | Acts.MODIFY | Acts.CLAIM, uint64(block.timestamp + 1 days)
        );
        vm.prank(anyone);
        vm.expectRevert();
        strategy.flip(c, _orderId(old, id), 0, 0);
        (, bool live) = strategy.pairOf(old, id);
        assertTrue(live);
    }

    // ------------------------------------------------------------------------------------------------- fuzz

    /// Any pair, any fills on either leg: a flip never asks the wallet, never reverts on the account (it holds nothing
    /// spare), moves all of the bid's base into the ask, and leaves at most the fee share and a bid unit's rounding of
    /// the ask's proceeds.
    function testFuzz_aFlipCompoundsWithinRounding(
        uint96 bidAmount,
        uint96 askAmount,
        uint16 bidSteps,
        uint16 askSteps,
        uint96 bidFill,
        uint96 askFill
    ) public {
        // legs the market lets rest (minQuote 1 near a price of 1.0), or empty
        bidAmount = uint96(bound(bidAmount, 0, 1e24));
        if (bidAmount < 1000) bidAmount = 0;
        askAmount = uint96(bound(askAmount, bidAmount == 0 ? 1000 : 0, 1e24));
        if (askAmount < 1000) askAmount = 0;
        uint256 tb = T - bound(bidSteps, 1, 20_000);
        uint256 ta = T + bound(askSteps, 0, 20_000);
        uint32 id = _host(_pair(600, tb, bidAmount, 601, ta, askAmount));
        uint256 bidOpen = _open(600);
        uint256 askOpen = _open(601);
        // takes the book lets through (a sell of a few wei is below its fee)
        bidFill = uint96(bound(bidFill, 0, bidOpen));
        if (bidFill < 1000) bidFill = 0;
        askFill = uint96(bound(askFill, 0, askOpen));
        if (askFill < 1000) askFill = 0;
        if (bidFill != 0) _sell(600, tb, bidFill);
        if (askFill != 0) _buy(601, ta, askFill);
        (,, uint256 bidFilled,,) = _order(600);
        (,, uint256 askFilled,,) = _order(601);
        uint256 askRests = _open(601);
        uint256 ownerBase = base.balanceOf(account);
        uint256 ownerQuote = quote.balanceOf(account);
        uint256 free0 = _free(quoteId);
        _flip(id, 0);
        assertEq(base.balanceOf(account), ownerBase, "base wallet");
        assertEq(quote.balanceOf(account), ownerQuote, "quote wallet");
        (,, uint256 bidPending,,) = _order(600);
        (,, uint256 askPending,,) = _order(601);
        if (bidFilled != 0 && bidPending == 0) {
            // all of the bid's base: in the ask, or (what its units drop, or a fill too small to rest) in the account
            assertEq(_free(baseId) + _open(601), askRests + bidFilled, "the base, all of it");
        }
        if (askFilled != 0 && askPending == 0 && _open(600) != 0) {
            // what stays: the fee shares (a 50 ppm fee here), a unit of the bid's rounding and a wei each way
            (uint256 q,) = OloMath.toUnits(_open(600));
            assertLe(
                _free(quoteId) - free0,
                _qd(askFilled, ta) / 10_000 + _qd(bidFilled, tb) / 10_000 + _qu(OloMath.pow10(q), tb) + _qu(1, tb) + 3,
                "the proceeds compounded"
            );
        }
    }

    // ----------------------------------------------------------------------------------------------- factory

    /// One strategy per clone: a second is StrategyExists, by `create` or by a module, and `strategyOf` names it.
    function test_oneStrategyPerClone() public {
        assertEq(flips.strategyOf(address(broker)), address(strategy));
        vm.prank(account);
        vm.expectRevert(IFlipStrategyFactory.StrategyExists.selector);
        flips.create(address(broker));
        ModuleSetup[] memory modules = new ModuleSetup[](2);
        modules[0] = ModuleSetup({
            factory: address(flips),
            init: "",
            value: 0,
            expiry: uint64(block.timestamp + 1 days),
            allMarkets: true,
            actions: 0
        });
        modules[1] = modules[0];
        vm.prank(account);
        vm.expectRevert(IFlipStrategyFactory.StrategyExists.selector);
        factory.createWith(new DelegateInit[](0), modules);
    }

    /// A clone and its strategy in one transaction, seated and with its policy; it hosts pairs at once.
    function test_aCloneAndItsStrategyInOneTransaction() public {
        FlipPolicy memory p = FlipPolicy({enabled: true, minEligibleFilled: uint112(LOT / 10)});
        ModuleSetup[] memory modules = new ModuleSetup[](1);
        modules[0] = ModuleSetup({
            factory: address(flips),
            init: abi.encode(p),
            value: 0,
            expiry: uint64(block.timestamp + 365 days),
            allMarkets: true,
            actions: SEAT
        });
        vm.prank(account);
        (address second, address[] memory made) = factory.createWith(new DelegateInit[](0), modules);
        FlipStrategy s = FlipStrategy(made[0]);
        assertEq(flips.strategyOf(second), address(s));
        assertEq(s.broker(), second);
        assertEq(abi.encode(s.policy()), abi.encode(p));
        assertEq(s.owner(), account);
        vm.startPrank(account);
        base.approve(second, type(uint256).max);
        quote.approve(second, type(uint256).max);
        s.hostPairs(c, _pair(700, TB, LOT, 701, TA, LOT), AUTO);
        vm.stopPrank();
        (, uint256 open,,, address maker) = book.orderOf(c, 700);
        assertEq(open, LOT);
        assertEq(maker, second);
    }

    function test_noNativeCurrency() public {
        ModuleSetup[] memory modules = new ModuleSetup[](1);
        modules[0] = ModuleSetup({
            factory: address(flips),
            init: "",
            value: 1,
            expiry: uint64(block.timestamp + 1 days),
            allMarkets: true,
            actions: 0
        });
        vm.deal(account, 1);
        vm.prank(account);
        vm.expectRevert(IFlipStrategyFactory.UnexpectedValue.selector);
        factory.createWith{value: 1}(new DelegateInit[](0), modules);
        vm.deal(anyone, 1);
        vm.prank(anyone);
        (bool ok,) = address(strategy).call{value: 1}("");
        assertFalse(ok, "a plain transfer is refused");
    }

    function test_theOwnerIsTheBrokersAndFixed() public {
        assertEq(strategy.owner(), broker.owner());
        assertEq(
            address(strategy).code,
            abi.encodePacked(
                hex"363d3d373d3d3d363d73", flips.implementation(), hex"5af43d82803e903d91602b57fd5bf3", account
            ),
            "EIP-1167, then the owner"
        );
        Broker other = Broker(factory.create(address(0xB0B)));
        vm.prank(account);
        vm.expectRevert(IFlipStrategyFactory.NotBrokerOwner.selector);
        flips.create(address(other));
        assertEq(FlipStrategy(flips.implementation()).owner(), address(1), "the implementation is no one's");
    }

    // ------------------------------------------------------------------------- exclusive legs, moved pairs, words

    /// Two pairs of one side and tick: a probe lands A's bid in B's free position. The position is A's from then on (the
    /// strategy records which pair rested each leg), so B's next flip rests B's bid apart instead of growing A's order:
    /// one pair's inventory is never sold at the other's price.
    function test_aLegLandedInAnotherPairsPositionIsNotThatPairs() public {
        uint32 a = _host(_pair(10, TB, LOT, 20, TA, 0));
        uint32 b = _host(_pair(11, TB, LOT, 21, TA + 100, 0));
        _sell(10, TB, LOT);
        _sell(11, TB, LOT);
        _flip(a, 0);
        _flip(b, 0);
        _buy(20, TA, LOT);
        vm.prank(taker);
        book.place(OloOps.key(c), OloOps.placeW(false, TA + 1000, LOT, 10, uint8(SettleFlags.WALLET)));
        (uint256 rest, uint256 stored) = _flip(a, 1);
        assertEq(rest, REST_KNOWN | REST_BID | 11, "A's bid probed into B's free position");
        (bool bound, uint32 owner) = strategy.legPairOf(c, 11);
        assertTrue(bound);
        assertEq(owner, a, "the position is A's");
        _buy(21, TA + 100, LOT);
        (rest,) = _flip(b, 1);
        assertEq(rest, REST_KNOWN | REST_BID | 12, "B's bid rests apart, not into A's order");
        (FlipPair memory pa,) = strategy.pairOf(c, a);
        (FlipPair memory pb,) = strategy.pairOf(c, b);
        _eq([uint256(pa.bidPos), pb.bidPos], [uint256(11), 12]);
        assertEq(_open(11), stored, "A's bid holds A's proceeds alone");
        (bound, owner) = strategy.legPairOf(c, 12);
        assertEq(owner, b);
        (bound,) = strategy.legPairOf(c, 13);
        assertFalse(bound, "no leg ever rested there");
    }

    /// hostPairs never links both legs in one position: a reserved ask beside a bid whose position someone holds, the
    /// bid's probes start past the ask's.
    function test_hostingNeverPutsBothLegsInOnePosition() public {
        vm.prank(taker);
        book.place(OloOps.key(c), OloOps.placeW(true, T - 5000, LOT, 640, uint8(SettleFlags.WALLET)));
        vm.prank(account);
        uint32 id = strategy.hostPairs(c, _pair(640, TB, LOT, 641, TA, 0), AUTO | (2 << 4));
        (FlipPair memory p,) = strategy.pairOf(c, id);
        _eq([uint256(p.bidPos), p.askPos], [uint256(642), 641]);
        assertEq(_open(641), 0, "the ask's reserved position left empty");
    }

    /// A pair a flip moved into the current version is cancelled there when the owner names its older version: a cancel
    /// list read before a fee change still pulls it, whoever flipped it since.
    function test_cancelFollowsAPairMovedIntoTheCurrentVersion() public {
        uint32 id = _hostOne(650, LOT, 651, LOT);
        _buy(651, TA, LOT / 2);
        MarketWord old = c;
        _setMarketFee(100);
        vm.prank(anyone);
        strategy.flip(c, _orderId(old, id), 0, 0);
        assertGt(_openIn(c, 650), 0, "moved: the bid rests in the current version");
        uint32[] memory ids = new uint32[](1);
        ids[0] = id;
        vm.recordLogs();
        vm.prank(account);
        assertEq(strategy.cancelPairs(old, ids, Settlement.Internal), 1, "followed into the current version");
        assertEq(_openIn(c, 650) + _openIn(c, 651), 0, "both legs cancelled where they rest");
        (, bool live) = strategy.pairOf(c, id);
        assertFalse(live);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 word =
            uint256(logs[logs.length - 1].data.length == 32 ? bytes32(logs[logs.length - 1].data) : bytes32(0));
        assertEq((word >> 208) & 0xffff, c.version(), "PairCancelled names the version it was cancelled in");
    }

    /// Ids live in neither the version named nor the current one (never hosted, cancelled already, listed twice) are
    /// skipped: one id never holds the others back, and the return counts what was cancelled.
    function test_cancelSkipsIdsLiveNowhere() public {
        uint32 a = _hostOne(652, LOT, 653, LOT);
        uint32 b = _hostOne(654, 0, 655, LOT);
        uint32[] memory ids = new uint32[](4);
        ids[0] = a;
        ids[1] = 999;
        ids[2] = b;
        ids[3] = a;
        vm.prank(account);
        assertEq(strategy.cancelPairs(c, ids, Settlement.Internal), 2);
        assertEq(_open(652) + _open(653) + _open(655), 0);
    }

    /// Sixteen busy positions block a leg's re-create (SlotBusy, the pair as it was); the owner moves the empty leg and
    /// flips in one call, so nothing takes the new position in between.
    function test_relocateUnblocksAPairWhosePositionsOthersHold() public {
        uint32 id = _hostOne(660, 0, 661, LOT);
        _squat(c, 660, 660);
        _squat(c, 662, 676);
        _buy(661, TA, LOT);
        vm.prank(anyone);
        vm.expectRevert(IOloBookBase.SlotBusy.selector);
        strategy.flip(c, id, 0, 15);
        vm.prank(anyone);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.relocatePair(c, id, 700, 661, 0);
        vm.prank(account);
        vm.expectRevert(IFlipStrategy.BadPair.selector);
        strategy.relocatePair(c, id, 661, 661, 0);
        vm.prank(account);
        (uint256 rest,) = strategy.relocatePair(c, id, 700, 661, 0);
        assertEq(rest, REST_KNOWN | REST_BID | 700, "the bid rested where the owner moved it");
        (FlipPair memory p,) = strategy.pairOf(c, id);
        _eq([uint256(p.bidPos), p.askPos], [uint256(700), 661]);
    }

    /// A pair of an older version whose positions in the current version others hold: its move reverts SlotBusy, so the
    /// owner relocates it, and it moves now, both legs at the new positions, its ask with no fill moved too.
    function test_relocateMovesAnOlderVersionsPairPastASquat() public {
        uint32 id = _hostOne(670, LOT, 671, LOT);
        _buy(671, TA, LOT / 2);
        MarketWord old = c;
        _setMarketFee(100);
        _squat(c, 670, 686);
        vm.prank(anyone);
        vm.expectRevert(IOloBookBase.SlotBusy.selector);
        strategy.flip(c, _orderId(old, id), 0, 15);
        vm.prank(account);
        (uint256 rest,) = strategy.relocatePair(old, id, 710, 711, 0);
        assertEq(rest, REST_KNOWN | REST_BID | 710, "the ask's proceeds into the bid, at its new position");
        assertEq(_openIn(c, 711), LOT / 2, "the ask's open part rested at its new position");
        (, bool live) = strategy.pairOf(old, id);
        assertFalse(live, "moved out of the older version");
        (FlipPair memory p,) = strategy.pairOf(c, id);
        _eq([uint256(p.bidPos), p.askPos], [uint256(710), 711]);
    }

    /// A word of an older version's tag but other bits (a version field patched into the current word) names no pair:
    /// cancelPairs ends nothing and cancels nothing under it, and the pair's own word still cancels it.
    function test_aWordWithAVersionsTagButOtherBitsNamesNoPair() public {
        uint32 id = _hostOne(690, LOT, 691, LOT);
        MarketWord old = c;
        _setMarketFee(100);
        MarketWord forged =
            MarketWord.wrap((MarketWord.unwrap(c) & ~(uint256(0xffff) << 208)) | (uint256(old.version()) << 208));
        assertTrue(MarketWord.unwrap(forged) != MarketWord.unwrap(old), "a forged word");
        (, bool live) = strategy.pairOf(forged, id);
        assertFalse(live, "no pair under it");
        uint32[] memory ids = new uint32[](1);
        ids[0] = id;
        vm.prank(account);
        assertEq(strategy.cancelPairs(forged, ids, Settlement.Internal), 0, "nothing ended");
        (, live) = strategy.pairOf(old, id);
        assertTrue(live, "still the older version's pair");
        assertEq(_openIn(old, 690), LOT, "its legs untouched");
        vm.prank(account);
        assertEq(strategy.cancelPairs(old, ids, Settlement.Internal), 1);
        assertEq(_openIn(old, 690) + _openIn(old, 691), 0, "cancelled under its own word");
    }

    /// An ask modified only to pay its own fills (the bid's dust adds no stored unit to it) did not grow: no Flipped for
    /// it, only the bid's that its proceeds grew.
    function test_anAskThatDidNotGrowIsNotLoggedAsFlipped() public {
        // an ask of 3e9 stores in units of 10 (q 1, its units below 2^30): 9 wei more adds no unit
        uint32 id = _hostOne(694, 2 * LOT, 695, 3000 * LOT);
        _buy(695, TA, 1000 * LOT);
        _sell(694, TB, 9);
        vm.recordLogs();
        (uint256 rest,) = _flip(id, 0);
        assertEq(rest, REST_KNOWN | REST_BID | 694, "the bid grew");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 flipped;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(strategy) && logs[i].topics[0] == IFlipStrategy.Flipped.selector) {
                ++flipped;
                assertTrue((uint256(bytes32(logs[i].data)) >> 26) & 1 == 1, "only the bid's");
            }
        }
        assertEq(flipped, 1);
        (, uint256 open,,,) = _order(695);
        assertEq(open, 2000 * LOT, "the ask kept its size");
    }

    /// A leg's own position busy, the other leg 2 positions on (the layout after a leg is probed past one order): the
    /// probes start past the other leg's, so two orders do not stop the pair. Stopping it takes its position and the 15
    /// past the other leg's, sixteen orders, as with the legs out of each other's reach.
    function test_twoOrdersDoNotStopAPairWhoseLegsSitTwoApart() public {
        uint32 id = _hostOne(720, 10 * LOT, 721, 0);
        _squat(c, 721, 721);
        _sell(720, TB, 10 * LOT);
        (uint256 rest,) = _flip(id, 15);
        assertEq(rest, REST_KNOWN | 722, "the ask probed past the order at 721");
        _squat(c, 720, 720);
        _buy(722, TA, _open(722));
        uint256 snap = vm.snapshotState();
        (rest,) = _flip(id, 15);
        assertEq(rest, REST_KNOWN | REST_BID | 723, "the bid past the ask's 722, not stopped by two orders");
        (FlipPair memory p,) = strategy.pairOf(c, id);
        _eq([uint256(p.bidPos), p.askPos], [uint256(723), 722]);
        (bool bound, uint32 pairId) = strategy.legPairOf(c, 723);
        assertTrue(bound && pairId == id, "the leg recorded where it landed");
        vm.revertToState(snap);
        _squat(c, 723, 736);
        snap = vm.snapshotState();
        (rest,) = _flip(id, 15);
        assertEq(rest, REST_KNOWN | REST_BID | 737, "the last probe lands");
        vm.revertToState(snap);
        _squat(c, 737, 737);
        vm.prank(anyone);
        vm.expectRevert(IOloBookBase.SlotBusy.selector);
        strategy.flip(c, id, 0, 15);
    }

    /// A word that differs from the market's C outside the tag (here the base token id's lowest bit) would read another
    /// pair's lane (pairs are keyed by C XOR a small index): every entry that takes a word refuses it, UnknownMarket,
    /// and no pair ends.
    function test_aWordWithOtherKeyBitsIsUnknownMarket() public {
        uint32 a = _hostOne(760, LOT, 761, LOT);
        _hostOne(762, LOT, 763, LOT);
        _hostOne(764, LOT, 765, LOT);
        MarketWord x = MarketWord.wrap(MarketWord.unwrap(c) ^ 1);
        vm.expectRevert(IFlipStrategy.UnknownMarket.selector);
        strategy.pairOf(x, a);
        vm.expectRevert(IFlipStrategy.UnknownMarket.selector);
        strategy.legPairOf(x, 760);
        uint32[] memory ids = new uint32[](1);
        ids[0] = a;
        vm.prank(account);
        vm.expectRevert(IFlipStrategy.UnknownMarket.selector);
        strategy.cancelPairs(x, ids, Settlement.Internal);
        vm.prank(account);
        vm.expectRevert(IFlipStrategy.UnknownMarket.selector);
        strategy.relocatePair(x, a, 800, 801, 0);
        for (uint32 id = a; id < a + 3; ++id) {
            (, bool live) = strategy.pairOf(c, id);
            assertTrue(live, "every pair intact");
        }
        // every bit outside the tag (174-223) is refused the same way
        for (uint256 bit; bit < 256; ++bit) {
            if (bit >= 174 && bit < 224) continue;
            vm.expectRevert(IFlipStrategy.UnknownMarket.selector);
            strategy.pairOf(MarketWord.wrap(MarketWord.unwrap(c) ^ (1 << bit)), a);
        }
    }

    /// A pair's move out of an older version at a q crossing: the bid's 3 wei of base would take the ask past 2^30
    /// units, where it stores less (1,073,741,820). The ask rests again at its open amount, the 3 wei stay in the
    /// account, no Flipped (no leg grew), and the return names the moved ask (a FLIPS hop follows it).
    function test_aMovedAskIsNotShrunkAtAQCrossing() public {
        uint256 open = (1 << 30) - 3;
        uint32 id = _hostOne(770, 10 * LOT, 771, open);
        _sell(770, TB, 3);
        MarketWord old = c;
        _setMarketFee(100);
        uint256 base0 = _free(baseId);
        vm.recordLogs();
        vm.prank(anyone);
        (uint256 rest, uint256 stored) = strategy.flip(c, _orderId(old, id), 0, 0);
        assertEq(_flippedLogs(), 0, "no leg grew");
        assertEq(_openIn(c, 771), open, "the ask at its open amount");
        assertEq(rest, REST_KNOWN | 771, "the moved ask named");
        assertEq(stored, open);
        assertEq(_free(baseId) - base0, 3, "the bid's 3 wei of base in the account");
        (, bool live) = strategy.pairOf(c, id);
        assertTrue(live, "moved into the current version");
    }

    /// The mirror for the bid: a bid of 2^30 - 1 wei that the ask's 3 wei of proceeds would take past 2^30 units rests
    /// again at its open amount, not 3 wei less; no Flipped; the return names it.
    function test_aMovedBidIsNotShrunkAtAQCrossing() public {
        uint256 open = (1 << 30) - 1;
        uint32 id = _host(_pair(780, T, open, 781, TA, 10 * LOT));
        assertEq(_open(780), open);
        _buy(781, TA, 3);
        MarketWord old = c;
        _setMarketFee(100);
        vm.recordLogs();
        vm.prank(anyone);
        (uint256 rest, uint256 stored) = strategy.flip(c, _orderId(old, id), 0, 0);
        assertEq(_flippedLogs(), 0, "no leg grew");
        assertEq(_openIn(c, 780), open, "the bid at its open amount");
        assertEq(rest, REST_KNOWN | REST_BID | 780, "the moved bid named");
        assertEq(stored, open);
    }

    // ------------------------------------------------------------------------------------------------ streams
    // hostPairs and cancelPairs of three pairs or more send their legs as one Stream operation of the clone's bulk (the
    // book's multicall): one Ops event for the legs, the pairs' events after it

    bytes32 internal constant OPS = keccak256("Ops(address,bytes)");
    bytes32 internal constant PLACED = keccak256("Placed(address,uint256)");
    bytes32 internal constant CANCELLED = keccak256("Cancelled(address,uint256)");

    /// How many of `logs` `emitter` logged with `topic`, and the index of the first (max: none).
    function _count(Vm.Log[] memory logs, address emitter, bytes32 topic)
        internal
        pure
        returns (uint256 n, uint256 first)
    {
        first = type(uint256).max;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == topic) {
                if (n == 0) first = i;
                ++n;
            }
        }
    }

    /// A leg as the book holds it: the clone's, on its side, at its tick, `open` base wei open; bound to `pairId`.
    function _legIs(uint32 pos, bool isBid, uint256 tick, uint256 open, uint32 pairId) internal view {
        (uint256 t, uint256 o,, bool b, address maker) = _order(pos);
        assertEq(maker, address(broker), "the clone's");
        assertEq(b, isBid, "its side");
        assertEq(t, tick, "its tick");
        assertEq(o, open, "its open amount");
        (bool bound, uint32 bp) = strategy.legPairOf(c, pos);
        assertTrue(bound && bp == pairId, "bound to its pair");
    }

    function _threePairs(uint32 from) internal pure returns (bytes memory) {
        return bytes.concat(
            _pair(from, TB, LOT, from + 1, TA, LOT),
            _pair(from + 2, TB - 1, LOT, from + 3, TA + 1, 0),
            _pair(from + 4, TB - 2, 0, from + 5, TA + 2, LOT)
        );
    }

    /// Three pairs at exact positions are one stream: each leg rests on its own side and tick, bound to its pair (a
    /// reserved leg holds nothing); the book logs one Ops event and no Placed, the strategy's PairSet events after it;
    /// AUTO pulls once a token; a streamed pair flips as any other.
    function test_threePairsAreHostedAsOneStream() public {
        vm.expectCall(address(broker), abi.encodeWithSelector(IOloPayCallback.oloPayCallback.selector), 2);
        vm.recordLogs();
        uint32 first = _host(_threePairs(900));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (uint256 ops, uint256 opsAt) = _count(logs, address(book), OPS);
        (uint256 placed,) = _count(logs, address(book), PLACED);
        (uint256 sets, uint256 setAt) = _count(logs, address(strategy), IFlipStrategy.PairSet.selector);
        assertEq(ops, 1, "one stream");
        assertEq(placed, 0, "no Placed: the legs are in the Ops event");
        assertEq(sets, 3);
        assertGt(setAt, opsAt, "the pairs logged after their legs");
        _legIs(900, true, TB, LOT, first);
        _legIs(901, false, TA, LOT, first);
        _legIs(902, true, TB - 1, LOT, first + 1);
        assertEq(_open(903), 0, "a reserved leg rests nothing");
        assertEq(_open(904), 0);
        _legIs(905, false, TA + 2, LOT, first + 2);
        assertEq(strategy.nextPairId(), first + 3);
        _buy(901, TA, LOT);
        (uint256 rest,) = _flip(first, 0);
        assertEq(rest, REST_KNOWN | REST_BID | 900, "the bid leg grew");
        assertGt(_open(900), LOT);
    }

    /// With probes the legs go one at a time, each landing where its probes find room; so do one and two pairs.
    function test_probesAndFewPairsGoLegByLeg() public {
        vm.recordLogs();
        vm.prank(account);
        strategy.hostPairs(c, _threePairs(920), AUTO | (2 << 4));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (uint256 ops,) = _count(logs, address(book), OPS);
        (uint256 placed,) = _count(logs, address(book), PLACED);
        assertEq(ops, 0);
        assertEq(placed, 4, "a Placed a leg");
        vm.recordLogs();
        _host(bytes.concat(_pair(940, TB, LOT, 941, TA, LOT), _pair(942, TB, LOT, 943, TA, LOT)));
        logs = vm.getRecordedLogs();
        (ops,) = _count(logs, address(book), OPS);
        (placed,) = _count(logs, address(book), PLACED);
        assertEq(ops, 0, "two pairs: leg by leg");
        assertEq(placed, 4);
    }

    /// Three pairs cancelled into the account are one stream, a pair a flip moved into the current version among them
    /// (the stream names both versions' words); a repeated id is cancelled once; the PairCancelled events follow the
    /// book's Ops event, each in its pair's version.
    function test_threePairsAreCancelledAsOneStream() public {
        uint32 first = _host(_threePairs(960));
        MarketWord old = c;
        _buy(961, TA, LOT);
        _setMarketFee(100);
        vm.prank(anyone);
        strategy.flip(c, _orderId(old, first), 0, 0);
        (, bool moved) = strategy.pairOf(c, first);
        assertTrue(moved, "moved into the current version");
        assertGt(_openIn(c, 960), 0);
        uint32[] memory ids = new uint32[](4);
        (ids[0], ids[1], ids[2], ids[3]) = (first, first + 1, first + 2, first + 1);
        vm.recordLogs();
        vm.prank(account);
        uint256 n = strategy.cancelPairs(old, ids, Settlement.Internal);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(n, 3, "the repeated id once");
        (uint256 ops, uint256 opsAt) = _count(logs, address(book), OPS);
        (uint256 cancelled,) = _count(logs, address(book), CANCELLED);
        (uint256 gone, uint256 goneAt) = _count(logs, address(strategy), IFlipStrategy.PairCancelled.selector);
        assertEq(ops, 1);
        assertEq(cancelled, 0);
        assertEq(gone, 3);
        assertGt(goneAt, opsAt);
        assertEq(_openIn(c, 960), 0, "the moved pair's bid cancelled in the current version");
        assertEq(_openIn(old, 962) + _openIn(old, 965), 0, "the others in theirs");
        (, bool live) = strategy.pairOf(c, first);
        assertFalse(live);
        (, live) = strategy.pairOf(old, first + 1);
        assertFalse(live);
    }

    /// More legs than a bulk's 64 operations run as several streams.
    function test_moreThanSixtyFourLegsRunAsSeveralStreams() public {
        bytes memory pairs;
        for (uint32 i; i < 33; ++i) {
            pairs = bytes.concat(pairs, _pair(1000 + 2 * i, TB - i, LOT, 1001 + 2 * i, TA + i, LOT));
        }
        vm.recordLogs();
        uint32 first = _host(pairs);
        (uint256 ops,) = _count(vm.getRecordedLogs(), address(book), OPS);
        assertEq(ops, 2, "64 legs, then 2");
        _legIs(1000, true, TB, LOT, first);
        _legIs(1065, false, TA + 32, LOT, first + 32);
        uint32[] memory ids = new uint32[](33);
        for (uint32 i; i < 33; ++i) {
            ids[i] = first + i;
        }
        vm.recordLogs();
        vm.prank(account);
        assertEq(strategy.cancelPairs(c, ids, Settlement.Internal), 33);
        (ops,) = _count(vm.getRecordedLogs(), address(book), OPS);
        assertEq(ops, 2);
        assertEq(_open(1000) + _open(1065), 0);
    }

    /// Under OwnerWallet each leg's release goes to the owner, one cancel a leg (a stream releases into the account).
    function test_ownerWalletCancellingGoesLegByLeg() public {
        uint32 first = _host(_threePairs(1100));
        uint32[] memory ids = new uint32[](3);
        (ids[0], ids[1], ids[2]) = (first, first + 1, first + 2);
        uint256 base0 = base.balanceOf(account);
        vm.recordLogs();
        vm.prank(account);
        strategy.cancelPairs(c, ids, Settlement.OwnerWallet);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (uint256 ops,) = _count(logs, address(book), OPS);
        (uint256 cancelled,) = _count(logs, address(book), CANCELLED);
        assertEq(ops, 0);
        assertEq(cancelled, 4, "a Cancelled a live leg");
        assertEq(base.balanceOf(account) - base0, 2 * LOT, "the asks' base to the owner");
    }

    /// The strategy's Flipped logs among the recorded ones.
    function _flippedLogs() internal returns (uint256 n) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(strategy) && logs[i].topics[0] == IFlipStrategy.Flipped.selector) ++n;
        }
    }

    /// Bids sized past 2^120 of quote at decades 40-42 (above 256 quote wei per base wei): exact, not capped early.
    function testFuzz_bidAmountIsExactBelowOverflow(uint256 quoteWei, uint256 tickSeed) public {
        BidAmountHarness h = new BidAmountHarness(address(book));
        uint256 decade = 40 + tickSeed % 3;
        uint256 tick = decade * PriceGrid.PER_DECADE + (tickSeed >> 8) % PriceGrid.PER_DECADE;
        quoteWei = bound(quoteWei, 1 << 120, 1 << 126);
        uint256 mantissa = PriceGrid.MANTISSA_BASE + tick % PriceGrid.PER_DECADE;
        uint256 exact = quoteWei * OloMath.pow10(PriceGrid.EXP_OFFSET - decade) / mantissa;
        assertEq(h.bidAmount(quoteWei, tick), exact > type(uint112).max ? type(uint112).max : exact);
    }

    /// `count` busy positions from `from` to `to` in the version `mc` names: the taker's far asks.
    function _squat(MarketWord mc, uint32 from, uint32 to) internal {
        vm.startPrank(taker);
        for (uint32 p = from; p <= to; ++p) {
            book.place(OloOps.key(mc), OloOps.placeW(false, TA + 1000, LOT / 100, p, uint8(SettleFlags.WALLET)));
        }
        vm.stopPrank();
    }
}

/// FlipStrategy's bid sizing, exposed.
contract BidAmountHarness is FlipStrategy {
    constructor(address book_) FlipStrategy(book_) {}

    function bidAmount(uint256 quoteWei, uint256 tick) external pure returns (uint256) {
        return _bidAmount(quoteWei, tick);
    }
}
