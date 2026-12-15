// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

/// @title OloRouter: wallet swaps on OloBook, paid by callback
/// @notice The input goes from the payer's wallet straight to the book (the book asks for it by `oloPayCallback`, and
/// the router `transferFrom`s the payer), and the output goes from the book straight to the recipient (`takeAndPay`).
/// `swap` is one take; `swapRoute` is several, chained through the router's own book account (a pair without a market)
/// or split across versions or markets. The router emits no event of its own for a swap: the book's Take events and
/// the tokens' Transfer events say what moved, as a Uniswap router's pools do. What it keeps of a route's leftovers
/// belongs to the protocol: anyone may sweep it to the book's fee recipient. The router has no owner.
/// @dev The entries take packed words, so that a swap's call data is short (OLO_ROUTER.md, Interface):
/// - `amounts`: amountIn (bits 0-127), the most the payer pays, and amountOut (bits 128-255), the least the recipient
///   receives.
/// - `dest`: the recipient (bits 0-159; 0: the sender), the deadline (bits 160-223, a unix time), bit 255 UNWRAP_OUT
///   (deliver the output, WETH, as native ETH); bits 224-254 are not read.
/// - `take`: the take's params word, as the book reads it: buyBase 0 | amount 1-112 (0: auto, the input's source,
///   input-sized only) | mode 113-120 (QUOTE, FOK) | maxLeft 121-197; bits 198-205 the router's (a route hop's
///   FROM_PAYER, bit 198: its input is the payer's, by callback; TO_RECIPIENT, bit 199: its output goes to the
///   recipient; FLIPS, bit 200: its list is followed by flips to run before its take; a swap's are not read); bits
///   206-255 zero (the router writes the version's tag).
/// - a route's `hops`: each hop, packed: its C (32 bytes) | its take (32) | its keep (14, a uint112) | its list's
///   length (2, a uint16) | its list; with FLIPS, then the flips' count (1, a uint8) | each flip: its strategy (20) |
///   the filled order's position (4) | where to rest its opposite (4) | the probes (1) | the byte offset in the list
///   of the pool entry that names the rest (2) | the filled order's version tag (7: its C's bits 174-223, 0 when it is
///   the hop's own version).
/// A FLIPS hop (its C the market's current version, the one a flip rests in) runs its flips, in order, before its take:
/// `flip(c, pos | tag << 206, restPos, probes)` on each strategy
/// (IFlipStrategy, Flip to Make: anyone's call, which claims a clone's filled order, in its version, the current one or
/// an older one, and rests its opposite at the owner's spread in the current version). Each flip's rest position (the one it made, or with nothing left to flip the last one from `pos`) is
/// written into the 4 position bytes of the entry it names, so the take fills the rest wherever the book put it. A flip
/// that reverts or names no rest is skipped: the take goes on with the list as given, and amountOut decides.
/// No token address is named: a take's C and side say what it pays and receives. Native ETH in (msg.value == amountIn)
/// pays WETH only.
interface IOloRouter {
    /// @notice An EIP-2612 permit of `token` to the router, by the sender (the permit entries)
    struct Permit {
        address token;
        uint256 value;
        uint256 deadline;
        uint8 v;
        bytes32 r;
        bytes32 s;
    }

    /// @notice `token` (address(0): native ETH) swept to `to`, the book's fee recipient: `account` from the router's
    /// book account, `wallet` from its wallet
    event Swept(address indexed token, address indexed to, uint256 account, uint256 wallet);

