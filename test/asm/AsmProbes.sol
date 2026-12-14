// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Brutalizer} from "olobook/test/utils/Brutalizer.sol";
import {TransientLock} from "../../src/base/TransientLock.sol";
import {FixedOwnerClone} from "../../src/base/FixedOwnerClone.sol";
import {CloneFactory} from "../../src/base/CloneFactory.sol";
import {Broker} from "../../src/broker/Broker.sol";
import {FlipStrategy} from "../../src/hosting/FlipStrategy.sol";

/// Frames of their own for the periphery's internal assembly blocks (docs/ASSEMBLY.md), each run clean or under the
/// core's Brutalizer (junk in the scratch space and the free memory, the free memory pointer off its word boundary,
/// dirty high bits): PeripheryAsmMemory calls them both ways and compares. The router's blocks are private and are
/// held through its entries instead (OloRouterAsm).

/// TransientLock's `_lockWord` and `_setLockWord` (Solidity: a block measures byte for byte the same; ASSEMBLY.md, "Kept
/// in Solidity"), beside the `nonReentrant` modifier that reads and writes the same slot.
contract LockProbe is TransientLock, Brutalizer {
    error Reentered();

    function _reentered() internal pure override {
        revert Reentered();
    }

    /// `_setLockWord(word)` then `_lockWord()`, under junk when `brutal`. Then a `nonReentrant` call (`guarded`): it
    /// runs only on a zero word (the modifier's Solidity read of what the block wrote) and returns the word inside it
    /// (the block's read of what the modifier wrote: 1). `afterGuard` is the word once it returned, or failed. The word
    /// is cleared at the end.
    function h_roundTrip(bool brutal, uint256 seed, uint256 word)
        external
        returns (uint256 read, bool guardedRan, uint256 inside, uint256 afterGuard)
    {
        Armed memory armed;
        if (brutal) armed = _arm(seed);
        _setLockWord(word);
        read = _lockWord();
        if (brutal) _checkMemory(armed);
        bytes memory ret;
        (guardedRan, ret) = address(this).call(abi.encodeCall(this.guarded, ()));
        if (guardedRan) inside = abi.decode(ret, (uint256));
        afterGuard = _lockWord();
        _setLockWord(0);
    }

    function guarded() external nonReentrant returns (uint256) {
        return _lockWord();
    }
}

/// FixedOwnerClone's `_owner` (bytes 45-64 of the running account's code), as a clone or as the implementation runs
/// it.
contract OwnerProbe is FixedOwnerClone, Brutalizer {
    function h_owner(bool brutal, uint256 seed) external view returns (address o) {
        Armed memory armed;
        if (brutal) armed = _arm(seed);
        o = _owner();
        if (brutal) _checkMemory(armed);
    }
}

/// CloneFactory's `_cloneOwned`: under junk, the owner passed with dirty high bits.
contract CloneProbeFactory is CloneFactory, Brutalizer {
    constructor(address implementation_) CloneFactory(implementation_) {}

    function h_clone(address owner_, bool brutal, uint256 seed) external returns (address instance) {
        Armed memory armed;
        if (brutal) {
            armed = _arm(seed);
            owner_ = _dirtyAddress(owner_, seed);
        }
        instance = _cloneOwned(owner_);
        if (brutal) _checkMemory(armed);
    }
}

/// The Broker's calldata helpers: `_empty` (`msg.data[0:0]`, Solidity) and BrokerSigned's `_recover`.
/// Any address with code serves as the book: none reads it.
contract BrokerAsmProbe is Broker, Brutalizer {
    constructor(address book_) Broker(book_) {}

    function h_empty() external pure returns (uint256 offset, uint256 length) {
        bytes calldata list = _empty();
        assembly ("memory-safe") {
            offset := list.offset
            length := list.length
        }
    }

    function h_recover(bytes32 digest, bytes calldata signature) external pure returns (address) {
        return _recover(digest, signature);
    }
}

/// FlipStrategy's stream buffer (`_newStream`, `_push`: the bytes a streamed hostPairs or cancelPairs sends as one
/// Stream operation). Any address with code serves as the book.
contract FlipStreamProbe is FlipStrategy, Brutalizer {
    constructor(address book_) FlipStrategy(book_) {}

    /// A stream of `ops`, each its word's first `lens[i]` bytes (the rest of the word whatever it holds), after a header
    /// of `w0` (and `w1` when not 0), under junk when `brutal`.
    function h_stream(
        uint256 w0,
        uint256 w1,
        uint256[] calldata ops,
        uint256[] calldata lens,
        bool brutal,
        uint256 seed
    ) external pure returns (bytes memory data) {
        Armed memory armed;
        if (brutal) armed = _arm(seed);
        data = _newStream(w0, w1);
        for (uint256 i; i < ops.length; ++i) {
            _push(data, ops[i], lens[i]);
        }
        if (brutal) _checkMemory(armed);
    }
}
