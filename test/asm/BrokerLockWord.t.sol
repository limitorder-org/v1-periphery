// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "../broker/BrokerFixture.sol";
import {IBroker} from "../../src/broker/IBroker.sol";

/// The Broker's pull callback reads its call's frame from the lock's word (TransientLock `_lockWord`):
/// the actor and PAYS, which a trading call writes (`_setLockWord`) and clears. Every pull test runs it inside a trading
/// call; this one runs it outside.
contract BrokerLockWordTest is BrokerFixture {
    /// Outside a trading call the word is zero: the book's own call is refused as anyone else's (NotAuthorized), and
    /// nothing moves; after a trading call it is zero again.
    function test_the_pull_callback_reads_the_lock_word() public {
        uint256 held = base.balanceOf(account);
        vm.expectRevert(IBroker.NotAuthorized.selector);
        broker.oloPayCallback(address(base), 1);
        vm.prank(address(book));
        vm.expectRevert(IBroker.NotAuthorized.selector);
        broker.oloPayCallback(address(base), 1);
        vm.prank(account);
        broker.depositToBook(address(base), 5);
        vm.prank(address(book));
        vm.expectRevert(IBroker.NotAuthorized.selector);
        broker.oloPayCallback(address(base), 1);
        assertEq(base.balanceOf(account), held - 5, "only the deposit moved");
    }
}
