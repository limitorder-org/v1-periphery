// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IOloBook} from "olobook/src/interfaces/IOloBook.sol";
import {C_KEY_MASK, MarketLib, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;

/// @title MarketKey
/// @notice A market's key K: a config word C with its tag bits (the version, the fee, the share) cleared, the same for
/// every version of the market. A word is a listed market's K only when it is exactly its current C's key, the book's
/// own test (`_current`): a full C, a stale key or an id never listed is no market's K.
library MarketKey {
    /// @return The key K of the market `c` is a version of
    function keyOf(MarketWord c) internal pure returns (MarketWord) {
        return MarketWord.wrap(MarketWord.unwrap(c) & C_KEY_MASK);
    }

    /// @return cur The market's current C when `k` is its key; the zero word (not `isSet`) otherwise
    function current(address book, MarketWord k) internal view returns (MarketWord cur) {
        cur = IOloBook(book).configOf(k.marketId());
        if (!cur.isSet() || MarketWord.unwrap(keyOf(cur)) != MarketWord.unwrap(k)) return MarketWord.wrap(0);
    }
}
