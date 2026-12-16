// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {Broker} from "../../src/broker/Broker.sol";
import {IBrokerFactory, ModuleSetup} from "../../src/broker/IBrokerFactory.sol";
import {DelegateInit, IBroker} from "../../src/broker/IBroker.sol";
import {FlipStrategy} from "../../src/hosting/FlipStrategy.sol";
import {FlipStrategyFactory} from "../../src/hosting/FlipStrategyFactory.sol";
import {FlipPolicy} from "../../src/hosting/IFlipStrategy.sol";
import {IClone} from "../../src/interfaces/IClone.sol";
import {ICloneFactory} from "../../src/interfaces/ICloneFactory.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";

/// BrokerFactory's CREATE2 entries: `createAt` and `createWithAt` make the clone `cloneAddress` names before it
/// exists, at an address no other caller's call can take, bound to its owner.
contract BrokerFactoryAtTest is BrokerFixture {
    address internal creator = address(0xC4EA);
    address internal owner2 = address(0x0A2);
    address internal attacker = address(0xBAD);
    bytes32 internal constant SALT = keccak256("salt");

    /// The clone lands where `cloneAddress` said, owned by its owner, initialized bare, and logs its creation.
    function test_createAtLandsWhereCloneAddressSays() public {
        address predicted = factory.cloneAddress(creator, owner2, SALT);
        assertEq(predicted.code.length, 0, "not made yet");
        vm.expectEmit(true, true, false, false, address(factory));
        emit IBrokerFactory.BrokerCreated(owner2, predicted);
        vm.prank(creator);
        address made = factory.createAt(owner2, SALT);
        assertEq(made, predicted);
        assertEq(Broker(made).owner(), owner2);
        assertEq(Broker(made).activeDelegates().length, 0);
        assertEq(factory.creating(), address(0));
        assertEq(Broker(made).factory(), address(factory));
    }

    /// The salt binds the caller: an attacker's call with the same salt lands elsewhere, and the creator's call still
    /// lands where it was told.
    function test_noOtherCallerTakesTheAddress() public {
        address predicted = factory.cloneAddress(creator, owner2, SALT);
        vm.prank(attacker);
        address elsewhere = factory.createAt(owner2, SALT);
        assertTrue(elsewhere != predicted, "another caller, another address");
        assertEq(elsewhere, factory.cloneAddress(attacker, owner2, SALT));
        vm.prank(creator);
        assertEq(factory.createAt(owner2, SALT), predicted);
    }

    /// The address binds the owner (it is in the creation code), and a salt makes one clone: a second is
    /// CreateFailed.
    function test_theOwnerIsBoundAndASaltMakesOne() public {
        assertTrue(factory.cloneAddress(creator, owner2, SALT) != factory.cloneAddress(creator, account, SALT));
        assertTrue(factory.cloneAddress(creator, owner2, SALT) != factory.cloneAddress(creator, owner2, bytes32(0)));
        vm.startPrank(creator);
        factory.createAt(owner2, SALT);
        vm.expectRevert(ICloneFactory.CreateFailed.selector);
        factory.createAt(owner2, SALT);
        vm.expectRevert(ICloneFactory.BadAddress.selector);
        factory.createAt(address(0), bytes32(uint256(1)));
        vm.stopPrank();
    }

    /// The clone made by CREATE2 runs its implementation's code as one made by CREATE does: the same runtime code but
    /// the owner it carries.
    function test_aCreate2CloneIsACreateClone() public {
        vm.prank(creator);
        address made = factory.createAt(account, SALT);
        assertEq(keccak256(made.code), keccak256(address(broker).code), "the fixture's clone, the same owner");
    }

    /// An owner approves its tokens to the address before the clone exists; the clone's first bulk pulls on that
    /// allowance.
    function test_anApprovalBeforeTheCloneIsHonoured() public {
        address predicted = factory.cloneAddress(owner2, owner2, SALT);
        quote.mint(owner2, 1e30);
        vm.startPrank(owner2);
        quote.approve(predicted, type(uint256).max);
        factory.createAt(owner2, SALT);
        Broker(predicted).place(OloOps.key(c), OloOps.placeW(true, T, LOT, 950, SettleFlags.AUTO));
        vm.stopPrank();
        (,,,, address maker) = book.orderOf(c, 950);
        assertEq(maker, predicted);
    }

    /// `createWithAt`: the caller's clone at `cloneAddress(caller, caller, salt)`, its strategy made and seated and its
    /// delegates seated, as `createWith` does; the modules' value checked first.
    function test_createWithAtMakesAndSeats() public {
        FlipStrategyFactory flips = _newFlipFactory(address(book), address(factory));
        uint64 expiry = uint64(block.timestamp + 30 days);
        ModuleSetup[] memory modules = new ModuleSetup[](1);
        modules[0] = ModuleSetup({
            factory: address(flips),
            init: abi.encode(FlipPolicy({enabled: true, minEligibleFilled: 0})),
            value: 0,
            expiry: expiry,
            allMarkets: true,
            actions: 0
        });
        DelegateInit[] memory delegates = new DelegateInit[](1);
        delegates[0] = DelegateInit({who: address(0xD1), expiry: expiry, allMarkets: true, actions: 0});
        address predicted = factory.cloneAddress(owner2, owner2, SALT);

        vm.deal(owner2, 1);
        vm.prank(owner2);
        vm.expectRevert(IBrokerFactory.UnexpectedValue.selector);
        factory.createWithAt{value: 1}(delegates, modules, SALT);

        vm.prank(owner2);
        (address made, address[] memory strategies) = factory.createWithAt(delegates, modules, SALT);
        assertEq(made, predicted);
        assertEq(Broker(made).owner(), owner2);
        assertEq(Broker(made).activeDelegates().length, 2);
        assertEq(FlipStrategy(strategies[0]).broker(), made);
        assertEq(flips.strategyOf(made), strategies[0]);
        (,,,, bool active,) = Broker(made).delegateOf(strategies[0]);
        assertTrue(active, "the strategy seated");
        assertEq(factory.creating(), address(0));
    }
}

