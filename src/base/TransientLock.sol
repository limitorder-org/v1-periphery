// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

/// @title TransientLock
/// @notice A reentrancy lock in transient storage. It takes no storage slot, so a clone's layout is unchanged.
/// @dev Each contract reverts a reentered call with its own error (`_reentered`): the lock adds nothing to an ABI.
abstract contract TransientLock {
    uint256 private transient _locked;

    modifier nonReentrant() {
        if (_locked != 0) _reentered();
        _locked = 1;
        _;
        _locked = 0;
    }

    /// @dev The lock's word: nonzero while a call holds the lock. A contract may keep its call's frame in it (the
    /// Broker keeps the actor and the pull window there), any nonzero word still being the lock.
    function _lockWord() internal view returns (uint256 word) {
        word = _locked;
    }

    /// @dev Writes the lock's word: nonzero only while the lock is held (inside a `nonReentrant` call).
    function _setLockWord(uint256 word) internal {
        _locked = word;
    }

    /// @dev Reverts with the contract's own error for a call made while the lock is held.
    function _reentered() internal pure virtual;
}
