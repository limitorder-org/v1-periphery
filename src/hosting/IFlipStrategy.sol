// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IBrokerModule} from "../broker/IBrokerModule.sol";
import {Settlement} from "../broker/IBroker.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";

/// @notice The owner's rules over every pair the strategy hosts. Whoever flips cannot set these.
struct FlipPolicy {
    /// @dev False stops every flip (FlipDisabled). The owner's own entries (`hostPairs`, `amendPair`, `cancelPairs`) run
    /// either way.
    bool enabled;
    /// @dev The least unclaimed fill, base wei, a leg flips at while it is still open: below it there is nothing to flip
    /// yet, so no one can split a leg's inventory into fills that each round against the owner. A fully filled leg
    /// fills no further, so it flips whatever its fill. Zero: any fill.
    uint112 minEligibleFilled;
}

/// @notice One flip pair: a bid leg and an ask leg of one version of one market, each the other's flip-to order. The
/// bid buys below the ask (`bidTick < askTick`); what one leg's fills pay goes into the other.
struct FlipPair {
    /// @dev Where the bid leg rests (or would rest: a leg with nothing in it is still the pair's)
    uint32 bidPos;
    /// @dev Where the ask leg rests
    uint32 askPos;
    /// @dev The bid leg's tick, a maker tick of the market
    uint32 bidTick;
    /// @dev The ask leg's tick, above the bid's
    uint32 askTick;
}

/// @title IFlipStrategy
/// @notice A Broker delegate that hosts its clone's flip pairs (Flip to Make): two orders linked as one entity, a bid
/// and an ask, each the other's flip-to order. When a leg fills, anyone may flip the pair (`flip`), typically a taker
/// that wants the other leg and flips it in the transaction of its take (OloRouter's FLIPS hops, the pair's id where a
/// position was), paying the flip's gas. A flip compounds: a filled bid's base goes, all of it, into the ask leg, and a
/// filled ask's quote proceeds, all of them, into the bid leg (the largest bid they escrow at the bid's tick). It adds
/// to the other leg where it rests (the book's `modify`) and rests it again where it does not (a leg the owner
/// cancelled through the clone is re-created), at the pair's position or past it (`probes`, when someone took it), never
/// in the pair's other leg's position. A leg is the clone's order at the leg's position, on its side, at its tick, that
/// the strategy rested there for this pair (`legPairOf`): two pairs never share an order.
/// A pair hosted before a fee or share change (an older version's: its orders fill, cancel and claim, but rest no new
/// order) moves into the market's current version when it flips: both legs settled in their version and rested again,
/// the flip's fills added, in the current one (`flip` names the pair's version by its tag).
/// A flip runs on the clone's book account alone: its claims settle into it and its rests are escrowed from it,
/// never pulled from the owner's wallet. The maker's part of the fee stays in the account, free, as anything a
/// rounding leaves.
/// The owner hosts pairs in bulk (`hostPairs`), moves or resizes a pair's legs (`amendPair`), moves a pair's empty legs
/// to other positions (`relocatePair`) and cancels pairs, both legs together (`cancelPairs`); so may any delegate of the
/// clone, each within its own seat there (an operator: the Broker's seat is the one ledger, this strategy keeps none).
/// Made per clone by a FlipStrategyFactory (an IBrokerModuleFactory), at most one per clone. Its owner is its Broker clone's owner, fixed in its code at its creation (IClone): no transfer.
interface IFlipStrategy is IBrokerModule {
    error WrongBook();
    error FlipDisabled();
    error BadProbes();
    /// `c` is not the market's current C (an older version's, a key, no market's): hosting, amending and flipping act
    /// in the current version only (a flip names an older version's pair by its tag); cancelling takes any version's C.
    error UnknownMarket();
    /// A pair whose bid tick is not below its ask tick, a tick that is not a maker tick of the market, both legs at
    /// one position, or a pair hosted with nothing in either leg.
    error BadPair();
    /// A `hostPairs` stream whose length is not a whole number of 44-byte pairs, or no pair at all.
    error BadPairs();
    /// No pair of that id in that version of that market (never hosted, cancelled, or moved into a later version).
    error NoPair();
    /// More pairs than the ids below 2^32 - 1.
    error TooManyPairs();
    /// A pair entry from neither the owner nor an operator: a delegate of the clone whose seat there is seated and
    /// unexpired, grants the actions the entry needs and covers the market, while the clone is not paused and this
    /// strategy's own seat there is seated and unexpired (an entry that reaches no call of the clone is held to them
    /// too).
    error NotOperator();

