// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {OloBase} from "./OloBase.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {MarketLib, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;

/// OLO_INDEXING.md's "Mixed sides, worked" (3): its four `manageBatchSubs` words, here as the document gives them, held
/// to the core's encoder (OloOps, which the core's tests hold to the book) and run on the book. A sub-order's side is
/// its own params bit, 136 + i, stored at 246 + i: a modify rests each named order on the side its bit names, so an s_i
/// left 0 turns a bid into an ask; bit 3 (there is no slot-wide side) makes the kind 8-15, BadBatch.
contract OloBatchSidesTest is OloBase {
    uint16 internal constant SLOT = 7;
    uint256 internal constant ASK_TICK = 34_200_100;
    uint256 internal constant BID_TICK = 34_190_000;

    // the document's words (p before the tag, amountWords[0]; amountWords[1] is 0 throughout)
    uint256 internal constant POST_P = 0x020000000000000826cac209da2400000070;
    uint256 internal constant POST_A = 0x1e848000000000000000000000000f4240;
    uint256 internal constant KEEP_P = 0x020000000000000826cac000000020000072;
    uint256 internal constant TURN_P = 0x000000000000000826cac000000020000072;
    uint256 internal constant MODIFY_A = 0x2dc6c00000000000000000000000000000;
    uint256 internal constant BIT3_P = 0x0209b2b000000078;
    uint256 internal constant BIT3_A = 0x1e8480;

    address internal mk;

    function setUp() public {
        _deploy();
        mk = _maker();
    }

    /// Each word is the one the core's encoder builds for the call the document names.
    function test_theDocumentsWordsAreTheCoresEncoder() public pure {
        uint256[3] memory post = OloOps.withSides(
            OloOps.batchW(
                OloOps.POST, false, SLOT, 0, 0, [OloOps.sub(ASK_TICK, 1_000_000), OloOps.sub(BID_TICK, 2_000_000), 0, 0]
            ),
            0x2
        );
        assertEq(post[0], POST_P, "post p");
        assertEq(post[1], POST_A, "post amounts");
        assertEq(post[2], 0);
        uint256[4] memory bid3 = [uint256(0), OloOps.sub(BID_TICK, 3_000_000), 0, 0];
        uint256[3] memory keep = OloOps.withSides(OloOps.batchW(OloOps.MODIFY, false, SLOT, 0, 0x2, bid3), 0x2);
        assertEq(keep[0], KEEP_P, "keep p");
        assertEq(keep[1], MODIFY_A, "modify amounts");
        assertEq(keep[2], 0);
        uint256[3] memory turn = OloOps.batchW(OloOps.MODIFY, false, SLOT, 0, 0x2, bid3);
        assertEq(turn[0], TURN_P, "turn p");
        assertEq(turn[1], MODIFY_A);
        uint256[3] memory bit3 =
            OloOps.batchW(OloOps.POST, false, SLOT, 0, 0, [OloOps.sub(BID_TICK, 2_000_000), 0, 0, 0]);
        assertEq(bit3[0] | 1 << 3, BIT3_P, "p with bit 3 set");
        assertEq(bit3[1], BIT3_A);
    }

    /// The words on the book: the post rests an ask and a bid; the modify with s_1 = 1 keeps the bid; the same modify
    /// with s_1 = 0 settles the bid on its side and rests an ask of 3,000,000 at the bid's tick, below the price, from
    /// the maker's base; a post with bit 3 set is BadBatch.
    function test_theDocumentsWordsOnTheBook() public {
        uint256 baseId = book.tokenId(address(base));
        uint256 quoteId = book.tokenId(address(quote));
        MarketWord k = OloOps.key(c);

        vm.prank(mk);
        vm.expectRevert(IOloBookBase.BadBatch.selector);
        book.manageBatchSubs(k, BIT3_P, [BIT3_A, 0]);

        vm.prank(mk);
        book.manageBatchSubs(k, POST_P, [POST_A, 0]);
        (uint256 word,) = book.batchOf(c, mk, SLOT);
        assertEq((word >> 246) & 0xf, 0x2, "an ask, a bid");

        uint256 snap = vm.snapshotState();
        vm.prank(mk);
        book.manageBatchSubs(k, OloOps.tagW(c, KEEP_P), [MODIFY_A, 0]);
        (word,) = book.batchOf(c, mk, SLOT);
        assertEq((word >> 246) & 0xf, 0x2, "s_1 = 1: still an ask, a bid");
        _units(3_000_000, word, 1); // the bid's new amount
        vm.revertToState(snap);

        uint256 baseBefore = book.balanceOf(baseId, mk);
        uint256 quoteBefore = book.balanceOf(quoteId, mk);
        vm.prank(mk);
        book.manageBatchSubs(k, OloOps.tagW(c, TURN_P), [MODIFY_A, 0]);
        (word,) = book.batchOf(c, mk, SLOT);
        assertEq((word >> 246) & 0xf, 0x0, "s_1 = 0: an ask, an ask");
        assertEq((word >> (2 + 61)) & ((1 << 26) - 1), BID_TICK, "at the bid's tick");
        _units(3_000_000, word, 1);
        assertEq(baseBefore - book.balanceOf(baseId, mk), 3_000_000, "the ask's base escrowed");
        assertGt(book.balanceOf(quoteId, mk), quoteBefore, "the bid's quote refunded");
    }

    /// Sub-order `i`'s open units in `word`, checked against `amount` stored as its units and q.
    function _units(uint256 amount, uint256 word, uint256 i) internal pure returns (uint256 units) {
        uint256 sub = (word >> (2 + 61 * i)) & ((1 << 61) - 1);
        units = sub >> 31;
        assertEq(units * 10 ** ((sub >> 26) & 0x1f), amount, "stored amount");
    }
}
