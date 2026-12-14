// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {IOloBook} from "olobook/src/interfaces/IOloBook.sol";
import {IOwned2Step} from "olobook/src/interfaces/IOwned2Step.sol";
import {OloSlots} from "olobook/src/OloTypes.sol";
import {C_FEE_PPM, C_KEY_MASK, C_MARKET_ID, MarketLib, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;

/// The deployments JSON of OloBook (docs/DEPLOY_OLO.md, section 7): one file per deployment, written by DeployOlo
/// (`deployments/<env>/<chainId>.json`) and OloDevnet (`deployments/devnet.json`). Its tokens, markets and sentinel
/// are read from the book itself (every registered token, every listed market at its current version, the listing
/// fee, the owner when it is a sentinel of the book), so a file rewritten later lists what the book holds then. The
/// text is built by hand: forge's serializer writes nested object arrays as strings.
library OloJson {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant MULTICALL3 = 0xcA11bde05977b3631167028862bE2a173976CA11;

    /// The most gas a token's symbol() or decimals() may use: any listing registers a token, so a token that burns
    /// gas must not stall the script that writes the file.
    uint256 internal constant META_GAS = 100_000;

    /// C's market id, bits 224-255.
    uint256 private constant ID_FIELD = uint256(type(uint32).max) << C_MARKET_ID;

    struct Deployment {
        uint256 chainId;
        string rpcUrl; // "": null
        address book;
        address ext;
        address router; // 0: null
        bytes32 routerCodeHash; // the runtime code hash the router is recorded with (with router 0: null)
        address weth; // 0: null
        address multicall3; // 0: null
        uint256 startBlock;
        uint256 endBlock;
        string accounts; // the "accounts" object
        string privateKeys; // the "privateKeys" object, or "" to leave the member out
        string extra; // further top-level members, `"key": value` joined by ", ", or ""
        // fees the markets may have been listed at besides their current one (DeployOlo: its configured markets'),
        // each written as a market's listedFeePpm only where the listing word holds the market's id
        uint256[] listedFees;
    }

    /// Writes the file, making its directory first: a checkout need not have `deployments/` or the environment's
    /// directory in it.
    function write(string memory path, Deployment memory d) internal {
        string memory dir = dirOf(path);
        if (bytes(dir).length != 0) vm.createDir(dir, true);
        vm.writeFile(path, render(d));
    }

    /// `path` up to its last `/`, or "" when it names no directory.
    function dirOf(string memory path) internal pure returns (string memory) {
        bytes memory b = bytes(path);
        uint256 n = b.length;
        while (n != 0 && b[n - 1] != "/") --n;
        if (n < 2) return "";
        bytes memory dir = new bytes(n - 1);
        for (uint256 i; i < n - 1; ++i) {
            dir[i] = b[i];
        }
        return string(dir);
    }

    function render(Deployment memory d) internal view returns (string memory s) {
        IOloBook book = IOloBook(d.book);
        s = string.concat(
            "{\n",
            '  "chainId": ',
            vm.toString(d.chainId),
            ',\n  "rpcUrl": ',
            bytes(d.rpcUrl).length == 0 ? "null" : str(d.rpcUrl),
            ',\n  "book": ',
            addr(d.book),
            ',\n  "ext": ',
            addr(d.ext),
            ',\n  "sentinel": ',
            addr(sentinelOf(book)),
            ',\n  "router": ',
            addr(d.router),
            ',\n  "routerCodeHash": ',
            d.router == address(0) ? "null" : string.concat('"', vm.toString(d.routerCodeHash), '"'),
            ',\n  "weth": ',
            addr(d.weth),
            ',\n  "multicall3": ',
            addr(d.multicall3)
        );
        s = string.concat(
            s,
            ',\n  "startBlock": ',
            vm.toString(d.startBlock),
            ',\n  "endBlock": ',
            vm.toString(d.endBlock),
            ',\n  "listingFee": "',
            vm.toString(uint256(book.listingFeeCurrent())),
            '"',
            ',\n  "tokens": ',
            tokens(book),
            ',\n  "markets": ',
            markets(book, d.listedFees),
            ',\n  "accounts": ',
            d.accounts
        );
        if (bytes(d.privateKeys).length != 0) s = string.concat(s, ',\n  "privateKeys": ', d.privateKeys);
        if (bytes(d.extra).length != 0) s = string.concat(s, ",\n  ", d.extra);
        s = string.concat(s, "\n}\n");
    }

    /// Every token the book registered, in id order; a symbol or decimals the token does not give is null. Only
    /// listings register tokens (base, then quote), so the tokens are the markets' and a token's id is new the first
    /// time a market names it: read from the markets, the registry need not start at 1.
    function tokens(IOloBook book) internal view returns (string memory s) {
        uint256 n = book.marketCount();
        uint256[] memory ids = new uint256[](2 * n);
        uint256 k;
        for (uint32 m = 1; m <= n; ++m) {
            MarketWord c = book.configOf(m);
            uint256[2] memory pair = [uint256(c.baseId()), uint256(c.quoteId())];
            for (uint256 j; j < 2; ++j) {
                if (k == 0 || pair[j] > ids[k - 1]) ids[k++] = pair[j];
            }
        }
        require(k == 0 || book.tokenCount() == ids[k - 1], "OloJson: the markets' last token is the registry's last");
        s = "[";
        for (uint256 i; i < k; ++i) {
            uint256 id = ids[i];
            address t = book.tokenAddr(id);
            (bool okS, string memory sym) = symbolOf(t);
            (bool okD, uint256 dec) = decimalsOf(t);
            s = string.concat(
                s,
                i == 0 ? "\n    " : ",\n    ",
                '{ "symbol": ',
                okS ? str(sym) : "null",
                ', "address": ',
                addr(t),
                ', "decimals": ',
                okD ? vm.toString(dec) : "null",
                ', "tokenId": ',
                vm.toString(id),
                " }"
            );
        }
        s = string.concat(s, k == 0 ? "]" : "\n  ]");
    }

    /// The book's owner when it is an OloSentinel of the book (a contract whose `book()` is it), else address(0).
    function sentinelOf(IOloBook book) internal view returns (address owner) {
        owner = IOwned2Step(address(book)).owner();
        if (owner.code.length == 0) return address(0);
        (bool ok, bytes memory ret) = owner.staticcall{gas: META_GAS}(abi.encodeWithSignature("book()"));
        if (!ok || ret.length != 32 || abi.decode(ret, (address)) != address(book)) return address(0);
    }

    /// Every listed market (ids 1 .. marketCount) at its current version: its ids, C, K and C's fields (OLO_INDEXING
    /// 1.1), and the fee it was listed at where `listedFees` or its current fee is it (`listedFee`).
    function markets(IOloBook book, uint256[] memory listedFees) internal view returns (string memory s) {
        uint256 n = book.marketCount();
        s = "[";
        for (uint32 id = 1; id <= n; ++id) {
            s = string.concat(s, id == 1 ? "\n    " : ",\n    ", market(book, id, book.configOf(id), listedFees));
        }
        s = string.concat(s, n == 0 ? "]" : "\n  ]");
    }

    /// One market: its id, C (`configOf`: its current version's, 32 bytes of hex, the id in its top 4 bytes), K (C
    /// without its tag, bits 174-223: the market's key, fixed for its life), the base and quote addresses of the two
    /// ids, and C's fields as the book's MarketLib reads them: version 208-223, feePpm 188-207 (the current version's),
    /// makerBps 174-187, spacing 64-73 with the significant figures beside it, minQuote 74-169 as a decimal string (up
    /// to 2^96 - 1: past what a JSON number holds exactly). `listedFeePpm` is the fee it was listed at, the fee its
    /// listing parameters carry (null when neither its current fee nor one of `listedFees` is: `listedFee`).
    function market(IOloBook book, uint32 id, MarketWord c, uint256[] memory listedFees)
        internal
        view
        returns (string memory)
    {
        require(c.marketId() == id, "configOf(id): another id in C");
        (bool known, uint256 listed) = listedFee(book, c, listedFees);
        string memory head = string.concat(
            '{ "marketId": ',
            vm.toString(uint256(id)),
            ', "config": "',
            hexOf(MarketWord.unwrap(c), 32),
            '", "key": "',
            hexOf(MarketWord.unwrap(c) & C_KEY_MASK, 32),
            '", "version": ',
            vm.toString(uint256(c.version())),
            ', "base": ',
            addr(book.tokenAddr(c.baseId())),
            ', "quote": ',
            addr(book.tokenAddr(c.quoteId()))
        );
        return string.concat(
            head,
            ', "feePpm": ',
            vm.toString(uint256(c.feePpm())),
            ', "listedFeePpm": ',
            known ? vm.toString(listed) : "null",
            ', "makerBps": ',
            vm.toString(uint256(c.makerBps())),
            ', "spacing": ',
            vm.toString(uint256(c.spacing())),
            ', "sigFigs": ',
            vm.toString(sigFigsOf(c.spacing())),
            ', "minQuote": "',
            vm.toString(c.minQuote()),
            '" }'
        );
    }

    /// The fee `c`'s market was listed at, among its current fee and `candidates`: the one whose listing parameters'
    /// listing word (OLO_INDEXING 2, read with `vm.load`) holds the market's id. One listing wrote it, so at most one
    /// fee does; not known when none of these is it (a fee the owner changed since, not among `candidates`).
    function listedFee(IOloBook book, MarketWord c, uint256[] memory candidates) internal view returns (bool, uint256) {
        if (_listedAt(book, c, c.feePpm())) return (true, c.feePpm());
        for (uint256 i; i < candidates.length; ++i) {
            if (candidates[i] <= MarketLib.MAX_FEE_PPM && _listedAt(book, c, candidates[i])) {
                return (true, candidates[i]);
            }
        }
        return (false, 0);
    }

    /// Whether the listing word of `c`'s market's parameters at `feePpm` holds its id.
    function _listedAt(IOloBook book, MarketWord c, uint256 feePpm) private view returns (bool) {
        uint256 params = (MarketWord.unwrap(c) & C_KEY_MASK & ~ID_FIELD) | (feePpm << C_FEE_PPM);
        uint256 word = uint256(vm.load(address(book), bytes32(OloSlots.listingSlot(MarketWord.wrap(params)))));
        return word == c.marketId();
    }

    /// The significant figures of a maker tick spacing: 6, 5, 4, 3 for 1, 10, 100, 1000.
    function sigFigsOf(uint256 spacing) internal pure returns (uint256 f) {
        f = 6;
        for (; spacing > 1; spacing /= 10) {
            --f;
        }
    }

    // ------------------------------------------------------------------ values

    /// A quoted string, `"` and `\` escaped and control characters dropped.
    function str(string memory v) internal pure returns (string memory) {
        bytes memory b = bytes(v);
        bytes memory out = new bytes(b.length * 2 + 2);
        uint256 n;
        out[n++] = '"';
        for (uint256 i; i < b.length; ++i) {
            bytes1 ch = b[i];
            if (uint8(ch) < 0x20) continue;
            if (ch == '"' || ch == "\\") out[n++] = "\\";
            out[n++] = ch;
        }
        out[n++] = '"';
        assembly ("memory-safe") {
            mstore(out, n)
        }
        return string(out);
    }

    /// A quoted checksummed address, or null for address(0).
    function addr(address a) internal pure returns (string memory) {
        return a == address(0) ? "null" : string.concat('"', vm.toString(a), '"');
    }

    function addrs(address[] memory a) internal pure returns (string memory s) {
        s = "[";
        for (uint256 i; i < a.length; ++i) {
            s = string.concat(s, i == 0 ? "" : ", ", addr(a[i]));
        }
        s = string.concat(s, "]");
    }

    /// Private keys as quoted 0x + 64 hex.
    function keys(uint256[] memory k) internal pure returns (string memory s) {
        s = "[";
        for (uint256 i; i < k.length; ++i) {
            s = string.concat(s, i == 0 ? "" : ", ", '"', hexOf(k[i], 32), '"');
        }
        s = string.concat(s, "]");
    }

    /// `v`'s low `n` bytes as 0x and 2n lowercase hex digits.
    function hexOf(uint256 v, uint256 n) internal pure returns (string memory) {
        bytes memory out = new bytes(2 + 2 * n);
        out[0] = "0";
        out[1] = "x";
        for (uint256 i; i < n; ++i) {
            uint8 b = uint8(v >> (8 * (n - 1 - i)));
            out[2 + 2 * i] = _digit(b >> 4);
            out[3 + 2 * i] = _digit(b & 15);
        }
        return string(out);
    }

    /// `v` as a JSON-RPC quantity: 0x and its hex digits, no leading zeros.
    function quantity(uint256 v) internal pure returns (string memory) {
        if (v == 0) return "0x0";
        uint256 n;
        for (uint256 x = v; x != 0; x >>= 4) {
            ++n;
        }
        bytes memory out = new bytes(2 + n);
        out[0] = "0";
        out[1] = "x";
        for (uint256 i; i < n; ++i) {
            out[1 + n - i] = _digit(uint8((v >> (4 * i)) & 15));
        }
        return string(out);
    }

    function _digit(uint8 d) private pure returns (bytes1) {
        return bytes1(d < 10 ? 48 + d : 87 + d);
    }

    // ------------------------------------------------------------------ tokens

    /// `symbol()` as an ABI string, or as a bytes32 (MKR style: up to its first zero byte). Not ok when the call fails
    /// or returns anything else: listings are permissionless, so the return is decoded by hand (`abi.decode` reverts
    /// on a string whose offset or length runs past the data, and would stop the script).
    function symbolOf(address t) internal view returns (bool, string memory) {
        (bool ok, bytes memory ret) = t.staticcall{gas: META_GAS}(abi.encodeWithSignature("symbol()"));
        if (!ok) return (false, "");
        uint256 n = ret.length;
        if (n == 32) {
            bytes32 w = bytes32(ret);
            uint256 k;
            while (k < 32 && w[k] != 0) ++k;
            return (true, string(_slice(ret, 0, k)));
        }
        if (n < 64) return (false, "");
        uint256 off;
        assembly ("memory-safe") {
            off := mload(add(ret, 0x20))
        }
        if (off > n - 32) return (false, "");
        uint256 len;
        assembly ("memory-safe") {
            len := mload(add(add(ret, 0x20), off))
        }
        if (len > n - 32 - off) return (false, "");
        return (true, string(_slice(ret, off + 32, len)));
    }

    /// `len` bytes of `b` from `from` (in range).
    function _slice(bytes memory b, uint256 from, uint256 len) private pure returns (bytes memory out) {
        out = new bytes(len);
        for (uint256 i; i < len; ++i) {
            out[i] = b[from + i];
        }
    }

    function decimalsOf(address t) internal view returns (bool, uint256) {
        (bool ok, bytes memory ret) = t.staticcall{gas: META_GAS}(abi.encodeWithSignature("decimals()"));
        if (!ok || ret.length < 32) return (false, 0);
        uint256 d = abi.decode(ret, (uint256));
        return (d <= 255, d);
    }
}
