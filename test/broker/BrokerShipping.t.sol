// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {OloBase} from "../OloBase.sol";
import {Artifacts} from "../../script/olo/Artifacts.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {Broker} from "../../src/broker/Broker.sol";
import {BrokerFactory} from "../../src/broker/BrokerFactory.sol";
import {ModuleSetup} from "../../src/broker/IBrokerFactory.sol";
import {DelegateInit, Settlement} from "../../src/broker/IBroker.sol";
import {FlipStrategy} from "../../src/hosting/FlipStrategy.sol";
import {FlipStrategyFactory} from "../../src/hosting/FlipStrategyFactory.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";

/// Exercise the actual source-only shipping artifacts, not the test compilation's creation code.
contract BrokerShippingTest is OloBase {
    BrokerFactory internal factory;
    FlipStrategyFactory internal flips;
    address internal account = address(0xA11CE);

    function setUp() public {
        _deploy();
        Artifacts.requireFresh(Artifacts.BROKER_FACTORY_ART, "");
        Artifacts.requireFresh(Artifacts.FLIP_FACTORY_ART, "");
        factory = BrokerFactory(vm.deployCode(Artifacts.BROKER_FACTORY_ART, abi.encode(address(book))));
        flips =
            FlipStrategyFactory(vm.deployCode(Artifacts.FLIP_FACTORY_ART, abi.encode(address(book), address(factory))));
    }

    function test_shippingRuntimesFitEIP170() public view {
        assertEq(factory.implementation().code.length, 19_836, "Broker runtime changed: review size margin");
        assertLe(factory.implementation().code.length, 24_576);
        assertLe(address(factory).code.length, 24_576);
        assertLe(flips.implementation().code.length, 24_576);
        assertLe(address(flips).code.length, 24_576);
    }

    function test_shippingFactoryPlacesAndReturnsOwnerFunds() public {
        Broker broker = Broker(factory.create(account));
        base.mint(account, LOT);
        vm.startPrank(account);
        base.approve(address(broker), LOT);
        broker.place(OloOps.key(c), OloOps.placeW(false, T, LOT, 7, SettleFlags.AUTO));
        assertEq(base.balanceOf(account), 0);
        broker.cancel(OloOps.key(c), OloOps.tagW(c, OloOps.posW(7, 0)), Settlement.OwnerWallet);
        vm.stopPrank();
        assertEq(base.balanceOf(account), LOT);
        assertEq(base.balanceOf(address(broker)), 0);
        assertEq(quote.balanceOf(address(broker)), 0);
        assertEq(broker.activeDelegates().length, 0);
        assertEq(broker.owner(), account);
    }

    function test_shippingFactoriesCreateOptInHostingAtomically() public {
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
        (address broker_, address[] memory made) = factory.createWith(new DelegateInit[](0), modules);
        address strategy_ = made[0];
        Broker broker = Broker(broker_);
        FlipStrategy strategy = FlipStrategy(strategy_);
        assertEq(broker.owner(), account);
        assertEq(broker.book(), address(book));
        assertEq(broker.activeDelegates().length, 1);
        assertEq(strategy.owner(), account);
        assertEq(strategy.book(), address(book));
        assertEq(strategy.broker(), broker_);
        assertEq(strategy_.balance, 0, "a strategy holds no native currency");
        assertEq(base.allowance(account, broker_), 0, "creation grants no trading allowance");
    }
}
