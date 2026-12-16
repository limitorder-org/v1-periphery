// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {DelegateInit} from "./IBroker.sol";
import {ICloneFactory} from "../interfaces/ICloneFactory.sol";

/// @notice A contract delegate made for the new clone by `factory` (an IBrokerModuleFactory of this factory's book),
/// funded with `value` of the call's native value, and seated on the terms given (`expiry` required; `actions == 0`
/// selects every action bit, as in `DelegateInit`, unlike `addDelegate`).
struct ModuleSetup {
    address factory;
    bytes init;
    uint256 value;
    uint64 expiry;
    bool allMarkets;
    uint16 actions;
}

/// @title IBrokerFactory
/// @notice One Broker implementation for one book, and a clone of it per owner. It knows no module type: `createWith`
/// seats any module an IBrokerModuleFactory of this book makes, so the hosting layer depends on this one, never the
/// other way.
interface IBrokerFactory is ICloneFactory {
    /// `createWith`'s native value is not the sum of its modules' `value`s.
    error UnexpectedValue();
    /// A module's factory is of another book, or the module it made is not this book's, this clone's and the caller's.
    error WrongModuleFactory();

    event BrokerCreated(address indexed owner, address indexed broker);

    /// @notice The OloBook every clone of this factory trades on
    function book() external view returns (address);

    /// @notice The clone `create`, `createWith`, `createAt` or `createWithAt` is making while it runs (zero otherwise).
    /// A clone's owner is fixed in its code from the start, so it cannot tell a new clone from a running one: the clone
    /// initializes only while it is this (AlreadyInitialized), and a module factory makes a module only for it
    function creating() external view returns (address);

    /// @notice A clone owned by `owner_`, and nothing else: no delegate, no module, no allowance
    function create(address owner_) external returns (address broker);

    /// @notice A clone owned by the caller, its modules made and seated first, then `delegates`, in one transaction. At
    /// most ten seats in all. `msg.value` funds the modules: it must be the sum of their `value`s. Grants no ERC-20
    /// allowance.
    function createWith(DelegateInit[] calldata delegates, ModuleSetup[] calldata modules)
        external
        payable
        returns (address broker, address[] memory moduleAddresses);

    /// @notice `create(owner_)` at an address known before it exists, `cloneAddress(msg.sender, owner_, salt)`: CREATE2,
    /// its salt `keccak256(abi.encode(msg.sender, salt))`, so no one else's call can take the address first. An owner
    /// approves its tokens to the clone, or a wallet batches that approval and the clone's first calls, before the clone
    /// is made. CreateFailed when the address holds a clone already (pick another salt).
    function createAt(address owner_, bytes32 salt) external returns (address broker);

    /// @notice `createWith(delegates, modules)` at an address known before it exists, `cloneAddress(msg.sender,
    /// msg.sender, salt)` (CREATE2, as `createAt`). The modules' own addresses are their factories'.
    function createWithAt(DelegateInit[] calldata delegates, ModuleSetup[] calldata modules, bytes32 salt)
        external
        payable
        returns (address broker, address[] memory moduleAddresses);

    /// @notice The address of the clone owned by `owner_` that `creator`'s `createAt(owner_, salt)` makes, or, with
    /// `owner_` the creator, its `createWithAt(..., salt)`: whether it exists yet or not.
    function cloneAddress(address creator, address owner_, bytes32 salt) external view returns (address);
}
