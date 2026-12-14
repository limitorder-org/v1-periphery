// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {Broker} from "../../src/broker/Broker.sol";
import {BrokerFactory} from "../../src/broker/BrokerFactory.sol";
import {IBrokerFactory, ModuleSetup} from "../../src/broker/IBrokerFactory.sol";
import {DelegateInit, IBroker} from "../../src/broker/IBroker.sol";
import {FlipStrategy} from "../../src/hosting/FlipStrategy.sol";
import {FlipStrategyFactory} from "../../src/hosting/FlipStrategyFactory.sol";
import {IFlipStrategyFactory} from "../../src/hosting/IFlipStrategyFactory.sol";
import {FlipPolicy} from "../../src/hosting/IFlipStrategy.sol";
import {ICloneFactory} from "../../src/interfaces/ICloneFactory.sol";
import {Artifacts} from "../../script/olo/Artifacts.sol";

/// A module factory that reports the right book but hands back a strategy that is not the caller's: what
/// `createWith` must refuse to seat as a delegate.
contract LyingModuleFactory {
    address public immutable book;
    address public immutable strategy;

    constructor(address book_, address strategy_) {
        book = book_;
        strategy = strategy_;
    }

    function createModule(address, bytes calldata) external payable returns (address) {
        return strategy;
    }
}

