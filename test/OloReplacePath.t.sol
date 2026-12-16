// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {OloBase} from "./OloBase.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {OloBook} from "olobook/src/OloBook.sol";
import {OloIndexer} from "../script/olo/OloIndexer.sol";

/// The replace path counter. A cleared side bit on an index that no longer rests is not a flip.
/// A live sub-order rested on the other side is. The empty slot is its own path. None of these
/// counts is relaxed: each assertion is the one path and not the others.
contract OloReplacePathTest is OloBase, OloIndexer {
    function setUp() public {
        vm.recordLogs();
        _deploy();
        _ixSeedOwner(address(this));
        _ixSeedTokens(baseId - 1);
        _ixApplyLogs(address(book), vm.getRecordedLogs());
    }

    function test_replace_paths_distinguish_empty_same_side_and_a_live_flip() public {
        address maker = _maker();
        _ixApplyLogs(address(book), vm.getRecordedLogs());

        uint256 emptyBefore = ixPath[P_REPLACE_EMPTY];
        uint256 keptBefore = ixPath[P_REPLACE];
        uint256 flipBefore = ixPath[P_REPLACE_FLIP];
        // nothing live in slot 7: a replace there is the empty path, not a flip, even though the new word has side bits
        _send(maker, OloOps.ladderW(OloOps.REPLACE, true, 7, 0, T - 10, LOT, 2, 1));
        assertEq(ixPath[P_REPLACE_EMPTY], emptyBefore + 1);
        assertEq(ixPath[P_REPLACE], keptBefore);
        assertEq(ixPath[P_REPLACE_FLIP], flipBefore);

        // three bids. Replacing them with two bids clears index 2's side bit. The two that still rest stay bids.
        _send(maker, OloOps.ladderW(OloOps.POST, true, 4, 0, T - 40, LOT, 3, 1));
        keptBefore = ixPath[P_REPLACE];
        flipBefore = ixPath[P_REPLACE_FLIP];
        _send(maker, OloOps.ladderW(OloOps.REPLACE, true, 4, 0, T - 50, LOT, 2, 1));
        assertEq(ixPath[P_REPLACE], keptBefore + 1, "same side, one index emptied");
        assertEq(ixPath[P_REPLACE_FLIP], flipBefore, "clearing an emptied index is not a flip");

        // those two live bids rested again as asks
        keptBefore = ixPath[P_REPLACE];
        flipBefore = ixPath[P_REPLACE_FLIP];
        _send(maker, OloOps.ladderW(OloOps.REPLACE, false, 4, 0, T + 50, LOT, 2, 1));
        assertEq(ixPath[P_REPLACE_FLIP], flipBefore + 1, "a live bid rested as an ask");
        assertEq(ixPath[P_REPLACE], keptBefore);
    }

    function _send(address maker, uint256[3] memory w) internal {
        uint256 params = w[0] & 0xf == OloOps.POST ? w[0] : OloOps.tagW(c, w[0]);
        vm.prank(maker);
        book.manageBatchSubs(OloOps.key(c), params, OloOps.wordsOf(w));
        _ixApplyLogs(address(book), vm.getRecordedLogs());
    }
}