    /// A swap is running: a swap or a sweep reentered it.
    error Locked();
    /// block.timestamp > the deadline.
    error Expired();
    /// A route with no hop.
    error NoHops();
    /// A route that pays and delivers one token.
    error SameToken();
    /// The recipient is the router, the book or WETH.
    error BadRecipient();
    /// UNWRAP_OUT on a router without WETH, or on takes that delivered a nonzero amount of a token other than WETH
    /// (their output token's registry id is not WETH's; takes that delivered nothing pass, and amountOut decides).
    error BadUnwrap();
    /// The constructor's WETH has no registry id yet: a router with WETH is deployed after the book listed a market of
    /// it (the listing registers it).
    error WethNotListed();
    /// msg.value != 0 on a router without WETH, or with amountIn != msg.value.
    error BadValue();
    /// Take or hop `i` (a swap's is 0): a mode bit but QUOTE and FOK; any of bits 206-255 set (the router writes the
    /// version's tag there); an auto amount whose mode is not its side's (an auto sell is base mode, an auto buy quote
    /// mode) or of 2^112 or more; a FROM_PAYER hop paying another token than the route's first, a TO_RECIPIENT hop
    /// delivering another token than the route's first; a hop running past the end of `hops` (its flips included); a
    /// flip whose entry (8 bytes from its offset) runs past the hop's list, checked as the hop runs its flips (a hop whose
    /// auto amount has nothing to spend runs neither them nor its take); a route's last hop without TO_RECIPIENT.
    error BadHop(uint256 i);
    /// Take or hop `i` paid more than its input's source held: what was left of amountIn, or what earlier hops left.
    error HopOverspent(uint256 i);
    /// What the swap delivered is below amountOut.
    error InsufficientOutput(uint256 amountOut, uint256 minAmountOut);
    /// The permit entries: allowance(msg.sender, router) < amountIn after the permit.
    error InsufficientAllowance();
    /// Native ETH from anyone but WETH.
    error NotWeth();
    /// A token call failed or returned false.
    error TokenCallFailed();
    /// Sending native ETH failed.
    error EthTransferFailed();
    /// The constructor's book has no code (zero or a wallet).
    error BadAddress();
    /// `oloPayCallback` from another than the book, outside a swap, or for another token than WETH in a swap paid in
    /// native ETH.
    error BadCallback();

    /// @notice One take over the orders of the version `c` names (its key K and its tag): the take's input from the
    /// payer's wallet (or msg.value, wrapped as the book takes it) to the book, its output from the book to the
    /// recipient; the ETH the book does not take goes back to the sender
    /// @param c The C of the version whose orders `list` names
    /// @param take The take's params word
    /// @param amounts amountIn (bits 0-127) | amountOut (bits 128-255)
    /// @param dest The recipient (bits 0-159; 0: the sender) | the deadline (bits 160-223) | UNWRAP_OUT (bit 255)
    /// @param list The take list
    /// @return charged What the payer paid, at most amountIn
    /// @return received What the take delivered (the book's amount; native ETH out: the WETH unwrapped), at least
    /// amountOut
    function swap(uint256 c, uint256 take, uint256 amounts, uint256 dest, bytes calldata list)
        external
        payable
        returns (uint256 charged, uint256 received);

    /// @notice `swap` over several takes, in order: each hop's input from the payer (FROM_PAYER: what is left of
    /// amountIn) or from what earlier hops left in the router's account, its output to the recipient (TO_RECIPIENT) or
    /// into that account; what the route leaves there beyond each token's keep goes back to the sender. A FLIPS hop runs
    /// its flips before its take (a hop with an auto amount and nothing to spend runs neither)
    /// @param amounts amountIn (bits 0-127) | amountOut (bits 128-255)
    /// @param dest The recipient (bits 0-159; 0: the sender) | the deadline (bits 160-223) | UNWRAP_OUT (bit 255)
    /// @param hops The hops, packed: C (32 bytes) | take (32) | keep (14) | the list's length (2) | the list (| with
    /// FLIPS, the flips' count (1) | strategy 20, pos 4, restPos 4, probes 1, entry 2, the filled order's version tag 7
    /// each)
    /// @return charged What the payer paid, at most amountIn
    /// @return received What the TO_RECIPIENT hops delivered, at least amountOut
    function swapRoute(uint256 amounts, uint256 dest, bytes calldata hops)
        external
        payable
        returns (uint256 charged, uint256 received);

    /// @notice An EIP-2612 permit of `permit.token` to the router (its result ignored: the allowance must cover amountIn
    /// whatever it did), then `swap`
    function swapWithPermit(
        uint256 c,
        uint256 take,
        uint256 amounts,
        uint256 dest,
        bytes calldata list,
        Permit calldata permit
    ) external returns (uint256 charged, uint256 received);

    /// @notice An EIP-2612 permit of `permit.token` to the router, as `swapWithPermit`, then `swapRoute`
    function swapRouteWithPermit(uint256 amounts, uint256 dest, bytes calldata hops, Permit calldata permit)
        external
        returns (uint256 charged, uint256 received);

    /// @notice Anyone's call: sends the router's book account and wallet balance of `token` (address(0): its native
    /// ETH) to the book's fee recipient, never during a swap (Locked). Named for its selector, which sorts after every
    /// swap entry's in the dispatcher.
    /// @return account What came from the book account
    /// @return wallet What came from the wallet
    function sweepToFees(address token) external returns (uint256 account, uint256 wallet);

    /// @notice The OloBook the router trades on
    function book() external view returns (address);

    /// @notice The wrapped native token (address(0): no native ETH in or out)
    function weth() external view returns (address);
}
