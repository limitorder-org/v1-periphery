// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IOloFlashCallback} from "olobook/src/interfaces/IOloFlashCallback.sol";

/// @title OloFlashUncross: one same-book uncross paid for by the book's flash
/// @notice The caller names two takes on one pair of one OloBook: both on one market, or one on each of two markets
/// listed for the same base and quote (another fee, spacing, minQuote or proprietary bit, so another id and key). A
/// cross between two such listings is uncrossed the same way as a cross inside one. The contract flashes the first
/// take's input token, runs the two takes on its own accounts while the book's lock is open, and the book debits that
/// account by the flashed amount when the callback returns. What the two takes earned above that debit is withdrawn to
/// `recipient` in the same transaction. The caller brings no tokens. There is no external venue: an AMM is not an
/// input and is not called.
/// @dev Repayment is only the book's debit of the caller's account. A token transferred to the book credits no
/// account and does not repay. The callback runs only for the flash this contract just started, and the only calls
/// it makes are the two takes. The contract has no owner and no admin entry.
interface IOloFlashUncross is IOloFlashCallback {
    /// @notice One take. The same word the router passes to `take`: buyBase at bit 0, amount at 1-112 (0: this
    /// operation's whole balance of the input, and then the mode must be quote for a buy and base for a sell), mode
    /// at 113-120 (only QUOTE 0x02 and FOK 0x80), maxLeft at 121-197. Bits 198-205 are unused by the book's `take`
    /// and must be zero. Bits 206-255 are zero; the contract writes the version's tag there. `c` is the C of the
    /// version whose orders `list` names, and the take runs under that market's key. The two legs are one market
    /// (any versions of it), or two markets of the same base and quote. A word no listing has is not refused here: the
    /// book derives every order's slot from the full C, so such a take fills nothing.
    struct Leg {
        uint256 c;
        uint256 params;
        bytes list;
    }

    /// @notice One uncross. `token` is flashed and is the first leg's input. `profitToken` is the base or the quote;
    /// `minProfit` is the least the call may leave of it above what this contract held. Both legs' positive nets,
    /// of either token, are paid to `recipient`.
    struct UncrossParams {
        address token;
        uint256 amount;
        address profitToken;
        uint256 minProfit;
        address recipient;
        uint256 deadline;
        Leg first;
        Leg second;
    }

    /// @notice `profit` of `profitToken` was earned above what this contract already held and sent to `recipient`
    event Uncrossed(
        address indexed sender,
        address indexed recipient,
        address indexed token,
        uint256 amount,
        address profitToken,
        uint256 profit
    );

    /// @notice `token` (address(0): native ETH) swept to `to`, the book's fee recipient
    /// @param account What came from this contract's book account
    /// @param wallet What came from its wallet
    event Swept(address indexed token, address indexed to, uint256 account, uint256 wallet);

    /// An uncross is already running.
    error Locked();
    /// block.timestamp > deadline.
    error Expired();
    /// amount is 0.
    error ZeroAmount();
    /// The constructor's book has no code.
    error BadAddress();
    /// recipient is 0, this contract or the book.
    error BadRecipient();
    /// The two legs are not two sides of one pair (the same base and quote ids, a market id that is not 0), the first
    /// does not spend `token`, `profitToken` is neither of the pair's tokens, or a take's params are not a take this
    /// contract will sign (a tag already set, a bit set in 198-205, a mode other than QUOTE and FOK, an auto amount
    /// with the wrong mode, an empty balance).
    error BadLeg();
    /// oloFlashCallback's caller is not the book.
    error NotBook();
    /// oloFlashCallback is not the callback of the flash this contract's `uncross` just started, or its token and
    /// amount are not that flash's.
    error BadCallback();
    /// A take paid more of its input token than this operation held, or an input-sized amount (a quote-mode buy, a
    /// base-mode sell) already exceeded that balance. A base-mode buy sizes the base bought and a quote-mode sell
    /// sizes the quote received; those are not the input. A balance this contract already had is not spent.
    error Overspent();
    /// The flashed token's account would not cover the book's debit.
    error Unpaid();
    /// A sweep's token call failed, returned false, or the token did not answer a balance read.
    error TokenCallFailed();
    /// A sweep's native transfer failed.
    error EthTransferFailed();
    /// `profitToken` gained less than `minProfit`, or neither token gained anything.
    error NotProfit();
    /// What the two takes left of either token above the flash is 2^128 or more: this contract keeps the two nets in
    /// one word, 128 bits each. The book's accounts hold up to 2^255 - 1, so the bound is this contract's own (a book
    /// whose accounts held up to 2^128 - 1 refused such an uncross itself, with the same error).
    error AmountOverflow();

    /// @notice Flash `token`, run the two legs, repay by the book's debit, pay what was earned to `recipient`
    /// @return profit What `recipient` received of `profitToken` from this call
    function uncross(UncrossParams calldata p) external returns (uint256 profit);

    /// @notice Anyone's call: sends this contract's book account and wallet balance of `token` (address(0): its native
    /// ETH) to the book's fee recipient, never during an uncross (Locked). An uncross does not leave its profit here;
    /// this is for a token that was sent here outside an uncross. Named for its selector, which sorts after `uncross`'s
    /// and the callback's in the dispatcher.
    function sweepToFees(address token) external returns (uint256 account, uint256 wallet);

    /// @notice The OloBook this contract flashes and takes on
    function book() external view returns (address);
}
