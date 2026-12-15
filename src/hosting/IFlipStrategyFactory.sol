// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IBrokerModuleFactory} from "../broker/IBrokerModule.sol";
import {ICloneFactory} from "../interfaces/ICloneFactory.sol";

/// @title IFlipStrategyFactory
/// @notice One shared FlipStrategy implementation per book, and at most one strategy per Broker clone: a clone is one
/// Flip to Make strategy (one policy over its orders, its book account the strategy's inventory), and an owner with
/// several strategies has several clones. A strategy is created only when an owner opts in: on its own (`create`), or
/// as a module of a new Broker clone (`createModule`, called by `BrokerFactory.createWith`). Only for a clone of the
/// BrokerFactory it was deployed with (`brokerFactory`): a strategy calls the clone's entries of that Broker's source
/// (`claimToAmendRest`, a bulk's Stream operation), which a clone of an earlier BrokerFactory of the same book lacks.
interface IFlipStrategyFactory is ICloneFactory, IBrokerModuleFactory {
    /// `createModule` from anyone but the clone's own factory, or for a clone already initialized; `create` or
    /// `createModule` for a clone whose factory is not `brokerFactory`.
    error NotBrokerFactory();
    /// `create` from anyone but the Broker clone's owner.
    error NotBrokerOwner();
    /// The clone already has a strategy from this factory.
    error StrategyExists();
    /// `createModule` with native currency: a strategy holds none.
    error UnexpectedValue();

    event StrategyCreated(address indexed owner, address indexed broker, address indexed strategy);

    /// @notice The BrokerFactory whose clones this factory makes strategies for (fixed at deployment)
    function brokerFactory() external view returns (address);

    /// @notice The strategy this factory made for the Broker clone `broker_`, or address(0)
    function strategyOf(address broker_) external view returns (address);

    /// @notice A disabled strategy for `broker_`, by the clone's owner (NotBrokerOwner otherwise), who owns it: its owner
    /// is fixed in its code. NotBrokerFactory when the clone is not `brokerFactory`'s; StrategyExists when it has one. It
    /// writes no policy and moves no tokens; the owner then sets a policy and seats it as a delegate of the clone
    /// (actions place, amend, cancel and claim).
    function create(address broker_) external returns (address strategy);
}
