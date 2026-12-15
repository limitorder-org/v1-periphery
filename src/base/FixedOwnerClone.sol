// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IClone} from "../interfaces/IClone.sol";
import {TransientLock} from "./TransientLock.sol";

/// @title FixedOwnerClone
/// @notice A clone whose owner is fixed at its creation: the 20 bytes after the clone's EIP-1167 runtime (45 bytes,
/// then the owner; CloneFactory `_cloneOwned`), read with EXTCODECOPY on the clone's own address (warm: the account
/// that runs, about 100 gas) rather than from storage (2,100 for the first read of a transaction). A caller cannot
/// forge them: they are the running account's code, and on the implementation itself 20 bytes of its own bytecode,
/// not an address anyone chose. No transfer, and no transfer function: a new owner means a new clone.
abstract contract FixedOwnerClone is IClone, TransientLock {
    /// @inheritdoc IClone
    address public immutable factory;
    /// @dev The implementation's own address: called on it, `owner()` is address(1), so it is never an account.
    address internal immutable _self;

    modifier onlyOwner() {
        if (msg.sender != _owner()) revert NotOwner();
        _;
    }

    constructor() {
        factory = msg.sender;
        _self = address(this);
    }

    /// @inheritdoc IClone
    /// @dev Bytes 45-64 of its code. address(1) on the implementation, which is never an account.
    function owner() public view returns (address) {
        return address(this) == _self ? address(1) : _owner();
    }

    /// @dev Bytes 45-64 of this account's code: the clone's owner. On the implementation, bytes of its own code.
    function _owner() internal view returns (address o) {
        assembly ("memory-safe") {
            extcodecopy(address(), 0x00, 45, 20)
            o := shr(96, mload(0x00))
        }
    }

    /// @dev The factory's initialization names the owner it wrote into the clone's code.
    function _initOwner(address owner_) internal view {
        if (msg.sender != factory) revert NotFactory();
        if (owner_ == address(0) || owner_ == address(1) || owner_ != _owner()) revert BadAddress();
    }

    function _reentered() internal pure override {
        revert Locked();
    }
}
