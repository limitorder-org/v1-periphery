// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {IBroker, OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";
import {Acts, Op, Ops} from "./BrokerTestLib.sol";

/// Claim and cancel releases. One settlement for a call. OwnerWallet moves only that release.
contract BrokerSettlementTest is BrokerFixture {
    address internal session = address(0xB0B);

    function _ask(uint32 pos) internal {
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, 4 * LOT, pos, SettleFlags.AUTO));
    }

    function _fill(uint32 pos, uint256 amount) internal {
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.poolList(OloOps.poolEntry(pos, T)),
            OloOps.tagW(c, OloOps.takeW(true, amount, OloOps.WALLET))
        );
    }

    function test_claimInternalStaysInTheBook() public {
        _ask(110);
        _fill(110, LOT);
        uint256 wallet = quote.balanceOf(account);
        uint256 before = book.balanceOf(quoteId, address(broker));
        vm.prank(account);
        broker.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(110, 0)), Settlement.Internal);
        assertGt(book.balanceOf(quoteId, address(broker)), before);
        assertEq(quote.balanceOf(account), wallet);
        _noResidue();
    }

    function test_ownerWalletMovesOnlyTheRelease() public {
        vm.prank(account);
        broker.depositToBook(address(quote), 1_000);
        _ask(111);
        _fill(111, LOT);
        uint256 free = book.balanceOf(quoteId, address(broker));
        uint256 wallet = quote.balanceOf(account);
        uint256 delegateWallet = quote.balanceOf(session);
        vm.prank(account);
        broker.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(111, 0)), Settlement.OwnerWallet);
        assertEq(book.balanceOf(quoteId, address(broker)), free);
        assertGt(quote.balanceOf(account), wallet);
        assertEq(quote.balanceOf(session), delegateWallet);
        _noResidue();
    }

    function test_delegateMayChooseOwnerWalletWithoutAnExtraBit() public {
        vm.startPrank(account);
        broker.addDelegate(session, true, Acts.CLAIM, uint64(block.timestamp + 24 hours));
        vm.stopPrank();
        _ask(112);
        _fill(112, LOT);
        uint256 free = book.balanceOf(quoteId, address(broker));
        uint256 wallet = quote.balanceOf(account);
        vm.prank(session);
        broker.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(112, 0)), Settlement.OwnerWallet);
        assertEq(book.balanceOf(quoteId, address(broker)), free);
        assertGt(quote.balanceOf(account), wallet);
        assertEq(quote.balanceOf(session), 0);
        _noResidue();
    }

    /// An OwnerWallet claim or cancel passes the book only what `claim` and `cancel` read, the position and the tag;
    /// the op's kind alone sets the cancel bit (40) of the book's release to an address. A delegate allowed to claim
    /// cannot cancel by setting bit 40, and bits 40-205, which `claim` and `cancel` leave unread, settle as under
    /// Internal rather than reverting.
    function test_ownerWalletReadsOnlyThePositionAndTheTag() public {
        vm.startPrank(account);
        broker.addDelegate(session, true, Acts.CLAIM, uint64(block.timestamp + 24 hours));
        vm.stopPrank();
        _ask(121);
        _fill(121, LOT);
        uint256 junk = (uint256(1) << 40) | (uint256(1) << 41) | (uint256(1) << 150);
        uint256 baseWallet = base.balanceOf(account);
        uint256 quoteWallet = quote.balanceOf(account);
        vm.prank(session);
        broker.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(121, 0)) | junk, Settlement.OwnerWallet);
        (, uint256 open,,,) = book.orderOf(c, 121);
        assertEq(open, 3 * LOT, "claimed, not cancelled: the order rests on");
        assertEq(base.balanceOf(account), baseWallet, "no refund");
        assertGt(quote.balanceOf(account), quoteWallet, "the fills' proceeds");
        // a delegate without the cancel right still cannot cancel
        vm.prank(session);
        vm.expectRevert(IBroker.ActionDenied.selector);
        broker.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(121, 0)) | junk, Settlement.OwnerWallet);
        // the owner's cancel with the same bits cancels, its open amount refunded
        vm.prank(account);
        broker.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(121, 0)) | junk, Settlement.OwnerWallet);
        assertEq(base.balanceOf(account), baseWallet + 3 * LOT, "the open amount refunded");
        _noResidue();
    }

    function test_callerWithoutClaimCannotRoute() public {
        vm.startPrank(account);
        broker.addDelegate(session, true, Acts.PLACE, uint64(block.timestamp + 24 hours));
        vm.stopPrank();
        _ask(113);
        _fill(113, LOT);
        vm.prank(session);
        vm.expectRevert(IBroker.ActionDenied.selector);
        broker.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(113, 0)), Settlement.OwnerWallet);
        vm.prank(session);
        vm.expectRevert(IBroker.ActionDenied.selector);
        broker.claim(OloOps.key(c), OloOps.tagW(c, OloOps.posW(113, 0)), Settlement.Internal);
    }

    function test_bulkUsesOneDestination() public {
        _ask(114);
        _ask(115);
        _fill(114, LOT);
        _fill(115, LOT);
        uint256 free = book.balanceOf(quoteId, address(broker));
        Op[] memory ops = new Op[](2);
        ops[0] = Op(OpKind.Claim, MarketWord.unwrap(OloOps.key(c)), OloOps.tagW(c, OloOps.posW(114, 0)), 0, 0, "");
        ops[1] = Op(OpKind.Claim, MarketWord.unwrap(OloOps.key(c)), OloOps.tagW(c, OloOps.posW(115, 0)), 0, 0, "");
        vm.prank(account);
        broker.runBulk(Settlement.OwnerWallet, Ops.pack(ops));
        assertEq(book.balanceOf(quoteId, address(broker)), free);
        _noResidue();
        _ask(116);
        _fill(116, LOT);
        uint256 wallet = quote.balanceOf(account);
        ops = new Op[](1);
        ops[0] = Op(OpKind.Claim, MarketWord.unwrap(OloOps.key(c)), OloOps.tagW(c, OloOps.posW(116, 0)), 0, 0, "");
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        assertEq(quote.balanceOf(account), wallet);
        assertGt(book.balanceOf(quoteId, address(broker)), free);
    }

    function test_releaseThenConsumeDoesNotDoubleSpend() public {
        vm.prank(account);
        broker.depositToBook(address(quote), 1_000);
        _ask(117);
        _fill(117, LOT);
        uint256 placeWord = OloOps.placeW(true, T, LOT, 118, SettleFlags.AUTO);
        uint256 escrow = _escrow(placeWord);
        Op[] memory ops = new Op[](2);
        ops[0] = Op(OpKind.Claim, MarketWord.unwrap(OloOps.key(c)), OloOps.tagW(c, OloOps.posW(117, 0)), 0, 0, "");
        ops[1] = Op(OpKind.Place, MarketWord.unwrap(OloOps.key(c)), placeWord, 0, 0, "");
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        broker.runBulk(Settlement.OwnerWallet, Ops.pack(ops));
        // 1,000 stayed available for the bid, so the wallet only funded escrow - 1,000, and got the release, paid by the
        // book straight to the wallet (the clone logs no event of its own for it).
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
        assertEq(quote.balanceOf(account), wallet + _qu(LOT, T) + 50 - (escrow - 1_000));
        _noResidue();
    }

    function test_internalReleaseIsReusedByTheNextOp() public {
        _ask(119);
        _fill(119, LOT);
        uint256 wallet = quote.balanceOf(account);
        Op[] memory ops = new Op[](2);
        ops[0] = Op(OpKind.Claim, MarketWord.unwrap(OloOps.key(c)), OloOps.tagW(c, OloOps.posW(119, 0)), 0, 0, "");
        ops[1] = Op(
            OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, T, LOT, 120, SettleFlags.AUTO), 0, 0, ""
        );
        vm.prank(account);
        broker.runBulk(Settlement.Internal, Ops.pack(ops));
        // Claim proceeds are about a lot plus the fee, and the bid escrows one lot. No wallet pull.
        assertEq(quote.balanceOf(account), wallet);
        assertGt(book.balanceOf(quoteId, address(broker)), 0);
        _noResidue();
    }

    function test_takeInAnOwnerWalletBulkStaysInternal() public {
        address maker = _plain(T - 1, true, LOT);
        bytes memory list = OloOps.poolList(OloOps.poolEntry(posOf[maker], T - 1));
        uint256 params = OloOps.takeW(false, LOT, SettleFlags.AUTO);
        Op[] memory ops = new Op[](1);
        // the sale's base comes from the owner's wallet (AUTO)
        ops[0] = Op(OpKind.Take, MarketWord.unwrap(OloOps.key(c)), OloOps.tagW(c, params), 0, 0, list);
        uint256 wallet = base.balanceOf(account);
        vm.prank(account);
        broker.runBulk(Settlement.OwnerWallet, Ops.pack(ops));
        assertLt(base.balanceOf(account), wallet);
        assertGt(book.balanceOf(quoteId, address(broker)), 0);
        _noResidue();
    }

    function test_cancelRefundDoesNotSweepPreexisting() public {
        vm.prank(account);
        broker.depositToBook(address(base), LOT + 500);
        vm.prank(account);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, 121, SettleFlags.AUTO));
        assertEq(book.balanceOf(baseId, address(broker)), 500);
        uint256 wallet = base.balanceOf(account);
        vm.prank(account);
        broker.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(121, 0)), Settlement.OwnerWallet);
        assertEq(book.balanceOf(baseId, address(broker)), 500);
        assertEq(base.balanceOf(account), wallet + LOT);
        _noResidue();
    }
}
