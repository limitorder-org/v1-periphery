// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {OloBase} from "./OloBase.sol";
import {Artifacts} from "../script/olo/Artifacts.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {MockWETH} from "../script/olo/MockWETH.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {OloRouter} from "../src/router/OloRouter.sol";
import {IOloRouter} from "../src/router/IOloRouter.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {MarketLib, MarketWord} from "olobook/src/types/Market.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";

using MarketLib for MarketWord;

/// Fixture for OloRouter on OloBase's book: market M = OloBase's `c`, base B / quote Q (6/6 decimals, 50 ppm, sigFigs
/// 6, minQuote 1) with an ask of 5e12 at TK and a bid of 5e12 at TB (both q 4); market N = C / Q (6 decimals, 50 ppm,
/// sigFigs 6, minQuote 1) with an ask of 5e12 at TC (P = 1.5); market W = WETH / Q (18/6, 300 ppm, sigFigs 6, minQuote
/// 1e6) with an ask of 1e19 at WA ($2,500) and a bid of 1e19 at WB ($2,499). Each market's word (`c`, `cN`, `cW`) is
/// its C at version 1, the listing's; an order rests under the market's key K, in its current version, and records
/// that version's C. Makers rest from their wallets; `alice` swaps from hers to `rcpt`. The book's
/// fee recipient is FEE_TO, where every sweep goes; the router has no owner. The router is deployed from this repo's
/// hirun artifact when it exists and is fresh, as it ships (OloBase does the same for the book, from the core's
/// build).
abstract contract RouterBase is OloBase {
    uint256 internal constant TK = 34_334_567; // P 2.34567
    uint256 internal constant TB = 34_334_467; // P 2.34467
    uint256 internal constant TC = 34_250_000; // P 1.5
    uint256 internal constant WA = 26_250_000; // P 2.5e-9: $2,500 a WETH
    uint256 internal constant WB = 26_249_900; // $2,499
    /// A buy's unbounded entry tick (a sell's is 0).
    uint256 internal constant ANY = type(uint32).max;
    uint8 internal constant QM = OloOps.QUOTE;
    address internal constant FEE_TO = address(0xFEE70);
    /// A route hop's take bits (IOloRouter, `take`).
    uint256 internal constant FROM_PAYER = 1 << 198;
    uint256 internal constant TO_RECIPIENT = 1 << 199;

    /// A swap in the shape the tests read: its tokens (what the balance checks watch; the router names none) and its
    /// fields, sent to the router as its packed words (`_swapData`, `_routeData`).
    struct Swap {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 amountOut;
        address recipient;
        uint256 deadline;
        bool unwrapOut;
        uint256 c;
        uint256 take;
        bytes list;
    }

    struct RouteHop {
        uint256 c;
        uint256 take;
        uint256 keep;
        bytes list;
    }

    struct Route {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 amountOut;
        address recipient;
        uint256 deadline;
        bool unwrapOut;
        RouteHop[] hops;
    }

    /// A resting order: its maker, position and tick, and the C of the version it rests in (the market's K with the
    /// tag of `place`'s order id).
    struct Rest {
        address maker;
        uint32 pos;
        uint256 tick;
        MarketWord c;
    }

    OloRouter router;
    MockWETH weth;
    MockERC20 tokC;
    MarketWord cN;
    MarketWord cW;
    Rest oAsk; // M's ask at TK
    Rest oBid; // M's bid at TB
    Rest oC; // N's ask at TC
    Rest oWA; // W's ask at WA
    Rest oWB; // W's bid at WB
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address rcpt = address(0xC0FFEE);
    uint256 nRest;

    receive() external payable {}

    function _setUpRouter() internal {
        _deploy();
        book.setFeeRecipient(FEE_TO);
        weth = new MockWETH();
        tokC = new MockERC20("C", "C", 6);
        cN = _list(address(tokC), address(quote), 50, 6, 1);
        cW = _list(address(weth), address(quote), 300, 6, 1e6);
        // after WETH's first listing, which gave it the registry id the router reads at its construction
        router = _newRouter(address(weth));
        oAsk = _rest(c, false, TK, 5e12);
        oBid = _rest(c, true, TB, 5e12);
        oC = _rest(cN, false, TC, 5e12);
        oWA = _rest(cW, false, WA, 1e19);
        oWB = _rest(cW, true, WB, 1e19);
        _fund(alice);
    }

    /// 1e24 of B, Q and C, 1e24 wei of ETH and 1e21 of WETH, each approved to the router.
    function _fund(address who) internal {
        _give(who, address(base), 1e24);
        _give(who, address(quote), 1e24);
        _give(who, address(tokC), 1e24);
        _give(who, address(weth), 1e21);
        vm.deal(who, who.balance + 1e24);
        _approve(who, address(base), address(router));
        _approve(who, address(quote), address(router));
        _approve(who, address(tokC), address(router));
        _approve(who, address(weth), address(router));
    }

    /// A market listed with no warming; its C at version 1.
    function _list(address b, address q, uint24 feePpm, uint8 sigFigs, uint96 minQuote) internal returns (MarketWord) {
        return book.configOf(book.listMarketQuote(b, q, feePpm, sigFigs, minQuote, 0));
    }

    /// A router on the fixture's book with `w` as its WETH (0: no native ETH), from the shipping artifact (and only
    /// if no source it was compiled from changed since: Artifacts.requireRouter).
    function _newRouter(address w) internal returns (OloRouter) {
        Artifacts.requireRouter(Artifacts.ROUTER_ART);
        return OloRouter(payable(vm.deployCode(Artifacts.ROUTER_ART, abi.encode(address(book), w))));
    }

    function _baseOf(MarketWord cc) internal view returns (address) {
        return book.tokenAddr(cc.baseId());
    }

    function _quoteOf(MarketWord cc) internal view returns (address) {
        return book.tokenAddr(cc.quoteId());
    }

    // ------------------------------------------------------------- tokens

    function _give(address who, address token, uint256 amt) internal {
        if (token == address(weth)) {
            vm.deal(who, who.balance + amt);
            vm.prank(who);
            weth.deposit{value: amt}();
        } else {
            MockERC20(token).mint(who, amt);
        }
    }

    /// approve(spender, max) by `who`, for tokens that return nothing too.
    function _approve(address who, address token, address spender) internal {
        vm.prank(who);
        (bool ok,) = token.call(abi.encodeWithSelector(0x095ea7b3, spender, type(uint256).max));
        require(ok, "approve");
    }

    function _balOf(address token, address who) internal view returns (uint256) {
        return MockERC20(token).balanceOf(who);
    }

    /// The router's book account of `token`.
    function _acct(address token) internal view returns (uint256) {
        return book.balanceOf(book.tokenId(token), address(router));
    }

    // ------------------------------------------------------------- makers

    function _restMaker() internal returns (address) {
        return address(uint160(0x200000 + (++nRest)));
    }

    /// A fresh maker resting `amount` base wei (stored as units x 10^q) at `tick` on the market of `cc` (K or any of
    /// its versions' C: the order rests in the current version) from its wallet.
    function _rest(MarketWord cc, bool isBid, uint256 tick, uint256 amount) internal returns (Rest memory r) {
        return _restBy(_restMaker(), cc, isBid, tick, amount);
    }

    function _restBy(address mk, MarketWord cc, bool isBid, uint256 tick, uint256 amount)
        internal
        returns (Rest memory r)
    {
        address token = isBid ? _quoteOf(cc) : _baseOf(cc);
        _give(mk, token, isBid ? PriceGrid.quoteUp(amount, tick) : amount);
        _approve(mk, token, address(book));
        uint32 pos = _pos();
        MarketWord k = OloOps.key(cc);
        vm.prank(mk);
        (uint256 orderId,) = book.place(k, OloOps.placeW(isBid, tick, amount, pos, 0x02));
        r = Rest(mk, pos, tick, k.withTag(orderId));
    }

    /// The pool entry of `r` at its tick.
    function _e(Rest memory r) internal pure returns (bytes memory) {
        return OloOps.poolEntry(r.pos, r.tick);
    }

    /// A one-entry pool list.
    function _l(Rest memory r) internal pure returns (bytes memory) {
        return OloOps.poolList(_e(r));
    }

    /// A two-entry pool list, in this order.
    function _l2(Rest memory r0, Rest memory r1) internal pure returns (bytes memory) {
        return OloOps.poolList(bytes.concat(_e(r0), _e(r1)));
    }

    /// The maker of `r` cancels it (to its wallet), in the version it rests in.
    function _cancel(Rest memory r) internal {
        vm.prank(r.maker);
        book.cancel(OloOps.key(r.c), OloOps.tagW(r.c, OloOps.posW(r.pos, 0x02)));
    }

    /// The maker of `r` moves it to `newTick` with `newAmount` (to and from its wallet), in place: its version must be
    /// the current one.
    function _modify(Rest memory r, uint256 newTick, uint256 newAmount) internal {
        vm.prank(r.maker);
        book.modify(OloOps.key(r.c), OloOps.tagW(r.c, OloOps.modifyW(r.pos, newTick, newAmount, 0x02)));
    }

    // ------------------------------------------------------------- swaps

    /// A fill-or-kill take word: what is left of `amount` (its unit) at most `maxLeft`.
    function _fok(bool buy, uint256 amount, uint8 mode, uint256 maxLeft) internal pure returns (uint256) {
        return OloOps.fokW(buy, amount, mode, maxLeft);
    }

    /// A `swap` of one take over the orders of the version `cc` names, to `rcpt`, due now.
    function _sw(
        address tIn,
        address tOut,
        uint256 amountIn,
        uint256 amountOut,
        MarketWord cc,
        uint256 take,
        bytes memory list
    ) internal view returns (Swap memory) {
        return Swap(tIn, tOut, amountIn, amountOut, rcpt, block.timestamp, false, MarketWord.unwrap(cc), take, list);
    }

    /// A route hop over the orders of the version `cc` names, its take word with FROM_PAYER and TO_RECIPIENT as asked.
    function _rh(MarketWord cc, uint256 take, bool fromPayer, bool toRecipient, uint256 keep, bytes memory list)
        internal
        pure
        returns (RouteHop memory)
    {
        if (fromPayer) take |= FROM_PAYER;
        if (toRecipient) take |= TO_RECIPIENT;
        return RouteHop(MarketWord.unwrap(cc), take, keep, list);
    }

    /// A route to `rcpt`, due now.
    function _rt(address tIn, address tOut, uint256 amountIn, uint256 amountOut, RouteHop[] memory hops)
        internal
        view
        returns (Route memory)
    {
        return Route(tIn, tOut, amountIn, amountOut, rcpt, block.timestamp, false, hops);
    }

    function _hops(RouteHop memory a) internal pure returns (RouteHop[] memory h) {
        h = new RouteHop[](1);
        h[0] = a;
    }

    function _hops(RouteHop memory a, RouteHop memory b) internal pure returns (RouteHop[] memory h) {
        h = new RouteHop[](2);
        (h[0], h[1]) = (a, b);
    }

    function _hops(RouteHop memory a, RouteHop memory b, RouteHop memory c3)
        internal
        pure
        returns (RouteHop[] memory h)
    {
        h = new RouteHop[](3);
        (h[0], h[1], h[2]) = (a, b, c3);
    }

    // ------------------------------------------------------------- the router's packed words

    /// `amounts`: amountIn (bits 0-127) | amountOut (bits 128-255).
    function _amounts(uint256 amountIn, uint256 amountOut) internal pure returns (uint256) {
        require(amountIn < 1 << 128 && amountOut < 1 << 128, "amounts");
        return amountIn | (amountOut << 128);
    }

    /// `dest`: the recipient (bits 0-159) | the deadline (bits 160-223) | UNWRAP_OUT (bit 255).
    function _dest(address recipient, uint256 deadline, bool unwrapOut) internal pure returns (uint256) {
        require(deadline < 1 << 64, "deadline");
        return uint256(uint160(recipient)) | (deadline << 160) | (unwrapOut ? 1 << 255 : 0);
    }

    /// A route's hops, packed: C (32 bytes) | take (32) | keep (14) | the list's length (2) | the list.
    function _packHops(RouteHop[] memory hops) internal pure returns (bytes memory packed) {
        for (uint256 i; i < hops.length; ++i) {
            RouteHop memory h = hops[i];
            require(h.keep < 1 << 112 && h.list.length < 1 << 16, "hop");
            packed = bytes.concat(packed, abi.encodePacked(h.c, h.take, uint112(h.keep), uint16(h.list.length), h.list));
        }
    }

    /// The router call of `s`: `swap`.
    function _swapData(Swap memory s) internal pure returns (bytes memory) {
        return abi.encodeCall(
            IOloRouter.swap,
            (s.c, s.take, _amounts(s.amountIn, s.amountOut), _dest(s.recipient, s.deadline, s.unwrapOut), s.list)
        );
    }

    /// The router call of `r`: `swapRoute`.
    function _routeData(Route memory r) internal pure returns (bytes memory) {
        return abi.encodeCall(
            IOloRouter.swapRoute,
            (_amounts(r.amountIn, r.amountOut), _dest(r.recipient, r.deadline, r.unwrapOut), _packHops(r.hops))
        );
    }

    /// `data` sent to router `r` with `value` (one external call: a `vm.prank` or `vm.expectRevert` before it applies
    /// to it); its revert bubbled; its two returned words (none after an expected revert, which the cheatcode turns
    /// into a success returning the revert data).
    function _send(OloRouter r, bytes memory data, uint256 value) internal returns (uint256 charged, uint256 received) {
        (bool ok, bytes memory ret) = address(r).call{value: value}(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        if (ret.length == 64) (charged, received) = abi.decode(ret, (uint256, uint256));
    }

    // ------------------------------------------------------------- checked swaps

    /// The fixture's tokens, in a fixed order, for the balance checks.
    function _tokens() internal view returns (address[4] memory) {
        return [address(base), address(quote), address(tokC), address(weth)];
    }

    /// Balances a swap may move: the payer's tokenIn (or ETH), the recipient's tokenOut (or ETH), and the router's
    /// book account, wallet and ETH per fixture token.
    struct Snap {
        uint256 payerIn;
        uint256 recipientOut;
        uint256[4] acct;
        uint256[4] wallet;
        uint256 eth;
    }

    function _snap(address from, address tIn, address tOut, address to, bool unwrapOut, uint256 value)
        internal
        view
        returns (Snap memory b)
    {
        b.payerIn = value != 0 ? from.balance : _balOf(tIn, from);
        b.recipientOut = unwrapOut ? to.balance : _balOf(tOut, to);
        address[4] memory t = _tokens();
        for (uint256 i; i < 4; ++i) {
            b.acct[i] = _acct(t[i]);
            b.wallet[i] = _balOf(t[i], address(router));
        }
        b.eth = address(router).balance;
    }

    /// Runs `s` from `from` with `value` and checks it against the balances: the payer paid exactly what the router
    /// says it charged (ETH: what it sent less the refund), at most amountIn; the recipient received exactly what the
    /// router says, at least amountOut; the router's wallets, ETH and book accounts did not move; it logged nothing.
    function _swapAs(address from, Swap memory s, uint256 value) internal returns (uint256 charged, uint256 received) {
        Snap memory b = _snap(from, s.tokenIn, s.tokenOut, s.recipient, s.unwrapOut, value);
        vm.recordLogs();
        vm.prank(from);
        (charged, received) = _send(router, _swapData(s), value);
        _checkMoved(b, from, s.tokenIn, s.tokenOut, s.recipient, s.unwrapOut, value, charged, received);
        assertLe(charged, s.amountIn, "charged within amountIn");
        assertGe(received, s.amountOut, "received at least amountOut");
        uint256[4] memory none;
        _checkRouter(b, none);
    }

    /// `_swapAs` for a route: the router's book account may grow, per token, by at most the largest keep among the hops
    /// that leave that token in it (no TO_RECIPIENT), and never shrinks.
    function _routeAs(address from, Route memory r, uint256 value)
        internal
        returns (uint256 charged, uint256 received)
    {
        Snap memory b = _snap(from, r.tokenIn, r.tokenOut, r.recipient, r.unwrapOut, value);
        vm.recordLogs();
        vm.prank(from);
        (charged, received) = _send(router, _routeData(r), value);
        _checkMoved(b, from, r.tokenIn, r.tokenOut, r.recipient, r.unwrapOut, value, charged, received);
        assertLe(charged, r.amountIn, "charged within amountIn");
        assertGe(received, r.amountOut, "received at least amountOut");
        uint256[4] memory keep;
        address[4] memory t = _tokens();
        for (uint256 h; h < r.hops.length; ++h) {
            RouteHop memory hop = r.hops[h];
            if (hop.take & TO_RECIPIENT != 0) continue;
            MarketWord cc = MarketWord.wrap(hop.c);
            address out = hop.take & 1 != 0 ? _baseOf(cc) : _quoteOf(cc);
            for (uint256 i; i < 4; ++i) {
                if (t[i] == out && hop.keep > keep[i]) keep[i] = hop.keep;
            }
        }
        _checkRouter(b, keep);
    }

    function _checkMoved(
        Snap memory b,
        address from,
        address tIn,
        address tOut,
        address to,
        bool unwrapOut,
        uint256 value,
        uint256 charged,
        uint256 received
    ) internal view {
        uint256 payerIn = value != 0 ? from.balance : _balOf(tIn, from);
        uint256 recipientOut = unwrapOut ? to.balance : _balOf(tOut, to);
        assertEq(b.payerIn - payerIn, charged, "the payer paid what the router charged");
        assertEq(recipientOut - b.recipientOut, received, "the recipient got what the router says");
    }

    /// The router's wallets and ETH did not move, and its book account per token grew by at most `keep[i]`.
    function _checkRouter(Snap memory b, uint256[4] memory keep) internal {
        address[4] memory t = _tokens();
        for (uint256 i; i < 4; ++i) {
            uint256 acct = _acct(t[i]);
            assertGe(acct, b.acct[i], "the router's account never pays a swap");
            assertLe(acct - b.acct[i], keep[i], "the router keeps at most the signed keep");
            assertEq(_balOf(t[i], address(router)), b.wallet[i], "the router's wallet holds nothing of a swap");
        }
        assertEq(address(router).balance, b.eth, "the router's ETH does not move");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].emitter != address(router), "the router logs nothing for a swap");
        }
    }
}
