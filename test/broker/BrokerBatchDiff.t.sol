// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {Settlement} from "../../src/broker/IBroker.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";

/// Broker batch debits against the same `manageBatchSubs` on a mirror maker.
/// The fee floor is the listing constraint; both paths read the market's fee from C.
contract BrokerBatchDiffTest is BrokerFixture {
    function test_postAndPartialClaim_shareZeroAndRounded() public {
        _postAndClaim(0, 1_234_567, 7);
        _postAndClaim(3_333, 4_000_001, 8);
    }

    function test_replaceAndModifyMatchTheBook() public {
        book.setMarketMakerShare(m, 3_333);
        c = book.configOf(m);
        address mirror = _maker();
        _sync(mirror, address(broker), 2, false, LOT, LOT);
        uint256[4] memory smaller;
        smaller[0] = OloOps.sub(T, LOT / 2);
        smaller[1] = OloOps.sub(T + 1, LOT / 2);
        _apply(mirror, address(broker), OloOps.REPLACE, false, 2, 0, smaller);
        _sync(mirror, address(broker), 3, false, LOT, 0);
        uint256[4] memory moved;
        moved[0] = OloOps.sub(T + 4, LOT);
        _apply(mirror, address(broker), OloOps.MODIFY, false, 3, 1, moved);
    }

    function test_frozenMarketCancelsAndRefusesANewPost() public {
        address mirror = _maker();
        _sync(mirror, address(broker), 5, false, LOT, 0);
        MarketWord posted = c;
        book.setMarketFee(m, 10_050, 0);
        uint256[4] memory again;
        again[0] = OloOps.sub(T, LOT);
        // The fee move is a new version of the same key. A replace that names the previous version
        // cannot rest there. Cancel of that version still settles.
        uint256[3] memory replace = OloOps.batchW(OloOps.REPLACE, false, 5, SettleFlags.AUTO, 0, again);
        vm.prank(account);
        vm.expectRevert();
        broker.manageBatch(
            OloOps.key(posted), OloOps.tagW(posted, replace[0]), [replace[1], replace[2]], Settlement.Internal
        );
        uint256[3] memory cancel = OloOps.batchW(OloOps.CANCEL, false, 5, 0, 1, again);
        _applyWords(mirror, address(broker), cancel);
    }

    function test_replaceOwnerWalletDoesNotPayReleasedEscrow() public {
        vm.prank(account);
        broker.depositToBook(address(base), 2 * LOT);
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, LOT);
        uint256[3] memory post = OloOps.batchW(OloOps.POST, false, 9, SettleFlags.AUTO, 0, orders);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), OloOps.tagW(c, post[0]), [post[1], post[2]], Settlement.Internal);
        uint256[4] memory smaller;
        smaller[0] = OloOps.sub(T, LOT / 2);
        uint256[3] memory replaced = OloOps.batchW(OloOps.REPLACE, false, 9, SettleFlags.AUTO, 0, smaller);
        uint256 wallet = base.balanceOf(account);
        uint256 bookBefore = book.balanceOf(baseId, address(broker));
        vm.prank(account);
        broker.manageBatch(
            OloOps.key(c), OloOps.tagW(c, replaced[0]), [replaced[1], replaced[2]], Settlement.OwnerWallet
        );
        assertEq(base.balanceOf(account), wallet);
        assertGt(book.balanceOf(baseId, address(broker)), bookBefore);
        _noResidue();
    }

    function _postAndClaim(uint16 share, uint256 amount, uint16 slot) internal {
        book.setMarketMakerShare(m, share);
        c = book.configOf(m);
        address mirror = _maker();
        _sync(mirror, address(broker), slot, false, amount, 0);
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.batchList(OloOps.slotGroupAt(mirror, slot, 1, T)),
            OloOps.tagW(c, OloOps.takeW(true, amount / 2, OloOps.WALLET))
        );
        vm.prank(taker);
        book.take(
            OloOps.key(c),
            OloOps.batchList(OloOps.slotGroupAt(address(broker), slot, 1, T)),
            OloOps.tagW(c, OloOps.takeW(true, amount / 2, OloOps.WALLET))
        );
        uint256[4] memory none;
        uint256[3] memory claim = OloOps.batchW(OloOps.CLAIM, false, slot, 0, 0, none);
        _applyWords(mirror, address(broker), claim);
    }

    /// Posts the same ask on `mirror` and the broker, then checks the book-balance deltas match.
    function _sync(address mirror, address clone, uint16 slot, bool bid, uint256 amount0, uint256 amount1) internal {
        uint256[4] memory orders;
        orders[0] = OloOps.sub(T, amount0);
        if (amount1 != 0) orders[1] = OloOps.sub(T + 1, amount1);
        uint256[3] memory w = OloOps.batchW(OloOps.POST, bid, slot, SettleFlags.AUTO, 0, orders);
        _applyWords(mirror, clone, w);
    }

    function _apply(
        address mirror,
        address clone,
        uint8 kind,
        bool bid,
        uint16 slot,
        uint8 mask,
        uint256[4] memory orders
    ) internal {
        _applyWords(mirror, clone, OloOps.batchW(kind, bid, slot, 0, mask, orders));
    }

    function _applyWords(address mirror, address clone, uint256[3] memory w) internal {
        uint256 mirrorBase = book.balanceOf(baseId, mirror);
        uint256 mirrorQuote = book.balanceOf(quoteId, mirror);
        vm.prank(mirror);
        book.manageBatchSubs(OloOps.key(c), w[0] & 7 == 0 ? w[0] : OloOps.tagW(c, w[0]), [w[1], w[2]]);

        uint256 brokerBase = book.balanceOf(baseId, clone);
        uint256 brokerQuote = book.balanceOf(quoteId, clone);
        uint256 walletBase = base.balanceOf(account);
        uint256 walletQuote = quote.balanceOf(account);
        vm.prank(account);
        broker.manageBatch(OloOps.key(c), OloOps.tagW(c, w[0]), [w[1], w[2]], Settlement.Internal);
        int256 mirrorBaseCost = int256(mirrorBase) - int256(book.balanceOf(baseId, mirror));
        int256 mirrorQuoteCost = int256(mirrorQuote) - int256(book.balanceOf(quoteId, mirror));
        int256 brokerBaseCost = int256(brokerBase) - int256(book.balanceOf(baseId, clone)) + int256(walletBase)
            - int256(base.balanceOf(account));
        int256 brokerQuoteCost = int256(brokerQuote) - int256(book.balanceOf(quoteId, clone)) + int256(walletQuote)
            - int256(quote.balanceOf(account));
        assertEq(brokerBaseCost, mirrorBaseCost);
        assertEq(brokerQuoteCost, mirrorQuoteCost);
        assertEq(base.balanceOf(clone), 0);
        assertEq(quote.balanceOf(clone), 0);
    }
}
