// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IOloFlashUncross} from "./IOloFlashUncross.sol";
import {FeeSweeper} from "../base/FeeSweeper.sol";
import {MarketKey} from "../libraries/MarketKey.sol";
import {OloParams} from "../libraries/OloParams.sol";
import {TokenOps} from "../libraries/TokenOps.sol";
import {IOloBook} from "olobook/src/interfaces/IOloBook.sol";
import {MarketLib, TAG_CARRIED, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;

/// @title OloFlashUncross
/// @notice See IOloFlashUncross. One pair, two takes, opposite sides, the first spending the flashed token: both on one
/// market, or one on each of two listings of the same base and quote (each leg under its own market's key). The
/// book's `flash` credits this contract's account, calls `oloFlashCallback` with the lock open, then debits the
/// account by the same amount. The two takes run in the callback and nowhere else. Profit is withdrawn after the
/// debit, to the recipient the caller named. Nothing this contract already held is spent or paid out by `uncross`.
/// @dev What the takes earned is counted from the amounts each take returns, the amounts the book moves on this
/// contract's accounts (the router's rule: the book's output is trusted), not from balance reads around the flash.
contract OloFlashUncross is IOloFlashUncross, FeeSweeper {
    /// @inheritdoc IOloFlashUncross
    address public immutable book;

    /// @dev 1 while `uncross` runs, the withdrawals to the recipient included (a token's hook there cannot uncross or
    /// sweep), 2 while its callback runs.
    uint256 private transient _lock;
    /// @dev What the callback's two takes left above the flash: the flashed token's net 0-127 | the other token's
    /// 128-255. `_run` refuses a net of 2^128 or more (AmountOverflow), so each fits its half.
    uint256 private transient _nets;

    /// @dev The take modes a leg may set: QUOTE and FOK. WALLET would settle through this contract's wallet.
    uint256 private constant LEG_MODES = OloParams.TAKE_QUOTE | OloParams.TAKE_FOK;

    constructor(address book_) {
        if (book_.code.length == 0) revert BadAddress();
        book = book_;
    }

    /// @inheritdoc IOloFlashUncross
    function uncross(UncrossParams calldata p) external returns (uint256 profit) {
        if (_lock != 0) revert Locked();
        if (block.timestamp > p.deadline) revert Expired();
        if (p.amount == 0) revert ZeroAmount();
        address recipient = p.recipient;
        address b = book;
        if (recipient == address(0) || recipient == address(this) || recipient == b) revert BadRecipient();
        bool profitIsFlash = _checkLegs(p);

        _lock = 1;
        // the callback reads these same params: the book passes `data` to it as given
        IOloBook(b).flash(p.token, p.amount, msg.data[4:]);

        uint256 nets = _nets;
        uint256 flashNet = uint128(nets);
        uint256 otherNet = nets >> 128;
        profit = profitIsFlash ? flashNet : otherNet;
        // here, not in the callback: `profitIsFlash` is known (`_checkLegs`), and a revert undoes the flash all the same
        if (profit < p.minProfit || nets == 0) revert NotProfit();
        if (flashNet != 0) IOloBook(b).withdrawTo(p.token, flashNet, recipient);
        if (otherNet != 0) {
            // the pair's other token: the profit token when that is not the flashed one, else read from the registry
            address other = profitIsFlash ? IOloBook(b).tokenAddr(_otherId(p.first)) : p.profitToken;
            IOloBook(b).withdrawTo(other, otherNet, recipient);
        }
        _lock = 0;
        emit Uncrossed(msg.sender, recipient, p.token, p.amount, p.profitToken, profit);
    }

    /// @notice The book's callback. Reverts unless this contract just called `flash` and these are that call's arguments.
    /// @dev The book calls back only the account that called `flash`, with that call's token, amount and data as given
    /// (OloBookExt.flash). This contract calls `flash` only from `uncross`, which holds `_lock` at 1 around it and
    /// whose callback holds it at 2: a call from the book at 1 is that flash's callback, and `data` is `uncross`'s
    /// own params, read where they lie (`_paramsIn`).
    function oloFlashCallback(address token, uint256 amount, bytes calldata data) external {
        address b = book;
        if (msg.sender != b) revert NotBook();
        if (_lock != 1) revert BadCallback();
        _lock = 2;
        UncrossParams calldata p = _paramsIn(data);
        if (p.token != token || p.amount != amount) revert BadCallback();
        _run(p);
        _lock = 1;
    }

    /// @inheritdoc IOloFlashUncross
    /// @dev The book's fee recipient is never 0 or the book (the book's BadAddress), so it is not checked here.
    function sweepToFees(address token) external returns (uint256 account, uint256 wallet) {
        if (_lock != 0) revert Locked();
        address to;
        (to, account, wallet) = _sweepToFees(book, token);
        emit Swept(token, to, account, wallet);
    }

    function _sweepNative(address to, uint256 amount) internal override {
        if (!TokenOps.sendNative(to, amount)) revert EthTransferFailed();
    }

    function _sweepBalance(address token) internal view override returns (uint256 amount) {
        bool ok;
        (ok, amount) = TokenOps.balanceOf(token, address(this));
        if (!ok) revert TokenCallFailed();
    }

    function _sweepTransfer(address token, address to, uint256 amount) internal override {
        if (!TokenOps.transfer(token, to, amount)) revert TokenCallFailed();
    }

    /// @dev The two legs before anything is flashed: one pair (the same base and quote ids), the two legs one market or
    /// two markets of that pair, opposite sides, the first spending `token`, `profitToken` one of the two. A leg's word
    /// is not looked up: the book derives every order's slot from the full C, so a word no listing has finds no order
    /// and its take fills nothing (a proprietary bit it was not listed with is refused by the book, NotAdmitted).
    function _checkLegs(UncrossParams calldata p) private view returns (bool profitIsFlash) {
        MarketWord first = MarketWord.wrap(p.first.c);
        MarketWord second = MarketWord.wrap(p.second.c);
        uint256 baseId = first.baseId();
        uint256 quoteId = first.quoteId();
        if (
            baseId == 0 || quoteId == 0 || baseId == quoteId || second.baseId() != baseId || second.quoteId() != quoteId
                || first.marketId() == 0 || second.marketId() == 0 || (p.first.params ^ p.second.params) & 1 == 0
        ) revert BadLeg();
        address b = book;
        // the tokens by their ids, not their addresses: `flash` and `withdrawTo` read the same tokenId slots right after
        bool buy = p.first.params & 1 != 0;
        if (IOloBook(b).tokenId(p.token) != (buy ? quoteId : baseId)) revert BadLeg();
        profitIsFlash = p.profitToken == p.token;
        if (!profitIsFlash && IOloBook(b).tokenId(p.profitToken) != (buy ? baseId : quoteId)) revert BadLeg();
        _checkParams(p.first.params);
        _checkParams(p.second.params);
    }

    /// @dev The id of the token `leg` does not spend: the base for a buy, the quote for a sell.
    function _otherId(Leg calldata leg) private pure returns (uint256) {
        MarketWord c = MarketWord.wrap(leg.c);
        return leg.params & 1 != 0 ? c.baseId() : c.quoteId();
    }

    function _checkParams(uint256 params) private pure {
        if (
            params >> TAG_CARRIED != 0 || params & OloParams.TAKE_RESERVED != 0
                || OloParams.takeMode(params) & ~LEG_MODES != 0
        ) revert BadLeg();
    }

    /// @dev The UncrossParams that `data` encodes, read in calldata where they lie instead of copied into memory
    /// (`abi.decode(data, (UncrossParams))` costs an uncross 1,037 more on the shipping build). Solidity makes a calldata struct only from a
    /// parameter, and the callback's is `bytes`, so one assembly line names where the tuple starts; Solidity reads the
    /// tuple's offset (the encoding's first word) and slices `data` from there, each step bounds-checked, and its
    /// accessors read every field. The block touches no memory and does no arithmetic.
    /// Relies on: `data` is `uncross`'s own calldata after the selector (the callback runs only for that flash), whose
    /// tuple head Solidity checked on entry, so the head is inside `data`. A dynamic field is bounded by the calldata's
    /// end, not by `data`'s: `data` is the call's last argument, so past it lies only its padding, fewer than 32 zero
    /// bytes. A `list` declared into that padding reads those zeros where `abi.decode` would revert; it is the
    /// caller's own uncross, and the book takes the list as any other.
    function _paramsIn(bytes calldata data) internal pure returns (UncrossParams calldata p) {
        bytes calldata tuple = data[uint256(bytes32(data[:32])):];
        assembly ("memory-safe") {
            p := tuple.offset
        }
    }

    /// @dev The two takes. `bal` starts as the flash credit and nothing else. Each take pays from it. The flash is the
    /// first leg's input (`_checkLegs`): quote for a buy, base for a sell.
    function _run(UncrossParams calldata p) private {
        bool flashBase = p.first.params & 1 == 0;
        uint256[2] memory bal;
        if (flashBase) bal[0] = p.amount;
        else bal[1] = p.amount;
        _take(p.first, bal);
        _take(p.second, bal);
        uint256 have = flashBase ? bal[0] : bal[1];
        if (have < p.amount) revert Unpaid();
        uint256 surplus = have - p.amount;
        uint256 other = flashBase ? bal[1] : bal[0];
        // each net must fit its half: the book's accounts hold up to 2^255 - 1, so the bound is checked here, and a net
        // that passed it would spill into the other's bits; `uncross` checks the profit after the flash
        if ((surplus | other) >> 128 != 0) revert AmountOverflow();
        _nets = surplus | (other << 128);
    }

    /// @dev One take on this operation's balances. An amount of 0 is the whole balance of the input, and only in the
    /// mode whose amount is that input (a buy in quote mode, a sell in base mode). A base-mode buy's amount is base
    /// bought and a quote-mode sell's amount is quote received: neither is compared to the input balance here. The
    /// take's own payment is, in that input's unit. The take runs under the leg's own market's key, in the version its
    /// C names.
    function _take(Leg calldata leg, uint256[2] memory bal) private {
        // the leg's pair was checked against the other leg's before the flash (`_checkLegs`): the callback's params are
        // those same bytes
        MarketWord c = MarketWord.wrap(leg.c);
        MarketWord key = MarketKey.keyOf(c);
        uint256 params = leg.params;
        bool buy = params & 1 != 0;
        bool quoteMode = OloParams.takeMode(params) & OloParams.TAKE_QUOTE != 0;
        // quote-mode buy: amount is quote paid. Base-mode sell: amount is base sold. The other two name the output.
        bool amountIsInput = quoteMode == buy;
        uint256 amount = OloParams.takeAmount(params);
        uint256 inIdx = buy ? 1 : 0;
        if (amount == 0) {
            if (!amountIsInput) revert BadLeg();
            amount = bal[inIdx];
            if (amount == 0 || amount >= OloParams.AMOUNT_LIMIT) revert BadLeg();
            params |= amount << OloParams.TAKE_AMOUNT;
        } else if (amountIsInput && amount > bal[inIdx]) {
            revert Overspent();
        }
        (uint256 baseAmount, uint256 quoteAmount) = IOloBook(book).take(key, leg.list, params | c.tagCarried());
        (uint256 paid, uint256 got) = buy ? (quoteAmount, baseAmount) : (baseAmount, quoteAmount);
        if (paid > bal[inIdx]) revert Overspent();
        unchecked {
            // paid at most the balance (Overspent above); got what the book credited, so the sum stays within this
            // contract's account, below the book's account bound of 2^255
            bal[inIdx] -= paid;
            bal[buy ? 0 : 1] += got;
        }
    }
}
