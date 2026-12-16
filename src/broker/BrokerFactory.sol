// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Broker} from "./Broker.sol";
import {DelegateInit, IBrokerInit} from "./IBroker.sol";
import {IBrokerFactory, ModuleSetup} from "./IBrokerFactory.sol";
import {IBrokerModule, IBrokerModuleFactory} from "./IBrokerModule.sol";
import {CloneFactory} from "../base/CloneFactory.sol";

/// @title BrokerFactory
/// @notice See IBrokerFactory. The implementation is deployed with the factory (a book without code: BadAddress).
contract BrokerFactory is IBrokerFactory, CloneFactory {
    /// @inheritdoc IBrokerFactory
    address public immutable book;

    /// @inheritdoc IBrokerFactory
    address public transient creating;

    constructor(address book_) CloneFactory(address(new Broker(book_))) {
        book = book_;
    }

    /// @inheritdoc IBrokerFactory
    function create(address owner_) external returns (address broker) {
        if (owner_ == address(0)) revert BadAddress();
        broker = _cloneOwned(owner_);
        _initBare(owner_, broker);
    }

    /// @inheritdoc IBrokerFactory
    function createAt(address owner_, bytes32 salt) external returns (address broker) {
        if (owner_ == address(0)) revert BadAddress();
        broker = _cloneOwnedAt(owner_, _saltOf(msg.sender, salt));
        _initBare(owner_, broker);
    }

    /// @inheritdoc IBrokerFactory
    function cloneAddress(address creator, address owner_, bytes32 salt) external view returns (address) {
        return _cloneOwnedAddress(owner_, _saltOf(creator, salt));
    }

    /// @dev A bare clone's initialization: no delegate, no module.
    function _initBare(address owner_, address broker) private {
        creating = broker;
        IBrokerInit(broker).initialize(owner_, new DelegateInit[](0));
        creating = address(0);
        emit BrokerCreated(owner_, broker);
    }

    /// @dev The CREATE2 salt of a clone `creator` makes with `salt`: no one else's call can take its address first.
    function _saltOf(address creator, bytes32 salt) private pure returns (bytes32) {
        return keccak256(abi.encode(creator, salt));
    }

    /// @inheritdoc IBrokerFactory
    /// @dev A module is seated only when its factory reports this factory's book and the module itself reports this
    /// book, the new clone and the caller as its owner (WrongModuleFactory). Those are the contracts' own answers: they
    /// catch a factory of another book or a misrouted call, not a contract built to lie, so the caller names module
    /// factories it trusts.
    function createWith(DelegateInit[] calldata delegates, ModuleSetup[] calldata modules)
        external
        payable
        returns (address broker, address[] memory moduleAddresses)
    {
        _checkFunding(modules);
        broker = _cloneOwned(msg.sender);
        moduleAddresses = _initWith(broker, delegates, modules);
    }

    /// @inheritdoc IBrokerFactory
    function createWithAt(DelegateInit[] calldata delegates, ModuleSetup[] calldata modules, bytes32 salt)
        external
        payable
        returns (address broker, address[] memory moduleAddresses)
    {
        _checkFunding(modules);
        broker = _cloneOwnedAt(msg.sender, _saltOf(msg.sender, salt));
        moduleAddresses = _initWith(broker, delegates, modules);
    }

    /// @dev `msg.value` must be the sum of the modules' `value`s (UnexpectedValue).
    function _checkFunding(ModuleSetup[] calldata modules) private view {
        uint256 funded;
        for (uint256 i; i < modules.length; ++i) {
            funded += modules[i].value;
        }
        if (funded != msg.value) revert UnexpectedValue();
    }

    /// @dev `createWith`'s setup of the caller's new clone `broker`: its modules made and seated first, then
    /// `delegates`.
    function _initWith(address broker, DelegateInit[] calldata delegates, ModuleSetup[] calldata modules)
        private
        returns (address[] memory moduleAddresses)
    {
        creating = broker;
        moduleAddresses = new address[](modules.length);
        DelegateInit[] memory seats = new DelegateInit[](modules.length + delegates.length);
        for (uint256 i; i < modules.length; ++i) {
            ModuleSetup calldata m = modules[i];
            address module = _makeModule(m, broker);
            moduleAddresses[i] = module;
            seats[i] = DelegateInit({who: module, expiry: m.expiry, allMarkets: m.allMarkets, actions: m.actions});
        }
        for (uint256 i; i < delegates.length; ++i) {
            seats[modules.length + i] = delegates[i];
        }
        IBrokerInit(broker).initialize(msg.sender, seats);
        creating = address(0);
        emit BrokerCreated(msg.sender, broker);
    }

    function _makeModule(ModuleSetup calldata m, address broker) private returns (address module) {
        if (m.factory == address(0)) revert BadAddress();
        if (IBrokerModuleFactory(m.factory).book() != book) revert WrongModuleFactory();
        module = IBrokerModuleFactory(m.factory).createModule{value: m.value}(broker, m.init);
        if (
            IBrokerModule(module).book() != book || IBrokerModule(module).broker() != broker
                || IBrokerModule(module).owner() != msg.sender
        ) revert WrongModuleFactory();
    }
}