    event Initialized(address indexed owner, address indexed broker);
    event PolicySet(FlipPolicy policy);
    /// @notice A pair hosted, or its legs moved (`amendPair`, `relocatePair`, a flip that rested a leg past a busy
    /// position, or a flip that moved an older version's pair into the current one: the version in the word is the
    /// pair's from then on). One
    /// data word: bidPos 0-31 | askPos 32-63 | bidTick 64-89 | askTick 90-115 | the market's id 176-207 | its version
    /// 208-223.
    event PairSet(uint32 indexed pairId, uint256 pair);
    /// @notice A pair cancelled, both legs; the word as `PairSet`'s, the pair as it was, in the version it was cancelled
    /// in.
    event PairCancelled(uint32 indexed pairId, uint256 pair);
    /// @notice One leg of a pair grown by a flip: the other leg's fills claimed and added to it (its stored amount larger
    /// than before; a leg modified only to pay its own fills is not logged). A flip of a pair whose legs both filled logs
    /// two. One data word: the leg's tick 0-25 | a bid 26 | the base wei it holds once stored
    /// 27-138 | its position 144-175 | the market's id 176-207 | its version 208-223 (the market's current one) | the
    /// version the fills were in 224-239 (the same, or an older one the pair moved from)
    /// @param caller Who flipped (a taker's router, a taker, the owner's `amendPair`, anyone)
    event Flipped(address indexed caller, uint32 indexed pairId, uint256 leg);

    /// @notice The owner's current policy (all zero, so disabled, until one is set).
    function policy() external view returns (FlipPolicy memory);

    /// @notice The Broker clone this strategy flips for, set once at initialization.
    function broker() external view returns (address);

    /// @notice The id the next hosted pair takes. Ids run from 0, one strategy's across every market and version.
    function nextPairId() external view returns (uint32);

    /// @notice The pair `pairId` in the version `c` names, and whether it is live (hosted and not cancelled).
    /// @param c A version's C, any version's
    function pairOf(MarketWord c, uint32 pairId) external view returns (FlipPair memory pair, bool live);

    /// @notice The pair whose leg the strategy last rested in position `pos` of the version `c` names (hosting, amending,
    /// a flip, a move), if any. The clone's order there is that pair's leg only while it is on the leg's side at the
    /// leg's tick, and the pair's word names the position.
    /// @param c A version's exact C
    function legPairOf(MarketWord c, uint32 pos) external view returns (bool bound, uint32 pairId);

    /// @notice Factory-only, once. `configurePolicy` writes `policy` (else the strategy starts disabled).
    function initialize(address owner_, address broker_, bool configurePolicy, FlipPolicy calldata policy) external;

    /// @notice Owner only. Replaces the policy.
    function setPolicy(FlipPolicy calldata policy) external;

    /// @notice The owner, or an operator whose seat grants PLACE (NotOperator): hosts pairs in the market's current
    /// version, each placed from the clone (its book account first; with AUTO, what it lacks from the owner's wallet,
    /// bounded by the owner's allowance to the clone, an operator's as the owner's) and linked. Each pair is 44 bytes,
    /// packed: bidPos u32 | bidTick u32 | bidAmount
    /// u112 | askPos u32 | askTick u32 | askAmount u112, amounts in base wei (a bid escrows its quote at its tick). A leg
    /// of amount 0 is not placed: the pair's other leg flips into it. A leg that lands past its position (its probes)
    /// is linked where it landed, never in the other leg's position. Ids are given in order from `nextPairId()`. Three
    /// pairs or more with no probes and AUTO or no flag run as one Stream operation of the clone's bulk (the book's
    /// multicall: one pull a token; at most 64 legs a stream): the book logs their legs in one Ops event rather than a
    /// Placed each, and the PairSet events follow it. Otherwise each leg is its own place, logged by its Placed before
    /// its pair's PairSet.
    /// @param c The market's current C
    /// @param flags The legs' place flags byte: AUTO (0x04) or 0, and probes in bits 4-7
    /// @return first The first pair's id
    function hostPairs(MarketWord c, bytes calldata pairs, uint8 flags) external returns (uint32 first);

    /// @notice The owner, or an operator whose seat grants PLACE, MODIFY, CANCEL and CLAIM:
    /// flips the pair's pending fills (whatever `minEligibleFilled`), then sets each leg to the tick and amount given. A leg that rests is modified (its amount 0: kept as it is, at the new tick); a leg that does
    /// not rests the amount given, or with 0 stays empty at the new tick.
    /// @param flags AUTO (0x04) or 0, and the probes of a leg rested again (bits 4-7)
    function amendPair(
        MarketWord c,
        uint32 pairId,
        uint256 bidTick,
        uint256 bidAmount,
        uint256 askTick,
        uint256 askAmount,
        uint8 flags
    ) external;

