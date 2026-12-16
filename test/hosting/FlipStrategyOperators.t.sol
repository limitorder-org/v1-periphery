// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "../broker/BrokerFixture.sol";
import {Acts} from "../broker/BrokerTestLib.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {IBroker, Settlement} from "../../src/broker/IBroker.sol";
import {FlipPolicy, FlipPair, IFlipStrategy} from "../../src/hosting/IFlipStrategy.sol";
import {FlipStrategy} from "../../src/hosting/FlipStrategy.sol";
import {FlipStrategyFactory} from "../../src/hosting/FlipStrategyFactory.sol";
import {IClone} from "../../src/interfaces/IClone.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";

/// FlipStrategy's operators: a delegate of the clone runs the pair entries (hostPairs, amendPair, relocatePair,
/// cancelPairs) within its own seat on the clone, the one ledger of who may act for the owner; the strategy keeps no
/// permission state. The seat is read at each call: its expiry, its actions, its markets, and with them the clone's
/// pause and the strategy's own seat. A pull through the strategy (AUTO) is bounded as one on the clone is, by the
/// owner's allowance alone.
contract FlipStrategyOperatorsTest is BrokerFixture {
    FlipStrategyFactory internal flips;
    FlipStrategy internal strategy;
    /// The UI's session key.
    address internal key = address(0x0E0A);
    address internal anyone = address(0xFEE);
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
        broker.depositToBook(address(base), 20 * LOT);
        broker.depositToBook(address(quote), 20 * LOT);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------------------------------------ helpers

    function _pair(uint32 bidPos, uint32 askPos) internal pure returns (bytes memory) {
        return abi.encodePacked(bidPos, uint32(TB), uint112(LOT), askPos, uint32(TA), uint112(LOT));
    }

    /// The key seated with `actions`, on every market or on this one alone, for a day.
    function _seatKey(uint16 actions, bool allMarkets) internal {
        vm.startPrank(account);
        broker.addDelegate(key, allMarkets, actions, uint64(block.timestamp + 1 days));
        if (!allMarkets) broker.allowMarket(key, uint32(m), true);
        vm.stopPrank();
    }

    function _live(uint32 id) internal view returns (bool live) {
        (, live) = strategy.pairOf(c, id);
    }

    function _pairOf(uint32 id) internal view returns (FlipPair memory p) {
        (p,) = strategy.pairOf(c, id);
    }

    function _ids(uint32 a) internal pure returns (uint32[] memory ids) {
        ids = new uint32[](1);
        ids[0] = a;
    }

    /// The strategy's record and the book after a call: the pairs, their legs' orders, the clone's account.
    function _state(uint32 n) internal view returns (bytes32 h) {
        h = keccak256(abi.encode(strategy.nextPairId(), book.balanceOf(baseId, address(broker))));
        h = keccak256(abi.encode(h, book.balanceOf(quoteId, address(broker)), base.balanceOf(account)));
        h = keccak256(abi.encode(h, quote.balanceOf(account)));
        for (uint32 i; i < n; ++i) {
            FlipPair memory p = _pairOf(i);
            (uint256 bt, uint256 bo, uint256 bf, bool bb,) = book.orderOf(c, p.bidPos);
            (uint256 at, uint256 ao, uint256 af, bool ab,) = book.orderOf(c, p.askPos);
            h = keccak256(abi.encode(h, p, bt, bo, bf, bb, at, ao, af, ab));
        }
    }

    // ------------------------------------------------------------------------------------------------ the entries

    /// A key seated with the strategy's four actions runs each pair entry: hosts, amends after a fill, relocates,
    /// cancels; the pairs are the owner's, the record the strategy's, as if the owner had called.
    function test_anOperatorRunsEachPairEntry() public {
        _seatKey(SEAT, true);
        vm.prank(key);
        uint32 id = strategy.hostPairs(c, _pair(400, 401), 0);
        assertEq(id, 0);
        assertTrue(_live(0));
        vm.prank(taker);
        book.take(OloOps.key(c), OloOps.poolList(OloOps.poolEntry(401, TA)), OloOps.tagW(c, OloOps.takeW(true, LOT, 1)));
        vm.prank(key);
        strategy.amendPair(c, 0, TB - 50, 0, TA + 50, 0, 0);
        FlipPair memory p = _pairOf(0);
        assertEq(p.bidTick, TB - 50);
        assertEq(p.askTick, TA + 50);
        vm.prank(key);
        id = strategy.hostPairs(
            c, abi.encodePacked(uint32(410), uint32(TB), uint112(0), uint32(411), uint32(TA), uint112(LOT)), 0
        );
        vm.prank(key);
        strategy.relocatePair(c, id, 420, 411, 0);
        assertEq(_pairOf(id).bidPos, 420, "the empty bid leg moved");
        uint32[] memory ids = new uint32[](2);
        (ids[0], ids[1]) = (0, id);
        vm.prank(key);
        assertEq(strategy.cancelPairs(c, ids, Settlement.Internal), 2);
        assertFalse(_live(0));
    }

    /// The key's hostPairs leaves what the owner's would, to the wei and the record.
    function test_anOperatorHostsAsTheOwnerWould() public {
        _seatKey(SEAT, true);
        bytes memory pairs = bytes.concat(_pair(400, 401), _pair(402, 403), _pair(404, 405), _pair(406, 407));
        uint256 snap = vm.snapshotState();
        vm.prank(account);
        strategy.hostPairs(c, pairs, 0);
        bytes32 owners = _state(4);
        vm.revertToState(snap);
        vm.prank(key);
        strategy.hostPairs(c, pairs, 0);
        assertEq(_state(4), owners);
    }

    /// Each entry needs the actions it uses in the key's seat: hosting PLACE, cancelling CANCEL, amending and
    /// relocating all four (they flip, place, modify and, for a move, cancel).
    function test_eachEntryNeedsItsActionsInTheSeat() public {
        vm.prank(account);
        strategy.hostPairs(c, _pair(400, 401), 0);
        _seatKey(Acts.CANCEL, true);
        vm.startPrank(key);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.hostPairs(c, _pair(402, 403), 0);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.amendPair(c, 0, TB, 0, TA, 0, 0);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.relocatePair(c, 0, 500, 501, 0);
        vm.stopPrank();
        vm.prank(account);
        broker.updateDelegate(key, true, Acts.PLACE, uint64(block.timestamp + 1 days));
        vm.startPrank(key);
        strategy.hostPairs(c, _pair(402, 403), 0);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.cancelPairs(c, _ids(0), Settlement.Internal);
        vm.stopPrank();
        // PLACE, MODIFY and CLAIM without CANCEL: no amend (a move would cancel)
        vm.prank(account);
        broker.updateDelegate(key, true, Acts.PLACE | Acts.MODIFY | Acts.CLAIM, uint64(block.timestamp + 1 days));
        vm.prank(key);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.amendPair(c, 0, TB, 0, TA, 0, 0);
        vm.prank(account);
        broker.updateDelegate(key, true, Acts.CANCEL, uint64(block.timestamp + 1 days));
        vm.prank(key);
        assertEq(strategy.cancelPairs(c, _ids(0), Settlement.Internal), 1);
    }

    /// The seat's markets bind: a key scoped to other markets is refused here; allowed here, it runs; an allowance of
    /// an earlier generation (revoked, seated again) is not this seat's.
    function test_theSeatsMarketsBind() public {
        vm.startPrank(account);
        broker.addDelegate(key, false, SEAT, uint64(block.timestamp + 1 days));
        broker.allowMarket(key, uint32(m) + 7, true);
        vm.stopPrank();
        vm.prank(key);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.hostPairs(c, _pair(400, 401), 0);
        vm.prank(account);
        broker.allowMarket(key, uint32(m), true);
        vm.prank(key);
        strategy.hostPairs(c, _pair(400, 401), 0);
        vm.startPrank(account);
        broker.revokeDelegate(key);
        broker.addDelegate(key, false, SEAT, uint64(block.timestamp + 1 days));
        vm.stopPrank();
        vm.prank(key);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.hostPairs(c, _pair(402, 403), 0);
    }

    /// Expired (a seat stays `active` past its expiry), revoked or never seated: refused. Renewed: runs again.
    function test_anExpiredRevokedOrUnseatedKeyIsRefused() public {
        _seatKey(SEAT, true);
        // explicit times: under via-IR a test's block.timestamp reads may not follow vm.warp
        uint256 t0 = block.timestamp;
        vm.warp(t0 + 1 days);
        (,,,, bool active,) = broker.delegateOf(key);
        assertTrue(active, "seated, though expired");
        vm.prank(key);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.hostPairs(c, _pair(400, 401), 0);
        vm.prank(account);
        broker.updateDelegate(key, true, SEAT, uint64(t0 + 2 days));
        vm.prank(key);
        strategy.hostPairs(c, _pair(400, 401), 0);
        vm.prank(account);
        broker.revokeDelegate(key);
        vm.prank(key);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.cancelPairs(c, _ids(0), Settlement.Internal);
        vm.prank(anyone);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.cancelPairs(c, _ids(0), Settlement.Internal);
        assertTrue(_live(0));
    }

    /// The clone paused: the strategy reads the pause and refuses the key before it calls the clone; resumed, it runs.
    function test_aPausedCloneStopsAnOperator() public {
        _seatKey(SEAT, true);
        vm.prank(account);
        broker.setPaused(true);
        vm.prank(key);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.hostPairs(c, _pair(400, 401), 0);
        vm.prank(account);
        broker.setPaused(false);
        vm.prank(key);
        strategy.hostPairs(c, _pair(400, 401), 0);
    }

    /// Pair 0 with its ask alone funded (its bid leg empty at TB), pair 1 with no live leg (its one leg cancelled on
    /// the clone): what an entry can change with no call of the clone.
    function _twoRecordOnlyPairs() internal {
        vm.startPrank(account);
        strategy.hostPairs(
            c, abi.encodePacked(uint32(410), uint32(TB), uint112(0), uint32(411), uint32(TA), uint112(LOT)), 0
        );
        strategy.hostPairs(
            c, abi.encodePacked(uint32(420), uint32(TB), uint112(0), uint32(421), uint32(TA), uint112(LOT)), 0
        );
        broker.cancel(OloOps.key(c), OloOps.tagW(c, 421), Settlement.Internal);
        vm.stopPrank();
    }

    /// Each entry that reaches no call of the clone, from the key: an empty leg's tick, an empty leg's position, a
    /// pair with no live leg ended. All NotOperator, the record as it was.
    function _recordEditsAreRefused() internal {
        bytes32 before = _state(2);
        vm.startPrank(key);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.amendPair(c, 0, T, 0, TA, 0, 0);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.relocatePair(c, 0, 999, 411, 0);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.cancelPairs(c, _ids(1), Settlement.Internal);
        vm.stopPrank();
        assertEq(_state(2), before, "the record and the book as they were");
        assertTrue(_live(1), "the pair with no live leg still hosted");
    }

    /// The clone paused: the key cannot rewrite the record either (an empty leg's tick or position, a pair with no live
    /// leg): the strategy reads the clone's pause and its own seat before anything else.
    function test_aPausedCloneHoldsAnOperatorsRecordEdits() public {
        _seatKey(SEAT, true);
        _twoRecordOnlyPairs();
        vm.prank(account);
        broker.setPaused(true);
        _recordEditsAreRefused();
        // resumed: the same entries run
        vm.prank(account);
        broker.setPaused(false);
        vm.startPrank(key);
        strategy.amendPair(c, 0, T, 0, TA, 0, 0);
        strategy.relocatePair(c, 0, 999, 411, 0);
        assertEq(strategy.cancelPairs(c, _ids(1), Settlement.Internal), 1);
        vm.stopPrank();
        assertEq(_pairOf(0).bidTick, T);
        assertEq(_pairOf(0).bidPos, 999);
        assertFalse(_live(1));
    }

    /// The strategy's own seat revoked, or past its expiry: the clone would refuse the strategy's calls, and the key's
    /// entries that make none are refused as well.
    function test_anOperatorNeedsTheStrategySeated() public {
        // read once: via-IR may reuse an earlier block.timestamp after a warp
        uint256 t0 = vm.getBlockTimestamp();
        vm.prank(account);
        broker.addDelegate(key, true, SEAT, uint64(t0 + 90 days));
        _twoRecordOnlyPairs();
        uint256 snap = vm.snapshotState();
        vm.prank(account);
        broker.revokeDelegate(address(strategy));
        _recordEditsAreRefused();
        vm.prank(key);
        vm.expectRevert(IFlipStrategy.NotOperator.selector);
        strategy.hostPairs(c, _pair(400, 401), 0);
        vm.revertToState(snap);
        // the strategy's seat ends in 30 days (setUp), the key's in 90
        vm.warp(t0 + 30 days);
        _recordEditsAreRefused();
        vm.prank(account);
        broker.updateDelegate(address(strategy), true, SEAT, uint64(t0 + 60 days));
        vm.prank(key);
        strategy.amendPair(c, 0, T, 0, TA, 0, 0);
        assertEq(_pairOf(0).bidTick, T, "renewed: the key's entry runs");
    }

    /// The owner's entries read no seat and no pause: the owner's own calls run either way, on the clone and here.
    function test_theOwnersRecordEditsRunWhilePaused() public {
        _twoRecordOnlyPairs();
        vm.startPrank(account);
        broker.setPaused(true);
        strategy.amendPair(c, 0, T, 0, TA, 0, 0);
        assertEq(strategy.cancelPairs(c, _ids(1), Settlement.Internal), 1);
        vm.stopPrank();
        assertEq(_pairOf(0).bidTick, T);
    }

    /// An operator's AUTO: a pull through the strategy is bounded as a pull on the clone is, by the owner's allowance
    /// to the clone alone. The key draws through the strategy what it could draw on the clone itself, no more: past the
    /// allowance the clone refuses the pull (AllowanceShort) on either path, and within it the pull spends it.
    function test_anOperatorsAutoIsBoundedByTheOwnersAllowance() public {
        _seatKey(SEAT, true);
        vm.startPrank(account);
        broker.withdraw(address(base), 20 * LOT);
        broker.withdraw(address(quote), 20 * LOT);
        // an allowance below the pair's escrow of each token
        base.approve(address(broker), LOT - 1);
        quote.approve(address(broker), 1);
        vm.stopPrank();
        bytes memory pair = _pair(400, 401);
        vm.prank(key);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        strategy.hostPairs(c, pair, AUTO);
        // the same ask on the clone, by the key itself: the same refusal
        vm.prank(key);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        broker.place(OloOps.key(c), OloOps.placeW(false, TA, LOT, 401, AUTO));
        // enough: the pull runs, spending the allowance by what it took
        vm.startPrank(account);
        base.approve(address(broker), 10 * LOT);
        quote.approve(address(broker), 10 * LOT);
        vm.stopPrank();
        uint256 b0 = base.balanceOf(account);
        uint256 q0 = quote.balanceOf(account);
        vm.prank(key);
        strategy.hostPairs(c, pair, AUTO);
        uint256 pulledBase = b0 - base.balanceOf(account);
        uint256 pulledQuote = q0 - quote.balanceOf(account);
        assertEq(pulledBase, LOT, "the ask's base from the wallet");
        assertGt(pulledQuote, 0, "the bid's escrow from the wallet");
        assertEq(base.allowance(account, address(broker)), 10 * LOT - pulledBase);
        assertEq(quote.allowance(account, address(broker)), 10 * LOT - pulledQuote);
    }

    /// An allowance of 0 keeps an operator, as everyone, to the clone's book account: hosted from it with AUTO or
    /// without, and refused once the account is short.
    function test_aZeroAllowanceKeepsAnOperatorToTheAccount() public {
        _seatKey(SEAT, true);
        vm.startPrank(account);
        base.approve(address(broker), 0);
        quote.approve(address(broker), 0);
        vm.stopPrank();
        uint256 b0 = base.balanceOf(account);
        uint256 q0 = quote.balanceOf(account);
        // the account holds 20 LOT of each (setUp)
        vm.prank(key);
        strategy.hostPairs(c, _pair(400, 401), AUTO);
        assertEq(base.balanceOf(account), b0);
        assertEq(quote.balanceOf(account), q0);
        vm.startPrank(account);
        broker.withdraw(address(base), book.balanceOf(baseId, address(broker)));
        broker.withdraw(address(quote), book.balanceOf(quoteId, address(broker)));
        vm.stopPrank();
        vm.prank(key);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        strategy.hostPairs(c, _pair(402, 403), AUTO);
    }

    /// The owner reads no seat: its AUTO is bounded by its allowance alone, as everyone's, and the owner is no
    /// delegate.
    function test_theOwnerIsUnchanged() public {
        vm.startPrank(account);
        broker.withdraw(address(base), 20 * LOT);
        broker.withdraw(address(quote), 20 * LOT);
        strategy.hostPairs(c, _pair(400, 401), AUTO);
        strategy.amendPair(c, 0, TB - 10, 0, TA + 10, 0, 0);
        strategy.relocatePair(c, 0, 400, 401, 0);
        assertEq(strategy.cancelPairs(c, _ids(0), Settlement.OwnerWallet), 1);
        vm.stopPrank();
    }

    /// OwnerWallet pays the owner whoever cancels: the key receives nothing.
    function test_anOperatorsOwnerWalletCancelPaysTheOwner() public {
        _seatKey(SEAT, true);
        vm.prank(account);
        strategy.hostPairs(c, _pair(400, 401), 0);
        uint256 b0 = base.balanceOf(account);
        uint256 q0 = quote.balanceOf(account);
        vm.prank(key);
        strategy.cancelPairs(c, _ids(0), Settlement.OwnerWallet);
        assertEq(base.balanceOf(account) - b0, LOT, "the ask's base to the owner");
        assertGt(quote.balanceOf(account), q0, "the bid's quote to the owner");
        assertEq(base.balanceOf(key) + quote.balanceOf(key), 0);
    }

    /// The policy stays the owner's: a key with every action may not set it.
    function test_thePolicyStaysTheOwners() public {
        _seatKey(SEAT, true);
        vm.prank(key);
        vm.expectRevert(IClone.NotOwner.selector);
        strategy.setPolicy(FlipPolicy({enabled: false, minEligibleFilled: 0}));
    }
}