/// BrokerFactory: a bare clone seats nobody; `createWith` makes, funds and seats its modules and delegates in one
/// transaction, and refuses a module of another book, clone or owner.
contract BrokerFactoryTest is BrokerFixture {
    address internal third = address(0x3333);

    function test_bareCreateHasNoDelegateAndNoFlip() public {
        address bare = factory.create(account);
        Broker created = Broker(bare);
        assertEq(created.owner(), account);
        assertEq(created.activeDelegates().length, 0);
    }

    /// Each seat the factory writes logs the scope it starts with: a `DelegateInit`'s actions 0 as every action (63),
    /// allMarkets as given.
    function test_createWithLogsEachSeatAsItStarts() public {
        uint64 expiry = uint64(block.timestamp + 30 days);
        DelegateInit[] memory delegates = new DelegateInit[](2);
        delegates[0] = DelegateInit({who: address(0xD1), expiry: expiry, allMarkets: true, actions: 0});
        delegates[1] = DelegateInit({who: address(0xD2), expiry: expiry, allMarkets: false, actions: 1});
        vm.expectEmit(true, false, false, true);
        emit IBroker.DelegateAdded(
            address(0xD1), uint256(expiry) | uint256(1) << 64 | uint256(63) << 128 | uint256(1) << 144
        );
        vm.expectEmit(true, false, false, true);
        emit IBroker.DelegateAdded(address(0xD2), uint256(expiry) | uint256(1) << 64 | uint256(1) << 128);
        vm.prank(account);
        factory.createWith(delegates, new ModuleSetup[](0));
    }

    function test_createWithFlipAndDelegateIsOneTransaction() public {
        FlipStrategyFactory flips = _newFlipFactory(address(book), address(factory));
        uint64 expiry = uint64(block.timestamp + 30 days);
        FlipPolicy memory policy = FlipPolicy({enabled: true, minEligibleFilled: 0});
        ModuleSetup[] memory modules = new ModuleSetup[](1);
        modules[0] = ModuleSetup({
            factory: address(flips), init: abi.encode(policy), value: 0, expiry: expiry, allMarkets: true, actions: 0
        });
        DelegateInit[] memory delegates = new DelegateInit[](1);
        delegates[0] = DelegateInit({who: address(0xD1), expiry: expiry, allMarkets: true, actions: 0});
        vm.prank(account);
        (address created, address[] memory made) = factory.createWith(delegates, modules);
        address strategy = made[0];
        Broker broker2 = Broker(created);
        FlipStrategy flip = FlipStrategy(strategy);
        assertEq(broker2.owner(), account);
        assertEq(broker2.activeDelegates().length, 2);
        assertEq(flip.owner(), account);
        assertEq(flip.broker(), created);
        assertEq(address(flip).balance, 0, "a strategy holds no native currency");
        assertEq(flips.strategyOf(created), strategy);
        assertTrue(flip.policy().enabled);
        (,,,, bool flipActive, bool flipAll) = broker2.delegateOf(strategy);
        (,,,, bool delegateActive, bool delegateAll) = broker2.delegateOf(address(0xD1));
        assertTrue(flipActive && flipAll);
        assertTrue(delegateActive && delegateAll);
    }

    function test_createWithRejectsASeatWithoutExpiry() public {
        FlipStrategyFactory flips = _newFlipFactory(address(book), address(factory));
        ModuleSetup[] memory modules = new ModuleSetup[](1);
        modules[0] = ModuleSetup({factory: address(flips), init: "", value: 0, expiry: 0, allMarkets: true, actions: 0});
        vm.expectRevert(IBroker.BadExpiry.selector);
        vm.prank(account);
        factory.createWith(new DelegateInit[](0), modules);
    }

    function test_createWithFundsItsModulesExactly() public {
        FlipStrategyFactory flips = _newFlipFactory(address(book), address(factory));
        ModuleSetup[] memory modules = new ModuleSetup[](1);
        modules[0] = ModuleSetup({
            factory: address(flips),
            init: "",
            value: 1 ether,
            expiry: uint64(block.timestamp + 30 days),
            allMarkets: true,
            actions: 0
        });
        vm.deal(account, 3 ether);
        vm.prank(account);
        vm.expectRevert(IBrokerFactory.UnexpectedValue.selector);
        factory.createWith{value: 2 ether}(new DelegateInit[](0), modules);
        vm.prank(account);
        vm.expectRevert(IBrokerFactory.UnexpectedValue.selector);
        factory.createWith(new DelegateInit[](0), modules);
        vm.prank(account);
        vm.expectRevert(IBrokerFactory.UnexpectedValue.selector);
        factory.createWith{value: 1}(new DelegateInit[](0), new ModuleSetup[](0));
        modules[0].factory = address(0);
        modules[0].value = 0;
        vm.prank(account);
        vm.expectRevert(ICloneFactory.BadAddress.selector);
        factory.createWith(new DelegateInit[](0), modules);
    }

    function test_aModuleIsMadeOnlyDuringItsClonesCreation() public {
        FlipStrategyFactory flips = _newFlipFactory(address(book), address(factory));
        // a caller that is not the clone's factory, then the factory itself once the clone is initialized
        vm.expectRevert(IFlipStrategyFactory.NotBrokerFactory.selector);
        flips.createModule(address(broker), "");
        vm.prank(address(factory));
        vm.expectRevert(IFlipStrategyFactory.NotBrokerFactory.selector);
        flips.createModule(address(broker), "");
    }

    /// A FlipStrategyFactory makes strategies for its own BrokerFactory's clones only (`brokerFactory`): a clone of
    /// another BrokerFactory of the same book is NotBrokerFactory, whether its owner asks (`create`) or its factory
    /// does (a `createWith` module).
    function test_aStrategyIsMadeOnlyForItsBrokerFactorysClones() public {
        FlipStrategyFactory flips = _newFlipFactory(address(book), address(factory));
        assertEq(flips.brokerFactory(), address(factory));
        BrokerFactory other = _newBrokerFactory(address(book));
        address foreign = other.create(account);
        vm.prank(account);
        vm.expectRevert(IFlipStrategyFactory.NotBrokerFactory.selector);
        flips.create(foreign);
        ModuleSetup[] memory modules = new ModuleSetup[](1);
        modules[0] = ModuleSetup({
            factory: address(flips),
            init: "",
            value: 0,
            expiry: uint64(block.timestamp + 30 days),
            allMarkets: true,
            actions: 0
        });
        vm.prank(account);
        vm.expectRevert(IFlipStrategyFactory.NotBrokerFactory.selector);
        other.createWith(new DelegateInit[](0), modules);
        assertEq(flips.strategyOf(foreign), address(0));
        // its own BrokerFactory's clone: made
        address own = factory.create(account);
        vm.prank(account);
        address strategy = flips.create(own);
        assertEq(flips.strategyOf(own), strategy);
    }

    /// A FlipStrategyFactory is deployed for a BrokerFactory of its own book: an address with no code, or a
    /// BrokerFactory of another book, is BadAddress.
    function test_aFlipFactoryNeedsABrokerFactoryOfItsBook() public {
        Artifacts.requireFactories();
        bytes memory code = vm.getCode(Artifacts.FLIP_FACTORY_ART);
        vm.expectRevert(ICloneFactory.BadAddress.selector);
        this.deployRaw(bytes.concat(code, abi.encode(address(book), address(0xBEEF))));
        address otherBooks = address(_newBrokerFactory(address(quote)));
        vm.expectRevert(ICloneFactory.BadAddress.selector);
        this.deployRaw(bytes.concat(code, abi.encode(address(book), otherBooks)));
        assertTrue(this.deployRaw(bytes.concat(code, abi.encode(address(book), address(factory)))) != address(0));
    }

    /// CREATE of `init`, its revert bubbled.
    function deployRaw(bytes memory init) external returns (address made) {
        assembly ("memory-safe") {
            made := create(0, add(init, 0x20), mload(init))
            if iszero(made) {
                returndatacopy(0, 0, returndatasize())
                revert(0, returndatasize())
            }
        }
    }

    function test_createWithRefusesAModuleFactoryOfAnotherBook() public {
        FlipStrategyFactory elsewhere = _newFlipFactory(address(quote), address(_newBrokerFactory(address(quote))));
        vm.prank(account);
        vm.expectRevert(IBrokerFactory.WrongModuleFactory.selector);
        factory.createWith(new DelegateInit[](0), _oneModule(address(elsewhere)));
    }

    function test_createWithRefusesAStrategyThatIsNotTheCallers() public {
        // a real strategy of this book, made for someone else's clone, handed back by a lying factory
        FlipStrategyFactory flips = _newFlipFactory(address(book), address(factory));
        address theirs = factory.create(third);
        vm.prank(third);
        address stranger = flips.create(theirs);
        LyingModuleFactory liar = new LyingModuleFactory(address(book), stranger);
        vm.prank(account);
        vm.expectRevert(IBrokerFactory.WrongModuleFactory.selector);
        factory.createWith(new DelegateInit[](0), _oneModule(address(liar)));
    }

    function _oneModule(address moduleFactory) internal view returns (ModuleSetup[] memory modules) {
        modules = new ModuleSetup[](1);
        modules[0] = ModuleSetup({
            factory: moduleFactory,
            init: "",
            value: 0,
            expiry: uint64(block.timestamp + 30 days),
            allMarkets: true,
            actions: 0
        });
    }
}
