// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Brutalizer} from "olobook/test/utils/Brutalizer.sol";

/// OloRouter's route ledger (docs/ASSEMBLY.md: `_swapRoute`'s allocation, `_keepOrRefund`'s read, `_find`,
/// `_heldBalance`, `_spendHeld`, `_addHeld`), its six assembly blocks copied here as they are in the router: the router's
/// are private, so they run here in a frame a test can arm. `test_the_twin_is_the_routers_assembly` holds every block
/// below to the router's text, so the copy cannot drift from what ships.
library RouterLedgerAsm {
    /// The ledger of a route whose packed hops are `hopsLength` bytes, as `_swapRoute` takes it.
    function alloc(uint256 hopsLength) internal pure returns (uint256 ledger) {
        uint256 size;
        unchecked {
            size = hopsLength / 80 * 0x60;
        }
        assembly ("memory-safe") {
            // not zeroed: the route reads an entry only once it has written it whole (`_addHeld`)
            ledger := mload(0x40)
            mstore(0x40, add(ledger, size))
        }
    }

    /// Entry `e`, as `_keepOrRefund` reads it.
    function read(uint256 ledger, uint256 e) internal pure returns (uint256 id, uint256 bal, uint256 keep) {
        assembly ("memory-safe") {
            let x := add(ledger, mul(e, 0x60))
            id := mload(x)
            bal := mload(add(x, 0x20))
            keep := mload(add(x, 0x40))
        }
    }

    function find(uint256 ledger, uint256 n, uint256 id) internal pure returns (uint256 e) {
        assembly ("memory-safe") {
            for {} and(lt(e, n), iszero(eq(mload(add(ledger, mul(e, 0x60))), id))) { e := add(e, 1) } {}
        }
    }

    function heldBalance(uint256 ledger, uint256 e) internal pure returns (uint256 bal) {
        assembly ("memory-safe") {
            bal := mload(add(add(ledger, mul(e, 0x60)), 0x20))
        }
    }

    function spendHeld(uint256 ledger, uint256 e, uint256 amount) internal pure {
        assembly ("memory-safe") {
            let x := add(add(ledger, mul(e, 0x60)), 0x20)
            mstore(x, sub(mload(x), amount))
        }
    }

    function addHeld(uint256 ledger, uint256 e, uint256 id, uint256 got, uint256 keep, bool isNew) internal pure {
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
}

/// The ledger's plainest statement: a token's entry found by a scan in Solidity, its balance and keep in checked
/// arrays.
struct LedgerRef {
    uint256[] ids;
    uint256[] bals;
    uint256[] keeps;
    uint256 n;
}

/// The router's ledger blocks against LedgerRef, step by step, as a route uses them (each hop: its input found and
/// spent, its output found and added), over random routes of up to 12 hops and 5 tokens, with the ledger's memory full
/// of junk from the start (Brutalizer): a block that read an entry it had not written would read junk. After every
/// step every entry must match; after the route, the frame must be intact and a canary right past the ledger untouched
/// (no write past its allocation).
contract RouterLedgerTwinTest is Test, Brutalizer {
    uint256 constant CANARY_PAST = 0x5ca1ab1e5ca1ab1e5ca1ab1e5ca1ab1e5ca1ab1e5ca1ab1e5ca1ab1e5ca1ab1e;

    function _rnd(uint256 seed, uint256 salt) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, salt)));
    }

    function _refFind(LedgerRef memory r, uint256 id) internal pure returns (uint256 e) {
        while (e < r.n && r.ids[e] != id) {
            ++e;
        }
    }

    /// Every entry of the twin's ledger against the reference's: the same count is the caller's.
    function _same(uint256 ledger, LedgerRef memory r) internal pure {
        for (uint256 e; e < r.n; ++e) {
            (uint256 id, uint256 bal, uint256 keep) = RouterLedgerAsm.read(ledger, e);
            require(id == r.ids[e], "id");
            require(bal == r.bals[e], "balance");
            require(keep == r.keeps[e], "keep");
        }
    }

    /// One random route through both ledgers. Returns the entries it ended with.
    function _route(uint256 seed) internal pure returns (uint256 entries) {
        uint256 hops = 1 + _rnd(seed, 0) % 12;
        uint256 hopsLength = hops * 80 + _rnd(seed, 1) % 80; // the shortest packed hops, and up to 79 bytes of lists
        Armed memory armed = _arm(seed);
        uint256 ledger = RouterLedgerAsm.alloc(hopsLength);
        // a canary right past the ledger's allocation
        uint256 past;
        assembly ("memory-safe") {
            past := mload(0x40)
            mstore(past, CANARY_PAST)
            mstore(0x40, add(past, 0x20))
        }
        require(past - ledger == hops * 0x60, "one entry a hop");
        LedgerRef memory r =
            LedgerRef({ids: new uint256[](hops), bals: new uint256[](hops), keeps: new uint256[](hops), n: 0});
        for (uint256 i; i < hops; ++i) {
            uint256 w = _rnd(seed, 100 + i);
            // the input: a token of five, from the account (as a hop without FROM_PAYER), spending at most what it holds
            if (w & 1 != 0) {
                uint256 inId = 1 + (w >> 8) % 5;
                uint256 eIn = RouterLedgerAsm.find(ledger, r.n, inId);
                require(eIn == _refFind(r, inId), "find the input");
                uint256 available = eIn < r.n ? RouterLedgerAsm.heldBalance(ledger, eIn) : 0;
                require(available == (eIn < r.n ? r.bals[eIn] : 0), "available");
                if (eIn < r.n) {
                    // at most the balance, as HopOverspent leaves it; the whole balance one time in four
                    uint256 paid = (w >> 64) % 4 == 0 ? available : (w >> 72) % (available + 1);
                    RouterLedgerAsm.spendHeld(ledger, eIn, paid);
                    r.bals[eIn] -= paid;
                }
            }
            // the output into the account (as a hop without TO_RECIPIENT): what the book credited, here below 2^120
            // (the book's accounts hold up to 2^255 - 1), and the hop's keep, below 2^112; zero now and then
            uint256 outId = 1 + (w >> 16) % 5;
            uint256 got = (w >> 128) % 8 == 0 ? 0 : (w >> 128) % (1 << 120);
            uint256 keep = (w >> 24) % 4 == 0 ? 0 : _rnd(w, 1) % (1 << 112);
            uint256 n = r.n;
            uint256 eOut = RouterLedgerAsm.find(ledger, n, outId);
            require(eOut == _refFind(r, outId), "find the output");
            RouterLedgerAsm.addHeld(ledger, eOut, outId, got, keep, eOut == n);
            if (eOut == n) {
                (r.ids[n], r.bals[n], r.keeps[n]) = (outId, got, keep);
                r.n = n + 1;
            } else {
                r.bals[eOut] += got;
                if (keep > r.keeps[eOut]) r.keeps[eOut] = keep;
            }
            _same(ledger, r);
        }
        _checkMemory(armed);
        uint256 canary;
        assembly ("memory-safe") {
            canary := mload(past)
        }
        require(canary == CANARY_PAST, "a write past the ledger");
        entries = r.n;
    }

    function testFuzz_ledger_twin_against_its_reference(uint256 seed) public pure {
        _route(seed);
    }

    /// The routes the fuzz draws reach what matters: a ledger of four tokens or more (so `_find` steps past several
    /// entries) in most of 64 seeds.
    function test_the_twin_reaches_long_ledgers() public pure {
        uint256 long;
        for (uint256 s; s < 64; ++s) {
            if (_route(s) >= 4) ++long;
        }
        assertGe(long, 16, "ledgers of four tokens or more");
    }

    // ============================================================ the copy is the router's

    /// Every assembly block in this file appears in OloRouter.sol as it is here (whitespace aside), so the twin runs
    /// the router's code. A change to a ledger block in the router fails here until the copy follows it.
    function test_the_twin_is_the_routers_assembly() public view {
        bytes[] memory router = _blocks(bytes(vm.readFile("src/router/OloRouter.sol")));
        bytes[] memory twin = _blocks(bytes(vm.readFile("test/asm/RouterLedgerTwin.t.sol")));
        // the first six in this file are the twin's (the test's own come after: the canary's two, `_squeeze`'s)
        uint256 found;
        for (uint256 i; i < 6; ++i) {
            for (uint256 j; j < router.length; ++j) {
                if (keccak256(twin[i]) == keccak256(router[j])) {
                    ++found;
                    break;
                }
            }
        }
        assertEq(found, 6, "each of the twin's six blocks is one of the router's");
    }

    /// The assembly blocks of a source, in order, whitespace removed.
    function _blocks(bytes memory src) internal pure returns (bytes[] memory out) {
        // built in pieces, so that this file's text does not hold the tag outside a block
        bytes memory tag = bytes.concat("assembly (", '"memory-safe"', ") {");
        bytes[] memory all = new bytes[](32);
        uint256 count;
        for (uint256 i; i + tag.length <= src.length; ++i) {
            if (!_at(src, i, tag)) continue;
            uint256 depth;
            uint256 j = i + tag.length - 1;
            for (; j < src.length; ++j) {
                if (src[j] == "{") ++depth;
                else if (src[j] == "}" && --depth == 0) break;
            }
            require(j < src.length, "a block without its end");
            all[count++] = _squeeze(src, i, j + 1);
            i = j;
        }
        out = new bytes[](count);
        for (uint256 k; k < count; ++k) {
            out[k] = all[k];
        }
    }

    function _at(bytes memory src, uint256 i, bytes memory tag) internal pure returns (bool) {
        for (uint256 k; k < tag.length; ++k) {
            if (src[i + k] != tag[k]) return false;
        }
        return true;
    }

    function _squeeze(bytes memory src, uint256 from, uint256 to) internal pure returns (bytes memory s) {
        s = new bytes(to - from);
        uint256 n;
        for (uint256 k = from; k < to; ++k) {
            bytes1 c = src[k];
            if (c != " " && c != "\n" && c != "\t" && c != "\r") s[n++] = c;
        }
        assembly ("memory-safe") {
            mstore(s, n)
        }
    }
}
