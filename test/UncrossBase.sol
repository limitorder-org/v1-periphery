// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {OloBase} from "./OloBase.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {MarketWord} from "olobook/src/types/Market.sol";
import {OloFlashUncross} from "../src/uncross/OloFlashUncross.sol";
import {IOloFlashUncross} from "../src/uncross/IOloFlashUncross.sol";

/// The fixture (OloBase) with an executor on its book, and what the uncross suites build their calls from: resting
/// orders and their lists, legs on the fixture market or another, and params that pay `recipient`.
abstract contract UncrossBase is OloBase {
    OloFlashUncross internal exec;
    address internal recipient = address(0xB0B);
    /// One decade above T: P = 10 quote wei per base wei.
    uint256 internal constant RICH = 35_100_000;

    function setUp() public virtual {
        _deploy();
        exec = _newExec();
    }

    /// A fresh maker's order of `size` at `tick` on the fixture market. Returns its one-entry list.
    function _place(bool isBid, uint256 tick, uint256 size) internal returns (bytes memory) {
        return _placeOn(c, isBid, tick, size);
    }

    /// A fresh maker's order of `size` at `tick` on `mc`. Returns its one-entry list.
    function _placeOn(MarketWord mc, bool isBid, uint256 tick, uint256 size) internal returns (bytes memory) {
        address maker = _maker();
        uint32 pos = _pos();
        vm.prank(maker);
        book.place(OloOps.key(mc), OloOps.placeW(isBid, tick, size, pos, 0));
        return OloOps.poolList(OloOps.poolEntry(pos, tick));
    }

    /// An ask at `askTick` and a bid at `bidTick` on the fixture market, `size` each, by two fresh makers.
    function _cross(uint256 askTick, uint256 bidTick, uint256 size)
        internal
        returns (bytes memory ask, bytes memory bid)
    {
        return _crossOn(c, askTick, bidTick, size);
    }

    /// An ask at `askTick` and a bid at `bidTick` on `mc`, `size` each, by two fresh makers.
    function _crossOn(MarketWord mc, uint256 askTick, uint256 bidTick, uint256 size)
        internal
        returns (bytes memory ask, bytes memory bid)
    {
        ask = _placeOn(mc, false, askTick, size);
        bid = _placeOn(mc, true, bidTick, size);
    }

    /// A leg on the fixture market: a take of `amount` (`mode`, OloOps.takeW) over `list`.
    function _leg(bool buy, uint256 amount, uint8 mode, bytes memory list)
        internal
        view
        returns (IOloFlashUncross.Leg memory)
    {
        return _legOn(c, buy, amount, mode, list);
    }

    /// A leg on `mc`: a take of `amount` (`mode`, OloOps.takeW) over `list`.
    function _legOn(MarketWord mc, bool buy, uint256 amount, uint8 mode, bytes memory list)
        internal
        pure
        returns (IOloFlashUncross.Leg memory)
    {
        return IOloFlashUncross.Leg(MarketWord.unwrap(mc), OloOps.takeW(buy, amount, mode), list);
    }

    /// The params of a flash of `amount` of `token` through `first` then `second`, paying `recipient` at least
    /// `minProfit` of `profitToken`, within the hour.
    function _params(
        address token,
        uint256 amount,
        address profitToken,
        uint256 minProfit,
        IOloFlashUncross.Leg memory first,
        IOloFlashUncross.Leg memory second
    ) internal view returns (IOloFlashUncross.UncrossParams memory) {
        return IOloFlashUncross.UncrossParams(
            token, amount, profitToken, minProfit, recipient, block.timestamp + 1 hours, first, second
        );
    }

    /// The executor holds neither fixture token, in its wallet or in the book.
    function _executorEmpty() internal view {
        _walletEmpty();
        assertEq(book.balanceOf(baseId, address(exec)), 0);
        assertEq(book.balanceOf(quoteId, address(exec)), 0);
    }

    /// The executor's wallet holds neither fixture token.
    function _walletEmpty() internal view {
        assertEq(base.balanceOf(address(exec)), 0);
        assertEq(quote.balanceOf(address(exec)), 0);
    }
}
