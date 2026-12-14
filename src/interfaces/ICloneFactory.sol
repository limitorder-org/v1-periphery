// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

/// @title ICloneFactory
/// @notice What the periphery's clone factories share (BrokerFactory, FlipStrategyFactory): one implementation, deployed
/// with the factory, and an EIP-1167 clone of it per owner.
interface ICloneFactory {
    /// An address argument is zero, or a book without code.
    error BadAddress();
    /// The clone's CREATE or CREATE2 failed (CREATE2: its address holds a clone already).
    error CreateFailed();

    /// @notice The implementation every clone of this factory delegates to
    function implementation() external view returns (address);
}
