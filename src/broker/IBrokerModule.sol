// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IClone} from "../interfaces/IClone.sol";

/// @title IBrokerModule
/// @notice A contract delegate made for one clone by a module factory (a FlipStrategy is one): a clone itself, its owner
/// the Broker clone's owner, fixed at its creation. BrokerFactory reads its book, its broker and its owner before it
/// seats the module, so a module of another book, clone or owner is refused.
interface IBrokerModule is IClone {
    function book() external view returns (address);

    function broker() external view returns (address);
}

/// @title IBrokerModuleFactory
/// @notice What `BrokerFactory.createWith` asks of a factory of modules. The broker layer defines it and knows no
/// module type: a hosting layer implements it, so the dependency runs one way, hosting to broker.
interface IBrokerModuleFactory {
    function book() external view returns (address);

    /// @notice Makes a module of this book for the clone `broker`, owned by the clone's owner (fixed in the clone's code
    /// from its creation), during the clone's creation (the clone is not yet initialized). `init` is the module's own
    /// setup, `msg.value` its native funding.
    function createModule(address broker, bytes calldata init) external payable returns (address module);
}
