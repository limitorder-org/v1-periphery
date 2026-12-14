// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {IBroker} from "./IBroker.sol";
import {FixedOwnerClone} from "../base/FixedOwnerClone.sol";
import {MarketLib} from "olobook/src/types/Market.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";

using MarketLib for MarketWord;

/// @title BrokerDelegates
/// @notice Who may act for a Broker clone's owner: the delegates' seats, their scopes, and the check each operation
/// runs (`_authorize`).
///
/// Seats. At most ten delegates, never the owner, each until the expiry the owner gives. Each seating is a new
/// generation of that address: what was written for an older generation (a market allowlist, a signature) never
/// applies to a later one, and only the seated generation acts.
///
/// Scopes. A delegate runs the actions its seat grants (ACT_*), on every market or on those the owner allowed for its
/// generation, until its expiry, and not while the owner has paused delegates. A bulk, the caller's or a relayed one,
/// is its operations, each checked as the same single call: it needs no action bit of its own. A seat starts at the
/// scope its seating gives; one seated without `allMarkets` runs nothing until a market is allowed, so an owner who
/// configures it over several transactions never leaves it wider than meant.
///
/// Pulls. The owner's ERC-20 allowance to the clone is the one bound on what comes from the owner's wallet, shared by
/// the owner's own calls and every delegate's: the clone keeps no cap of its own, per delegate or in all. The owner
/// bounds a delegate's pulls by what it approves (0: the account alone), and gives a key that needs a budget of its own
/// a clone of its own.
abstract contract BrokerDelegates is IBroker, FixedOwnerClone {
    /// @dev The action bits, one per entry kind, and the most delegates seated at once. Constants with no getter: each
    /// getter's selector is one more comparison in the dispatcher for every call (OloRouter's rule); IBroker documents
    /// them.
    uint16 internal constant ACT_PLACE = 1;
    uint16 internal constant ACT_MODIFY = 2;
    uint16 internal constant ACT_CANCEL = 4;
    uint16 internal constant ACT_CLAIM = 8;
    uint16 internal constant ACT_TAKE = 16;
    uint16 internal constant ACT_TAKE_REST = 32;
    uint16 internal constant ACT_ALL = ACT_PLACE | ACT_MODIFY | ACT_CANCEL | ACT_CLAIM | ACT_TAKE | ACT_TAKE_REST;
    uint8 internal constant MAX_DELEGATES = 10;

    address public immutable book;

    /// @dev Declared first, so they share slot 0, which only the owner's calls read: a delegate's check reads its own
    /// seat, where the pause is copied (`Delegate.paused`), and the owner is not in storage (FixedOwnerClone). The
    /// owner's relay nonce is here too (BrokerSigned), as a delegate's is in its seat. All of the Broker's storage is
    /// this contract's.
    uint8 internal activeCount;
    bool public paused;
    uint64 internal _ownerNonce;

    struct Delegate {
        uint64 expiry;
        uint64 generation;
        uint16 actions;
        uint8 index;
        bool active;
        bool allMarkets;
        /// @dev The owner's pause, copied into every seat (`setPaused`, `_seat`): a delegate's check reads its own
        /// seat only, never slot 0.
        bool paused;
        /// @dev This address's relay nonce (BrokerSigned), in the word the relay reads for its generation anyway. Every
        /// write to a seat is field by field, so nothing else moves it: a renewal, a pause, a retirement or a new
        /// seating keeps it, and it only rises.
        uint64 nonce;
    }

    mapping(address => Delegate) internal _delegates;
    address[MAX_DELEGATES] internal _active;
    mapping(address => mapping(uint64 => mapping(uint32 => bool))) public marketAllowed;

    /// @dev The implementation itself is never an account: its `owner()` is address(1), and the 20 bytes of its own
    /// code where a clone keeps its owner are no one's (FixedOwnerClone).
    constructor(address book_) {
        if (book_.code.length == 0) revert BadAddress();
        book = book_;
    }

    /// @dev Pauses the delegates only: the owner's own calls run either way. `paused` is the record a new seat copies.
    function setPaused(bool next) external onlyOwner nonReentrant {
        paused = next;
        // into every seat: the check a delegate's call runs reads its seat, not this word
        uint256 n = activeCount;
        for (uint256 i; i < n; ++i) {
            _delegates[_active[i]].paused = next;
        }
        emit PausedSet(next);
    }

    // ------------------------------------------------------------ seats

    /// @dev The seat starts at the scope the owner gives, as `updateDelegate` writes it (`actions` 0 is `BadActions`
    /// here, not every action as in `DelegateInit`). With `allMarkets` false it runs nothing until `allowMarket` names a
    /// market: no transaction leaves it wider than meant.
    function addDelegate(address who, bool allMarkets, uint16 actions, uint64 expiry) external onlyOwner nonReentrant {
        _seat(who, expiry, allMarkets, actions, false);
    }

    /// @dev Factory initialization and `addDelegate` share this, and it logs the scope the seat starts with
    /// (`DelegateAdded`). `actions == 0` selects `ACT_ALL` when `zeroIsAll` (a `DelegateInit`) and is `BadActions`
    /// otherwise (`addDelegate`, as `updateDelegate`). Each caller passes `zeroIsAll` as a literal, so the compiler
    /// specializes this function for each and inlines both copies; with variables only it stays one shared function,
    /// which costs each seat the factory writes 244 gas more and a clone with no seat 6.
    function _seat(address who, uint64 expiry, bool allMarkets, uint16 actions, bool zeroIsAll) internal {
        if (who == address(0) || who == _owner() || who == address(this) || who == book || who == factory) {
            revert BadDelegate();
        }
        Delegate storage d = _delegates[who];
        if (d.active) revert AlreadyActive();
        if (activeCount == MAX_DELEGATES) revert DelegateCap();
        uint16 act = actions == 0 && zeroIsAll ? ACT_ALL : actions;
        if (act == 0 || act & ~ACT_ALL != 0) revert BadActions();
        if (expiry <= block.timestamp) revert BadExpiry();
        // a new generation: nothing written for an earlier one applies to it
        uint64 gen = d.generation + 1;
        d.expiry = expiry;
        d.generation = gen;
        d.actions = act;
        d.active = true;
        d.allMarkets = allMarkets;
        d.paused = paused;
        d.index = activeCount;
        _active[activeCount] = who;
        unchecked {
            // below MAX_DELEGATES: DelegateCap above
            activeCount += 1;
        }
        // the seat as it starts, in one word (IBroker's `DelegateAdded`)
        emit DelegateAdded(
            who, uint256(expiry) | uint256(gen) << 64 | uint256(act) << 128 | (allMarkets ? 1 << 144 : 0)
        );
    }

    function updateDelegate(address who, bool allMarkets, uint16 actions, uint64 expiry)
        external
        onlyOwner
        nonReentrant
    {
        Delegate storage d = _delegates[who];
        if (!d.active) revert NotActive();
        if (actions == 0 || actions & ~ACT_ALL != 0) revert BadActions();
        if (expiry <= block.timestamp) revert BadExpiry();
        d.allMarkets = allMarkets;
        d.actions = actions;
        d.expiry = expiry;
        emit DelegateUpdated(who, allMarkets, actions, expiry);
    }

    function allowMarket(address who, uint32 marketId, bool allowed) external onlyOwner nonReentrant {
        Delegate storage d = _delegates[who];
        if (!d.active) revert NotActive();
        if (d.allMarkets) revert AllMarketsOn();
        marketAllowed[who][d.generation][marketId] = allowed;
        emit MarketPermission(who, d.generation, marketId, allowed);
    }

    /// @dev The seat leaves the active list; its generation stays, so the next seating is a later one.
    function revokeDelegate(address who) external onlyOwner nonReentrant {
        Delegate storage d = _delegates[who];
        if (!d.active) revert NotActive();
        uint8 i = d.index;
        uint8 last = activeCount - 1;
        if (i != last) {
            address moved = _active[last];
            _active[i] = moved;
            _delegates[moved].index = i;
        }
        _active[last] = address(0);
        activeCount = last;
        d.active = false;
        d.index = 0;
        emit DelegateRetired(who, d.generation);
    }

    // ----------------------------------------------------------- checks

    /// @dev May `actor` run an operation of `action` on market `k`: the owner may do anything; a delegate only while
    /// seated, unpaused, unexpired and granted `action` (`_checkSeat`), on a market its allowlist names. The book checks the rest (the market key, the order's owner).
    function _authorize(address actor, uint16 action, MarketWord k) internal view {
        // the owner read once: each read is an EXTCODECOPY of the clone's code
        if (actor == _owner()) return;
        Delegate storage d = _checkSeat(actor, action);
        if (!d.allMarkets && !marketAllowed[actor][d.generation][k.marketId()]) revert MarketDenied();
    }

    /// @dev A delegate's seat: seated, unpaused, unexpired and granted every bit of `action`.
    function _checkSeat(address actor, uint16 action) internal view returns (Delegate storage d) {
        d = _delegates[actor];
        if (!d.active) revert NotAuthorized();
        if (d.paused) revert Paused();
        if (block.timestamp >= d.expiry) revert DelegateExpired();
        if (d.actions & action != action) revert ActionDenied();
    }

    // ------------------------------------------------------------ views

    function delegateOf(address who)
        external
        view
        returns (uint64 expiry, uint64 generation, uint16 actions, uint8 index, bool active, bool allMarkets)
    {
        Delegate storage d = _delegates[who];
        return (d.expiry, d.generation, d.actions, d.index, d.active, d.allMarkets);
    }

    function activeDelegates() external view returns (address[] memory out) {
        uint256 n = activeCount;
        out = new address[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = _active[i];
        }
    }
}
