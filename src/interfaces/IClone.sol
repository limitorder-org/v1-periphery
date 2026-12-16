// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

/// @title IClone
/// @notice What every EIP-1167 clone of the periphery shares (a Broker, a FlipStrategy): an owner fixed when the clone
/// is created, in its code (FixedOwnerClone), the factory that deployed its implementation, and the errors both use.
/// There is no ownership transfer: a new owner means a new clone.
interface IClone {
    /// The caller is not the clone's owner.
    error NotOwner();
    /// A call came in while another call holds the contract's lock.
    error Locked();
    /// An address argument is zero, or the implementation's lock value address(1), or has no code where code is needed.
    error BadAddress();
    /// The clone's initialization, from anyone but the factory.
    error NotFactory();
    /// The initialization of a clone that is initialized already, or of the implementation.
    error AlreadyInitialized();

    /// @notice The clone's owner, fixed at its creation (address(1) on the implementation, which is never an account)
    function owner() external view returns (address);

    /// @notice The factory that deployed the implementation, the only caller that may initialize a clone
    function factory() external view returns (address);
}
