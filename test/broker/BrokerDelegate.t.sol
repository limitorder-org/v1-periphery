// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {Acts, BrokerSig, Op, Ops} from "./BrokerTestLib.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IBroker, OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {MarketLib} from "olobook/src/types/Market.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";

using MarketLib for MarketWord;

contract BrokerDelegateTest is BrokerFixture {
    address internal session = address(0xB0B);
    address internal ai = address(0xA1);

    function _place() internal pure returns (uint256) {
        return OloOps.placeW(true, T, LOT, 90, SettleFlags.AUTO);
    }

    /// A seat lasts until the expiry the owner gives, any time after the block's: the clone sets no bounds and no
    /// default.
    function test_seatNeedsAFutureExpiry() public {
        vm.prank(account);
        vm.expectRevert(IBroker.BadExpiry.selector);
        broker.addDelegate(ai, true, Acts.ALL, 0);
        vm.prank(account);
        vm.expectRevert(IBroker.BadExpiry.selector);
        broker.addDelegate(ai, true, Acts.ALL, uint64(block.timestamp));
        vm.prank(account);
        broker.addDelegate(session, true, Acts.ALL, uint64(block.timestamp + 30 minutes));
        (uint64 expiry, uint64 gen, uint16 actions,, bool active, bool allMarkets) = broker.delegateOf(session);
        assertEq(expiry, uint64(block.timestamp + 30 minutes));
        assertEq(gen, 1);
        assertEq(actions, actDefault);
        assertTrue(active && allMarkets);
        assertEq(broker.activeDelegates().length, 1);
        vm.prank(account);
        broker.addDelegate(ai, true, Acts.ALL, uint64(block.timestamp + 365 days));
        assertEq(broker.activeDelegates().length, 2);
        vm.prank(account);
        vm.expectRevert(IBroker.BadExpiry.selector);
        broker.updateDelegate(ai, true, actDefault, uint64(block.timestamp));
    }

    /// A seat takes the scope its seating gives, as `updateDelegate` writes it: no action bit, or a bit outside
    /// ACT_*, is `BadActions`. `DelegateAdded` logs the seat as it starts: expiry, generation, action bits and
    /// allMarkets in one word.
    function test_seatTakesItsScope() public {
        uint64 expiry = uint64(block.timestamp + 1 days);
        vm.startPrank(account);
        vm.expectRevert(IBroker.BadActions.selector);
        broker.addDelegate(ai, true, 0, expiry);
        vm.expectRevert(IBroker.BadActions.selector);
        broker.addDelegate(ai, true, Acts.ALL | 64, expiry);
        vm.expectEmit(true, false, false, true, address(broker));
        emit IBroker.DelegateAdded(ai, uint256(expiry) | uint256(1) << 64 | uint256(Acts.PLACE | Acts.CANCEL) << 128);
        broker.addDelegate(ai, false, Acts.PLACE | Acts.CANCEL, expiry);
        // a re-seat with every market: the next generation, bit 144 set
        broker.revokeDelegate(ai);
        vm.expectEmit(true, false, false, true, address(broker));
        emit IBroker.DelegateAdded(
            ai, uint256(expiry) | uint256(2) << 64 | uint256(Acts.ALL) << 128 | uint256(1) << 144
        );
        broker.addDelegate(ai, true, Acts.ALL, expiry);
        broker.updateDelegate(ai, false, Acts.PLACE | Acts.CANCEL, expiry);
        vm.stopPrank();
        (,, uint16 actions,, bool active, bool allMarkets) = broker.delegateOf(ai);
        assertEq(actions, Acts.PLACE | Acts.CANCEL);
        assertTrue(active);
        assertFalse(allMarkets);
    }

    /// The order an owner wallet sending one call per transaction follows: a seat without every market runs nothing,
    /// and pulls nothing from the wallet, until a market is allowed, so its market goes in last, and no transaction in
    /// between leaves it wider than meant.
    function test_scopedSeatRunsNothingUntilAMarketIsAllowed() public {
        vm.prank(account);
        broker.addDelegate(session, false, actPlace, uint64(block.timestamp + 24 hours));
        uint256 wallet = quote.balanceOf(account);
        Op[] memory ops = new Op[](1);
        ops[0] = Op(OpKind.Place, MarketWord.unwrap(OloOps.key(c)), _place(), 0, 0, "");
        vm.startPrank(session);
        vm.expectRevert(IBroker.MarketDenied.selector);
        broker.place(OloOps.key(c), _place());
        vm.expectRevert(IBroker.MarketDenied.selector);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        vm.stopPrank();
        assertEq(quote.balanceOf(account), wallet, "nothing pulled before a market is allowed");

        // the owner's allowance as its budget, then its market
        uint256 need = _escrow(_place());
        vm.startPrank(account);
        quote.approve(address(broker), need);
        broker.allowMarket(session, c.marketId(), true);
        vm.stopPrank();
        vm.prank(session);
        broker.place(OloOps.key(c), _place());
        assertEq(wallet - quote.balanceOf(account), need);
        // the allowance is spent, and the seat runs only the actions it was seated with
        vm.startPrank(session);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 91, SettleFlags.AUTO));
        vm.expectRevert(IBroker.ActionDenied.selector);
        broker.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(90, 0)), Settlement.Internal);
        vm.stopPrank();
        _noResidue();
    }

    /// A delegate pulls on the owner's allowance, the one bound. A max allowance does not decrease; a finite one is
    /// spent by each pull, an allowance below the escrow refuses the pull (`AllowanceShort`) and nothing moves, and an
    /// allowance of zero keeps the delegate to the account.
    function test_aDelegatePullsOnTheOwnersAllowanceAlone() public {
        vm.prank(account);
        broker.addDelegate(session, true, Acts.ALL, uint64(block.timestamp + 24 hours));
        uint256 need = _escrow(_place());
        uint256 allowance = quote.allowance(account, address(broker));
        vm.prank(session);
        broker.place(OloOps.key(c), _place());
        assertEq(quote.allowance(account, address(broker)), allowance, "a max allowance does not decrease");
        _noResidue();

        vm.prank(account);
        quote.approve(address(broker), 0);
        uint256 wallet = quote.balanceOf(account);
        vm.prank(session);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 91, SettleFlags.AUTO));
        assertEq(quote.balanceOf(account), wallet);

        vm.prank(account);
        quote.approve(address(broker), need - 1);
        vm.prank(session);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 91, SettleFlags.AUTO));
        assertEq(quote.allowance(account, address(broker)), need - 1, "a refused pull spends nothing");

        vm.prank(account);
        quote.approve(address(broker), need);
        vm.prank(session);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 91, SettleFlags.AUTO));
        assertEq(quote.allowance(account, address(broker)), 0, "the pull spent the allowance");
        assertEq(wallet - quote.balanceOf(account), need);
        _noResidue();
    }

    /// The owner trades with no seat: it is no delegate, and its pull is its own, drawn on its allowance.
    function test_ownerPullRunsWithNoSeat() public {
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        broker.place(OloOps.key(c), _place());
        assertEq(wallet - quote.balanceOf(account), _escrow(_place()));
        (,,,, bool active,) = broker.delegateOf(account);
        assertFalse(active, "the owner is no delegate");
        _noResidue();
    }

    /// Ten seats at most; an expired seat still holds its place until the owner revokes it.
    function test_capAndRevokeExpiredAndGeneration() public {
        address[10] memory ones;
        vm.startPrank(account);
        for (uint256 i; i < 10; ++i) {
            ones[i] = address(uint160(0x100 + i));
            broker.addDelegate(ones[i], true, Acts.ALL, uint64(block.timestamp + 2 days));
        }
        vm.expectRevert(IBroker.DelegateCap.selector);
        broker.addDelegate(address(0xEE), true, Acts.ALL, uint64(block.timestamp + 2 days));
        vm.stopPrank();
        assertEq(broker.activeDelegates().length, 10);
        vm.warp(1 + 3 days);
        vm.prank(ones[0]);
        vm.expectRevert(IBroker.DelegateExpired.selector);
        broker.place(OloOps.key(c), _place());
        vm.prank(account);
        vm.expectRevert(IBroker.DelegateCap.selector);
        broker.addDelegate(address(0xEE), true, Acts.ALL, uint64(1 + 5 days));
        vm.prank(account);
        broker.revokeDelegate(ones[0]);
        assertEq(broker.activeDelegates().length, 9);
        vm.prank(account);
        broker.addDelegate(address(0xEE), true, Acts.ALL, uint64(1 + 5 days));
        (,, uint16 actions,, bool active, bool allMarkets) = broker.delegateOf(address(0xEE));
        assertTrue(active && allMarkets);
        assertEq(actions, actDefault);
        assertFalse(broker.marketAllowed(address(0xEE), 1, c.marketId()));
        vm.prank(address(0xEE));
        broker.place(OloOps.key(c), _place());
        _noResidue();
    }

    function test_revokeFreesTheSlotAndKillsTheAllowlist() public {
        vm.startPrank(account);
        broker.addDelegate(session, false, actPlace, uint64(block.timestamp + 24 hours));
        broker.allowMarket(session, c.marketId(), true);
        vm.stopPrank();
        vm.prank(session);
        broker.place(OloOps.key(c), _place());
        vm.prank(account);
        broker.revokeDelegate(session);
        assertEq(broker.activeDelegates().length, 0);
        vm.prank(session);
        vm.expectRevert(IBroker.NotAuthorized.selector);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 92, SettleFlags.AUTO));
        vm.prank(account);
        broker.addDelegate(session, false, actDefault, uint64(block.timestamp + 24 hours));
        (uint64 expiry, uint64 gen,,,,) = broker.delegateOf(session);
        assertEq(gen, 2);
        assertGt(expiry, block.timestamp);
        assertFalse(broker.marketAllowed(session, gen, c.marketId()));
        vm.prank(session);
        vm.expectRevert(IBroker.MarketDenied.selector);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 93, SettleFlags.AUTO));
        vm.prank(account);
        broker.allowMarket(session, c.marketId(), true);
        vm.prank(session);
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 93, SettleFlags.AUTO));
        _noResidue();
    }

    function test_allMarketsIncludesAMarketListedLater() public {
        vm.prank(account);
        broker.addDelegate(session, true, Acts.ALL, uint64(block.timestamp + 24 hours));
        MockERC20 other = new MockERC20("Other", "OTH", 6);
        other.mint(account, 1e24);
        vm.startPrank(account);
        other.approve(address(broker), type(uint256).max);
        vm.stopPrank();
        uint32 id = book.listMarketQuote(address(other), address(quote), 50, 6, 1, 0);
        MarketWord mc = book.configOf(id);
        vm.prank(session);
        broker.place(OloOps.key(mc), OloOps.placeW(false, T, LOT, 94, SettleFlags.AUTO));
        (,,,, address maker) = book.orderOf(mc, 94);
        assertEq(maker, address(broker));
        vm.prank(account);
        broker.updateDelegate(session, false, actDefault, uint64(block.timestamp + 24 hours));
        vm.prank(session);
        vm.expectRevert(IBroker.MarketDenied.selector);
        broker.place(OloOps.key(mc), OloOps.placeW(false, T, LOT, 95, SettleFlags.AUTO));
    }

    function test_pauseBlocksDelegatesAndNotTheOwner() public {
        vm.prank(account);
        broker.addDelegate(session, true, Acts.ALL, uint64(block.timestamp + 24 hours));
        vm.prank(account);
        broker.setPaused(true);
        vm.prank(session);
        vm.expectRevert(IBroker.Paused.selector);
        broker.place(OloOps.key(c), _place());
        vm.prank(account);
        broker.place(OloOps.key(c), _place());
        vm.prank(account);
        broker.depositToBook(address(quote), 5);
        vm.prank(account);
        broker.withdraw(address(quote), 5);
        _noResidue();
    }

    /// The pause is copied into every seat: each seated delegate is refused, one seated while paused too, and all run
    /// again once resumed.
    function test_pauseReachesEverySeatAndANewOne() public {
        address third = address(0x7171);
        vm.startPrank(account);
        broker.addDelegate(session, true, Acts.ALL, uint64(block.timestamp + 24 hours));
        broker.addDelegate(ai, true, Acts.ALL, uint64(block.timestamp + 24 hours));
        broker.depositToBook(address(quote), _qu(10 * LOT, T));
        broker.setPaused(true);
        broker.addDelegate(third, true, Acts.ALL, uint64(block.timestamp + 24 hours));
        vm.stopPrank();
        address[3] memory who = [session, ai, third];
        for (uint256 i; i < 3; ++i) {
            vm.prank(who[i]);
            vm.expectRevert(IBroker.Paused.selector);
            broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, uint32(500 + i), SettleFlags.AUTO));
        }
        vm.prank(account);
        broker.setPaused(false);
        for (uint256 i; i < 3; ++i) {
            vm.prank(who[i]);
            broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, uint32(500 + i), SettleFlags.AUTO));
        }
        assertFalse(broker.paused());
        _noResidue();
    }

    /// A bulk needs no right of its own: each operation is checked as the same single call.
    function test_restrictionsApplyInsideBulk() public {
        vm.startPrank(account);
        broker.addDelegate(session, true, actPlace, uint64(block.timestamp + 24 hours));
        vm.stopPrank();
        Op[] memory ops = new Op[](1);
        ops[0] = Op(OpKind.Cancel, MarketWord.unwrap(OloOps.key(c)), OloOps.tagW(c, OloOps.posW(1, 0)), 0, 0, "");
        vm.prank(session);
        vm.expectRevert(IBroker.ActionDenied.selector);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        ops[0] = Op(OpKind.Place, MarketWord.unwrap(OloOps.key(c)), _place(), 0, 0, "");
        vm.prank(session);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        _noResidue();
    }

    function test_crossMarketCancelReadsTheOrder() public {
        vm.startPrank(account);
        broker.addDelegate(session, false, actDefault, uint64(block.timestamp + 24 hours));
        broker.addDelegate(ai, true, Acts.ALL, uint64(block.timestamp + 7 days));
        broker.allowMarket(session, c.marketId(), true);
        vm.stopPrank();
        MockERC20 other = new MockERC20("Other", "OTH", 6);
        other.mint(account, 1e24);
        vm.startPrank(account);
        other.approve(address(broker), type(uint256).max);
        vm.stopPrank();
        uint32 id = book.listMarketQuote(address(other), address(quote), 50, 6, 1, 0);
        MarketWord mc = book.configOf(id);
        vm.prank(account);
        broker.updateDelegate(ai, false, actDefault, uint64(block.timestamp + 7 days));
        vm.prank(account);
        broker.allowMarket(ai, id, true);
        vm.prank(ai);
        broker.place(OloOps.key(mc), OloOps.placeW(false, T, LOT, 96, SettleFlags.AUTO));
        vm.prank(session);
        vm.expectRevert(IBroker.MarketDenied.selector);
        broker.cancel(OloOps.key(mc), OloOps.tagW(mc, OloOps.posW(96, 0)), Settlement.Internal);
        // naming the allowed market's key instead reaches nothing: the book hashes the order's slot from C
        vm.prank(session);
        vm.expectRevert(IOloBookBase.NoOrder.selector);
        broker.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(96, 0)), Settlement.Internal);
        (,,,, address maker) = book.orderOf(mc, 96);
        assertEq(maker, address(broker));
    }

    function test_signedBulkBindsCloneChainGenerationAndNonce() public {
        uint256 pk = 0xBEEF;
        address signer = vm.addr(pk);
        vm.prank(account);
        broker.addDelegate(signer, true, Acts.ALL, uint64(block.timestamp + 3 days));
        Op[] memory ops = new Op[](1);
        ops[0] = Op(
            OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, T, LOT, 97, SettleFlags.AUTO), 0, 0, ""
        );
        bytes32 digest = BrokerSig.digest(broker, Settlement.Internal, ops, 1, 0, type(uint64).max);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        bytes memory sig = abi.encodePacked(r, s, v);
        vm.prank(address(0xCAFE));
        broker.relayBulk(Settlement.Internal, Ops.pack(ops), 1, type(uint64).max, 0, sig);
        _noResidue();
        vm.prank(address(0xCAFE));
        vm.expectRevert(IBroker.BadNonce.selector);
        broker.relayBulk(Settlement.Internal, Ops.pack(ops), 1, type(uint64).max, 0, sig);
        vm.prank(account);
        broker.revokeDelegate(signer);
        ops[0] = Op(
            OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, T, LOT, 98, SettleFlags.AUTO), 0, 0, ""
        );
        digest = BrokerSig.digest(broker, Settlement.Internal, ops, 1, 1, type(uint64).max);
        (v, r, s) = vm.sign(pk, digest);
        vm.prank(address(0xCAFE));
        vm.expectRevert(IBroker.BadGeneration.selector);
        broker.relayBulk(Settlement.Internal, Ops.pack(ops), 1, type(uint64).max, 1, abi.encodePacked(r, s, v));
    }

    function test_ownerIsNotADelegateSlot() public {
        vm.prank(account);
        vm.expectRevert(IBroker.BadDelegate.selector);
        broker.addDelegate(account, true, Acts.ALL, uint64(block.timestamp + 24 hours));
        vm.prank(account);
        vm.expectRevert(IBroker.BadDelegate.selector);
        broker.addDelegate(address(broker), true, Acts.ALL, uint64(block.timestamp + 1 days));
    }

    // ----------------------------------------------------------- claimToPlace

    /// An ask of the clone's at 300, bought whole by the taker: its fills wait to be claimed.
    function _filledAsk() internal {
        vm.startPrank(account);
        broker.depositToBook(address(base), LOT);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, 300, 0));
        vm.stopPrank();
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(300, T)),
            OloOps.tagW(c, OloOps.takeW(true, LOT, OloOps.WALLET))
        );
    }

    /// `claimToPlace` is `claim` (Internal) then `place`: the same order, the same returns, the same balances.
    function test_claimToPlaceIsClaimThenPlace() public {
        _filledAsk();
        uint256 claimW = OloOps.tagW(c, OloOps.posW(300, 0));
        uint256 placeW = OloOps.placeW(true, T, LOT, 300, 0);
        uint256 snap = vm.snapshotState();
        vm.startPrank(account);
        broker.claim(OloOps.key(c), claimW, Settlement.Internal);
        (uint256 id1, uint256 stored1) = broker.place(OloOps.key(c), placeW);
        vm.stopPrank();
        (uint256 tick1, uint256 open1,, bool bid1,) = book.orderOf(c, 300);
        uint256 base1 = book.balanceOf(baseId, address(broker));
        uint256 quote1 = book.balanceOf(quoteId, address(broker));
        vm.revertToState(snap);
        vm.prank(account);
        (uint256 id2, uint256 stored2) = broker.claimToPlace(OloOps.key(c), claimW, placeW);
        (uint256 tick2, uint256 open2,, bool bid2,) = book.orderOf(c, 300);
        assertEq(id2, id1, "order id");
        assertEq(stored2, stored1, "stored");
        assertEq(tick2, tick1);
        assertEq(open2, open1);
        assertEq(bid2, bid1);
        assertTrue(bid2, "the bid rests in place");
        assertEq(book.balanceOf(baseId, address(broker)), base1, "base account");
        assertEq(book.balanceOf(quoteId, address(broker)), quote1, "quote account");
        _noResidue();
    }

    /// Each half is checked as its own entry checks it, and a refusal of either undoes both: the claim needs CLAIM, the
    /// place PLACE; the market, the pause; a claim's settle flag, a place's unused bit, WALLET or CALLBACK. AUTO passes.
    function test_claimToPlaceChecksEachHalf() public {
        _filledAsk();
        uint256 claimW = OloOps.tagW(c, OloOps.posW(300, 0));
        uint256 placeW = OloOps.placeW(true, T, LOT, 300, 0);
        uint64 expiry = uint64(block.timestamp + 1 days);
        vm.prank(account);
        broker.addDelegate(ai, true, Acts.PLACE, expiry);
        _refused(ai, claimW, placeW, IBroker.ActionDenied.selector);
        vm.prank(account);
        broker.updateDelegate(ai, true, Acts.CLAIM, expiry);
        _refused(ai, claimW, placeW, IBroker.ActionDenied.selector);
        vm.prank(account);
        broker.updateDelegate(ai, false, Acts.CLAIM | Acts.PLACE, expiry);
        _refused(ai, claimW, placeW, IBroker.MarketDenied.selector);
        vm.startPrank(account);
        broker.updateDelegate(ai, true, Acts.CLAIM | Acts.PLACE, expiry);
        broker.setPaused(true);
        vm.stopPrank();
        _refused(ai, claimW, placeW, IBroker.Paused.selector);
        vm.prank(account);
        broker.setPaused(false);
        _refused(ai, OloOps.tagW(c, OloOps.posW(300, SettleFlags.WALLET)), placeW, IBroker.SettleFlagRejected.selector);
        _refused(ai, claimW, OloOps.placeW(true, T, LOT, 300, 0x01), IBroker.BadFlags.selector);
        _refused(ai, claimW, OloOps.placeW(true, T, LOT, 300, SettleFlags.WALLET), IBroker.SettleFlagRejected.selector);
        _refused(
            ai, claimW, OloOps.placeW(true, T, LOT, 300, SettleFlags.CALLBACK), IBroker.SettleFlagRejected.selector
        );
        vm.prank(ai);
        (, uint256 stored) =
            broker.claimToPlace(OloOps.key(c), claimW, OloOps.placeW(true, T, LOT, 300, SettleFlags.AUTO));
        assertEq(stored, LOT, "a delegate with both actions, AUTO allowed");
        (,, uint256 filled, bool isBid, address maker) = book.orderOf(c, 300);
        assertEq(filled, 0);
        assertTrue(isBid);
        assertEq(maker, address(broker));
    }

    /// `who`'s claimToPlace refused with `sel`, and the filled ask at 300 still waiting, unclaimed.
    function _refused(address who, uint256 claimW, uint256 placeW, bytes4 sel) internal {
        vm.prank(who);
        vm.expectRevert(sel);
        broker.claimToPlace(OloOps.key(c), claimW, placeW);
        (,, uint256 filled, bool isBid,) = book.orderOf(c, 300);
        assertEq(filled, LOT, "the fill still unclaimed");
        assertFalse(isBid);
    }

    /// `claimToPlace` checks a claim's and a place's flags inline, as `_checkFlags` and `_exec` would (Broker): with any
    /// flags byte on each half it ends as `claim` (Internal) then `place` do, the same revert where either refuses
    /// (the claim's first), with nothing changed (one call: a refused place undoes the claim), and otherwise the same
    /// order, returns and balances. A rule changed in one copy only fails here: every value of each half's flags byte,
    /// the other clear, and any two together.
    function test_claimToPlaceIsClaimThenPlaceForEveryClaimFlagsByte() public {
        _filledAsk();
        for (uint256 f; f < 256; ++f) {
            _sameAsClaimThenPlace(uint8(f), 0);
        }
    }

    function test_claimToPlaceIsClaimThenPlaceForEveryPlaceFlagsByte() public {
        _filledAsk();
        for (uint256 f; f < 256; ++f) {
            _sameAsClaimThenPlace(0, uint8(f));
        }
    }

    function testFuzz_claimToPlaceIsClaimThenPlaceForAnyFlags(uint8 claimFlags, uint8 placeFlags) public {
        _filledAsk();
        _sameAsClaimThenPlace(claimFlags, placeFlags);
    }

    /// `claimToPlace` with these flags bytes against `claim` (Internal) then `place`, each from the same state, which
    /// it leaves as it found it.
    function _sameAsClaimThenPlace(uint8 claimFlags, uint8 placeFlags) internal {
        uint256 claimW = OloOps.tagW(c, OloOps.posW(300, claimFlags));
        uint256 placeW = OloOps.placeW(true, T, LOT, 300, placeFlags);
        bytes32 before = _claimToPlaceState();
        uint256 snap = vm.snapshotState();
        vm.startPrank(account);
        (bool ok, bytes memory ret) =
            address(broker).call(abi.encodeCall(broker.claim, (OloOps.key(c), claimW, Settlement.Internal)));
        if (ok) (ok, ret) = address(broker).call(abi.encodeCall(broker.place, (OloOps.key(c), placeW)));
        vm.stopPrank();
        bytes32 apart = _claimToPlaceState();
        vm.revertToState(snap);
        vm.prank(account);
        (bool ok2, bytes memory ret2) =
            address(broker).call(abi.encodeCall(broker.claimToPlace, (OloOps.key(c), claimW, placeW)));
        assertEq(ok2, ok, "both run or both revert");
        assertEq(ret2, ret, "the same revert, or the same order id and stored");
        assertEq(_claimToPlaceState(), ok ? apart : before, "the same order and balances, or nothing changed");
        vm.revertToState(snap);
    }

    /// The order at 300, the clone's book balances and the owner's wallet.
    function _claimToPlaceState() internal view returns (bytes32) {
        (uint256 tick, uint256 open, uint256 filled, bool isBid, address maker) = book.orderOf(c, 300);
        return keccak256(
            abi.encode(
                tick,
                open,
                filled,
                isBid,
                maker,
                book.balanceOf(baseId, address(broker)),
                book.balanceOf(quoteId, address(broker)),
                base.balanceOf(account),
                quote.balanceOf(account)
            )
        );
    }

    // ----------------------------------------------------------- claimToAmendRest

    /// The filled ask at 300 and a bid of the clone's at 301, LOT at T, its growth to 2 LOT paid by the ask's quote.
    function _filledAskAndBid() internal {
        _filledAsk();
        vm.startPrank(account);
        broker.depositToBook(address(quote), _qu(LOT, T));
        broker.place(OloOps.key(c), OloOps.placeW(true, T, LOT, 301, 0));
        vm.stopPrank();
    }

    function _growW(uint8 flags) internal view returns (uint256) {
        return OloOps.tagW(c, OloOps.modifyW(301, T, 2 * LOT, flags));
    }

    /// `claimToAmendRest` is `claim` (Internal) then `amend`: the same order, the same return, the same balances.
    function test_claimToAmendRestIsClaimThenAmend() public {
        _filledAskAndBid();
        uint256 claimW = OloOps.tagW(c, OloOps.posW(300, 0));
        uint256 snap = vm.snapshotState();
        vm.startPrank(account);
        broker.claim(OloOps.key(c), claimW, Settlement.Internal);
        uint256 stored1 = broker.amend(OloOps.key(c), _growW(0));
        vm.stopPrank();
        bytes32 apart = _claimToAmendRestState();
        vm.revertToState(snap);
        vm.prank(account);
        uint256 stored2 = broker.claimToAmendRest(OloOps.key(c), claimW, _growW(0));
        assertEq(stored2, stored1, "stored");
        assertEq(stored2, 2 * LOT, "the bid grown");
        assertEq(_claimToAmendRestState(), apart, "the same orders and balances");
        (,, uint256 filled,,) = book.orderOf(c, 300);
        assertEq(filled, 0, "the ask claimed");
        _noResidue();
    }

    /// Each half is checked as its own entry checks it, and a refusal of either undoes both: the claim needs CLAIM, the
    /// modify MODIFY; the market, the pause; a claim's settle flag, a modify's WALLET or CALLBACK. AUTO passes.
    function test_claimToAmendRestChecksEachHalf() public {
        _filledAskAndBid();
        uint256 claimW = OloOps.tagW(c, OloOps.posW(300, 0));
        uint64 expiry = uint64(block.timestamp + 1 days);
        vm.prank(account);
        broker.addDelegate(ai, true, Acts.MODIFY, expiry);
        _amendRefused(ai, claimW, _growW(0), IBroker.ActionDenied.selector);
        vm.prank(account);
        broker.updateDelegate(ai, true, Acts.CLAIM | Acts.PLACE, expiry);
        _amendRefused(ai, claimW, _growW(0), IBroker.ActionDenied.selector);
        vm.prank(account);
        broker.updateDelegate(ai, false, Acts.CLAIM | Acts.MODIFY, expiry);
        _amendRefused(ai, claimW, _growW(0), IBroker.MarketDenied.selector);
        vm.startPrank(account);
        broker.updateDelegate(ai, true, Acts.CLAIM | Acts.MODIFY, expiry);
        broker.setPaused(true);
        vm.stopPrank();
        _amendRefused(ai, claimW, _growW(0), IBroker.Paused.selector);
        vm.prank(account);
        broker.setPaused(false);
        _amendRefused(
            ai, OloOps.tagW(c, OloOps.posW(300, SettleFlags.WALLET)), _growW(0), IBroker.SettleFlagRejected.selector
        );
        _amendRefused(ai, claimW, _growW(SettleFlags.WALLET), IBroker.SettleFlagRejected.selector);
        _amendRefused(ai, claimW, _growW(SettleFlags.CALLBACK), IBroker.SettleFlagRejected.selector);
        vm.prank(ai);
        uint256 stored = broker.claimToAmendRest(OloOps.key(c), claimW, _growW(SettleFlags.AUTO));
        assertEq(stored, 2 * LOT, "a delegate with both actions, AUTO allowed");
        (,, uint256 filled,,) = book.orderOf(c, 300);
        assertEq(filled, 0, "the ask claimed");
    }

    /// `who`'s claimToAmendRest refused with `sel`: the filled ask at 300 still waiting, unclaimed, the bid at 301 as it was.
    function _amendRefused(address who, uint256 claimW, uint256 modifyW, bytes4 sel) internal {
        vm.prank(who);
        vm.expectRevert(sel);
        broker.claimToAmendRest(OloOps.key(c), claimW, modifyW);
        (,, uint256 filled,,) = book.orderOf(c, 300);
        assertEq(filled, LOT, "the fill still unclaimed");
        (, uint256 open,,,) = book.orderOf(c, 301);
        assertEq(open, LOT, "the bid as it was");
    }

    /// `claimToAmendRest` checks a claim's and a modify's flags inline, as `_checkFlags` and `_exec` would (Broker), held
    /// to `claim` (Internal) then `amend` as `claimToPlace` is to `claim` then `place`: every value of each half's
    /// flags byte, the other clear, and any two together.
    function test_claimToAmendRestIsClaimThenAmendForEveryClaimFlagsByte() public {
        _filledAskAndBid();
        for (uint256 f; f < 256; ++f) {
            _sameAsClaimThenAmend(uint8(f), 0);
        }
    }

    function test_claimToAmendRestIsClaimThenAmendForEveryModifyFlagsByte() public {
        _filledAskAndBid();
        for (uint256 f; f < 256; ++f) {
            _sameAsClaimThenAmend(0, uint8(f));
        }
    }

    function testFuzz_claimToAmendRestIsClaimThenAmendForAnyFlags(uint8 claimFlags, uint8 modifyFlags) public {
        _filledAskAndBid();
        _sameAsClaimThenAmend(claimFlags, modifyFlags);
    }

    /// `claimToAmendRest` with these flags bytes against `claim` (Internal) then `amend`, each from the same state, which
    /// it leaves as it found it.
    function _sameAsClaimThenAmend(uint8 claimFlags, uint8 modifyFlags) internal {
        uint256 claimW = OloOps.tagW(c, OloOps.posW(300, claimFlags));
        uint256 modifyW = _growW(modifyFlags);
        bytes32 before = _claimToAmendRestState();
        uint256 snap = vm.snapshotState();
        vm.startPrank(account);
        (bool ok, bytes memory ret) =
            address(broker).call(abi.encodeCall(broker.claim, (OloOps.key(c), claimW, Settlement.Internal)));
        if (ok) (ok, ret) = address(broker).call(abi.encodeCall(broker.amend, (OloOps.key(c), modifyW)));
        vm.stopPrank();
        bytes32 apart = _claimToAmendRestState();
        vm.revertToState(snap);
        vm.prank(account);
        (bool ok2, bytes memory ret2) =
            address(broker).call(abi.encodeCall(broker.claimToAmendRest, (OloOps.key(c), claimW, modifyW)));
        assertEq(ok2, ok, "both run or both revert");
        assertEq(ret2, ret, "the same revert, or the same stored");
        assertEq(_claimToAmendRestState(), ok ? apart : before, "the same orders and balances, or nothing changed");
        vm.revertToState(snap);
    }

    /// `_claimToPlaceState` and the bid at 301.
    function _claimToAmendRestState() internal view returns (bytes32) {
        (uint256 tick, uint256 open, uint256 filled, bool isBid, address maker) = book.orderOf(c, 301);
        return keccak256(abi.encode(_claimToPlaceState(), tick, open, filled, isBid, maker));
    }

    /// A batch replace or modify rests a new order at an empty index (a replace of one is a post; a modify rests every
    /// index its mask names), so a delegate needs place and amend both for either: an amend-only seat opens nothing
    /// through a batch.
    function test_aBatchReplaceOrModifyNeedsPlaceAndAmend() public {
        address bot = address(0xB07);
        vm.startPrank(account);
        broker.depositToBook(address(base), 2 * LOT);
        broker.addDelegate(bot, true, Acts.MODIFY, uint64(block.timestamp + 1 days));
        vm.stopPrank();
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        uint256[3] memory replace = OloOps.batchW(OloOps.REPLACE, false, 9, 0, 0, orders);
        uint256[3] memory modify = OloOps.batchW(OloOps.MODIFY, false, 9, 0, 1, orders);
        vm.prank(bot);
        vm.expectRevert(IBroker.ActionDenied.selector);
        broker.manageBatch(OloOps.key(c), OloOps.tagW(c, replace[0]), [replace[1], replace[2]], Settlement.Internal);
        vm.prank(bot);
        vm.expectRevert(IBroker.ActionDenied.selector);
        broker.manageBatch(OloOps.key(c), OloOps.tagW(c, modify[0]), [modify[1], modify[2]], Settlement.Internal);
        vm.prank(account);
        broker.updateDelegate(bot, true, Acts.PLACE | Acts.MODIFY, uint64(block.timestamp + 1 days));
        vm.prank(bot);
        broker.manageBatch(OloOps.key(c), OloOps.tagW(c, replace[0]), [replace[1], replace[2]], Settlement.Internal);
        assertEq(book.balanceOf(baseId, address(broker)), LOT, "the post escrowed LOT of the account's base");
    }
}
