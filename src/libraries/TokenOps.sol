// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

/// @notice The token calls the periphery makes, encoded with `abi.encodeCall` and sent through TokenOps (a token may
/// return nothing). The core's IERC20Minimal names three of them.
interface IERC20Calls {
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function transfer(address to, uint256 amount) external returns (bool);
    function transferFrom(address from, address to, uint256 amount) external returns (bool);
    function permit(address owner, address spender, uint256 value, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external;
}

/// @title TokenOps
/// @notice The periphery's token and native-currency calls, under one rule for what a token's answer means.
/// @dev No errors of its own: a library's errors join its callers' ABIs, so each call returns whether it succeeded and
/// the caller reverts with its own error.
library TokenOps {
    /// @return ok The call did not revert, and the token returned a word equal to 1 (true), or returned nothing and has
    /// code. A token that returns nothing (USDT) passes; one that returns false, a short answer or any other word does
    /// not, and neither does an address without code. The code is read only when the answer is empty.
    function tryCall(address token, bytes memory data) internal returns (bool ok) {
        bytes memory ret;
        (ok, ret) = token.call(data);
        if (!ok) return false;
        if (ret.length == 0) return token.code.length != 0;
        return ret.length >= 32 && abi.decode(ret, (uint256)) == 1;
    }

    /// @return ok The view call did not revert and returned at least one word
    /// @return value That word, or 0 when `ok` is false
    function tryRead(address token, bytes memory data) internal view returns (bool ok, uint256 value) {
        bytes memory ret;
        (ok, ret) = token.staticcall(data);
        if (!ok || ret.length < 32) return (false, 0);
        value = abi.decode(ret, (uint256));
    }

    /// @return ok `balanceOf(who)` did not revert and returned at least one word
    /// @return amount That word, or 0 when `ok` is false
    /// @dev `tryRead` of `balanceOf`, in the scratch space: no memory is allocated. `who` is written with its high
    /// bits cleared, as an ABI encoder writes an address.
    function balanceOf(address token, address who) internal view returns (bool ok, uint256 amount) {
        assembly ("memory-safe") {
            mstore(0x00, 0x70a08231) // balanceOf(address), in bytes 28-31
            mstore(0x20, shr(96, shl(96, who)))
            // the call runs before returndatasize is read (Yul evaluates arguments right to left)
            ok := and(gt(returndatasize(), 0x1f), staticcall(gas(), token, 0x1c, 0x24, 0x00, 0x20))
            amount := mul(mload(0x00), ok)
        }
    }

    function allowance(address token, address owner, address spender) internal view returns (bool, uint256) {
        return tryRead(token, abi.encodeCall(IERC20Calls.allowance, (owner, spender)));
    }

    /// @dev `tryCall` of `transfer`, its call data written past the free memory pointer: no memory is allocated. The
    /// address is written with its high bits cleared, as an ABI encoder writes it; the answer's first word lands in the
    /// scratch space.
    function transfer(address token, address to, uint256 amount) internal returns (bool ok) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, shl(224, 0xa9059cbb)) // transfer(address,uint256)
            mstore(add(p, 0x04), shr(96, shl(96, to)))
            mstore(add(p, 0x24), amount)
            ok := call(gas(), token, 0, p, 0x44, 0x00, 0x20)
            // tryCall's rule: an empty answer passes only from an address with code; any other must be a word or more,
            // the first equal to 1
            switch returndatasize()
            case 0 { ok := and(ok, gt(extcodesize(token), 0)) }
            default { ok := and(ok, and(gt(returndatasize(), 0x1f), eq(mload(0x00), 1))) }
        }
    }

    /// @dev `tryCall` of `transferFrom`, as `transfer`.
    function transferFrom(address token, address from, address to, uint256 amount) internal returns (bool ok) {
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, shl(224, 0x23b872dd)) // transferFrom(address,address,uint256)
            mstore(add(p, 0x04), shr(96, shl(96, from)))
            mstore(add(p, 0x24), shr(96, shl(96, to)))
            mstore(add(p, 0x44), amount)
            ok := call(gas(), token, 0, p, 0x64, 0x00, 0x20)
            // tryCall's rule: an empty answer passes only from an address with code; any other must be a word or more,
            // the first equal to 1
            switch returndatasize()
            case 0 { ok := and(ok, gt(extcodesize(token), 0)) }
            default { ok := and(ok, and(gt(returndatasize(), 0x1f), eq(mload(0x00), 1))) }
        }
    }

    /// @notice EIP-2612 `permit`. Its outcome is not reported: a permit front-run from the mempool reverts here while
    /// its allowance stands, so the caller checks the allowance instead.
    function permit(
        address token,
        address owner,
        address spender,
        uint256 value,
        uint256 deadline,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) internal {
        tryCall(token, abi.encodeCall(IERC20Calls.permit, (owner, spender, value, deadline, v, r, s)));
    }

    /// @return ok Sending `amount` wei of the native currency to `to` did not revert
    function sendNative(address to, uint256 amount) internal returns (bool ok) {
        (ok,) = to.call{value: amount}("");
    }
}