    /// @notice The owner, or an operator whose seat grants CANCEL: cancels each pair, both legs together (what rests and
    /// what filled, as the clone's `cancel` settles them, to `settlement`: OwnerWallet pays the owner, whoever calls), and
    /// ends it: no flip re-creates it. A pair not live in `c`'s version that a flip
    /// has moved into the market's current version is cancelled there; an id live in neither is skipped. Three pairs or
    /// more under Settlement.Internal run as one Stream operation of the clone's bulk (at most 64 legs a stream): the
    /// book logs their legs' cancels in one Ops event rather than a Cancelled each (a cancel's fills settled in it), and
    /// the PairCancelled events follow it. Otherwise, OwnerWallet always, each leg is its own cancel.
    /// @param c The pairs' version's exact C, any version's
    /// @return cancelled How many pairs it cancelled (a client compares it with the ids it sent)
    function cancelPairs(MarketWord c, uint32[] calldata pairIds, Settlement settlement)
        external
        returns (uint256 cancelled);

    /// @notice The owner, or an operator whose seat grants PLACE, MODIFY, CANCEL and CLAIM, for a pair whose positions
    /// others hold past its probes (`SlotBusy`). A pair of the current
    /// version: its empty legs take the new positions (a leg that rests or filled keeps its own; BadPair when both would
    /// share one), then its pending fills flip, whatever `minEligibleFilled`, in the same call, so nothing takes the new
    /// positions between. A pair of an older version moves into the current one now, fills or not (as a flip naming its
    /// tag would), both legs resting at the new positions. The return is `flip`'s.
    /// @param c The pair's version's exact C
    /// @param probes How many positions past a busy one a leg may rest (at most 15)
    function relocatePair(MarketWord c, uint32 pairId, uint32 bidPos, uint32 askPos, uint8 probes)
        external
        returns (uint256 rest, uint256 stored);

    /// @notice Flips the pair `order` names: claims a filled leg's fills into the clone's book account and adds them to
    /// the other leg, compounding (a bid's base into the ask; an ask's quote proceeds into the bid, as the largest bid
    /// they escrow at its tick), modifying that leg where it rests and resting it at its position, or one of the next
    /// `probes`, where it does not (never in the other leg's position: from a busy position with the other leg's within
    /// the probes, they start past the other leg's).
    /// A pair of an older version (hosted before a fee or share change) moves into `c`'s:
    /// both legs are cancelled in their version into the clone's book account and rest again in `c`'s at their
    /// positions and ticks (or past a busy position), the ask with its open base and the bid's fills, the bid as the
    /// largest its open part's escrow and the ask's proceeds buy; a leg too small to rest stays empty, its funds in the
    /// account. Anyone's call. A pair with nothing to flip (no pair, no fill, a fill below `minEligibleFilled` of a leg
    /// still open) changes nothing and returns 0, in whatever version it rests. Reverts (the policy's, and the clone's
    /// and the book's: paused, a seat expired or not allowed, the account short, a size the market refuses, every probe
    /// busy) leave the pair as it was. The selector and the return are OloRouter's FLIPS hop's (a hop's flip names the
    /// pair's id and version where an order's were).
    /// @param c The market's current C: where the flip's legs rest, whose positions a caller's list names. Any other word
    /// is UnknownMarket: an older version's C (a fee or share change since, so a caller's take list of that version and
    /// the flip never part), a key, a word no market's
    /// @param order The pair's id (bits 0-31) | its version's tag (bits 206-255: its C's bits 174-223), 0 for `c`'s own.
    /// Bits 32-205 are not read. A tag no version of the market has names no pair: nothing to flip
    /// @param restPos Not read: the FLIPS hop's field, kept for its layout
    /// @param probes How many positions past a busy leg position the book may try (at most 15)
    /// @return rest REST_KNOWN (bit 32) | REST_BID (bit 33) when the leg is a bid | the position of the leg the flip
    /// grew (the bid when both grew), or 0 when nothing flipped; for a move, the leg the other's fills went into, where
    /// it rests now, grown or not (Flipped logs only a leg grown)
    /// @return stored The base wei that leg holds once stored; 0 when nothing flipped
    function flip(MarketWord c, uint256 order, uint32 restPos, uint8 probes)
        external
        returns (uint256 rest, uint256 stored);
}
