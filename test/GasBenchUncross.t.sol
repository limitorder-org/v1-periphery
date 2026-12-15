// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {UncrossBase} from "./UncrossBase.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";
import {IOloFlashUncross} from "../src/uncross/IOloFlashUncross.sol";

/// Gas of OloFlashUncross (its shipping artifact, OloBase `_newExec`) against the same two takes sent to the book
/// directly (run with --isolate), each row as frame
/// gas and, as `rc_`, receipt gas (what the sender pays). An uncross of one ask at T and one bid at T + 100, a lot each,
/// flashing quote: `uncross_first` is the executor's first and its recipient's first profit, `uncross` the next one.
/// The direct rows are a taker's account-mode buy of the ask and sell into the bid, its quote already in the book.
contract GasBenchUncross is UncrossBase {
    function _uncross(string memory row) internal {
        (bytes memory ask, bytes memory bid) = _cross(T, T + 100, LOT);
        IOloFlashUncross.UncrossParams memory p = _params(
            address(quote),
            PriceGrid.quoteUp(LOT, T) * 2,
            address(quote),
            1,
            _leg(true, LOT, 0, ask),
            _leg(false, LOT, 0, bid)
        );
        exec.uncross(p);
        _logGas(row);
    }

    function test_gas_uncross() public {
        _uncross("uncross_first");
        _uncross("uncross");
        (bytes memory ask, bytes memory bid) = _cross(T, T + 100, LOT);
        vm.prank(taker);
        book.deposit(address(quote), PriceGrid.quoteUp(LOT, T) * 2);
        vm.prank(taker);
        book.take(OloOps.key(c), ask, OloOps.tagW(c, OloOps.takeW(true, LOT, 0)));
        _logGas("direct_uncross_buy");
        vm.prank(taker);
        book.take(OloOps.key(c), bid, OloOps.tagW(c, OloOps.takeW(false, LOT, 0)));
        _logGas("direct_uncross_sell");
    }
}
