// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IFlipStrategy, FlipPolicy, FlipPair} from "./IFlipStrategy.sol";
import {IBroker, Settlement} from "../broker/IBroker.sol";
import {FixedOwnerClone} from "../base/FixedOwnerClone.sol";
import {MarketKey} from "../libraries/MarketKey.sol";
import {OloParams} from "../libraries/OloParams.sol";
import {ViewCall} from "../libraries/ViewCall.sol";
import {IOloBook} from "olobook/src/interfaces/IOloBook.sol";
import {MarketLib} from "olobook/src/types/Market.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";
import {OloMath} from "olobook/src/libraries/OloMath.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";

using MarketLib for MarketWord;

/// @title FlipStrategy
/// @notice Flip to Make pairs, just in time: the owner hosts pairs of orders (a bid and an ask, each the other's flip-to
/// order, linked as one entity), and anyone calls `flip` on a pair whose leg filled, typically a taker that wants the
/// other leg and takes it in the same transaction (OloRouter's FLIPS hops). This contract, not the caller, is the Broker
/// delegate: it claims a leg's fills into the clone's book account and adds them, compounding, to the other leg, from
/// that account alone (no AUTO: never a pull from the owner's wallet). The caller chooses only how far past a busy
/// position a leg may rest again. Its owner is its Broker clone's owner, fixed in this clone's code when it is created
/// (FixedOwnerClone): the pairs and the inventory they trade have one owner.
contract FlipStrategy is IFlipStrategy, FixedOwnerClone {
    address public immutable book;

    /// @dev A: broker 0-159 | ENABLED 160 | HAS_C 161 | the next pair id 168-199. C (only when HAS_C): minEligibleFilled.
    uint256 internal _wordA;
    uint256 internal _wordC;

    /// @dev The pairs, two to a word: word `(marketId << 16 | version) << 31 | pairId >> 1`, lane `pairId & 1` of 128
    /// bits, each bidPos 0-31 | askPos 32-63 | bidTick 64-89 | askTick 90-115 | LIVE 116, or 0. A pair lives in the
    /// version it was hosted in (positions are each version's own: its C hashes into its orders' slots) until a flip
    /// moves it into a later current version (`_movePair`).
    mapping(uint256 => uint256) internal _pairs;
    /// @dev The pair whose leg last landed in each position, per version: word `C ^ pos >> 3` (C, the version's word),
    /// eight 32-bit lanes (lane `pos & 7`) of pairId + 1, or 0. Written wherever the strategy rests a leg (a landing is
    /// in a free position: no other pair's leg rests there), read by `_leg`: the clone's order at a leg's position is
    /// the leg only when it landed there for that pair, so two pairs never share an order.
    mapping(uint256 => uint256) internal _legPairs;

    uint256 private constant ENABLED = 1 << 160;
    uint256 private constant HAS_C = 1 << 161;
    uint256 private constant NEXT_ID = 168;
    uint256 private constant MASK_32 = (1 << 32) - 1;
    uint256 private constant MASK_26 = (1 << 26) - 1;
    uint256 private constant MASK_112 = (1 << 112) - 1;
    uint256 private constant LANE_MASK = (1 << 128) - 1;
    uint256 private constant ASK_POS = 32;
    uint256 private constant BID_TICK = 64;
    uint256 private constant ASK_TICK = 90;
    uint256 private constant LIVE = 1 << 116;
    /// @dev An event word's market id and version (PairSet, PairCancelled, Flipped), and a Flipped word's fills' version
    uint256 private constant EV_MARKET = 176;
    uint256 private constant EV_VERSION = 208;
    uint256 private constant EV_FROM = 224;
    /// @dev An order id's version tag (the book's): bits 206-255, a C's bits 174-223
    uint256 private constant TAG_SHIFT = 206;
    uint256 private constant C_TAG_SHIFT = 174;
    /// @dev A flip's return, OloRouter's: a known leg, whatever its position (0 included), and a bid
    uint256 private constant REST_KNOWN = 1 << 32;
    uint256 private constant REST_BID = 1 << 33;
    /// @dev A `hostPairs` pair's bytes
    uint256 private constant PAIR_BYTES = 44;
    /// @dev The settle bits of a flags byte the owner's entries pass on (the Broker refuses all but AUTO)
    uint256 private constant SETTLE_BITS = 0x0f;
    /// @dev `_movePair`'s relocation flag (its `probes` word): the owner's relocation, its positions in bits 8-71
    uint256 private constant MOVE_TO = 1 << 72;
    /// @dev The settle flag a stream carries for its pulls: AUTO, the one the Broker lets a caller set
    uint256 private constant AUTO = 0x04;
    /// @dev The seat actions an operator needs (BrokerDelegates' ACT_*): hosting places; amending and relocating may
    /// flip, place, modify and cancel (a move); cancelling cancels (a cancel settles fills too).
    uint16 private constant ACT_PLACE = 1;
    uint16 private constant ACT_FLIPS = 1 | 2 | 4 | 8;
    uint16 private constant ACT_CANCEL = 4;
    /// @dev The fewest pairs `hostPairs` and `cancelPairs` send as one Stream operation of the clone's bulk (the book's
    /// multicall: one Broker call, one book call, a pull a token): a stream costs about 5k more to start and less a
    /// leg, so up to two pairs go one leg at a time (GasBenchFlipStrategy's flip_host_* and flip_cancel_* rows)
    uint256 private constant STREAM_MIN_PAIRS = 3;
    /// @dev A Broker bulk's most operations (IBroker `runBulk`): each op of a stream counts
    uint256 private constant BULK_MAX = 64;
    /// @dev A host stream's data length past which two more PLACE ops would exceed BULK_MAX: its one-word header (33
    /// bytes) and BULK_MAX - 2 PLACE ops of 25 bytes.
    uint256 private constant HOST_FULL = 33 + (BULK_MAX - 2) * 25;
    /// @dev A cancel stream's data length, with a one-word header, past which two more CANCEL ops would exceed
    /// BULK_MAX (a two-word header adds 32): the header (33 bytes) and BULK_MAX - 2 CANCEL ops of 6 bytes.
    uint256 private constant CANCEL_FULL = 33 + (BULK_MAX - 2) * 6;

    /// @dev One leg as the book holds it: whether the clone's order at the leg's position is the leg (the clone's, on
    /// the leg's side, at its tick, open or filled), and its open and filled base wei.
    struct Leg {
        uint256 pos;
        uint256 tick;
        bool live;
        /// @dev The position holds an order that is not the leg (someone's, or the clone's of another pair or of none)
        bool busy;
        uint256 open;
        uint256 filled;
    }

    /// @dev The implementation itself is never a strategy: its owner is address(1) (FixedOwnerClone).
    constructor(address book_) {
        if (book_.code.length == 0) revert BadAddress();
        book = book_;
    }

    /// @inheritdoc IFlipStrategy
    /// @dev Its factory calls it once, on the clone it has just made with `owner_` (the broker's owner) in its code.
    function initialize(address owner_, address broker_, bool configurePolicy, FlipPolicy calldata policy_) external {
        _initOwner(owner_);
        if (broker_ == address(0)) revert BadAddress();
        if (IBroker(broker_).book() != book) revert WrongBook();
        _wordA = uint160(broker_);
        if (configurePolicy) _writePolicy(policy_);
        emit Initialized(owner_, broker_);
    }

    // ------------------------------------------------------------------------------------------------------ views

    /// @inheritdoc IFlipStrategy
    function policy() external view returns (FlipPolicy memory p) {
        uint256 a = _wordA;
        p.enabled = a & ENABLED != 0;
        if (a & HAS_C != 0) p.minEligibleFilled = uint112(_wordC);
    }

    /// @inheritdoc IFlipStrategy
    function broker() external view returns (address) {
        return address(uint160(_wordA));
    }

    /// @inheritdoc IFlipStrategy
    function nextPairId() external view returns (uint32) {
        return uint32(_wordA >> NEXT_ID);
    }

    /// @inheritdoc IFlipStrategy
    function pairOf(MarketWord c, uint32 pairId) external view returns (FlipPair memory pair, bool live) {
        _versionOf(c);
        uint256 lane = _lane(c, pairId);
        pair.bidPos = uint32(lane);
        pair.askPos = uint32(lane >> ASK_POS);
        pair.bidTick = uint32((lane >> BID_TICK) & MASK_26);
        pair.askTick = uint32((lane >> ASK_TICK) & MASK_26);
        live = lane & LIVE != 0;
    }

    /// @inheritdoc IFlipStrategy
    function legPairOf(MarketWord c, uint32 pos) external view returns (bool bound, uint32 pairId) {
        _versionOf(c);
        uint256 v = _boundTo(c, pos);
        if (v != 0) (bound, pairId) = (true, uint32(v - 1));
    }

    // ------------------------------------------------------------------------------------------------------ owner

    /// @inheritdoc IFlipStrategy
    function setPolicy(FlipPolicy calldata policy_) external onlyOwner nonReentrant {
        _writePolicy(policy_);
    }

    /// @dev The owner, or an operator: a delegate of the clone acting within its own seat there, the one ledger of who
    /// may act for the owner (this strategy keeps none). The seat is read at each call, so the owner's revoking, renewing,
    /// rescoping or pausing applies at once: seated and unexpired (`active` alone stays true past the expiry), granted
    /// every bit of `actions`, and covering `c`'s market (allMarkets, or allowed in its generation). A pull through the
    /// strategy (AUTO) is bounded as a pull on the clone is, by the owner's allowance to the clone alone: an operator
    /// draws through the strategy what it could draw there itself. An operator's entry also needs the clone not paused
    /// and the strategy's own seat there seated and unexpired, read here: the clone refuses the strategy's calls
    /// otherwise, but an entry that reaches no call of the clone (an empty leg's tick or position, a pair with no live
    /// leg) would run all the same, under a pause the owner set to stop every delegate. The owner is checked first and
    /// reads nothing more.
    function _checkOperator(MarketWord c, uint16 actions) internal view {
        if (msg.sender != _owner()) _checkSeat(c, actions);
    }

    /// @dev The seat checks of `_checkOperator`. The clone's answers are read raw (ViewCall: Solidity's decoders here
    /// moved every flip's layout); the clone is a clone of the factory's pinned BrokerFactory, so its answers are its
    /// own Broker's words (a bool 0 or 1, the actions below 2^16).
    function _checkSeat(MarketWord c, uint16 actions) private view {
        address brk = address(uint160(_wordA));
        uint256[6] memory w;
        // delegateOf: expiry, generation, actions, index, active, allMarkets
        ViewCall.read(brk, IBroker.delegateOf.selector, uint160(msg.sender), 0, 0, w, 6);
        if (w[4] == 0 || block.timestamp >= w[0] || w[2] & actions != actions) revert NotOperator();
        if (w[5] == 0) {
            ViewCall.read(brk, IBroker.marketAllowed.selector, uint160(msg.sender), w[1], c.marketId(), w, 1);
            if (w[0] == 0) revert NotOperator();
        }
        // the clone's pause, then the strategy's own seat (seated, unexpired): what the clone would refuse the
        // strategy's call for, checked here for the entries that make none
        ViewCall.read(brk, IBroker.paused.selector, 0, 0, 0, w, 1);
        if (w[0] != 0) revert NotOperator();
        // delegateOf, the strategy's own: expiry, generation, actions, index, active
        ViewCall.read(brk, IBroker.delegateOf.selector, uint160(address(this)), 0, 0, w, 5);
        if (w[4] == 0 || block.timestamp >= w[0]) revert NotOperator();
    }

    /// @dev C is written when it holds a value or held one (so a cleared floor reads back 0), and read only while
    /// HAS_C says it holds one.
    function _writePolicy(FlipPolicy memory policy_) internal {
        uint256 a = _wordA;
        uint256 c = policy_.minEligibleFilled;
        if (c != 0 || a & HAS_C != 0) _wordC = c;
        _wordA = (a & ~(ENABLED | HAS_C)) | (policy_.enabled ? ENABLED : 0) | (c != 0 ? HAS_C : 0);
        emit PolicySet(policy_);
    }

    /// @inheritdoc IFlipStrategy
    function hostPairs(MarketWord c, bytes calldata pairs, uint8 flags) external nonReentrant returns (uint32 first) {
        _checkOperator(c, ACT_PLACE);
        _checkCurrent(c);
        if (pairs.length == 0 || pairs.length % PAIR_BYTES != 0) revert BadPairs();
        uint256 a = _wordA;
        IBroker brk = IBroker(address(uint160(a)));
        MarketWord k = MarketKey.keyOf(c);
        uint256 id = (a >> NEXT_ID) & MASK_32;
        first = uint32(id);
        uint256 settle = (uint256(flags) & SETTLE_BITS) << OloParams.PLACE_FLAGS;
        uint256 probes = uint256(flags) >> OloParams.PROBE_SHIFT;
        // legs at exact positions (no probes: each lands where it names, or the book refuses it), AUTO or no flag, two
        // pairs or more: one Stream of PLACE ops (`_hostStream`); otherwise one place a leg, each landing where its
        // probes find room
        if (probes == 0 && (flags & SETTLE_BITS) | AUTO == AUTO && pairs.length >= STREAM_MIN_PAIRS * PAIR_BYTES) {
            return _hostStream(c, pairs, a, flags & SETTLE_BITS != 0);
        }
        for (uint256 offset; offset < pairs.length; offset += PAIR_BYTES) {
            if (id >= MASK_32) revert TooManyPairs();
            // each leg's 22 bytes: pos u32 | tick u32 | amount u112, the bid's then the ask's (slices within the length
            // checked above)
            uint256 bid = uint176(bytes22(pairs[offset:offset + 22]));
            uint256 ask = uint176(bytes22(pairs[offset + 22:offset + PAIR_BYTES]));
            uint256 bidPos = bid >> 144;
            uint256 bidTick = (bid >> 112) & MASK_32;
            uint256 bidAmount = bid & MASK_112;
            uint256 askPos = ask >> 144;
            uint256 askTick = (ask >> 112) & MASK_32;
            uint256 askAmount = ask & MASK_112;
            if (
                bidTick >= askTick || bidPos == askPos || bidAmount | askAmount == 0 || !c.makerTick(bidTick)
                    || !c.makerTick(askTick)
            ) revert BadPair();
            // a leg lands where its probes found room: the pair is linked where it landed
            if (bidAmount != 0) {
                (uint256 orderId,) = brk.place(
                    k, _placeNear(c, OloParams.placeWord(true, bidTick, bidAmount, bidPos, 0), askPos, probes) | settle
                );
                bidPos = uint32(orderId);
                _bind(c, bidPos, id);
            }
            if (askAmount != 0) {
                (uint256 orderId,) = brk.place(
                    k, _placeNear(c, OloParams.placeWord(false, askTick, askAmount, askPos, 0), bidPos, probes) | settle
                );
                askPos = uint32(orderId);
                _bind(c, askPos, id);
            }
            _setPair(c, uint32(id), _laneOf(bidPos, askPos, bidTick, askTick));
            unchecked {
                // below 2^32 + 1: checked at the loop's top
                ++id;
            }
        }
        _wordA = (a & ~(MASK_32 << NEXT_ID)) | (id << NEXT_ID);
    }

    /// @inheritdoc IFlipStrategy
    function amendPair(
        MarketWord c,
        uint32 pairId,
        uint256 bidTick,
        uint256 bidAmount,
        uint256 askTick,
        uint256 askAmount,
        uint8 flags
    ) external nonReentrant {
        _checkOperator(c, ACT_FLIPS);
        _checkCurrent(c);
        if (_lane(c, pairId) & LIVE == 0) revert NoPair();
        if (bidTick >= askTick || !c.makerTick(bidTick) || !c.makerTick(askTick)) revert BadPair();
        if (bidAmount > MASK_112 || askAmount > MASK_112) revert BadPair();
        uint256 a = _wordA;
        uint256 probes = flags >> OloParams.PROBE_SHIFT;
        // the pending fills first, whatever their size: an amend must not settle a leg's fills out of the pair
        _flipPair(c, pairId, a, probes, 0);
        uint256 lane = _lane(c, pairId);
        IBroker brk = IBroker(address(uint160(a)));
        MarketWord k = MarketKey.keyOf(c);
        uint256 settle = flags & SETTLE_BITS;
        Leg memory bid = _leg(c, lane, true, address(brk), pairId);
        Leg memory ask = _leg(c, lane, false, address(brk), pairId);
        uint256 bidPos = _amendLeg(brk, c, k, bid, true, bidTick, bidAmount, settle, ask.pos, probes, pairId);
        uint256 askPos = _amendLeg(brk, c, k, ask, false, askTick, askAmount, settle, bidPos, probes, pairId);
        _setPair(c, pairId, _laneOf(bidPos, askPos, bidTick, askTick));
    }

    /// @dev One leg of `amendPair`: modified where it rests (amount 0 keeps its open amount; nothing when neither tick
    /// nor amount changes), rested where it does not and an amount is given. Returns the leg's position.
    function _amendLeg(
        IBroker brk,
        MarketWord c,
        MarketWord k,
        Leg memory leg,
        bool isBid,
        uint256 tick,
        uint256 amount,
        uint256 settle,
        uint256 other,
        uint256 probes,
        uint32 pairId
    ) internal returns (uint256) {
        if (leg.live) {
            uint256 next = amount == 0 ? leg.open : amount;
            if (tick != leg.tick || next != leg.open) {
                brk.amend(k, _modifyWord(leg.pos, tick, next, c.tagCarried()) | (settle << OloParams.MODIFY_FLAGS));
            }
            return leg.pos;
        }
        if (amount == 0) return leg.pos;
        (uint256 orderId,) = brk.place(
            k,
            _placeAt(OloParams.placeWord(isBid, tick, amount, leg.pos, 0), leg.busy, other, probes)
                | (settle << OloParams.PLACE_FLAGS)
        );
        _bind(c, uint32(orderId), pairId);
        return uint32(orderId);
    }

    /// @inheritdoc IFlipStrategy
    function cancelPairs(MarketWord c, uint32[] calldata pairIds, Settlement settlement)
        external
        nonReentrant
        returns (uint256 cancelled)
    {
        _checkOperator(c, ACT_CANCEL);
        MarketWord cur = _versionOf(c); // the market's current C
        address brk = address(uint160(_wordA));
        // into the clone's account, three pairs or more: one Stream of CANCEL ops (`_cancelStream`); OwnerWallet pays
        // each leg's release to the owner, one cancel a leg (a stream releases into the account alone)
        if (settlement == Settlement.Internal && pairIds.length >= STREAM_MIN_PAIRS) {
            return _cancelStream(c, cur, brk, pairIds);
        }
        MarketWord k = MarketKey.keyOf(c);
        for (uint256 i; i < pairIds.length; ++i) {
            uint32 pairId = pairIds[i];
            MarketWord v = c;
            uint256 lane = _lane(c, pairId);
            if (lane & LIVE == 0) {
                // moved since (a flip took it into the current version): cancelled there; live in neither: skipped
                if (MarketWord.unwrap(cur) == MarketWord.unwrap(c)) continue;
                v = cur;
                lane = _lane(v, pairId);
                if (lane & LIVE == 0) continue;
            }
            // both legs together: each that rests or filled is the clone's to cancel; an empty one is nothing to cancel
            Leg memory bid = _leg(v, lane, true, brk, pairId);
            Leg memory ask = _leg(v, lane, false, brk, pairId);
            uint256 tag = v.tagCarried();
            if (bid.live) IBroker(brk).cancel(k, tag | bid.pos, settlement);
            if (ask.live) IBroker(brk).cancel(k, tag | ask.pos, settlement);
            _storeLane(v, pairId, 0);
            emit PairCancelled(pairId, _eventWord(v, lane));
            ++cancelled;
        }
    }

    /// @dev `hostPairs` as Stream operations of the clone's bulk: every leg a PLACE op at its exact position (no
    /// probes), under the market's K, AUTO when `auto_`; at most BULK_MAX ops a stream. Each pair checked, bound and
    /// stored as `hostPairs` does it one leg at a time, and logged (PairSet) once the stream has run, after the book's
    /// Ops event that holds its legs.
    function _hostStream(MarketWord c, bytes calldata pairs, uint256 a, bool auto_) internal returns (uint32 first) {
        IBroker brk = IBroker(address(uint160(a)));
        uint256 id = (a >> NEXT_ID) & MASK_32;
        first = uint32(id);
        uint256 n = pairs.length / PAIR_BYTES;
        uint256[] memory lanes = new uint256[](n);
        bytes memory data = _newStream(MarketWord.unwrap(MarketKey.keyOf(c)), 0);
        for (uint256 i; i < n; ++i) {
            if (id >= MASK_32) revert TooManyPairs();
            // a stream full before this pair's two legs (its ops all PLACEs after a one-word header): run it, start
            // the next
            if (data.length > HOST_FULL) {
                _runStream(brk, data, auto_);
                data = _newStream(MarketWord.unwrap(MarketKey.keyOf(c)), 0);
            }
            uint256 offset = i * PAIR_BYTES;
            lanes[i] = _streamPair(c, data, pairs[offset:offset + PAIR_BYTES], id);
            unchecked {
                // below 2^32: checked at the loop's top
                ++id;
            }
        }
        _wordA = (a & ~(MASK_32 << NEXT_ID)) | (id << NEXT_ID);
        _runStream(brk, data, auto_);
        for (uint256 i; i < n; ++i) {
            emit PairSet(uint32(first + i), _eventWord(c, lanes[i]));
        }
    }

    /// @dev One pair of `_hostStream` (`pair` its 44 bytes, `id` its id): checked as `hostPairs` checks it, each funded
    /// leg a PLACE op pushed to `data` and bound, the pair's lane stored and returned. Apart from `_hostStream` so that
    /// neither holds more values than via-IR's reachable stack slots (PeripheryNoSpill).
    function _streamPair(MarketWord c, bytes memory data, bytes calldata pair, uint256 id)
        internal
        returns (uint256 lane)
    {
        uint256 bid = uint176(bytes22(pair[0:22]));
        uint256 ask = uint176(bytes22(pair[22:PAIR_BYTES]));
        uint256 bidTick = (bid >> 112) & MASK_32;
        uint256 askTick = (ask >> 112) & MASK_32;
        if (
            bidTick >= askTick || bid >> 144 == ask >> 144 || ((bid | ask) & MASK_112) == 0 || !c.makerTick(bidTick)
                || !c.makerTick(askTick)
        ) revert BadPair();
        if (bid & MASK_112 != 0) {
            _pushPlace(data, true, bidTick, bid & MASK_112, bid >> 144);
            _bind(c, bid >> 144, id);
        }
        if (ask & MASK_112 != 0) {
            _pushPlace(data, false, askTick, ask & MASK_112, ask >> 144);
            _bind(c, ask >> 144, id);
        }
        lane = _laneOf(bid >> 144, ask >> 144, bidTick, askTick);
        _storeLane(c, uint32(id), lane);
    }

    /// @dev `cancelPairs` under Settlement.Internal as Stream operations of the clone's bulk: every live leg a CANCEL op
    /// under its version's C (`c` as given, or the current one `cur` for a pair a flip moved there); at most BULK_MAX
    /// ops a stream. A pair is cleared as it is read (a repeated id then finds nothing, as one cancel a leg does), and
    /// logged (PairCancelled) once the stream has run, after the book's Ops event that holds its cancels.
    function _cancelStream(MarketWord c, MarketWord cur, address brk, uint32[] calldata pairIds)
        internal
        returns (uint256 cancelled)
    {
        // per pair: its lane (0: skipped) and whether it is in `cur` (bit 255)
        uint256[] memory done = new uint256[](pairIds.length);
        // the header's second word: the current C when it is not `c` (a pair may have moved there), else none
        uint256 w1 = MarketWord.unwrap(cur) != MarketWord.unwrap(c) ? MarketWord.unwrap(cur) : 0;
        bytes memory data = _newStream(MarketWord.unwrap(c), w1);
        for (uint256 i; i < pairIds.length; ++i) {
            // a stream full before this pair's two legs (its ops all CANCELs after the header): run it, start the next
            if (data.length > CANCEL_FULL + (w1 == 0 ? 0 : 32)) {
                _runStream(IBroker(brk), data, false);
                data = _newStream(MarketWord.unwrap(c), w1);
            }
            uint256 d = _cancelOne(data, c, w1, brk, pairIds[i]);
            if (d != 0) {
                done[i] = d;
                ++cancelled;
            }
        }
        // any op past the header
        if (data.length > (w1 == 0 ? 33 : 65)) _runStream(IBroker(brk), data, false);
        for (uint256 i; i < pairIds.length; ++i) {
            uint256 d = done[i];
            if (d == 0) continue;
            emit PairCancelled(pairIds[i], _eventWord(d >> 255 != 0 ? cur : c, d & LANE_MASK));
        }
    }

    /// @dev One pair of `_cancelStream`: found live in `c`, else in the current C `w1` (a flip moved it there; none
    /// when `w1` is 0), a CANCEL op pushed to `data` for each live leg (under header word 0 or 1), its lane cleared (a
    /// repeated id then finds nothing). Returns its lane there | 1 << 255 when that is `w1`'s, or 0 when it is live in
    /// neither (skipped). Apart from `_cancelStream` so that neither holds more values than via-IR's reachable stack
    /// slots (PeripheryNoSpill).
    function _cancelOne(bytes memory data, MarketWord c, uint256 w1, address brk, uint32 pairId)
        internal
        returns (uint256)
    {
        MarketWord v = c;
        uint256 lane = _lane(c, pairId);
        uint256 ci;
        if (lane & LIVE == 0) {
            // moved since (a flip took it into the current version): cancelled there; live in neither: skipped
            if (w1 == 0) return 0;
            v = MarketWord.wrap(w1);
            lane = _lane(v, pairId);
            if (lane & LIVE == 0) return 0;
            ci = 1;
        }
        Leg memory bid = _leg(v, lane, true, brk, pairId);
        Leg memory ask = _leg(v, lane, false, brk, pairId);
        if (bid.live) _pushCancel(data, ci, bid.pos);
        if (ask.live) _pushCancel(data, ci, ask.pos);
        _storeLane(v, pairId, 0);
        return lane | (ci << 255);
    }

    /// @dev A new stream's data: the book's multicall header, one market word `w0` (or two, with `w1`), then room for
    /// BULK_MAX ops of up to 25 bytes and a word of slack (an op is written by a whole word); its length is the header's
    /// until ops are pushed.
    function _newStream(uint256 w0, uint256 w1) internal pure returns (bytes memory data) {
        uint256 count = w1 == 0 ? 1 : 2;
        uint256 head = 1 + count * 32;
        data = new bytes(head + BULK_MAX * 25 + 32);
        assembly ("memory-safe") {
            let p := add(data, 0x20)
            mstore8(p, count)
            mstore(add(p, 1), w0)
            if w1 { mstore(add(p, 33), w1) }
            mstore(data, head)
        }
    }

    /// @dev Appends a PLACE op (1 | c 0 | tick u32 | side u8 | amount u112 | pos u32: 25 bytes) to `data`.
    function _pushPlace(bytes memory data, bool isBid, uint256 tick, uint256 amount, uint256 pos) internal pure {
        uint256 op = (1 << 248) | (tick << 208) | ((isBid ? uint256(1) : 0) << 200) | (amount << 88) | (pos << 56);
        _push(data, op, 25);
    }

    /// @dev Appends a CANCEL op (2 | c u8 | pos u32: 6 bytes) under header market `ci` to `data`.
    function _pushCancel(bytes memory data, uint256 ci, uint256 pos) internal pure {
        _push(data, (2 << 248) | (ci << 240) | (pos << 208), 6);
    }

    /// @dev Writes the op `op` (left-aligned in a word) at `data`'s end and grows its length by `len`: the word's other
    /// bytes land in the slack `_newStream` left, past the length.
    function _push(bytes memory data, uint256 op, uint256 len) internal pure {
        assembly ("memory-safe") {
            let l := mload(data)
            mstore(add(add(data, 0x20), l), op)
            mstore(data, add(l, len))
        }
    }

    /// @dev Runs `data` as one Stream operation of the clone's bulk (IBroker `runBulk`, Settlement.Internal): its header
    /// byte (OpKind 7, AUTO at bit 7), its length in 3 bytes, then the data.
    function _runStream(IBroker brk, bytes memory data, bool auto_) internal {
        brk.runBulk(Settlement.Internal, abi.encodePacked(uint8(auto_ ? 0x87 : 0x07), uint24(data.length), data));
    }

    /// @inheritdoc IFlipStrategy
    function relocatePair(MarketWord c, uint32 pairId, uint32 bidPos, uint32 askPos, uint8 probes)
        external
        nonReentrant
        returns (uint256 rest, uint256 stored)
    {
        _checkOperator(c, ACT_FLIPS);
        if (probes > OloParams.MAX_PROBES) revert BadProbes();
        MarketWord cur = _versionOf(c);
        uint256 lane = _lane(c, pairId);
        if (lane & LIVE == 0) revert NoPair();
        uint256 a = _wordA;
        if (MarketWord.unwrap(cur) != MarketWord.unwrap(c)) {
            // an older version's pair moves now, fills or not: both legs rest in the current version, at the new
            // positions (its positions there are all new)
            if (bidPos == askPos) revert BadPair();
            return _movePair(cur, c, pairId, a, probes | uint256(bidPos) << 8 | uint256(askPos) << 40 | MOVE_TO, 0);
        }
        address brk = address(uint160(a));
        // a leg that rests or filled keeps its position; an empty one takes the new one
        Leg memory bid = _leg(c, lane, true, brk, pairId);
        Leg memory ask = _leg(c, lane, false, brk, pairId);
        uint256 nb = bid.live ? bid.pos : bidPos;
        uint256 na = ask.live ? ask.pos : askPos;
        if (nb == na) revert BadPair();
        _setPair(c, pairId, _laneOf(nb, na, bid.tick, ask.tick));
        // then its pending fills, whatever their size, in the same call: nothing can take the new positions between
        return _flipPair(c, pairId, a, probes, 0);
    }

    // ------------------------------------------------------------------------------------------------------- flip

    /// @inheritdoc IFlipStrategy
    /// @dev Locked against reentry (a token's hook during the clone's calls cannot flip again). The clone's own checks
    /// run on this contract as its delegate: paused, the seat's expiry, its actions (place, amend, cancel, claim) and
    /// markets.
    function flip(MarketWord c, uint256 order, uint32, uint8 probes)
        external
        nonReentrant
        returns (uint256 rest, uint256 stored)
    {
        uint256 a = _wordA;
        if (a & ENABLED == 0) revert FlipDisabled();
        if (probes > OloParams.MAX_PROBES) revert BadProbes();
        _checkCurrent(c);
        uint32 pairId = uint32(order);
        uint256 minEligible = a & HAS_C != 0 ? _wordC : 0;
        // the pair's version: its tag (bits 206-255), `c`'s for none. Its C is the market's K and that tag, as the book
        // forms it; an older version of this market only (a later or another market's names no pair here)
        uint256 tag = order >> TAG_SHIFT;
        if (tag == 0) return _flipPair(c, pairId, a, probes, minEligible);
        MarketWord src = MarketWord.wrap(MarketWord.unwrap(MarketKey.keyOf(c)) | tag << C_TAG_SHIFT);
        if (MarketWord.unwrap(src) == MarketWord.unwrap(c)) return _flipPair(c, pairId, a, probes, minEligible);
        if (src.marketId() != c.marketId() || src.version() >= c.version()) return (0, 0);
        return _movePair(c, src, pairId, a, probes, minEligible);
    }

    /// @dev A flip of a pair of an older version `src` (a fee or share change since it was hosted, or last moved): that
    /// version's orders fill, cancel and claim, but rest no new order, so the pair moves into the current version `c`.
    /// Nothing moves while neither leg has an eligible fill (the pair rests where it is until it has something to flip).
    /// Then both legs are cancelled in `src` into the clone's book account, fills and all, and rest again in `c` at their
    /// positions (or past a busy one, `probes`) and ticks: the ask with its open base and the bid's fills (only when they
    /// add a stored unit), the bid as the largest its open part's escrow and the ask's proceeds buy. The return names the
    /// leg the other's fills went into, where it moved; Flipped logs it only when it grew. A leg whose amount is too
    /// small to rest (the market's minQuote) stays empty, what it would hold left in the account. A forged `src` (a tag
    /// no version has) reads legs that hold nothing: no fill, nothing moves.
    /// `probes`: bits 0-7; for the owner's `relocatePair`, MOVE_TO and the bid's new position (bits 8-39) and the ask's
    /// (40-71): the pair moves whatever its fills, at those positions (a flip's move keeps them).
    function _movePair(MarketWord c, MarketWord src, uint32 pairId, uint256 a, uint256 probes, uint256 minEligible)
        internal
        returns (uint256 rest, uint256 stored)
    {
        uint256 lane = _lane(src, pairId);
        if (lane & LIVE == 0) return (0, 0);
        IBroker brk = IBroker(address(uint160(a)));
        Leg memory bid = _leg(src, lane, true, address(brk), pairId);
        Leg memory ask = _leg(src, lane, false, address(brk), pairId);
        // a relocation's positions, else the legs' own
        uint256 askPos = probes & MOVE_TO != 0 ? uint32(probes >> 40) : ask.pos;
        uint256 bidPos = probes & MOVE_TO != 0 ? uint32(probes >> 8) : bid.pos;
        if (
            probes & MOVE_TO == 0 && !(bid.filled != 0 && (bid.open == 0 || bid.filled >= minEligible))
                && !(ask.filled != 0 && (ask.open == 0 || ask.filled >= minEligible))
        ) return (0, 0);
        // `_restMoved`'s word: the probes, the pair's id and the version the fills were in
        probes = (probes & 0xff) | (uint256(pairId) << 8) | (uint256(src.version()) << 40);
        {
            MarketWord k = MarketKey.keyOf(c);
            uint256 srcTag = src.tagCarried();
            if (bid.live) brk.cancel(k, srcTag | bid.pos, Settlement.Internal);
            if (ask.live) brk.cancel(k, srcTag | ask.pos, Settlement.Internal);
        }
        // every fill moves (both legs settled): the bid's base into the ask, the ask's proceeds into the bid, over what
        // the bid's open part escrowed (its refund is at least that rounded down). The ask takes the bid's base only when
        // that adds a stored unit (past 2^30 units a larger amount can store less, a q crossing), else rests at its open
        // amount, the base it would not store left in the account. A leg the other's fills went into is returned (where
        // it moved: a FLIPS hop's entry follows it); `_restMoved` logs a leg (Flipped) only when it grew
        uint256 amount = _cap(ask.open + bid.filled);
        if (_storedOf(amount) <= ask.open) amount = ask.open;
        if (_restable(c, ask.tick, amount)) {
            uint256 s;
            (askPos, s) =
                _restMoved(c, brk, OloParams.placeWord(false, ask.tick, amount, askPos, 0), bidPos, probes, ask.open);
            if (bid.filled != 0) (rest, stored) = (REST_KNOWN | askPos, s);
        }
        // the bid as the largest the refund and the proceeds escrow (never more: its open amount's escrow can exceed its
        // refund by a wei)
        amount =
            _bidAmount(PriceGrid.quoteDown(bid.open, bid.tick) + PriceGrid.quoteDown(ask.filled, ask.tick), bid.tick);
        // past 2^30 units a larger bid can store less (a q crossing): its open amount then, which that escrow covers
        if (amount > bid.open && _storedOf(amount) <= bid.open) amount = bid.open;
        if (_restable(c, bid.tick, amount)) {
            uint256 s;
            (bidPos, s) =
                _restMoved(c, brk, OloParams.placeWord(true, bid.tick, amount, bidPos, 0), askPos, probes, bid.open);
            if (ask.filled != 0) (rest, stored) = (REST_KNOWN | REST_BID | bidPos, s);
        }
        _storeLane(src, pairId, 0);
        _setPair(c, pairId, _laneOf(bidPos, askPos, bid.tick, ask.tick));
    }

    /// @dev A moved leg rested in `c`'s version (`word` its place word, no probes yet), never in `other`, and recorded as
    /// the pair's: `probesPair` the probes (bits 0-7), the pair's id (8-39) and the version its fills were in (40-55).
    /// Logged (Flipped) only when it stores more than `open`, what it held open before the move.
    function _restMoved(MarketWord c, IBroker brk, uint256 word, uint256 other, uint256 probesPair, uint256 open)
        internal
        returns (uint256 pos, uint256 stored)
    {
        uint256 orderId;
        (orderId, stored) = brk.place(MarketKey.keyOf(c), _placeNear(c, word, other, probesPair & 0xff));
        pos = uint32(orderId);
        uint32 pairId = uint32(probesPair >> 8);
        _bind(c, pos, pairId);
        if (stored > open) {
            emit Flipped(
                msg.sender,
                pairId,
                _legWord(c, (word >> OloParams.PLACE_TICK) & MASK_26, word & 1 != 0, stored, pos, probesPair >> 40)
            );
        }
    }

    /// @dev The flip: each leg's fills (the eligible ones, `minEligible` while a leg is open) claimed and added to the
    /// other leg, a bid's base into the ask, then an ask's quote proceeds into the bid. A leg that is touched has all its
    /// fills paid (a modify pays them): so a leg modified to take the other's fills has its own fills flipped too. A
    /// fill too small to rest on the other side (the market's minQuote) is no flip: it waits while its leg is open, and
    /// with nothing open it is claimed into the account, so a flip never reverts on a size.
    function _flipPair(MarketWord c, uint32 pairId, uint256 a, uint256 probes, uint256 minEligible)
        internal
        returns (uint256 rest, uint256 stored)
    {
        uint256 lane = _lane(c, pairId);
        if (lane & LIVE == 0) return (0, 0);
        IBroker brk = IBroker(address(uint160(a)));
        Leg memory bid = _leg(c, lane, true, address(brk), pairId);
        Leg memory ask = _leg(c, lane, false, address(brk), pairId);
        bool bidGo = bid.filled != 0 && (bid.open == 0 || bid.filled >= minEligible);
        bool askGo = ask.filled != 0 && (ask.open == 0 || ask.filled >= minEligible);
        // a leg about to be modified pays all its fills: flip them rather than leave them in the account
        if (askGo && bid.filled != 0) bidGo = true;
        if (bidGo && ask.live && ask.filled != 0) askGo = true;
        if (!bidGo && !askGo) return (0, 0);
        MarketWord k = MarketKey.keyOf(c);
        uint256 tag = c.tagCarried();
        uint256 moved = lane;
        bool askPaid;
        if (bidGo) {
            // the bid's base, all of it, into the ask
            uint256 amount = _cap(ask.open + bid.filled);
            // the ask takes it only where the book would rest it: worth the market's minimum (a modify or a place of
            // less reverts, so the whole flip would), and, where it rests, only when its stored amount grows (a fill
            // below the ask's unit, 10^q, adds nothing)
            bool fits = _restable(c, ask.tick, amount);
            bool grows = fits && (!ask.live || _storedOf(amount) > ask.open);
            if (ask.live && fits && (grows || ask.filled != 0)) {
                // the modify pays the ask's own fills too (askGo, below, flips them); kept at its size when the bid's
                // base adds no unit (what it adds stays in the account): then no leg grew, and none is logged
                uint256 s = brk.claimToAmendRest(
                    k, tag | bid.pos, _modifyWord(ask.pos, ask.tick, grows ? amount : ask.open, tag)
                );
                askPaid = true;
                if (grows) {
                    (rest, stored) = (REST_KNOWN | ask.pos, s);
                    emit Flipped(msg.sender, pairId, _legWord(c, ask.tick, false, stored, ask.pos, c.version()));
                }
                bid.live = bid.open != 0;
            } else if (!ask.live && grows) {
                uint256 orderId;
                (orderId, stored) = brk.claimToPlace(
                    k,
                    tag | bid.pos,
                    _placeAt(OloParams.placeWord(false, ask.tick, amount, ask.pos, 0), ask.busy, bid.pos, probes)
                );
                ask.pos = uint32(orderId);
                _bind(c, ask.pos, pairId);
                moved = (moved & ~(MASK_32 << ASK_POS)) | (ask.pos << ASK_POS);
                rest = REST_KNOWN | ask.pos;
                emit Flipped(msg.sender, pairId, _legWord(c, ask.tick, false, stored, ask.pos, c.version()));
                bid.live = bid.open != 0;
            } else if (bid.open == 0) {
                // a filled bid too small to rest as an ask, or to add a unit to it, or that would leave the ask below the
                // market's minimum: its base to the account
                brk.claim(k, tag | bid.pos, Settlement.Internal);
                bid.live = false;
            }
            // else: an open bid's fill too small to rest as an ask, or to add to it, waits for more
        }
        if (askGo) {
            // the ask's quote proceeds, all of them, into the bid: the largest bid they escrow at its tick, over what the
            // bid's open part escrows (a modify refunds that rounded down and escrows the new amount rounded up)
            uint256 quote = PriceGrid.quoteDown(ask.filled, ask.tick);
            uint256 open = bid.live ? bid.open : 0;
            uint256 amount = _bidAmount(PriceGrid.quoteDown(open, bid.tick) + quote, bid.tick);
            // likewise the bid only where the book would rest it, and only when its stored amount grows
            bool grows = _storedOf(amount) > open && _restable(c, bid.tick, amount);
            if (bid.live && grows) {
                uint256 modifyParams = _modifyWord(bid.pos, bid.tick, amount, tag);
                stored = askPaid ? brk.amend(k, modifyParams) : brk.claimToAmendRest(k, tag | ask.pos, modifyParams);
            } else if (!bid.live && grows) {
                uint256 placeParams =
                    _placeAt(OloParams.placeWord(true, bid.tick, amount, bid.pos, 0), bid.busy, ask.pos, probes);
                uint256 orderId;
                (orderId, stored) =
                    askPaid ? brk.place(k, placeParams) : brk.claimToPlace(k, tag | ask.pos, placeParams);
                bid.pos = uint32(orderId);
                _bind(c, bid.pos, pairId);
                moved = (moved & ~MASK_32) | bid.pos;
            } else {
                // proceeds too small to rest a unit more, or a bid they would leave below the market's minimum: claimed
                // into the account once the ask has nothing open (an open ask's fill waits for more)
                if (!askPaid && ask.open == 0) brk.claim(k, tag | ask.pos, Settlement.Internal);
                if (moved != lane) _setPair(c, pairId, moved);
                return (rest, stored);
            }
            rest = REST_KNOWN | REST_BID | bid.pos;
            emit Flipped(msg.sender, pairId, _legWord(c, bid.tick, true, stored, bid.pos, c.version()));
        }
        if (moved != lane) _setPair(c, pairId, moved);
    }

    /// @dev Whether `amount` base wei, as an order stores it, rests at `tick` in the market of `c` (the book's
    /// `_worthMin`: not zero, and worth at least the market's minQuote there).
    function _restable(MarketWord c, uint256 tick, uint256 amount) internal pure returns (bool) {
        (uint256 q, uint256 units) = OloMath.toUnits(amount);
        if (units == 0) return false;
        uint256 minQuote = c.minQuote();
        if (minQuote == 0) return true;
        unchecked {
            // the book's bounds: stored below 2^114, the mantissa below 2^20, 10^(d - 43) at most 10^31, minQuote below
            // 2^96, 10^43 below 2^143
            uint256 decade = tick / PriceGrid.PER_DECADE;
            uint256 v = units * OloMath.pow10(q) * (PriceGrid.MANTISSA_BASE + tick % PriceGrid.PER_DECADE);
            if (decade >= PriceGrid.EXP_OFFSET) return v * OloMath.pow10(decade - PriceGrid.EXP_OFFSET) >= minQuote;
            return v >= minQuote * OloMath.pow10(PriceGrid.EXP_OFFSET - decade);
        }
    }

    /// @dev `amount` as an order stores it: toUnits' units x 10^q.
    function _storedOf(uint256 amount) internal pure returns (uint256) {
        (uint256 q, uint256 units) = OloMath.toUnits(amount);
        unchecked {
            // units below 2^30, q at most 25
            return units * OloMath.pow10(q);
        }
    }

    function _modifyWord(uint256 pos, uint256 tick, uint256 amount, uint256 tag) internal pure returns (uint256) {
        return pos | (tick << OloParams.MODIFY_TICK) | (amount << OloParams.MODIFY_AMOUNT) | tag;
    }

    /// @dev An amount within the 112 bits of every amount field (what is past it stays in the account).
    function _cap(uint256 amount) internal pure returns (uint256) {
        return amount > MASK_112 ? MASK_112 : amount;
    }

    /// @dev The largest base amount a bid at `tick` escrows (quoteUp) within `quote` quote wei, below 2^112: quoteUp
    /// of n is at most `quote` exactly when n x mantissa is at most quote x 10^(43 - d) (d the tick's decade below 43),
    /// or n x mantissa x 10^(d - 43) at most quote. A stored amount (toUnits) is at most the amount, so its escrow too.
    function _bidAmount(uint256 quote, uint256 tick) internal pure returns (uint256 amount) {
        if (quote == 0) return 0;
        unchecked {
            // tick at most MAX_TICK: d at most 73, the mantissa below 2^20, 10^(d - 43) at most 10^30
            uint256 decade = tick / PriceGrid.PER_DECADE;
            uint256 mantissa = PriceGrid.MANTISSA_BASE + tick % PriceGrid.PER_DECADE;
            if (decade >= PriceGrid.EXP_OFFSET) {
                amount = quote / (mantissa * OloMath.pow10(decade - PriceGrid.EXP_OFFSET));
            } else {
                // a maker tick's decade is at least 4: the scale at most 10^39 (below 2^130); past 2^120 of quote the
                // amount is past 2^112 anyway
                uint256 scale = OloMath.pow10(PriceGrid.EXP_OFFSET - decade);
                amount = quote > type(uint256).max / scale ? MASK_112 : quote * scale / mantissa;
            }
        }
        amount = _cap(amount);
    }

    // ---------------------------------------------------------------------------------------------------- storage

    /// @dev The leg of `lane` on the bid side (`isBid`) as the book holds it at the leg's position in `c`'s version.
    function _leg(MarketWord c, uint256 lane, bool isBid, address brk, uint32 pairId)
        internal
        view
        returns (Leg memory leg)
    {
        leg.pos = isBid ? uint32(lane) : uint32(lane >> ASK_POS);
        leg.tick = (lane >> (isBid ? BID_TICK : ASK_TICK)) & MASK_26;
        (uint256 tick, uint256 open, uint256 filled, bool bid, address maker) =
            IOloBook(book).orderOf(c, uint32(leg.pos));
        // the clone's order at the position is the leg only on the leg's side, at its tick, and landed there for this
        // pair: anything else there (someone's, or the clone's order of another pair or of none) leaves the leg empty
        if (
            maker == brk && bid == isBid && tick == leg.tick && (open | filled) != 0
                && _boundTo(c, leg.pos) == uint256(pairId) + 1
        ) {
            leg.live = true;
            leg.open = open;
            leg.filled = filled;
        } else {
            leg.busy = (open | filled) != 0;
        }
    }

    /// @dev Keyed by the version's exact word XOR `pairId >> 1` (below 2^31, bits 0-30: the base token id's), as the
    /// bindings by C XOR `pos >> 3`. Two versions' words of one market differ only in the tag (bits 174-223), so their
    /// keys never meet; a word that differs from a version's C below bit 31 would read another pair's lane, so a word a
    /// caller supplies is checked first: a version of its market, its key the market's (`_versionOf`), or flip's and the
    /// owner's entries' current C (`_checkCurrent`). Only those words ever key a write.
    function _pairKey(MarketWord c, uint32 pairId) internal pure returns (uint256) {
        return MarketWord.unwrap(c) ^ (pairId >> 1);
    }

    /// @dev pairId + 1 of the pair whose leg last landed in `pos` of `c`'s version, or 0.
    function _boundTo(MarketWord c, uint256 pos) internal view returns (uint256) {
        return (_legPairs[MarketWord.unwrap(c) ^ (pos >> 3)] >> ((pos & 7) << 5)) & MASK_32;
    }

    /// @dev Records that a leg of `pairId` landed in `pos` of `c`'s version (written only when it changes).
    function _bind(MarketWord c, uint256 pos, uint256 pairId) internal {
        uint256 key = MarketWord.unwrap(c) ^ (pos >> 3);
        uint256 shift = (pos & 7) << 5;
        uint256 w = _legPairs[key];
        uint256 v = (pairId + 1) << shift;
        if (w & (MASK_32 << shift) != v) _legPairs[key] = (w & ~(MASK_32 << shift)) | v;
    }

    /// @dev A leg's place word (`word`, a place word with no probes): at its position, or with `probes` past it, but never
    /// in `other`, the pair's other leg's position (both legs in one position would flip in place, the position's side
    /// changing under an owner's direct amend). When `other` is within the probes (1 .. probes past the position): a free
    /// position takes the leg (the window stops short of `other`); a busy one starts the probes past `other`, as many
    /// positions as asked past its own (`other` + 1 .. `other` + probes), so freezing the leg takes as many squats as
    /// with `other` out of reach, whatever the gap (the positions between are skipped: one place tries one range). The
    /// book tries pos .. pos + probes, wrapping at 2^32 (the window never wraps onto `other` or the position: probes at
    /// most 15).
    function _placeAt(uint256 word, bool busy, uint256 other, uint256 probes) internal pure returns (uint256) {
        unchecked {
            uint256 pos = (word >> OloParams.PLACE_POS) & MASK_32;
            uint256 gap = (other - pos) & MASK_32;
            // `other` 1 .. probes past the position (a gap of 0 wraps past any probes)
            if (gap - 1 < probes) {
                if (busy) {
                    word = (word & ~(MASK_32 << OloParams.PLACE_POS)) | (((other + 1) & MASK_32) << OloParams.PLACE_POS);
                    probes -= 1;
                } else {
                    probes = gap - 1;
                }
            }
            return word | ((probes << OloParams.PROBE_SHIFT) << OloParams.PLACE_FLAGS);
        }
    }

    /// @dev `_placeAt` where the strategy has not read the leg's position: it reads it only when that matters (the
    /// other leg's position within the probes asked).
    function _placeNear(MarketWord c, uint256 word, uint256 other, uint256 probes) internal view returns (uint256) {
        bool busy;
        unchecked {
            uint256 pos = (word >> OloParams.PLACE_POS) & MASK_32;
            if (probes != 0 && ((other - pos) & MASK_32) - 1 < probes) {
                (, uint256 open, uint256 filled,,) = IOloBook(book).orderOf(c, uint32(pos));
                busy = (open | filled) != 0;
            }
        }
        return _placeAt(word, busy, other, probes);
    }

    function _lane(MarketWord c, uint32 pairId) internal view returns (uint256) {
        return (_pairs[_pairKey(c, pairId)] >> ((pairId & 1) << 7)) & LANE_MASK;
    }

    function _storeLane(MarketWord c, uint32 pairId, uint256 lane) internal {
        uint256 key = _pairKey(c, pairId);
        uint256 shift = (pairId & 1) << 7;
        _pairs[key] = (_pairs[key] & ~(LANE_MASK << shift)) | (lane << shift);
    }

    function _setPair(MarketWord c, uint32 pairId, uint256 lane) internal {
        _storeLane(c, pairId, lane);
        emit PairSet(pairId, _eventWord(c, lane));
    }

    function _laneOf(uint256 bidPos, uint256 askPos, uint256 bidTick, uint256 askTick) internal pure returns (uint256) {
        return bidPos | (askPos << ASK_POS) | (bidTick << BID_TICK) | (askTick << ASK_TICK) | LIVE;
    }

    function _eventWord(MarketWord c, uint256 lane) internal pure returns (uint256) {
        return (lane & ~LIVE) | (uint256(c.marketId()) << EV_MARKET) | (uint256(c.version()) << EV_VERSION);
    }

    /// @dev A Flipped word: the leg (in `c`'s version) and `from`, the version its fills were in.
    function _legWord(MarketWord c, uint256 tick, bool isBid, uint256 stored, uint256 pos, uint256 from)
        internal
        pure
        returns (uint256)
    {
        return tick | (isBid ? 1 << 26 : 0) | (stored << 27) | (pos << 144) | (uint256(c.marketId()) << EV_MARKET)
            | (uint256(c.version()) << EV_VERSION) | (from << EV_FROM);
    }

    /// @dev `c` must be a version of its market, any version's word: its key the market's current C's (every bit but
    /// the tag, MarketKey.current), its version not 0. Returns the market's current C. A word that differs from a
    /// version's C outside the tag is UnknownMarket: the keys are C XOR an index (`_pairKey`).
    function _versionOf(MarketWord c) internal view returns (MarketWord cur) {
        cur = MarketKey.current(book, MarketKey.keyOf(c));
        if (!cur.isSet() || c.version() == 0) revert UnknownMarket();
    }

    /// @dev `c` must be the market's current C, the book's own test: an older version's orders rest no new order, and a
    /// pair's positions are its version's.
    function _checkCurrent(MarketWord c) internal view {
        MarketWord cur = IOloBook(book).configOf(c.marketId());
        if (MarketWord.unwrap(cur) != MarketWord.unwrap(c) || !cur.isSet()) revert UnknownMarket();
    }
}
