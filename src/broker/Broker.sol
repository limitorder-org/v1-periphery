// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {DelegateInit, IBroker, IBrokerInit, OpKind, Settlement} from "./IBroker.sol";
import {IBrokerFactory} from "./IBrokerFactory.sol";
import {BrokerDelegates} from "./BrokerDelegates.sol";
import {BrokerSigned} from "./BrokerSigned.sol";
import {MarketKey} from "../libraries/MarketKey.sol";
import {OloParams} from "../libraries/OloParams.sol";
import {TokenOps} from "../libraries/TokenOps.sol";
import {IOloBook} from "olobook/src/interfaces/IOloBook.sol";
import {IOloPayCallback} from "olobook/src/interfaces/IOloPayCallback.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {MarketLib} from "olobook/src/types/Market.sol";
import {IOloBookRelease} from "olobook/src/interfaces/IOloBookRelease.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";

using MarketLib for MarketWord;

/// @title Broker
/// @notice Shared EIP-1167 implementation. One clone is one book account: Core's msg.sender and the maker of
/// every order. The owner can run typed atomic bulk immediately. Delegates are optional, at most ten, and the
/// owner is not one of them.
///
/// Custody. Core credits and debits msg.sender only, and pulls from nobody but msg.sender. A trade's pull is the
/// book's own: an operation its caller sends with AUTO (the book's settle flag) the clone sends with AUTO | CALLBACK,
/// and the book takes from this clone's account first and asks this clone for the rest (`oloPayCallback`), which moves
/// it from the owner's wallet (the owner has approved this clone) straight into the book, so the clone's own token
/// balance never moves; the book checks it received exactly the amount. Without AUTO the operation uses the account
/// alone, and the book reverts it when the account is short. An owner's
/// `depositToBook` is the book's DEPOSIT op settled the same way (`multicall` with CALLBACK): the book asks this clone
/// for the amount, and the owner's tokens go straight in. With OwnerWallet a claim's or a cancel's release, a batch
/// cancel's or claim's included, goes from the book straight to the owner (`IOloBookRelease.settlePositionToAddress`,
/// its batch bit for a batch; the owner is fixed in the clone's code), never through this clone's account. Take,
/// take-and-rest, place, and modify never use that path. Flags on the packed words cannot select
/// Core's settlement; those bits revert, and the clone sets AUTO | CALLBACK itself.
///
/// Funding. An operation that pays (a place, a modify, a take, a take-and-rest, a batch) sent with AUTO pulls what the
/// account lacks, as the book works it out; its own words bound what it pays. What may come from the wallet is bounded
/// by the owner's allowance to this clone (0: the account alone), a delegate's pull as the owner's own. An
/// operation sent without AUTO costs less (the book takes no lock for it) and uses the account alone. The book enforces
/// the rest: an order this clone does not own is NotOrderOwner, and a word that is not the market's key finds no market
/// (UnknownMarket) or no order.
///
/// Every trading entry, a single call or an item of a bulk, is one `_exec`: its flags checked, the actor authorized,
/// then the book call (its pull from the owner's wallet by callback), and for a release the payout its settlement
/// asks for.
///
/// Who may call is BrokerDelegates'; a relayed bulk's signature is BrokerSigned's. This contract is what each operation
/// does.
///
/// Attributable order namespaces are not part of this version. Callers on one clone share its orders.
contract Broker is IBrokerInit, BrokerSigned, IOloPayCallback {
    /// @dev The most operations in one bulk.
    uint256 internal constant BULK_MAX = 64;

    /// @dev `withdraw`'s and `rescueToken`'s amount for the whole balance.
    uint256 private constant ALL = type(uint256).max;

    /// @dev The book's AUTO settle flag, the one a caller may set (the account first, the rest from the wallet), and
    /// CALLBACK, the clone's addition to it (the rest by `oloPayCallback`): one bit above AUTO, in every flags byte.
    uint256 private constant AUTO = SettleFlags.AUTO;
    uint256 private constant CALLBACK = SettleFlags.CALLBACK;
    /// @dev `IOloBookRelease.settlePositionToAddress`'s params for an order: pos 0-31 | 0 at 32-39 | cancel 40 | 0 at
    /// 41-204 | batch 205 clear | tag. What `cancel` and `claim` read of theirs besides the flags byte, the position and
    /// the tag, is kept; the cancel bit is set from the op's kind. Here rather than in OloParams, which the router
    /// compiles too.
    uint256 private constant ORDER_POS_AND_TAG = 0xffffffff | (type(uint256).max << 206);
    uint256 private constant RELEASE_CANCEL = 1 << 40;
    /// @dev Its params for a batch slot: kind 0-3 | slot 4-19 | 0 at 20-27 | mask 28-31 | 0 at 32-204 | batch 205 set |
    /// tag; a claim's mask cleared too (it reads none). What `manageBatchSubs` leaves unread for a cancel and a claim
    /// is cleared, so it settles as under Internal.
    uint256 private constant BATCH_KIND_SLOT_AND_TAG = 0xfffff | (type(uint256).max << 206);
    uint256 private constant BATCH_MASK = uint256(0xf) << 28;
    uint256 private constant RELEASE_BATCH = 1 << 205;

    /// @dev The pay window, kept in the reentrancy lock's word (TransientLock) for the whole of a trading call: the
    /// actor its operations run for (bits 0-159) and PAYS (bit 160). Taking the lock opens it, releasing the lock closes
    /// it: the book asks for the owner's tokens only for an operation this clone sent with CALLBACK.
    uint256 private constant PAYS = 1 << 160;

    constructor(address book_) BrokerDelegates(book_) {}

    /// @dev The lock, its word the caller and PAYS: every operation of the call runs for `msg.sender`.
    modifier trading() {
        if (_lockWord() != 0) _reentered();
        _setLockWord(uint256(uint160(msg.sender)) | PAYS);
        _;
        _setLockWord(0);
    }

    /// @inheritdoc IBrokerInit
    function initialize(address owner_, DelegateInit[] calldata delegates) external {
        _initOwner(owner_);
        // once: while the factory is making this clone (its owner, fixed in the code, is no sign of a first call)
        if (IBrokerFactory(factory).creating() != address(this)) revert AlreadyInitialized();
        if (delegates.length > MAX_DELEGATES) revert DelegateCap();
        for (uint256 i; i < delegates.length; ++i) {
            DelegateInit calldata d = delegates[i];
            _seat(d.who, d.expiry, d.allMarkets, d.actions, true);
        }
        emit Initialized(owner_);
    }

    // ---------------------------------------------------------- owner funds

    /// @dev The book's DEPOSIT op settled by callback (`multicall`, CALLBACK): the book asks this clone for `amount`
    /// and the owner's tokens go straight into the book (`oloPayCallback`), this clone's own balance never moving. A
    /// token the book never registered and a zero amount are refused as the book's own `deposit` refuses them, before
    /// anything is pulled (UnknownToken, ZeroSize), and one of 2^128 or more too (AmountOverflow): the DEPOSIT op
    /// carries 128 bits, while the book's accounts hold up to 2^255 - 1, so a larger deposit goes in parts.
    function depositToBook(address token, uint256 amount) external onlyOwner nonReentrant {
        address b = book;
        uint256 id = IOloBook(b).tokenId(token);
        if (id == 0 || amount == 0 || amount >> 128 != 0) _refuseDeposit(id, amount);
        _setLockWord(uint256(uint160(msg.sender)) | PAYS);
        // no market in the header; DEPOSIT 0x05: token id u32 | amount u128
        IOloBook(b)
            .multicall(
                uint8(SettleFlags.CALLBACK), abi.encodePacked(uint8(0), uint8(0x05), uint32(id), uint128(amount))
            );
    }

    /// @dev The reason for a deposit refused, raised here: the book's own for an unregistered token and a zero amount,
    /// in the order its `deposit` checks them, then AmountOverflow for an amount the DEPOSIT op cannot carry.
    function _refuseDeposit(uint256 id, uint256 amount) private pure {
        if (id == 0) revert UnknownToken();
        if (amount == 0) revert ZeroSize();
        revert AmountOverflow();
    }

    /// @inheritdoc IBroker
    /// @dev ALL, the whole balance, is read from the book (`balanceOf` of the token's registry id, UnknownToken for a
    /// token it never registered) when the call runs; an empty account returns before the book is called.
    function withdraw(address token, uint256 amount) external onlyOwner nonReentrant {
        if (amount == ALL) {
            address b = book;
            uint256 id = IOloBook(b).tokenId(token);
            if (id == 0) revert UnknownToken();
            amount = IOloBook(b).balanceOf(id, address(this));
            if (amount == 0) return;
        }
        // the caller is the owner (onlyOwner): no second read of it, here and in the two rescues
        IOloBook(book).withdrawTo(token, amount, msg.sender);
        emit Withdrew(msg.sender, token, amount);
    }

    /// @inheritdoc IBroker
    /// @dev ALL is the token's balance at this address, read when the call runs (TokenCallFailed when the token does not
    /// answer); none returns before the transfer.
    function rescueToken(address token, uint256 amount) external onlyOwner nonReentrant {
        if (token == address(0)) revert BadAddress();
        if (amount == ALL) {
            bool ok;
            (ok, amount) = TokenOps.balanceOf(token, address(this));
            if (!ok) revert TokenCallFailed();
            if (amount == 0) return;
        }
        if (amount == 0) revert ZeroAmount();
        if (!TokenOps.transfer(token, msg.sender, amount)) revert TokenCallFailed();
        emit Rescued(msg.sender, token, amount);
    }

    // -------------------------------------------------------------- trading
    // Each entry is one `_exec`, as an item of a bulk is.

    function place(MarketWord k, uint256 params) external trading returns (uint256 orderId, uint256 stored) {
        (orderId, stored,,) = _exec(msg.sender, Settlement.Internal, OpKind.Place, k, params, 0, 0, _empty());
    }

    /// @inheritdoc IBroker
    function amend(MarketWord k, uint256 params) external trading returns (uint256 stored) {
        (stored,,,) = _exec(msg.sender, Settlement.Internal, OpKind.Modify, k, params, 0, 0, _empty());
    }

    function cancel(MarketWord k, uint256 params, Settlement settlement) external trading {
        _exec(msg.sender, settlement, OpKind.Cancel, k, params, 0, 0, _empty());
    }

    function claim(MarketWord k, uint256 params, Settlement settlement) external trading returns (uint256 proceeds) {
        (proceeds,,,) = _exec(msg.sender, settlement, OpKind.Claim, k, params, 0, 0, _empty());
    }

    /// @inheritdoc IBroker
    /// @dev The claim and the place `_exec` would run, spelled out here rather than two more `_exec` calls: two more call
    /// sites of `_exec` moved how via-IR lays out every entry's (`place` +61, `take` -68, measured). Its selector sorts
    /// after every other entry's, so no entry's dispatch moves but the last one's (`revokeDelegate`, +4).
    function claimToPlace(MarketWord k, uint256 claimParams, uint256 placeParams)
        external
        trading
        returns (uint256 orderId, uint256 stored)
    {
        // `_checkFlags` for a claim and a place: a claim carries no settle flag, a place no unused bit and AUTO at most
        if ((claimParams >> OloParams.ORDER_FLAGS) & 0xff != 0) revert SettleFlagRejected();
        uint256 flags = (placeParams >> OloParams.PLACE_FLAGS) & 0xff;
        if (flags & OloParams.PLACE_UNUSED_FLAGS != 0) revert BadFlags();
        uint256 settle = flags & SettleFlags.MASK;
        if (settle != 0 && settle != AUTO) revert SettleFlagRejected();
        // CLAIM, then PLACE, refused in the order two `_authorize` calls refuse them: the owner passes on one read of
        // the owner; a delegate is `_authorize`d for CLAIM (its seat and market), then PLACE from the same seat, warm.
        // Two `_authorize` calls read the owner and the seat twice and checked both twice (+218 a flip, +584 under a
        // market allowlist, measured); the seat's checks written out here with no `_authorize` moved `_exec`'s layout
        // instead (+1 every other delegate operation)
        if (msg.sender != _owner()) {
            _authorize(msg.sender, ACT_CLAIM, k);
            if (_delegates[msg.sender].actions & ACT_PLACE == 0) revert ActionDenied();
        }
        IOloBook(book).claim(k, claimParams);
        (orderId, stored) = IOloBook(book).place(k, _paid(placeParams, OloParams.PLACE_FLAGS));
    }

    /// @inheritdoc IBroker
    /// @dev `claimToPlace`'s, with a modify for the place: the claim's and the modify's checks inline, in `_exec`'s order.
    /// Named for its selector (0xff30e14b), which sorts after every other entry's, `claimToPlace`'s too: as
    /// `claimToAmend` (0x7e52358f) it sorted among them and moved every entry after it 22.
    function claimToAmendRest(MarketWord k, uint256 claimParams, uint256 modifyParams)
        external
        trading
        returns (uint256 stored)
    {
        if ((claimParams >> OloParams.ORDER_FLAGS) & 0xff != 0) revert SettleFlagRejected();
        uint256 settle = (modifyParams >> OloParams.MODIFY_FLAGS) & 0xff;
        if (settle != 0 && settle != AUTO) revert SettleFlagRejected();
        if (msg.sender != _owner()) {
            _authorize(msg.sender, ACT_CLAIM, k);
            if (_delegates[msg.sender].actions & ACT_MODIFY == 0) revert ActionDenied();
        }
        IOloBook(book).claim(k, claimParams);
        stored = IOloBook(book).modify(k, _paid(modifyParams, OloParams.MODIFY_FLAGS));
    }

    function take(MarketWord k, bytes calldata list, uint256 params)
        external
        trading
        returns (uint256 baseAmount, uint256 quoteAmount)
    {
        (baseAmount, quoteAmount,,) = _exec(msg.sender, Settlement.Internal, OpKind.Take, k, params, 0, 0, list);
    }

    function takeThenRest(MarketWord k, bytes calldata list, uint256 params)
        external
        trading
        returns (uint256 baseAmount, uint256 quoteAmount, uint256 rested, uint256 restOrderId)
    {
        (baseAmount, quoteAmount, rested, restOrderId) =
            _exec(msg.sender, Settlement.Internal, OpKind.TakeAndRest, k, params, 0, 0, list);
    }

    function manageBatch(MarketWord k, uint256 params, uint256[2] calldata amountWords, Settlement settlement)
        external
        trading
    {
        _exec(msg.sender, settlement, OpKind.Batch, k, params, amountWords[0], amountWords[1], _empty());
    }

    /// @dev Each operation is checked as the same single call (`_exec`): a bulk needs no right of its own.
    function runBulk(Settlement settlement, bytes calldata ops) external trading {
        _bulk(msg.sender, settlement, ops, 0);
    }

    /// @inheritdoc IBroker
    /// @dev Each call is a delegatecall to the implementation (`_self`), so it runs on this clone's storage and code
    /// (the owner its bytes) with `msg.sender` the owner, and takes and releases the lock itself as a direct call does;
    /// this entry holds no lock of its own, and none may be held when it starts. No value: a payable entry sees 0.
    function ownerSeries(bytes[] calldata calls) external onlyOwner {
        if (_lockWord() != 0) _reentered();
        address impl = _self;
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = impl.delegatecall(calls[i]);
            if (!ok) {
                assembly ("memory-safe") {
                    revert(add(ret, 0x20), mload(ret))
                }
            }
        }
    }

    /// @inheritdoc IBroker
    /// @dev Listing stays permissionless on the book; this lists an open market (bit 170 clear). Token allowance is a
    /// prior transaction.
    function listOpenAndRun(
        address base,
        address quote,
        uint24 feePpm,
        uint8 sigFigs,
        uint96 minQuote,
        uint16 positionsToWarm,
        bytes calldata ops,
        Settlement settlement
    ) external payable onlyOwner trading returns (uint32 marketId, MarketWord k) {
        marketId = IOloBook(book).listMarketQuote{value: msg.value}(
            base, quote, feePpm, sigFigs, minQuote, positionsToWarm
        );
        k = MarketKey.keyOf(IOloBook(book).configOf(marketId));
        _bulk(msg.sender, settlement, ops, MarketWord.unwrap(k));
    }

    /// @inheritdoc IBroker
    /// @dev The lock is taken once the signer is known, its word that signer: the signature check calls nothing but
    /// the ecrecover precompile, so no call can come in before it.
    function relayBulk(
        Settlement settlement,
        bytes calldata ops,
        uint64 generation,
        uint64 deadline,
        uint256 nonce,
        bytes calldata signature
    ) external {
        if (_lockWord() != 0) _reentered();
        if (ops.length == 0) revert EmptyBulk();
        address signer = _useSignature(settlement, ops, generation, nonce, deadline, signature);
        _setLockWord(uint256(uint160(signer)) | PAYS);
        _bulk(signer, settlement, ops, 0);
        _setLockWord(0);
    }

    // ------------------------------------------------------ one operation

    /// @dev Each operation of the op stream `ops` (IBroker `runBulk`), read and run in turn. `key` replaces every
    /// operation's market key when it is not zero (a listed key never is): `listOpenAndRun`'s new market, which also
    /// stands as the key before the first operation. A `Flip` operation runs its flip at once (`_exec`, `_flip`) and is
    /// pending until the next take of the bulk (a typed `Take` or `TakeAndRest`, or a `Stream`), which `_exec` is given
    /// with the count of the flips pending (in `amount1`, which neither kind otherwise reads) and whose list their rests
    /// are written into before the book reads it; a Flip that no take follows is BadFlip.
    function _bulk(address actor, Settlement settlement, bytes calldata ops, uint256 key) internal {
        if (ops.length == 0) revert EmptyBulk();
        uint256 ptr;
        // where the stream starts in the call data
        assembly ("memory-safe") {
            ptr := ops.offset
        }
        uint256 start = ptr;
        uint256 end;
        // call data offsets and lengths are below 2^32, so `end` is; `ptr` stays below end + 2^24 + 100 (one operation
        // past `end` at most, a list's length below 2^24) until the check, and never below `start`
        unchecked {
            end = ptr + ops.length;
        }
        uint256 k = key;
        // the operations run (bits 0-7: at most BULK_MAX + 1, the check's) and, from bit PENDING_AT, the Flip operations
        // run since the last take (`_flip`'s words, in transient storage), for the next take: one word, so the loop's
        // values fit the stack (a value more is a spill: test/asm/PeripheryNoSpill.t.sol)
        uint256 n;
        do {
            unchecked {
                ++n;
            }
            if (uint8(n) > BULK_MAX) revert BulkTooLarge();
            uint256 head = _word(ptr) >> 248;
            if (head == uint256(OpKind.Flip)) {
                // no key and no params: FLIP_OP bytes in all, its header's bit 7 clear (a header of 0x88 is BadOps
                // below, as a kind past Batch is); the stream must hold all of it before the strategy is called. Its
                // bytes after the header go to `_exec` as a list, its index among the flips pending as `amount0`
                unchecked {
                    ptr += FLIP_OP;
                }
                if (ptr > end) revert BadOps();
                bytes calldata flip = msg.data[ptr + 1 - FLIP_OP:ptr];
                _exec(actor, settlement, OpKind.Flip, MarketWord.wrap(0), 0, n >> PENDING_AT, 0, flip);
                unchecked {
                    n += 1 << PENDING_AT;
                }
                continue;
            }
            if (head & 0x7f == uint256(OpKind.Stream)) {
                // no key and no params: its header byte (bit 7, AUTO), its length in 3 bytes, then the book's multicall
                // data, which `_exec` takes as a take's list and runs (`_stream`), with the operations the bulk has
                // left, this one included, which it refuses to exceed before the book; it returns its ops' count. Its
                // key is the bulk's current one: its header's zero words (IBroker `runBulk`)
                uint256 length;
                unchecked {
                    length = _word(ptr + 1) >> 232;
                    ptr += 4 + length;
                }
                if (ptr > end) revert BadOps();
                // the Flip operations pending write their rests into its TAKE ops' lists (`amount1`)
                (uint256 count,,,) = _exec(
                    actor,
                    settlement,
                    OpKind.Stream,
                    MarketWord.wrap(key == 0 ? k : key),
                    head,
                    BULK_MAX + 1 - uint8(n),
                    n >> PENDING_AT,
                    msg.data[ptr - length:ptr]
                );
                // its ops count toward the bulk's 64, the stream itself among them (at most the budget: n stays below
                // 2^8); no Flip is pending after it
                n = uint8(n) + count - 1;
                continue;
            }
            uint256 kind = head & 0x7f;
            uint256 params;
            uint256 amount0;
            uint256 amount1;
            uint256 listFrom;
            uint256 listLength;
            // one operation's fields where the stream lays them out; past its end they are junk, refused below
            unchecked {
                ++ptr;
                if (head < 0x80) {
                    k = _word(ptr);
                    ptr += 32;
                }
                params = _word(ptr);
                ptr += 32;
                if (kind == uint256(OpKind.Batch)) {
                    amount0 = _word(ptr);
                    amount1 = _word(ptr + 32);
                    ptr += 64;
                } else if (kind == uint256(OpKind.Take) || kind == uint256(OpKind.TakeAndRest)) {
                    // the list is a Solidity slice of `ops` (below), so a length the stream gives passes through no
                    // assembly (the core's rule 4; a block setting the slice measured about 197 less an operation)
                    listLength = _word(ptr) >> 232;
                    listFrom = ptr + 3 - start;
                    ptr += 3 + listLength;
                    // the Flip operations pending write their rests into its list (`_exec`)
                    amount1 = n >> PENDING_AT;
                    n = uint8(n);
                }
            }
            if (kind > uint256(OpKind.Batch) || ptr > end || k | key == 0) revert BadOps();
            _exec(
                actor,
                settlement,
                OpKind(kind),
                MarketWord.wrap(key == 0 ? k : key),
                params,
                amount0,
                amount1,
                ops[listFrom:listFrom + listLength]
            );
        } while (ptr < end);
        // a flip feeds a take: one that none follows ran for nothing the bulk does
        if (n >> PENDING_AT != 0) revert BadFlip();
    }

    /// @dev A bulk's `Flip` operation, `op` its bytes after the header byte (IBroker `runBulk`): `flip(c, order, 0,
    /// probes)` on the strategy it names, anyone's call (IFlipStrategy: a Flip to Make pair's filled leg flipped into
    /// its other leg, from that clone's own book account), as OloRouter's FLIPS hop calls it. Keeps, as the `index`th
    /// flip pending, what the next take needs (`_patch`): the rest the flip names (bits 0-33: REST_KNOWN, REST_BID and the
    /// position, or 0 when the call reverted, returned fewer than two words, or named more than a position and its side),
    /// the entry (bits 40-55) and the take (bits 56-63) it is written into.
    /// @dev The call runs while this clone holds its lock: an entry of this clone the strategy calls is Locked (so a
    /// flip of this clone's own pair, whose strategy calls this clone, fails and is skipped), and the pay callback
    /// answers only the book. The book itself is never a strategy (BadFlip): a call of the book from this clone acts on
    /// its account. The selector is the one OloRouter calls, with the operation's own words: what a strategy does with
    /// them is its own (anyone may call it), and the take after it is bounded by its own words.
    function _flip(bytes calldata op, uint256 index) private {
        uint256 opAt;
        assembly ("memory-safe") {
            opAt := op.offset
        }
        address strategy = address(uint160(_word(opAt) >> 96));
        if (strategy == book) revert BadFlip();
        uint256 c = _word(opAt + 20);
        // pair 4 | tag 7 | probes 1 | take 1 | entry 2, from byte 52 after the header
        uint256 w = _word(opAt + 52);
        // the pair's id | its version's tag << 206 (a tag past 50 bits shifts out: it names no version)
        uint256 order = (w >> 224) | (((w >> 168) & TAG_BYTES) << 206);
        (bool ok, bytes memory ret) =
            strategy.call(abi.encodeWithSelector(FLIP_SELECTOR, c, order, uint32(0), uint8(w >> 160)));
        uint256 rest;
        if (ok && ret.length >= 64) rest = abi.decode(ret, (uint256));
        uint256 f = ((w >> 136) & 0xffff) << FLIP_ENTRY_AT | ((w >> 152) & 0xff) << FLIP_TAKE_AT;
        // REST_KNOWN, the rest's side and a position, nothing else: anything else names no rest
        if (rest >> 34 == 0) f |= rest;
        assembly ("memory-safe") {
            tstore(add(FLIPS_SLOT, index), f)
        }
    }

    /// @dev The `i`th flip pending (`_flip`).
    function _pendingFlip(uint256 i) private view returns (uint256 f) {
        assembly ("memory-safe") {
            f := tload(add(FLIPS_SLOT, i))
        }
    }

    /// @dev Writes the rests of the first `pending` flips that name take `nth` into its list: the `length` bytes of `d`
    /// from `listAt`. Each such flip's entry must lie in the list, its 8 bytes (a pool entry's position and tick)
    /// included (BadFlip), whatever the flip did; its rest is written into the entry's first 4 bytes when it names a
    /// position on the side the take takes (`takesBids`: a sell's bids, a buy's asks), and the entry is left as the
    /// caller named it otherwise (a flip that failed, found nothing to flip, or grew a leg on the other side), where what
    /// the caller meant still is. Returns how many flips named the take.
    function _patch(bytes memory d, uint256 listAt, uint256 length, uint256 pending, uint256 nth, bool takesBids)
        private
        view
        returns (uint256 named)
    {
        for (uint256 i; i < pending; ++i) {
            uint256 f = _pendingFlip(i);
            uint256 entry = (f >> FLIP_ENTRY_AT) & 0xffff;
            if (entry == NO_ENTRY || (f >> FLIP_TAKE_AT) & 0xff != nth) continue;
            ++named;
            if (entry + 8 > length) revert BadFlip();
            if ((f >> 32) & 3 != (takesBids ? REST_BID_HEAD : REST_ASK_HEAD)) continue;
            bytes4 landed = bytes4(uint32(f));
            uint256 p = listAt + entry;
            for (uint256 b; b < 4; ++b) {
                d[p + b] = landed[b];
            }
        }
    }

    /// @dev Checks that each of the first `pending` flips naming an entry (not NO_ENTRY) found its take: `named` of them
    /// did (BadFlip otherwise).
    function _checkNamed(uint256 pending, uint256 named) private view {
        uint256 all;
        for (uint256 i; i < pending; ++i) {
            if ((_pendingFlip(i) >> FLIP_ENTRY_AT) & 0xffff != NO_ENTRY) ++all;
        }
        if (named != all) revert BadFlip();
    }

    /// @dev A typed take's list with the first `pending` flips' rests written into it (`_patch`, take 0: a typed take is
    /// one take), in memory: a sell (`params` bit 0 clear) takes bids, a buy asks.
    function _flippedList(bytes calldata list, uint256 pending, uint256 params) private view returns (bytes memory d) {
        d = list;
        _checkNamed(pending, _patch(d, 0, d.length, pending, 0, params & 1 == 0));
    }

    /// @dev The book's multicall ops this clone runs (IBroker `runBulk`, `Stream`): their codes, each op's length.
    uint256 private constant SOP_PLACE = 1;
    uint256 private constant SOP_CANCEL = 2;
    uint256 private constant SOP_CLAIM = 3;
    uint256 private constant SOP_MODIFY = 4;
    uint256 private constant SOP_TAKE = 7;
    /// @dev A TAKE op's REST flag (its flags byte, the op's byte 2): a `takeThenRest`.
    uint256 private constant SOP_TAKE_REST = 0x04;

    /// @dev A bulk's `Flip` operation (IBroker `runBulk`): FLIP_OP bytes, its header byte included (strategy 20 | C 32 |
    /// pair 4 | tag 7 | probes 1 | take 1 | entry 2), and NO_ENTRY, the entry of a flip that writes into no list.
    uint256 private constant FLIP_OP = 68;
    /// @dev Where `_bulk` keeps its count of the Flip operations pending, above its count of operations (8 bits).
    uint256 private constant PENDING_AT = 8;
    uint256 private constant NO_ENTRY = 0xffff;
    /// @dev A Flip operation's version tag: 7 bytes (a C's tag is its bits 174-223, 50 of them).
    uint256 private constant TAG_BYTES = 0xffffffffffffff;
    /// @dev Where `_flip`'s word keeps the entry and the take, above the rest (bits 0-33).
    uint256 private constant FLIP_ENTRY_AT = 40;
    uint256 private constant FLIP_TAKE_AT = 56;
    /// @dev The transient slots of the flips pending (`_flip`, the `i`th at FLIPS_SLOT + i, i below 64): keccak256 of
    /// "olo.broker.flips", less 1, far from the lock's slot 0. A bulk reads only the flips it wrote since its last take,
    /// so what a call before it left there is never read.
    uint256 private constant FLIPS_SLOT = 0x8f8236557ea4425a34b79473b7646ca3590b8718a8b8e483e5e8d3f34770f7a1;
    /// @dev IFlipStrategy's `flip(MarketWord c, uint256 order, uint32 restPos, uint8 probes)`, MarketWord a uint256 in
    /// the ABI: OloRouter's FLIPS selector. A literal: the broker layer imports nothing of the hosting layer
    /// (IBrokerModule: the dependency runs one way, hosting to broker).
    bytes4 private constant FLIP_SELECTOR = bytes4(keccak256("flip(uint256,uint256,uint32,uint8)"));
    /// @dev A flip's `rest` naming a position (REST_KNOWN, bit 32 | REST_BID, bit 33 for a bid | the position): its bits
    /// 32-33 for a rest on each side, as OloRouter's FLIPS hop reads them.
    uint256 private constant REST_ASK_HEAD = 1;
    uint256 private constant REST_BID_HEAD = 3;

    /// @dev A `Stream` operation (IBroker `runBulk`, by `_exec`): the book's multicall `data`, walked here op by op
    /// before the book reads it, then sent as one book call, with AUTO | CALLBACK when its header byte `head` sets bit 7
    /// (0 otherwise: the account alone). The walk gives each op's length and the action its own entry needs, and refuses
    /// what the clone does not run through a stream (BadStreamOp): an op of another code (a DEPOSIT, whose pull is
    /// `depositToBook`'s, or a WITHDRAW, which would pay this clone), a CANCEL or CLAIM under OwnerWallet (the multicall
    /// releases into the account alone), an op cut short, a market index past the header, and a stream of no op. Then,
    /// in a memory copy, the header's zero words take `key` (the bulk's current key, or `listOpenAndRun`'s new market),
    /// and each header market is `_authorize`d for every action the ops need, as a single call is: the owner passes, a
    /// delegate needs its seat and the market. The book checks the rest as for a single call (the markets' keys and
    /// versions, the orders' owner, the ops' fields, TAKE ops leading). Returns the ops' count, at most `budget`, the
    /// operations the bulk has left (BulkTooLarge before the book otherwise). The first `pending` of `flips`, the bulk's
    /// Flip operations before this stream (`_bulk`), write their rests into its TAKE ops' lists in the memory copy,
    /// each into the TAKE op it names (0 the first: TAKE ops lead the stream), only inside a list (`_patch`), so a write
    /// changes no op's code, market or fields; a flip naming a take past the stream's TAKE ops is BadFlip.
    function _stream(
        address actor,
        Settlement settlement,
        uint256 head,
        bytes calldata data,
        uint256 key,
        uint256 budget,
        uint256 pending
    ) internal returns (uint256 count) {
        uint256 dataAt;
        assembly ("memory-safe") {
            dataAt := data.offset
        }
        uint256 numMarkets = data.length == 0 ? 0 : _word(dataAt) >> 248;
        uint256 acc = _walkStream(settlement, dataAt, data.length, numMarkets);
        count = acc >> 16;
        if (count > budget) revert BulkTooLarge();
        // in memory, the header's zero words the bulk's current key (`key`; none while it is 0): the words checked
        // below are the ones the book reads
        bytes memory d = data;
        for (uint256 i; i < numMarkets; ++i) {
            assembly ("memory-safe") {
                let p := add(d, add(33, shl(5, i)))
                if iszero(mload(p)) { mstore(p, key) }
            }
        }
        if (pending != 0) _patchStream(d, numMarkets, pending);
        // each market the header names, for every action the ops need: `_authorize`, as a single call checks it (the
        // owner passes; a delegate's seat and allowlist), one call a market (`_checkSeat` stays inlined in it)
        for (uint256 i; i < numMarkets; ++i) {
            uint256 word;
            assembly ("memory-safe") {
                word := mload(add(d, add(33, shl(5, i))))
            }
            _authorize(actor, uint16(acc), MarketWord.wrap(word));
        }
        IOloBook(book).multicall(head >= 0x80 ? uint8(AUTO | CALLBACK) : 0, d);
    }

    /// @dev The first `pending` flips' rests written into the TAKE ops of `d`, a stream's data in memory, walked as
    /// `_walkStream` walked it in call data (it checked every op lies within the data): the TAKE ops lead, each 29 bytes
    /// and its list (bytes 27-28 its length), its flags byte (byte 2) bit 0 a buy. Every flip naming an entry must name
    /// one of them (BadFlip).
    function _patchStream(bytes memory d, uint256 markets, uint256 pending) private view {
        uint256 cursor = 1 + markets * 32;
        uint256 nth;
        uint256 named;
        while (cursor < d.length) {
            uint256 w;
            assembly ("memory-safe") {
                w := mload(add(add(d, 32), cursor))
            }
            if (w >> 248 != SOP_TAKE) break;
            uint256 length = uint16(w >> 24);
            named += _patch(d, cursor + 29, length, pending, nth, (w >> 232) & 1 == 0);
            cursor += 29 + length;
            ++nth;
        }
        _checkNamed(pending, named);
    }

    /// @dev `_stream`'s walk of the data at call data offset `from`, `length` bytes (its header's market count `markets`):
    /// the action bits its ops need (bits 0-15) and its op count (from bit 16), or BadStreamOp.
    function _walkStream(Settlement settlement, uint256 from, uint256 length, uint256 markets)
        private
        pure
        returns (uint256 acc)
    {
        // offsets in call data, below 2^32, and lengths the walk adds below 2^16 + 29: no sum overflows; a word read
        // past the data reads what follows it in the call, and a stream that ends inside an op is refused below
        unchecked {
            uint256 end = from + length;
            uint256 cursor = from + 1 + markets * 32;
            if (length == 0 || cursor >= end) revert BadStreamOp();
            do {
                uint256 w = _word(cursor);
                if ((w >> 240) & 0xff >= markets) revert BadStreamOp();
                if (w >> 248 == SOP_TAKE) {
                    // 29 bytes, then its list (bytes 27-28 its length)
                    cursor += 29 + uint16(w >> 24);
                    acc |= (w >> 232) & SOP_TAKE_REST != 0 ? ACT_TAKE_REST : ACT_TAKE;
                } else if (w >> 248 == SOP_PLACE) {
                    cursor += 25;
                    acc |= ACT_PLACE;
                } else if (w >> 248 == SOP_MODIFY) {
                    cursor += 24;
                    acc |= ACT_MODIFY;
                } else if (w >> 248 == SOP_CANCEL || w >> 248 == SOP_CLAIM) {
                    if (settlement == Settlement.OwnerWallet) revert BadStreamOp();
                    cursor += 6;
                    acc |= w >> 248 == SOP_CANCEL ? ACT_CANCEL : ACT_CLAIM;
                } else {
                    revert BadStreamOp();
                }
                acc += 1 << 16;
            } while (cursor < end);
            if (cursor > end) revert BadStreamOp();
        }
    }

    /// @dev One typed operation for `actor`: the flags (`_checkFlags`), the actor's right to it (`_authorize`), the
    /// book call, and for a claim or a cancel the release paid to the owner when `settlement` is OwnerWallet. A batch
    /// post, replace or modify keeps what it releases in the book whatever `settlement` says. An operation its caller
    /// sent with AUTO goes to the book with AUTO | CALLBACK (`_paid`): the clone's book account pays first and the book
    /// asks this clone for the rest (`oloPayCallback`), which moves it from the owner's wallet straight into the book.
    /// Returns the book call's return values in order (unused words 0).
    ///
    /// The parameters after `settlement` are an operation's fields, in the op stream's order: a bulk's operation passes
    /// its own (`_bulk`), and a single-call entry passes 0 for each field it does not take (`amount0` and `amount1`,
    /// which only a batch has) and an empty `list` unless it takes. `claimToPlace` spells out a claim's and a place's
    /// run of this, inline: a change here is one there too.
    function _exec(
        address actor,
        Settlement settlement,
        OpKind kind,
        MarketWord k,
        uint256 params,
        uint256 amount0,
        uint256 amount1,
        bytes calldata list
    ) internal returns (uint256 r0, uint256 r1, uint256 r2, uint256 r3) {
        // a bulk's Stream (`_bulk`): its header byte in `params`, the operations the bulk has left in `amount0`, the
        // book's multicall data in `list`; here, so its code is once in the contract (`_bulk` is inlined into the three
        // entries that run a bulk), and returns its ops' count
        if (kind == OpKind.Stream) {
            return (_stream(actor, settlement, params, list, MarketWord.unwrap(k), amount0, amount1), 0, 0, 0);
        }
        // a bulk's Flip (`_bulk`): its bytes after the header in `list`, its index among the flips pending in `amount0`;
        // no action bit of its own (anyone may flip), and the take it feeds is checked as any
        if (kind == OpKind.Flip) {
            _flip(list, amount0);
            return (0, 0, 0, 0);
        }
        _checkFlags(kind, params);
        _authorize(actor, _actionOf(kind, params), k);
        if (kind == OpKind.Place) {
            (r0, r1) = IOloBook(book).place(k, _paid(params, OloParams.PLACE_FLAGS));
        } else if (kind == OpKind.Modify) {
            r0 = IOloBook(book).modify(k, _paid(params, OloParams.MODIFY_FLAGS));
        } else if (kind == OpKind.Take) {
            // `amount1`: the bulk's flips pending, whose rests go into a memory copy of the list (a single call's 0)
            if (amount1 == 0) {
                (r0, r1) = IOloBook(book).take(k, list, _paid(params, OloParams.TAKE_MODE));
            } else {
                bytes memory flipped = _flippedList(list, amount1, params);
                (r0, r1) = IOloBook(book).take(k, flipped, _paid(params, OloParams.TAKE_MODE));
            }
        } else if (kind == OpKind.TakeAndRest) {
            if (amount1 == 0) {
                (r0, r1, r2, r3) = IOloBook(book).takeThenRest(k, list, _paid(params, OloParams.TAKE_MODE));
            } else {
                bytes memory flipped = _flippedList(list, amount1, params);
                (r0, r1, r2, r3) = IOloBook(book).takeThenRest(k, flipped, _paid(params, OloParams.TAKE_MODE));
            }
        } else {
            if (kind == OpKind.Batch) {
                uint256 batchKind = params & OloParams.BP_KIND_MASK;
                if (batchKind != OloParams.BATCH_CANCEL && batchKind != OloParams.BATCH_CLAIM) {
                    settlement = Settlement.Internal;
                }
            }
            if (settlement != Settlement.OwnerWallet) {
                if (kind == OpKind.Claim) {
                    r0 = IOloBook(book).claim(k, params);
                } else if (kind == OpKind.Cancel) {
                    IOloBook(book).cancel(k, params);
                } else {
                    IOloBook(book).manageBatchSubs(k, _paid(params, OloParams.BP_FLAGS), [amount0, amount1]);
                }
            } else {
                // a claim's and a cancel's flags are zero (`_checkFlags`): `_paid` leaves them so
                r0 = _releaseToOwner(kind, k, params);
            }
        }
    }

    /// @dev A release paid to the owner's wallet (OwnerWallet). A claim's or a cancel's the book pays the owner itself
    /// (`settlePositionToAddress`), and returns a claim's proceeds; the clone's account is not touched. The book gets
    /// only what `claim` and `cancel` read, the position and the tag, and the cancel bit from the op's kind alone: the
    /// bits 40-205 they leave unread are cleared, so a caller allowed to claim cannot cancel by setting bit 40, and
    /// junk there settles as under Internal (the flags byte, 32-39, is zero: `_checkFlags`). A batch cancel's or claim's
    /// the book pays the owner by the same entry with its batch bit, given the kind, the slot, a cancel's mask and the
    /// tag alone (it returns no proceeds, as `manageBatchSubs` returns none). A release whose transfer to the owner
    /// fails reverts the bulk, its order as it was; the same operation with Internal settlement releases it into the
    /// clone's account instead.
    function _releaseToOwner(OpKind kind, MarketWord k, uint256 params) internal returns (uint256 proceeds) {
        if (kind != OpKind.Batch) {
            uint256 p = params & ORDER_POS_AND_TAG;
            return
                IOloBookRelease(book)
                    .settlePositionToAddress(k, kind == OpKind.Cancel ? p | RELEASE_CANCEL : p, _owner());
        }
        // a batch reaching here is a cancel or a claim (`_exec`)
        uint256 bp = (params & BATCH_KIND_SLOT_AND_TAG) | RELEASE_BATCH;
        if (params & OloParams.BP_KIND_MASK == OloParams.BATCH_CANCEL) bp |= params & BATCH_MASK;
        IOloBookRelease(book).settlePositionToAddress(k, bp, _owner());
    }

    /// @notice The book's call for what one of this clone's book calls pulls from the owner's wallet: `amount` of
    /// `token`, from the owner straight to the book.
    /// @dev Only the book, and only while a trading call holds the lock (its word, PAYS). How much is the book's: the
    /// operation's own words bound it, the book asks only for what the account lacks, and it checks that it received
    /// exactly `amount`. The owner's allowance is what the transfer draws on, for a delegate's pull as for the owner's
    /// own: the clone keeps no cap. Only a delegate's pull is logged: the owner's is the token's Transfer from the owner
    /// to the book.
    function oloPayCallback(address token, uint256 amount) external {
        uint256 w = _lockWord();
        address b = book;
        if (msg.sender != b || w & PAYS == 0) revert NotAuthorized();
        address actor = address(uint160(w));
        address from = _owner();
        if (!TokenOps.transferFrom(token, from, b, amount)) _pullFailed(token, from, amount);
        if (actor != from) emit Deposited(actor, token, amount);
    }

    // -------------------------------------------------------------- funding

    /// @dev Why the owner's transfer failed, read only once it has: the allowance to this clone (AllowanceShort), the
    /// wallet (WalletShort), or the token itself (TokenCallFailed).
    function _pullFailed(address token, address from, uint256 amount) internal view {
        (bool ok, uint256 value) = TokenOps.allowance(token, from, address(this));
        if (ok && value < amount) revert AllowanceShort();
        (ok, value) = TokenOps.balanceOf(token, from);
        if (ok && value < amount) revert WalletShort();
        revert TokenCallFailed();
    }

    // ---------------------------------------------------------- op words

    /// @dev `params` with CALLBACK added beside its AUTO, in the flags byte at bit `flagsAt`: the book then asks this
    /// clone for what the account lacks. Unchanged without AUTO.
    function _paid(uint256 params, uint256 flagsAt) internal pure returns (uint256) {
        return params | ((params & (AUTO << flagsAt)) << 1);
    }

    /// @dev The call data word at offset `p`.
    function _word(uint256 p) private pure returns (uint256 w) {
        assembly ("memory-safe") {
            w := calldataload(p)
        }
    }

    /// @dev Refuses, rather than clears, the bits an operation must not carry, so a relayed bulk runs exactly the
    /// params its signer signed. The one settle flag a caller may set is AUTO, on an operation that can pay; a cancel
    /// and a claim carry none. WALLET, and a CALLBACK of the caller's, are SettleFlagRejected (payouts go only where
    /// `Settlement` says, and the clone holds no tokens to pay from); the bits the book gives no meaning are BadFlags.
    /// `claimToPlace` and `claimToAmendRest` repeat the claim's and the place's or modify's checks inline, in this order: a
    /// change here is one there too (BrokerDelegate's `claimToPlaceIsClaimThenPlace` and `claimToAmendRestIsClaimThenAmend`
    /// tests hold each to one outcome).
    function _checkFlags(OpKind kind, uint256 params) internal pure {
        uint256 settle;
        if (kind == OpKind.Place) {
            uint256 flags = (params >> OloParams.PLACE_FLAGS) & 0xff;
            // bits 4-7 are the probes
            if (flags & OloParams.PLACE_UNUSED_FLAGS != 0) revert BadFlags();
            settle = flags & SettleFlags.MASK;
        } else if (kind == OpKind.Modify) {
            settle = (params >> OloParams.MODIFY_FLAGS) & 0xff;
        } else if (kind == OpKind.Cancel || kind == OpKind.Claim) {
            settle = (params >> OloParams.ORDER_FLAGS) & 0xff;
            if (settle != 0) revert SettleFlagRejected();
        } else if (kind == OpKind.Batch) {
            settle = (params >> OloParams.BP_FLAGS) & 0xff;
        } else {
            // a take and a takeThenRest: the mode bits each allows (the book's), then the settle bits
            uint256 mode = OloParams.takeMode(params);
            settle = mode
                & ~(kind == OpKind.TakeAndRest ? OloParams.TAKE_PROBES : OloParams.TAKE_QUOTE | OloParams.TAKE_FOK);
            if (settle & ~(OloParams.TAKE_WALLET | AUTO | CALLBACK) != 0) revert BadFlags();
        }
        if (settle != 0 && settle != AUTO) revert SettleFlagRejected();
    }

    /// @dev The action bits an operation needs, every one of them (`_checkSeat`). A batch's are its kind's (bits 0-3):
    /// a replace or a modify needs place and amend both, since the book rests a new order at an empty index of either
    /// (a replace of an empty index is a post, a modify rests each index its mask names); kinds 5-15 are the book's
    /// BadBatch (bit 3 was the slot-wide side) and are refused here first (BadBatchKind).
    function _actionOf(OpKind kind, uint256 params) internal pure returns (uint16) {
        if (kind == OpKind.Place) return ACT_PLACE;
        if (kind == OpKind.Modify) return ACT_MODIFY;
        if (kind == OpKind.Cancel) return ACT_CANCEL;
        if (kind == OpKind.Claim) return ACT_CLAIM;
        if (kind == OpKind.Take) return ACT_TAKE;
        if (kind == OpKind.TakeAndRest) return ACT_TAKE_REST;
        uint256 batchKind = params & OloParams.BP_KIND_MASK;
        if (batchKind == OloParams.BATCH_POST) return ACT_PLACE;
        if (batchKind == OloParams.BATCH_REPLACE || batchKind == OloParams.BATCH_MODIFY) return ACT_PLACE | ACT_MODIFY;
        if (batchKind == OloParams.BATCH_CANCEL) return ACT_CANCEL;
        if (batchKind == OloParams.BATCH_CLAIM) return ACT_CLAIM;
        revert BadBatchKind();
    }

    // ---------------------------------------------------------------- calldata

    /// @dev An empty calldata slice: the list of an operation that takes none.
    function _empty() internal pure returns (bytes calldata list) {
        list = msg.data[0:0];
    }
}
