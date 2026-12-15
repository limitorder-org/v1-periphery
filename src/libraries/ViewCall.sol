// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

/// @title ViewCall
/// @notice A view call of up to three word arguments, its first words read as they come: FlipStrategy's reads of a
/// clone's seats, market allowlist and pause (its operators). Solidity's return decoders, at these
/// call sites, moved how via-IR lays out every flip of the strategy (+48 a flip, +50 to +482 a cancel, measured:
/// docs/ASSEMBLY.md); this reads the words raw and leaves every decision to the caller.
library ViewCall {
    /// @dev `target`'s `selector(a, b, c)`, each argument a full word (a callee taking fewer reads its own and ignores
    /// the rest), its answer's first `n` words into `out[0 .. n - 1]`. Reverts as the call does, its revert data
    /// bubbled, and with no data when the call returns fewer than `n` words. The call data is written into `out` (the
    /// caller's allocation, 0x64 of its 0xc0 bytes) before the call and the answer over it: no other memory is
    /// touched, and `out[n ..]` holds what is left of the call data. `n` is 1 to 6 (the call sites' literals).
    function read(address target, bytes4 selector, uint256 a, uint256 b, uint256 c, uint256[6] memory out, uint256 n)
        internal
        view
    {
        assembly ("memory-safe") {
            // the selector in out's first 4 bytes; `a` from byte 4 overwrites whatever lies below them in its word
            mstore(out, selector)
            mstore(add(out, 0x04), a)
            mstore(add(out, 0x24), b)
            mstore(add(out, 0x44), c)
            // n at most 6: at most 0xc0 bytes, out's own
            let size := shl(5, n)
            if iszero(staticcall(gas(), target, out, 0x64, out, size)) {
                // the frame ends: the revert data from 0, over whatever lies there
                returndatacopy(0, 0, returndatasize())
                revert(0, returndatasize())
            }
            if lt(returndatasize(), size) { revert(0, 0) }
        }
    }
}
