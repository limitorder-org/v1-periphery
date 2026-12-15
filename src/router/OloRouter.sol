// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IOloRouter} from "./IOloRouter.sol";
import {FeeSweeper} from "../base/FeeSweeper.sol";
import {OloParams} from "../libraries/OloParams.sol";
import {MarketKey} from "../libraries/MarketKey.sol";
import {TokenOps} from "../libraries/TokenOps.sol";
import {IOloBook, IOloBookCore} from "olobook/src/interfaces/IOloBook.sol";
import {IOloPayCallback} from "olobook/src/interfaces/IOloPayCallback.sol";
import {MarketLib, TAG_CARRIED, C_QUOTE_ID, C_TOKEN_ID_MASK, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;

/// @notice The wrapped native token.
interface IWETH {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

/// @title OloRouter
/// @notice Wallet swaps on OloBook, paid by callback. The input goes from the payer's wallet straight to the book (the
/// book asks for it by `oloPayCallback`, and the router `transferFrom`s the payer), and the output goes from the book
/// straight to the recipient (`takeAndPay`). Two entries: `swap`, one take (a pair with a market, the common case), and
/// `swapRoute`, takes chained through the router's own book account (a pair without one) or split across versions or
/// markets, each hop saying where its input comes from and its output goes (FROM_PAYER, TO_RECIPIENT, as a Uniswap
/// Universal Router command's payerIsUser and recipient). A swap is bounded by amountIn and amountOut on the book's own
/// amounts, as Uniswap's V3 and V4 routers take their pools': the book pulls by callback exactly what its take pays (it
/// refuses any other delivery), at most amountIn in all, of one token (a take's input; a route's FROM_PAYER hops pay
/// one), and what the take delivered is the amount the book sent. A token that charges a fee on the book's transfer
/// out delivers less than that: the router does not measure the recipient's balance. Native ETH out is measured, in
/// the router's own WETH. The router emits no swap event: the book's Take events (the router the taker) and the tokens'
/// Transfer events say what moved.
/// @dev The router holds tokens only between the hops of a route, in its book account, and keeps of them at most what
/// the route signs per hop (its keep), refunding the rest; what it keeps anyone may sweep to the book's fee recipient
/// (`sweepToFees`). Nothing a route spends from that account is more than the route put there: its ledger bounds every
/// hop. The entries read their packed words and a route's packed hops with no ABI decoding beyond the words'
/// (IOloRouter, its layouts). The router has no owner and no admin entry.
contract OloRouter is IOloRouter, IOloPayCallback, FeeSweeper {
    /// @inheritdoc IOloRouter
    address public immutable book;

    /// @inheritdoc IOloRouter
    address public immutable weth;

    /// @dev WETH's id in the book's registry (0 with no WETH): an unwrap's output is WETH when the take's output token
    /// id is this one, read from the take's C, so the router reads no WETH balance.
    uint256 private immutable _wethId;

    /// @dev `weth`, or the book when the router has none: the address a recipient is compared with, so that a recipient
    /// of 0 (the sender) is never taken for the WETH a router without one does not have. The book, not the router
    /// itself: the runtime code then holds no address of its own, and one build's routers of a book and a WETH share it.
    address private immutable _wethOrBook;

    /// @dev The take modes a swap may set: QUOTE and FOK. The router adds WALLET | CALLBACK to a take the payer pays.
    uint256 private constant TAKE_MODES = OloParams.TAKE_QUOTE | OloParams.TAKE_FOK;

    /// @dev A route hop's take bits (IOloRouter, `take`): FROM_PAYER, its input is the payer's, by callback;
    /// TO_RECIPIENT, its output goes to the recipient. Constants, with no getter: a getter's selector can sort before
    /// the swap entries' in the dispatcher's chain, and costs each a comparison.
    uint256 private constant FROM_PAYER = 1 << 198;
    uint256 private constant TO_RECIPIENT = 1 << 199;
    /// @dev A route hop's take bit 200, FLIPS: the hop's list is followed by flips the router runs before its take
    /// (IOloRouter, `hops`).
    uint256 private constant FLIPS = 1 << 200;

    /// @dev A flip's bytes after a FLIPS hop's count: strategy 20 | pos 4 | restPos 4 | probes 1 | entry 2 | the filled
    /// order's version tag 7 (its C's bits 174-223, 0 for the hop's own version).
    uint256 private constant FLIP_BYTES = 38;
    /// @dev IFlipStrategy's `flip(MarketWord c, uint256 order, uint32 restPos, uint8 probes)`, MarketWord a uint256 in
    /// the ABI. A literal: the router's compilation imports nothing of the hosting layer (its own profile skips it).
    bytes4 private constant FLIP_SELECTOR = bytes4(keccak256("flip(uint256,uint256,uint32,uint8)"));
    /// @dev A flip's `rest` naming a position: REST_KNOWN (bit 32) | REST_BID (bit 33, a bid) | the position (bits
    /// 0-31), nothing else. Its bits from 32 up for a rest on each side: what `_flipInto` accepts.
    uint256 private constant REST_ASK_HEAD = 1;
    uint256 private constant REST_BID_HEAD = 3;

    /// @dev `dest`'s bit 255: the output, WETH, delivered as native ETH.
    uint256 private constant UNWRAP_OUT = 1 << 255;

    /// @dev Where `dest` holds the deadline (bits 160-223) and `amounts` amountOut (bits 128-255).
    uint256 private constant DEADLINE_AT = 160;
    uint256 private constant AMOUNT_OUT_AT = 128;

    /// @dev WALLET | CALLBACK in a take's mode: what the take pays, the book asks of the router (`oloPayCallback`).
    uint256 private constant PAID_BY_CALLBACK = (OloParams.TAKE_WALLET | OloParams.TAKE_CALLBACK)
        << OloParams.TAKE_MODE;

    /// @dev A packed hop's head, before its list: its C 32 bytes | its take 32 | its keep 14 | its list's length 2.
    uint256 private constant HOP_HEAD = 80;

    /// @dev The payer while a swap runs (the router itself for native ETH in), zero otherwise: it is also the lock. A
    /// uint256, so a write is one TSTORE: an address-typed transient reads the slot first, to keep the bytes the address
    /// does not use (+226 a swap, measured).
    uint256 private transient _payer;

    /// @dev A route's running state, in one memory struct so that no hop's locals spill (a spill taxes every entry).
    /// The ledger is what the route holds in the router's book account: three words a token, its id, its balance and
    /// the most of a leftover the route lets the router keep.
    struct RouteState {
        uint256 amountIn;
        uint256 charged; // what the FROM_PAYER hops paid
        uint256 received; // what the TO_RECIPIENT hops delivered
        uint256 inId; // the token every FROM_PAYER hop pays, 0 before the first
        uint256 outId; // the token every TO_RECIPIENT hop delivers, 0 before the first
        uint256 held; // the ledger's tokens
        uint256 ledger; // the ledger's memory offset
        address deliverTo;
    }

    constructor(address book_, address weth_) {
        if (book_.code.length == 0) revert BadAddress();
        book = book_;
        weth = weth_;
        // a token's registry id is fixed by the first listing of a market of it: WETH's must be there already
        uint256 wethId = weth_ == address(0) ? 0 : IOloBook(book_).tokenId(weth_);
        if (weth_ != address(0) && wethId == 0) revert WethNotListed();
        _wethId = wethId;
        _wethOrBook = weth_ == address(0) ? book_ : weth_;
    }

    /// @notice Native ETH only from WETH (an unwrap).
    receive() external payable {
        if (msg.sender != weth) revert NotWeth();
    }

    // ------------------------------------------------------------------ entries

    /// @inheritdoc IOloRouter
    function swap(uint256 c, uint256 take, uint256 amounts, uint256 dest, bytes calldata list)
        external
        payable
        returns (uint256 charged, uint256 received)
    {
        return _swap(c, take, amounts, dest, list);
    }

    /// @inheritdoc IOloRouter
    function swapRoute(uint256 amounts, uint256 dest, bytes calldata hops)
        external
        payable
        returns (uint256 charged, uint256 received)
    {
        return _swapRoute(amounts, dest, hops);
    }

    /// @inheritdoc IOloRouter
    function swapWithPermit(
        uint256 c,
        uint256 take,
        uint256 amounts,
        uint256 dest,
        bytes calldata list,
        Permit calldata permit
    ) external returns (uint256 charged, uint256 received) {
        _permit(permit, uint128(amounts));
        return _swap(c, take, amounts, dest, list);
    }

    /// @inheritdoc IOloRouter
    function swapRouteWithPermit(uint256 amounts, uint256 dest, bytes calldata hops, Permit calldata permit)
        external
        returns (uint256 charged, uint256 received)
    {
        _permit(permit, uint128(amounts));
        return _swapRoute(amounts, dest, hops);
    }

    /// @notice The book's call for what a take of this router's pays: `amount` of `token`, from the payer to the book.
    /// @dev Only the book, only inside a swap. The token is the take's input (one for a whole route: its FROM_PAYER
    /// hops are checked to pay one), and how much is not checked here: the take's returned amount is what this call
    /// moved (WALLET | CALLBACK pulls the whole payment), and the entry bounds it by amountIn. Native ETH in pays WETH
    /// only.
    function oloPayCallback(address token, uint256 amount) external {
        address payer = address(uint160(_payer));
        if (msg.sender != book || payer == address(0)) revert BadCallback();
        if (payer == address(this)) {
            // native ETH in: wrapped as the book takes it, so what it does not take stays ETH to refund
            if (token != weth) revert BadCallback();
            IWETH(token).deposit{value: amount}();
            _tokenCall(TokenOps.transfer(token, msg.sender, amount));
        } else {
            _tokenCall(TokenOps.transferFrom(token, payer, msg.sender, amount));
        }
    }

    /// @inheritdoc IOloRouter
    /// @dev The book's fee recipient is never 0 or the book (the book's BadAddress), so it is not checked here.
    function sweepToFees(address token) external returns (uint256 account, uint256 wallet) {
        if (_payer != 0) revert Locked(); // not while a route holds tokens in the router's account
        address to;
        (to, account, wallet) = _sweepToFees(book, token);
        emit Swept(token, to, account, wallet);
    }

    function _sweepNative(address to, uint256 amount) internal override {
        _sendNative(to, amount);
    }

    function _sweepBalance(address token) internal view override returns (uint256) {
        return _balanceOf(token, address(this));
    }

    function _sweepTransfer(address token, address to, uint256 amount) internal override {
        _tokenCall(TokenOps.transfer(token, to, amount));
    }

    // ------------------------------------------------------------------ swaps

    /// @notice One take: its input by callback from the payer, its output by `takeAndPay` to the recipient.
    function _swap(uint256 c, uint256 take, uint256 amounts, uint256 dest, bytes calldata list)
        private
        returns (uint256 charged, uint256 received)
    {
        uint256 amountIn = uint128(amounts);
        address to = _open(amountIn, dest);
        (uint256 params, bool buy) = _takeParams(c, take, amountIn, 0);
        (uint256 baseAmount, uint256 quoteAmount) = _takeAndPay(_keyOf(c), list, params | PAID_BY_CALLBACK, to);
        (charged, received) = buy ? (quoteAmount, baseAmount) : (baseAmount, quoteAmount);
        if (charged > amountIn) revert HopOverspent(0);
        if (dest & UNWRAP_OUT != 0) _unwrapSwap(dest, received);
        _close(amounts, charged, received);
    }

    /// @notice Hops in order: each hop's input from the payer or the router's account, its output to the recipient or
    /// the account; the last pays the recipient. What the route leaves in the account goes back to the sender beyond
    /// each token's keep.
    function _swapRoute(uint256 amounts, uint256 dest, bytes calldata hops)
        private
        returns (uint256 charged, uint256 received)
    {
        if (hops.length == 0) revert NoHops();
        RouteState memory st;
        st.amountIn = uint128(amounts);
        st.deliverTo = _open(st.amountIn, dest);
        uint256 p;
        assembly ("memory-safe") {
            p := hops.offset
        }
        uint256 end;
        uint256 size;
        unchecked {
            // a calldata offset and length, each below 2^32
            end = p + hops.length;
            // the ledger: at most one token a hop, and a hop is at least HOP_HEAD bytes; three words a token
            size = hops.length / HOP_HEAD * 0x60;
        }
        uint256 ledger;
        assembly ("memory-safe") {
            // not zeroed: the route reads an entry only once it has written it whole (`_addHeld`)
            ledger := mload(0x40)
            mstore(0x40, add(ledger, size))
        }
        st.ledger = ledger;
        uint256 take;
        uint256 i;
        while (p < end) {
            (p, take) = _hop(p, end, i, st);
            unchecked {
                // below the number of hops
                ++i;
            }
        }
        // a last hop that left its output in the router's account would leave the recipient nothing
        if (take & TO_RECIPIENT == 0) revert BadHop(i - 1);
        if (st.inId == st.outId) revert SameToken();
        _keepOrRefund(st);
        charged = st.charged;
        received = st.received;
        if (dest & UNWRAP_OUT != 0) _unwrap(dest, received, st.outId);
        _close(amounts, charged, received);
    }

    /// @notice An EIP-2612 permit of `permit.token` to the router, its result ignored (a permit someone ran first, or
    /// a token without one, still swaps when the allowance is there); InsufficientAllowance when it does not cover
    /// `amountIn`.
    function _permit(Permit calldata permit, uint256 amountIn) private {
        address token = permit.token;
        TokenOps.permit(token, msg.sender, address(this), permit.value, permit.deadline, permit.v, permit.r, permit.s);
        (bool ok, uint256 allowed) = TokenOps.allowance(token, msg.sender, address(this));
        if (!ok || allowed < amountIn) revert InsufficientAllowance();
    }

    // ------------------------------------------------------------------ a swap's frame

    /// @notice A swap's checks, before anything moves, and its payer set (the lock taken). Returns where the output
    /// is delivered: the recipient, or the router for an unwrap (it sends the ETH on).
    function _open(uint256 amountIn, uint256 dest) private returns (address deliverTo) {
        if (_payer != 0) revert Locked();
        if (block.timestamp > uint64(dest >> DEADLINE_AT)) revert Expired();
        address recipient = address(uint160(dest));
        address w = weth;
        // the book refuses itself as a recipient, and WETH keeps what it is sent (`_wethOrBook`: on a router without
        // WETH, the book again, never 0). A recipient of 0 is the sender, read where the output is delivered (below,
        // and an unwrap's in `_unwrap`), who is none of these: the router does not call itself, and neither the book
        // nor WETH calls a swap
        if (recipient == address(this) || recipient == book || recipient == _wethOrBook) revert BadRecipient();
        if (msg.value != 0 && (w == address(0) || amountIn != msg.value)) revert BadValue();
        _setPayer(msg.value != 0 ? address(this) : msg.sender);
        // a swap to its sender carries no address in its call data: 20 zero bytes, about 240 gas less
        if (dest & UNWRAP_OUT == 0) return recipient == address(0) ? msg.sender : recipient;
        if (w == address(0)) revert BadUnwrap();
        return address(this);
    }

    /// @notice `_unwrap` for a swap: the output token's id from its C, its base id for a buy, its quote id for a sell,
    /// both read from the call data (`swap` and `swapWithPermit` take C and the take first), so that nothing of them
    /// stays on the stack across the take for a swap that does not unwrap.
    function _unwrapSwap(uint256 dest, uint256 received) private {
        uint256 c = uint256(bytes32(msg.data[4:36]));
        _unwrap(dest, received, uint256(bytes32(msg.data[36:68])) & 1 != 0 ? c : c >> C_QUOTE_ID);
    }

    /// @notice An unwrap's output, the book's amount of WETH (`received`) it paid the router, unwrapped and sent as ETH
    /// to the recipient. `out` holds the output token's registry id in its bits 0-31: an output that is not WETH
    /// (another id) is BadUnwrap rather than left in the router, and a nonzero one only, so takes that delivered
    /// nothing pass and amountOut decides. The book is the router's immutable counterparty, whose amounts the router
    /// takes as delivered on every path, and WETH moves no fee: the router unwraps exactly what this swap's takes paid
    /// it, so WETH sent to it by mistake is never delivered (it stays for a sweep), and no WETH balance is read.
    function _unwrap(uint256 dest, uint256 received, uint256 out) private {
        if (received == 0) return;
        if (out & C_TOKEN_ID_MASK != _wethId) revert BadUnwrap();
        IWETH(weth).withdraw(received);
        address to = address(uint160(dest));
        _sendNative(to == address(0) ? msg.sender : to, received);
    }

    /// @notice A swap's end, an unwrap's ETH sent: amountOut checked, the ETH the book did not take sent back to the
    /// sender, the lock released.
    function _close(uint256 amounts, uint256 charged, uint256 received) private {
        if (received < amounts >> AMOUNT_OUT_AT) revert InsufficientOutput(received, amounts >> AMOUNT_OUT_AT);
        uint256 amountIn = uint128(amounts);
        if (msg.value != 0 && charged < amountIn) _sendNative(msg.sender, amountIn - charged);
        _setPayer(address(0));
    }

    /// @dev The payer written whole.
    function _setPayer(address payer) private {
        _payer = uint160(payer);
    }

    // ------------------------------------------------------------------ takes

    /// @notice The params the book gets for take `i`: `take` checked (QUOTE and FOK the only mode bits, nothing in
    /// the tag bits), an amount of 0 replaced by `auto_` (then the take must be input-sized: a sell in base mode, a buy
    /// in quote mode), and the version's tag from C. Returns whether the take buys base.
    function _takeParams(uint256 c, uint256 take, uint256 auto_, uint256 i)
        private
        pure
        returns (uint256 params, bool buy)
    {
        uint256 mode = OloParams.takeMode(take);
        if (mode & ~TAKE_MODES != 0 || take >> TAG_CARRIED != 0) revert BadHop(i);
        buy = take & 1 != 0;
        if (OloParams.takeAmount(take) == 0) {
            if ((mode & OloParams.TAKE_QUOTE != 0) != buy || auto_ >= OloParams.AMOUNT_LIMIT) revert BadHop(i);
            take |= auto_ << OloParams.TAKE_AMOUNT;
        }
        // bits 198-205 (a route hop's FROM_PAYER and TO_RECIPIENT) go to the book as they are: its take does not read
        // them (OloParams.TAKE_RESERVED), and clearing them would cost every take a mask. A core that read them would
        // need them cleared here first.
        params = take | MarketWord.wrap(c).tagCarried();
    }

    /// @notice The packed hop `i` at calldata offset `p` of a route whose hops end at `end`: its input from the payer
    /// (what is left of amountIn) or from what the route holds in the router's account, its output to the destination
    /// or into that account. Returns the next hop's offset and this hop's take.
    function _hop(uint256 p, uint256 end, uint256 i, RouteState memory st) private returns (uint256, uint256 take) {
        uint256 c;
        uint256 w;
        assembly ("memory-safe") {
            // 96 bytes from p: past the hops' end when the hop is short, and then the check below refuses it, as the
            // next offset is at least p + HOP_HEAD
            c := calldataload(p)
            take := calldataload(add(p, 0x20))
            w := calldataload(add(p, 0x40))
        }
        uint256 keep = w >> 144;
        uint256 listAt;
        uint256 len = (w >> 128) & 0xffff;
        unchecked {
            // p and the list's start are calldata offsets, below 2^32, and len below 2^16
            listAt = p + HOP_HEAD;
            p = listAt + len;
        }
        // a FLIPS hop's flips follow its list: their count (1 byte), then FLIP_BYTES each (`_flipThenTake` finds them at
        // the list's end, so nothing more rides across the hop: a word in the route's state cost every route 17)
        if (take & FLIPS != 0) {
            if (p >= end) revert BadHop(i);
            unchecked {
                // p below 2^32, the count below 2^8
                p += 1 + uint256(uint8(msg.data[p])) * FLIP_BYTES;
            }
        }
        if (p > end) revert BadHop(i);
        bytes calldata list;
        assembly ("memory-safe") {
            list.offset := listAt
            list.length := len
        }
        bool buy = take & 1 != 0;
        // the token ids C carries: base at bits 0-31, quote at 32-63
        uint256 inId = buy ? (c >> C_QUOTE_ID) & C_TOKEN_ID_MASK : c & C_TOKEN_ID_MASK;
        bool fromPayer = take & FROM_PAYER != 0;
        bool toRecipient = take & TO_RECIPIENT != 0;
        uint256 eIn;
        uint256 available;
        if (fromPayer) {
            // every FROM_PAYER hop pays the route's one token: amountIn and the charge are in it
            if (st.inId == 0) st.inId = inId;
            else if (st.inId != inId) revert BadHop(i);
            available = st.amountIn - st.charged;
        } else {
            eIn = _find(st.ledger, st.held, inId);
            available = eIn < st.held ? _heldBalance(st.ledger, eIn) : 0;
        }
        uint256 outId = buy ? c & C_TOKEN_ID_MASK : (c >> C_QUOTE_ID) & C_TOKEN_ID_MASK;
        if (toRecipient) {
            // every TO_RECIPIENT hop delivers the route's one token: what it received is their sum
            if (st.outId == 0) st.outId = outId;
            else if (st.outId != outId) revert BadHop(i);
        }
        (uint256 params,) = _takeParams(c, take, available, i);
        if (OloParams.takeAmount(params) == 0) return (p, take); // an auto amount with nothing to spend
        uint256 baseAmount;
        uint256 quoteAmount;
        if (take & FLIPS != 0) {
            // the hop's flips first, then its take over the list as they patched it
            (baseAmount, quoteAmount) = _flipThenTake(c, list, params, take, st, i);
        } else if (fromPayer || toRecipient) {
            (baseAmount, quoteAmount) = _takeAndPay(
                _keyOf(c), list, params | (fromPayer ? PAID_BY_CALLBACK : 0), toRecipient ? st.deliverTo : address(0)
            );
        } else {
            (baseAmount, quoteAmount) = _take(_keyOf(c), list, params);
        }
        (uint256 paid, uint256 got) = buy ? (quoteAmount, baseAmount) : (baseAmount, quoteAmount);
        if (paid > available) revert HopOverspent(i);
        if (fromPayer) st.charged += paid;
        else _spendHeld(st.ledger, eIn, paid);
        if (toRecipient) {
            st.received += got;
        } else {
            uint256 n = st.held;
            uint256 eOut = _find(st.ledger, n, outId);
            if (eOut == n) st.held = n + 1;
            _addHeld(st.ledger, eOut, outId, got, keep, eOut == n);
        }
        return (p, take);
    }

    /// @notice A FLIPS hop: its flips in order, then its take over its list as they patched it. Each flip is
    /// `flip(c, order, restPos, probes)` on the strategy it names, with the hop's C, anyone's call, which rests a filled
    /// Flip to Make order's opposite (IFlipStrategy) in that version only: a C no longer current is UnknownMarket, so
    /// a flip and the take it feeds never part. The filled order is `pos | tag << 206`, the flip's tag naming its
    /// version when that is an older one (0: the hop's own), so an order that rested before a fee or share change
    /// flips into the hop's current version. A flip that reverts, or returns fewer than two words, is skipped: the
    /// take goes on, and its list's entries, ticks included, bound what it fills; amountOut decides the swap. A flip
    /// whose `rest` names a position on the side the hop takes (REST_KNOWN | REST_BID for a bid | the position: the
    /// rest it made or, with nothing left to flip, the last one from `pos`; a sell takes bids, a buy asks) has that
    /// position written into the pool entry at byte `entry` of the list (its first 4 bytes), so the take reaches the
    /// rest wherever the book put it. A rest on the other side leaves the entry as the caller named it. The take is the
    /// book's `takeAndPay` (the hop's input from the payer, or its output to the recipient) or account-mode `take`, as
    /// `_takeAndPay` and `_take` make them, with the list in memory.
    /// @dev Solidity throughout but one block: only a FLIPS hop runs it, and a flip costs tens of thousands of gas, so the
    /// hand-encoded calls of the other hops would save nothing here worth a block. The choice of `take` or `takeAndPay`,
    /// and the latter's PAID_BY_CALLBACK and recipient, repeat `_hop`'s for the other hops: those calls take the list from
    /// calldata, this one takes it patched, from memory. The key is computed here, not passed: one call site of `_keyOf`
    /// fewer in `_hop` keeps every other route 14 cheaper. The strategy is the calldata's: a call the router
    /// makes on the swap's sender's word, with the one selector. It runs while the swap holds the lock (a swap or a sweep
    /// it starts reverts Locked), the pay callback answers only the book, which asks only its own caller, and the router
    /// holds no allowance to give and nothing in its wallet a swap relies on.
    function _flipThenTake(
        uint256 c,
        bytes calldata list,
        uint256 params,
        uint256 take,
        RouteState memory st,
        uint256 i
    ) private returns (uint256 baseAmount, uint256 quoteAmount) {
        uint256 flipsAt;
        assembly ("memory-safe") {
            // the list's end, where `_hop` found the flips (its count byte within the hops: `_hop` checked it)
            flipsAt := add(list.offset, list.length)
        }
        // a sell (take bit 0 clear) takes bids, a buy asks: a flip's rest is written into the list only on that side
        bytes memory patched = _flipAll(c, list, flipsAt, i, take & 1 == 0);
        uint256 k = _keyOf(c);
        if (take & (FROM_PAYER | TO_RECIPIENT) == 0) {
            return IOloBook(book).take(MarketWord.wrap(k), patched, params);
        }
        return IOloBook(book)
            .takeAndPay(
                MarketWord.wrap(k),
                patched,
                params | (take & FROM_PAYER != 0 ? PAID_BY_CALLBACK : 0),
                take & TO_RECIPIENT != 0 ? st.deliverTo : address(0)
            );
    }

    /// @notice The list, in memory, after the flips at calldata offset `flipsAt` (`_hop` checked they are within the
    /// hops): each run in order, each rest on the side the hop takes (`takesBids`) written into the entry it names.
    function _flipAll(uint256 c, bytes calldata list, uint256 flipsAt, uint256 i, bool takesBids)
        private
        returns (bytes memory patched)
    {
        patched = list;
        uint256 n = uint8(msg.data[flipsAt]);
        for (uint256 j; j < n; ++j) {
            uint256 from = flipsAt + 1 + j * FLIP_BYTES;
            _flipInto(patched, c, msg.data[from:from + FLIP_BYTES], i, takesBids);
        }
    }

    /// @notice One flip, `f` its 38 bytes (strategy 20 | pos 4 | restPos 4 | probes 1 | entry 2 | the filled order's
    /// version tag 7), and the position of the rest it names written into the pool entry at byte `entry` of `patched`
    /// (its first 4 bytes) when the rest is on the side the hop takes (`takesBids`: a sell's bids, else a buy's asks).
    function _flipInto(bytes memory patched, uint256 c, bytes calldata f, uint256 i, bool takesBids) private {
        uint256 entry = uint16(bytes2(f[29:31]));
        // the entry's position and tick within the list
        if (entry + 8 > patched.length) revert BadHop(i);
        // the filled order's id, as the book's claim takes it: its position | its version's tag << 206 (a tag past 50
        // bits shifts out: it names no version, and the flip finds nothing there)
        uint256 order = uint256(uint32(bytes4(f[20:24]))) | uint256(uint56(bytes7(f[31:38]))) << 206;
        uint256 rest = _flip(address(bytes20(f[0:20])), c, order, uint32(bytes4(f[24:28])), uint8(f[28]));
        // REST_KNOWN, the rest's side (REST_BID) and a position, nothing else: anything else names no rest. A rest on
        // the other side is not what the entry meant (a stale caller's flip of a rest in place flips that rest back): the
        // entry keeps the position the caller named, where what is left of the rest it meant still is
        if (rest >> 32 != (takesBids ? REST_BID_HEAD : REST_ASK_HEAD)) return;
        bytes4 landed = bytes4(uint32(rest));
        for (uint256 b; b < 4; ++b) {
            patched[entry + b] = landed[b];
        }
    }

    /// @notice One flip: `flip(c, order, restPos, probes)` on `strategy`. Returns its `rest`, or 0 when it reverted or
    /// returned fewer than two words.
    function _flip(address strategy, uint256 c, uint256 order, uint32 restPos, uint8 probes)
        private
        returns (uint256 rest)
    {
        (bool ok, bytes memory ret) = strategy.call(abi.encodeWithSelector(FLIP_SELECTOR, c, order, restPos, probes));
        if (ok && ret.length >= 64) rest = abi.decode(ret, (uint256));
    }

    /// @notice Each token the route still holds: up to its keep stays in the router's account, the rest goes back to
    /// the sender.
    function _keepOrRefund(RouteState memory st) private {
        uint256 ledger = st.ledger;
        for (uint256 e; e < st.held; ++e) {
            uint256 id;
            uint256 bal;
            uint256 keep;
            assembly ("memory-safe") {
                let x := add(ledger, mul(e, 0x60))
                id := mload(x)
                bal := mload(add(x, 0x20))
                keep := mload(add(x, 0x40))
            }
            if (bal > keep) IOloBook(book).withdrawTo(IOloBook(book).tokenAddr(id), bal - keep, msg.sender);
        }
    }

    /// @notice The index of token `id` among the ledger's first `n`, or `n` when it is not one of them.
    function _find(uint256 ledger, uint256 n, uint256 id) private pure returns (uint256 e) {
        assembly ("memory-safe") {
            for {} and(lt(e, n), iszero(eq(mload(add(ledger, mul(e, 0x60))), id))) { e := add(e, 1) } {}
        }
    }

    /// @notice What the route holds of the ledger's token `e`.
    function _heldBalance(uint256 ledger, uint256 e) private pure returns (uint256 bal) {
        assembly ("memory-safe") {
            bal := mload(add(add(ledger, mul(e, 0x60)), 0x20))
        }
    }

    /// @notice The ledger's token `e` less `amount`, at most its balance (HopOverspent checked it).
    function _spendHeld(uint256 ledger, uint256 e, uint256 amount) private pure {
        assembly ("memory-safe") {
            let x := add(add(ledger, mul(e, 0x60)), 0x20)
            mstore(x, sub(mload(x), amount))
        }
    }

    /// @notice The ledger's token `e` plus `got` and its keep the larger of the two; a new entry (`isNew`, `e` the
    /// count before) written whole. A balance is what the book credited to the router's account during the route, so
    /// within that account, below the book's account bound of 2^255: the sum does not overflow.
    function _addHeld(uint256 ledger, uint256 e, uint256 id, uint256 got, uint256 keep, bool isNew) private pure {
        assembly ("memory-safe") {
            let x := add(ledger, mul(e, 0x60))
            switch isNew
            case 0 {
                mstore(add(x, 0x20), add(mload(add(x, 0x20)), got))
                if gt(keep, mload(add(x, 0x40))) { mstore(add(x, 0x40), keep) }
            }
            default {
                mstore(x, id)
                mstore(add(x, 0x20), got)
                mstore(add(x, 0x40), keep)
            }
        }
    }

    function _keyOf(uint256 c) private pure returns (uint256) {
        return MarketWord.unwrap(MarketKey.keyOf(MarketWord.wrap(c)));
    }

    // ------------------------------------------------------------------ the book

    /// @notice The book's `takeAndPay`, its call data written past the free memory pointer: no memory is allocated.
    /// `_take` repeats this block for an account-mode take: a change here is one there too.
    function _takeAndPay(uint256 k, bytes calldata list, uint256 params, address to)
        private
        returns (uint256 baseAmount, uint256 quoteAmount)
    {
        address b = book;
        bytes4 selector = IOloBookCore.takeAndPay.selector;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, selector)
            mstore(add(p, 0x04), k)
            mstore(add(p, 0x24), 0x80) // the list's offset
            mstore(add(p, 0x44), params)
            mstore(add(p, 0x64), to)
            mstore(add(p, 0x84), list.length)
            calldatacopy(add(p, 0xa4), list.offset, list.length)
            if iszero(call(gas(), b, 0, p, add(0xa4, list.length), 0x00, 0x40)) {
                returndatacopy(p, 0, returndatasize())
                revert(p, returndatasize())
            }
            if lt(returndatasize(), 0x40) { revert(0, 0) }
            baseAmount := mload(0x00)
            quoteAmount := mload(0x20)
        }
    }

    /// @notice The book's account-mode `take` (a hop from and to the router's account), as `_takeAndPay`.
    function _take(uint256 k, bytes calldata list, uint256 params)
        private
        returns (uint256 baseAmount, uint256 quoteAmount)
    {
        address b = book;
        bytes4 selector = IOloBookCore.take.selector;
        assembly ("memory-safe") {
            let p := mload(0x40)
            mstore(p, selector)
            mstore(add(p, 0x04), k)
            mstore(add(p, 0x24), 0x60) // the list's offset
            mstore(add(p, 0x44), params)
            mstore(add(p, 0x64), list.length)
            calldatacopy(add(p, 0x84), list.offset, list.length)
            if iszero(call(gas(), b, 0, p, add(0x84, list.length), 0x00, 0x40)) {
                returndatacopy(p, 0, returndatasize())
                revert(p, returndatasize())
            }
            if lt(returndatasize(), 0x40) { revert(0, 0) }
            baseAmount := mload(0x00)
            quoteAmount := mload(0x20)
        }
    }

    // ------------------------------------------------------------------ tokens

    function _balanceOf(address token, address who) private view returns (uint256 amount) {
        bool ok;
        (ok, amount) = TokenOps.balanceOf(token, who);
        if (!ok) revert TokenCallFailed();
    }

    /// @notice TokenCallFailed unless a token write succeeded (one revert site for every write).
    function _tokenCall(bool ok) private pure {
        if (!ok) revert TokenCallFailed();
    }

    function _sendNative(address to, uint256 amount) private {
        if (!TokenOps.sendNative(to, amount)) revert EthTransferFailed();
    }
}
