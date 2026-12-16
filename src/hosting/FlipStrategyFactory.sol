// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {FlipStrategy} from "./FlipStrategy.sol";
import {FlipPolicy} from "./IFlipStrategy.sol";
import {IFlipStrategyFactory} from "./IFlipStrategyFactory.sol";
import {IBroker} from "../broker/IBroker.sol";
import {IBrokerFactory} from "../broker/IBrokerFactory.sol";
import {IBrokerModuleFactory} from "../broker/IBrokerModule.sol";
import {CloneFactory} from "../base/CloneFactory.sol";

/// @title FlipStrategyFactory
/// @notice See IFlipStrategyFactory. The implementation is deployed with the factory (a book without code: BadAddress).
/// `brokerFactory_` is the book's BrokerFactory of this source (its `book()` the same: BadAddress otherwise).
contract FlipStrategyFactory is IFlipStrategyFactory, CloneFactory {
    /// @inheritdoc IBrokerModuleFactory
    address public immutable book;

    /// @inheritdoc IFlipStrategyFactory
    address public immutable brokerFactory;

    /// @inheritdoc IFlipStrategyFactory
    mapping(address => address) public strategyOf;

    constructor(address book_, address brokerFactory_) CloneFactory(address(new FlipStrategy(book_))) {
        if (brokerFactory_.code.length == 0 || IBrokerModuleFactory(brokerFactory_).book() != book_) {
            revert BadAddress();
        }
        book = book_;
        brokerFactory = brokerFactory_;
    }

    /// @inheritdoc IFlipStrategyFactory
    function create(address broker_) external returns (address strategy) {
        if (broker_ == address(0)) revert BadAddress();
        if (msg.sender != IBroker(broker_).owner()) revert NotBrokerOwner();
        // a clone of this BrokerFactory: an earlier one's Broker lacks entries a strategy calls
        if (IBroker(broker_).factory() != brokerFactory) revert NotBrokerFactory();
        if (strategyOf[broker_] != address(0)) revert StrategyExists();
        strategy = _cloneOwned(msg.sender);
        strategyOf[broker_] = strategy;
        FlipPolicy memory none;
        FlipStrategy(strategy).initialize(msg.sender, broker_, false, none);
        emit StrategyCreated(msg.sender, broker_, strategy);
    }

    /// @inheritdoc IBrokerModuleFactory
    /// @dev Only `brokerFactory`, the clone's own, while it is making that clone (`creating()`; NotBrokerFactory
    /// otherwise). The
    /// strategy's owner is the clone's, read from it (fixed in its code from its creation). `init` is empty, for a
    /// disabled strategy, or `abi.encode(FlipPolicy)`, written as the strategy's policy. Payable as the interface is,
    /// but a strategy holds no native currency: any value is UnexpectedValue (it would stay in this factory).
    function createModule(address broker_, bytes calldata init) external payable returns (address strategy) {
        if (msg.value != 0) revert UnexpectedValue();
        if (broker_ == address(0)) revert BadAddress();
        if (msg.sender != brokerFactory || msg.sender != IBroker(broker_).factory()) revert NotBrokerFactory();
        // the clone's owner is fixed at its creation, so its owner cannot tell a new clone from a running one: the
        // factory's own record of the clone it is making does
        if (IBrokerFactory(msg.sender).creating() != broker_) revert NotBrokerFactory();
        bool configurePolicy = init.length != 0;
        FlipPolicy memory policy;
        if (configurePolicy) policy = abi.decode(init, (FlipPolicy));
        // a clone being created has no strategy yet, unless this same creation names this factory twice
        if (strategyOf[broker_] != address(0)) revert StrategyExists();
        address owner_ = IBroker(broker_).owner();
        strategy = _cloneOwned(owner_);
        strategyOf[broker_] = strategy;
        FlipStrategy(strategy).initialize(owner_, broker_, configurePolicy, policy);
        emit StrategyCreated(owner_, broker_, strategy);
    }
}
