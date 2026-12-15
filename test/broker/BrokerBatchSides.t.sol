// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IOloFlashCallback} from "olobook/src/interfaces/IOloFlashCallback.sol";
import {IOloBookExt} from "olobook/src/interfaces/IOloBookExt.sol";
import {IBroker, Settlement} from "../../src/broker/IBroker.sol";
import {OloMath} from "olobook/src/libraries/OloMath.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";
import {Acts} from "./BrokerTestLib.sol";

/// A caller of `flash`. The credit lands on this contract, not on a broker it does not call from.
contract FlashProbe is IOloFlashCallback {
    function poke(address book, address token, uint256 amount) external {
        IOloBookExt(book).flash(token, amount, "");
    }

    function oloFlashCallback(address, uint256, bytes calldata) external {}
}

/// Batch sides are per sub-order: a mixed post pulls each side's own token, and a take fills only the side it consumes.
contract BrokerBatchSidesTest is BrokerFixture {
    function test_mixedPostPullsEachSideExactly() public {
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        orders[1] = OloOps.sub(T + 1, LOT);
        uint256[3] memory w = OloOps.withSides(OloOps.batchW(OloOps.POST, false, 4, SettleFlags.AUTO, 0, orders), 0x1);
        (uint256 q, uint256 units) = OloMath.toUnits(LOT);
        uint256 stored = units * OloMath.pow10(q);
        uint256 pull =
            _walletPull(abi.encodeCall(broker.manageBatch, (OloOps.key(c), w[0], [w[1], w[2]], Settlement.Internal)));
        uint256 baseNeed = uint128(pull);
        uint256 quoteNeed = pull >> 128;
        assertEq(baseNeed, stored, "the ask");
        assertEq(quoteNeed, PriceGrid.quoteUp(stored, T), "the bid only");
        uint256 baseBefore = base.balanceOf(account);
        uint256 quoteBefore = quote.balanceOf(account);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), w[0], [w[1], w[2]], Settlement.Internal);
        assertEq(baseBefore - base.balanceOf(account), baseNeed);
        assertEq(quoteBefore - quote.balanceOf(account), quoteNeed);
        _noResidue();
    }

    /// A delegate's mixed post pulls each token's own escrow from the owner's wallet, spending each allowance by it.
    function test_delegateMixedPostPullsEachTokenExactly() public {
        address who = address(0xD2);
        vm.startPrank(account);
        broker.addDelegate(who, true, Acts.ALL, uint64(block.timestamp + 2 days));
        base.approve(address(broker), 1000 * LOT);
        quote.approve(address(broker), 1000 * LOT);
        vm.stopPrank();
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        orders[1] = OloOps.sub(T + 1, LOT);
        uint256[3] memory w = OloOps.withSides(OloOps.batchW(OloOps.POST, false, 5, SettleFlags.AUTO, 0, orders), 0x1);
        uint256 pull =
            _walletPull(abi.encodeCall(broker.manageBatch, (OloOps.key(c), w[0], [w[1], w[2]], Settlement.Internal)));
        uint256 baseNeed = uint128(pull);
        uint256 quoteNeed = pull >> 128;
        vm.prank(who);
        broker.manageBatch(OloOps.key(c), w[0], [w[1], w[2]], Settlement.Internal);
        assertEq(base.allowance(account, address(broker)), 1000 * LOT - baseNeed);
        assertEq(quote.allowance(account, address(broker)), 1000 * LOT - quoteNeed);
        assertGt(baseNeed, 0);
        assertGt(quoteNeed, 0);
        _noResidue();
    }

    function test_bit3IsNoSlotSide() public {
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        uint256[3] memory w = OloOps.batchW(OloOps.POST, true, 6, SettleFlags.AUTO, 0, orders);
        w[0] |= 1 << 3;
        uint256 quoteBefore = quote.balanceOf(account);
        vm.prank(account);
        // Bit 3 is not a slot side. The broker refuses the kind before the pull and the book.
        vm.expectRevert(IBroker.BadBatchKind.selector);
        broker.manageBatch(OloOps.key(c), w[0], [w[1], w[2]], Settlement.Internal);
        assertEq(quote.balanceOf(account), quoteBefore);
    }

    function test_takeOfAMixedSlotFillsOnlyTheOtherSide() public {
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        orders[1] = OloOps.sub(T + 1, LOT);
        uint256[3] memory w = OloOps.withSides(OloOps.batchW(OloOps.POST, false, 7, SettleFlags.AUTO, 0, orders), 0x1);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), w[0], [w[1], w[2]], Settlement.Internal);
        bytes memory list = OloOps.batchList(OloOps.slotGroup(address(broker), 7, 0x3, [uint256(T), T + 1, 0, 0]));
        uint256 params = OloOps.tagW(c, OloOps.takeW(true, LOT, SettleFlags.AUTO));
        uint256 pull = _walletPull(abi.encodeCall(broker.take, (OloOps.key(c), list, params)));
        assertEq(uint128(pull), 0);
        uint256 payQuote = pull >> 128;
        assertGt(payQuote, 0);
        uint256 quoteBefore = quote.balanceOf(account);
        vm.prank(account);
        (uint256 baseOut, uint256 quoteIn) = broker.take(OloOps.key(c), list, params);
        assertEq(baseOut, LOT);
        assertEq(quoteIn, payQuote);
        assertEq(quoteBefore - quote.balanceOf(account), payQuote);
        _noResidue();
    }

    function test_hundredPercentSellPullsNothing() public {
        uint32 id = book.listMarketQuote(address(base), address(quote), 1_000_000, 6, 1, 0);
        c = book.configOf(id);
        address maker = _maker();
        uint32 pos = _pos();
        posOf[maker] = pos;
        vm.prank(maker);
        book.place(OloOps.key(c), OloOps.placeW(true, T, LOT, pos, 0));
        bytes memory list = OloOps.poolList(OloOps.poolEntry(pos, T));
        uint256 params = OloOps.tagW(c, OloOps.takeW(false, LOT, OloOps.QUOTE | SettleFlags.AUTO));
        uint256 baseBefore = base.balanceOf(account);
        vm.prank(account);
        vm.expectRevert(IOloBookBase.SellBelowFee.selector);
        broker.take(OloOps.key(c), list, params);
        assertEq(base.balanceOf(account), baseBefore);
    }

    function test_flashDoesNotCreditTheClone() public {
        vm.prank(account);
        broker.depositToBook(address(quote), 10 * LOT);
        uint256 onClone = book.balanceOf(quoteId, address(broker));
        FlashProbe probe = new FlashProbe();
        // A flash credits the caller and debits that same account. The clone is not the caller.
        probe.poke(address(book), address(quote), 1);
        assertEq(book.balanceOf(quoteId, address(probe)), 0);
        assertEq(book.balanceOf(quoteId, address(broker)), onClone);
        vm.prank(account);
        (bool ok,) =
            address(broker).call(abi.encodeWithSignature("flash(address,uint256,bytes)", address(quote), 1, ""));
        assertFalse(ok);
        assertEq(book.balanceOf(quoteId, address(broker)), onClone);
    }
}
