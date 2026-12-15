// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {AMOUNT_FIELD} from "olobook/src/OloTypes.sol";

/// @title OloParams
/// @notice The packed params word of each book entry (the core's IOloBook; OLO_INDEXING 3), named once for the
/// periphery. The core keeps these offsets as internal constants of its own contracts (OloBook, OloBookOrders,
/// OloBookTakes, OloBookBatches); the names here are the core's. Bits 206-255 of a word that names a version carry its
/// tag (`MarketLib.withTag`, `TAG_CARRIED`). Every field is named, including the ones no periphery contract reads yet:
/// this is the layout in one place.
library OloParams {
    // ---- place(k, p): isBid 0 | tick 1-26 | amount 27-138 (base wei) | pos 139-170 | flags 171-178

    uint256 internal constant PLACE_TICK = 1;
    uint256 internal constant PLACE_AMOUNT = 27;
    uint256 internal constant PLACE_POS = 139;
    uint256 internal constant PLACE_FLAGS = 171;
    /// Flag bits 4-7: how many further positions the place may probe, at most MAX_PROBES.
    uint256 internal constant PROBE_SHIFT = 4;
    uint256 internal constant MAX_PROBES = 0x0f;
    /// Flag bit 0 means nothing to a place (the book's BadFlags); bits 1-3 are SettleFlags (WALLET, AUTO, CALLBACK).
    uint256 internal constant PLACE_UNUSED_FLAGS = 0x0f & ~uint256(SettleFlags.MASK);

    // ---- cancel(k, p), claim(k, p): pos 0-31 | flags 32-39 | tag

    uint256 internal constant ORDER_FLAGS = 32;

    // ---- modify(k, p): pos 0-31 | newTick 32-57 | newAmount 58-169 | flags 170-177 | tag

    uint256 internal constant MODIFY_TICK = 32;
    uint256 internal constant MODIFY_AMOUNT = 58;
    uint256 internal constant MODIFY_FLAGS = 170;

    // ---- take(k, list, p): buyBase 0 | amount 1-112 | mode 113-120 | maxLeft 121-197 | tag
    // ---- takeThenRest(k, list, p): buyBase 0 | amount 1-112 | mode 113-120 | limitTick 121-146 | pos 147-178 | tag

    uint256 internal constant TAKE_AMOUNT = 1;
    uint256 internal constant TAKE_MODE = 113;
    uint256 internal constant REST_TICK = 121;
    uint256 internal constant REST_POS = 147;
    /// Mode bits: settle through the caller's wallet; the amount is quote wei; with WALLET, the book asks the caller
    /// for the input (`oloPayCallback`: the core's SettleFlags.CALLBACK, a literal here so that a constant built from
    /// it folds); the rest's probes (takeThenRest); fill-or-kill against maxLeft (take).
    uint256 internal constant TAKE_WALLET = 0x01;
    uint256 internal constant TAKE_QUOTE = 0x02;
    uint256 internal constant TAKE_CALLBACK = 0x08;
    uint256 internal constant TAKE_PROBES = 0x70;
    uint256 internal constant TAKE_FOK = 0x80;
    /// A take's bits 198-205: past maxLeft (121-197), before the tag (206). The book's `take` does not read them.
    uint256 internal constant TAKE_RESERVED = 0xff << 198;
    /// Every amount field is 112 bits wide: an amount is below AMOUNT_LIMIT. `amount >= AMOUNT_LIMIT` compiles shorter
    /// and runs cheaper than `amount > AMOUNT_FIELD`.
    uint256 internal constant AMOUNT_LIMIT = AMOUNT_FIELD + 1;

    // ---- manageBatchSubs(k, p, amountWords): kind 0-3 | slot 4-19 | flags 20-27 | mask 28-31 | four ticks of 26
    // bits from 32 | sides 136-139 (1 a bid) | tag; the four amounts in amountWords, two a word of 112 bits each

    uint256 internal constant BP_KIND_MASK = 0xf;
    uint256 internal constant BP_SLOT = 4;
    uint256 internal constant BP_FLAGS = 20;
    uint256 internal constant BP_MASK = 28;
    uint256 internal constant BP_TICKS = 32;
    uint256 internal constant BP_TICK_BITS = 26;
    uint256 internal constant BP_SIDES = 136;
    uint256 internal constant BP_AMOUNT_BITS = 112;
    uint256 internal constant BATCH_POST = 0;
    uint256 internal constant BATCH_REPLACE = 1;
    uint256 internal constant BATCH_MODIFY = 2;
    uint256 internal constant BATCH_CANCEL = 3;
    uint256 internal constant BATCH_CLAIM = 4;

    /// @return A place's params word: an order of `amount` base wei on the bid side when `isBid`, at `tick`, landing at
    /// `pos` or one of the next `probes` positions
    function placeWord(bool isBid, uint256 tick, uint256 amount, uint256 pos, uint256 probes)
        internal
        pure
        returns (uint256)
    {
        return (isBid ? 1 : 0) | (tick << PLACE_TICK) | (amount << PLACE_AMOUNT) | (pos << PLACE_POS)
            | ((probes << PROBE_SHIFT) << PLACE_FLAGS);
    }

    /// @return The amount field of a take's or a takeThenRest's params (base wei, or quote wei in quote mode)
    function takeAmount(uint256 p) internal pure returns (uint256) {
        return (p >> TAKE_AMOUNT) & AMOUNT_FIELD;
    }

    /// @return The mode byte of a take's or a takeThenRest's params
    function takeMode(uint256 p) internal pure returns (uint256) {
        return (p >> TAKE_MODE) & 0xff;
    }
}
