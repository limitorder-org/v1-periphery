// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {ICloneFactory} from "../interfaces/ICloneFactory.sol";

/// @title CloneFactory
/// @notice One implementation, deployed with the factory, and an EIP-1167 minimal proxy of it per owner.
abstract contract CloneFactory is ICloneFactory {
    /// @inheritdoc ICloneFactory
    address public immutable implementation;

    constructor(address implementation_) {
        implementation = implementation_;
    }

    /// @dev A new EIP-1167 proxy of `implementation`, made with CREATE (CreateFailed if the create failed): its 45 bytes
    /// unchanged, with `owner_` in the 20 bytes after them (65 bytes in all: Solady LibClone's layout for a clone with
    /// immutable args). The proxy returns before it reaches them, so every call runs as on a plain EIP-1167 clone, and
    /// explorers still recognize it as one (checked on BscScan); the implementation reads the owner from the clone's
    /// code (FixedOwnerClone).
    function _cloneOwned(address owner_) internal returns (address instance) {
        address impl = implementation;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 0x3d604180600a3d3981f3363d3d373d3d3d363d73000000000000000000000000)
            mstore(add(ptr, 0x14), shl(0x60, impl))
            mstore(add(ptr, 0x28), 0x5af43d82803e903d91602b57fd5bf30000000000000000000000000000000000)
            mstore(add(ptr, 0x37), shl(0x60, owner_))
            instance := create(0, ptr, 0x4b)
        }
        if (instance == address(0)) revert CreateFailed();
    }

    /// @dev `_cloneOwned`'s clone, made with CREATE2 and `salt` (CreateFailed when the address holds code already): its
    /// address is `_cloneOwnedAddress(owner_, salt)` before it exists. The owner is in the creation code, so two owners
    /// never share an address, whatever the salt.
    function _cloneOwnedAt(address owner_, bytes32 salt) internal returns (address instance) {
        address impl = implementation;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 0x3d604180600a3d3981f3363d3d373d3d3d363d73000000000000000000000000)
            mstore(add(ptr, 0x14), shl(0x60, impl))
            mstore(add(ptr, 0x28), 0x5af43d82803e903d91602b57fd5bf30000000000000000000000000000000000)
            mstore(add(ptr, 0x37), shl(0x60, owner_))
            instance := create2(0, ptr, 0x4b, salt)
        }
        if (instance == address(0)) revert CreateFailed();
    }

    /// @dev The address `_cloneOwnedAt(owner_, salt)` makes (EIP-1014: this factory, the salt and the hash of the 75
    /// bytes of creation code `_cloneOwned` writes).
    function _cloneOwnedAddress(address owner_, bytes32 salt) internal view returns (address instance) {
        address impl = implementation;
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 0x3d604180600a3d3981f3363d3d373d3d3d363d73000000000000000000000000)
            mstore(add(ptr, 0x14), shl(0x60, impl))
            mstore(add(ptr, 0x28), 0x5af43d82803e903d91602b57fd5bf30000000000000000000000000000000000)
            mstore(add(ptr, 0x37), shl(0x60, owner_))
            let codeHash := keccak256(ptr, 0x4b)
            // 0xff | this factory | salt | the code's hash: 85 bytes from ptr + 11
            mstore(ptr, address())
            mstore8(add(ptr, 0x0b), 0xff)
            mstore(add(ptr, 0x20), salt)
            mstore(add(ptr, 0x40), codeHash)
            instance := and(keccak256(add(ptr, 0x0b), 0x55), 0xffffffffffffffffffffffffffffffffffffffff)
        }
    }
}
