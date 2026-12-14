// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {OloBase} from "../OloBase.sol";
import {Broker} from "../../src/broker/Broker.sol";
import {BrokerFactory} from "../../src/broker/BrokerFactory.sol";
import {FlipStrategy} from "../../src/hosting/FlipStrategy.sol";
import {FlipStrategyFactory} from "../../src/hosting/FlipStrategyFactory.sol";
import {OloParams} from "../../src/libraries/OloParams.sol";
import {Acts} from "./BrokerTestLib.sol";
import {AMOUNT_FIELD, TICK_FIELD} from "olobook/src/OloTypes.sol";
import {OloMath} from "olobook/src/libraries/OloMath.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";

/// One book, one factory, one clone owned by `account`, with both tokens approved to the clone.
abstract contract BrokerFixture is OloBase {
    BrokerFactory internal factory;
    Broker internal broker;
    address internal account = address(0xA11CE);
    uint16 internal constant actDefault = Acts.ALL;
    uint16 internal constant actPlace = Acts.PLACE;
    uint16 internal constant actClaim = Acts.CLAIM;

    function setUp() public virtual {
        _deploy();
        factory = _newBrokerFactory(address(book));
        broker = Broker(factory.create(account));
        base.mint(account, 1e30);
        quote.mint(account, 1e30);
        vm.startPrank(account);
        base.approve(address(broker), type(uint256).max);
        quote.approve(address(broker), type(uint256).max);
        vm.stopPrank();
    }

    /// @dev A place word's escrow, the book's formula: the stored amount for an ask, its quote rounded up for a bid.
    function _escrow(uint256 placeWord) internal pure returns (uint256) {
        (uint256 q, uint256 units) = OloMath.toUnits((placeWord >> OloParams.PLACE_AMOUNT) & AMOUNT_FIELD);
        uint256 stored = units * OloMath.pow10(q);
        if (placeWord & 1 == 0) return stored;
        return PriceGrid.quoteUp(stored, (placeWord >> OloParams.PLACE_TICK) & TICK_FIELD);
    }

    /// @dev What `call` on `on` (its words carrying AUTO) pulls from the owner's wallet, predicted the way a client
    /// would: simulated on a funded account, its net debit of each token read, the free balance subtracted, the
    /// simulation then reverted. Base in bits 0-127, quote in bits 128-255.
    function _walletPull(Broker on, bytes memory call) internal returns (uint256 pull) {
        address who = on.owner();
        uint256 freeBase = book.balanceOf(baseId, address(on));
        uint256 freeQuote = book.balanceOf(quoteId, address(on));
        uint256 snap = vm.snapshotState();
        base.mint(who, 2e24);
        quote.mint(who, 2e24);
        vm.startPrank(who);
        base.approve(address(on), type(uint256).max);
        quote.approve(address(on), type(uint256).max);
        on.depositToBook(address(base), 1e24);
        on.depositToBook(address(quote), 1e24);
        uint256 base0 = book.balanceOf(baseId, address(on));
        uint256 quote0 = book.balanceOf(quoteId, address(on));
        (bool ok,) = address(on).call(call);
        vm.stopPrank();
        require(ok, "simulated call reverted");
        uint256 baseDebit = base0 - _min(base0, book.balanceOf(baseId, address(on)));
        uint256 quoteDebit = quote0 - _min(quote0, book.balanceOf(quoteId, address(on)));
        vm.revertToState(snap);
        uint256 basePull = baseDebit > freeBase ? baseDebit - freeBase : 0;
        uint256 quotePull = quoteDebit > freeQuote ? quoteDebit - freeQuote : 0;
        pull = basePull | (quotePull << 128);
    }

    function _walletPull(bytes memory call) internal returns (uint256) {
        return _walletPull(broker, call);
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256) {
        return a < b ? a : b;
    }

    function _noResidue() internal view {
        assertEq(base.balanceOf(address(broker)), 0, "base residue");
        assertEq(quote.balanceOf(address(broker)), 0, "quote residue");
    }
}
