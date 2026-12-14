// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IOloBook} from "olobook/src/interfaces/IOloBook.sol";

/// @title FeeSweeper
/// @notice `sweepToFees`' body for the router and the uncross: what the contract holds of a token, in its book account
/// and its wallet, sent to the book's fee recipient. The three token moves are the contract's own (`_sweepNative`,
/// `_sweepBalance`, `_sweepTransfer`), each reverting with the contract's own error, so that the router keeps calling
/// the helpers its swaps use (fewer call sites would change how the optimizer inlines them into a swap).
abstract contract FeeSweeper {
    /// @dev Sends what this contract holds of `token` (address(0): native) to `book`'s fee recipient `to` (never 0 or the
    /// book: the book's own rule): its book account (a token the book has not registered has none) and its wallet.
    function _sweepToFees(address book, address token) internal returns (address to, uint256 account, uint256 wallet) {
        to = IOloBook(book).feeRecipient();
        if (token == address(0)) {
            wallet = address(this).balance;
            if (wallet != 0) _sweepNative(to, wallet);
        } else {
            uint256 id = IOloBook(book).tokenId(token);
            if (id != 0) {
                account = IOloBook(book).balanceOf(id, address(this));
                if (account != 0) IOloBook(book).withdrawTo(token, account, to);
            }
            wallet = _sweepBalance(token);
            if (wallet != 0) _sweepTransfer(token, to, wallet);
        }
    }

    /// @dev `amount` of native currency to `to`, or the contract's revert.
    function _sweepNative(address to, uint256 amount) internal virtual;

    /// @dev This contract's balance of `token`, or the contract's revert when the token does not answer.
    function _sweepBalance(address token) internal view virtual returns (uint256);

    /// @dev `amount` of `token` to `to`, or the contract's revert.
    function _sweepTransfer(address token, address to, uint256 amount) internal virtual;
}