/// `withdraw` and `rescueToken` of `type(uint256).max`: the whole balance, read when the call runs; nothing at all
/// when there is none.
contract BrokerWithdrawAllTest is BrokerFixture {
    uint256 internal constant ALL = type(uint256).max;

    function test_withdrawAllEmptiesTheAccount() public {
        vm.startPrank(account);
        broker.depositToBook(address(base), 5e18);
        uint256 wallet = base.balanceOf(account);
        vm.expectEmit(true, true, false, true, address(broker));
        emit IBroker.Withdrew(account, address(base), 5e18);
        broker.withdraw(address(base), ALL);
        vm.stopPrank();
        assertEq(book.balanceOf(baseId, address(broker)), 0);
        assertEq(base.balanceOf(account) - wallet, 5e18);
        _noResidue();
    }

    /// An empty account: no book call, no event, no revert, so a series of withdrawals runs whatever is left.
    function test_withdrawAllOfNothingDoesNothing() public {
        vm.recordLogs();
        vm.prank(account);
        broker.withdraw(address(quote), ALL);
        assertEq(vm.getRecordedLogs().length, 0);
    }

    function test_withdrawAllRefusesAnUnknownToken() public {
        vm.prank(account);
        vm.expectRevert(IBroker.UnknownToken.selector);
        broker.withdraw(address(0xDEAD), ALL);
    }

    function test_withdrawAllIsTheOwners() public {
        vm.prank(address(0xBAD));
        vm.expectRevert(IClone.NotOwner.selector);
        broker.withdraw(address(base), ALL);
    }

    function test_rescueAllSendsTheCloneBalance() public {
        quote.mint(address(broker), 777);
        uint256 wallet = quote.balanceOf(account);
        vm.expectEmit(true, true, false, true, address(broker));
        emit IBroker.Rescued(account, address(quote), 777);
        vm.prank(account);
        broker.rescueToken(address(quote), ALL);
        assertEq(quote.balanceOf(address(broker)), 0);
        assertEq(quote.balanceOf(account) - wallet, 777);
    }

    function test_rescueAllOfNothingDoesNothing() public {
        vm.recordLogs();
        vm.prank(account);
        broker.rescueToken(address(quote), ALL);
        assertEq(vm.getRecordedLogs().length, 0);
    }

    /// A token that does not answer `balanceOf` (no code here) is TokenCallFailed, not a silent nothing.
    function test_rescueAllOfANonTokenReverts() public {
        vm.prank(account);
        vm.expectRevert(IBroker.TokenCallFailed.selector);
        broker.rescueToken(address(0xDEAD), ALL);
    }

    /// The owner's whole exit in one transaction: every token's balance withdrawn, none read first.
    function test_anOwnerSeriesEmptiesTheClone() public {
        vm.startPrank(account);
        broker.depositToBook(address(base), 3e18);
        broker.depositToBook(address(quote), 4e18);
        bytes[] memory calls = new bytes[](3);
        calls[0] = abi.encodeCall(IBroker.withdraw, (address(base), ALL));
        calls[1] = abi.encodeCall(IBroker.withdraw, (address(quote), ALL));
        calls[2] = abi.encodeCall(IBroker.setPaused, (true));
        broker.ownerSeries(calls);
        vm.stopPrank();
        assertEq(book.balanceOf(baseId, address(broker)), 0);
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
        assertTrue(broker.paused());
    }
}
