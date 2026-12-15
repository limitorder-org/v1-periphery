// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {DevnetBase} from "./DevnetBase.sol";
import {console2} from "forge-std/Script.sol";
import {Vm} from "forge-std/Vm.sol";
import {IOloRouter} from "../../src/router/IOloRouter.sol";
import {IERC20Minimal} from "olobook/src/interfaces/IERC20Minimal.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {BatchView} from "olobook/test/BatchView.sol";
import {MarketLib, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;

/// @notice The router's part of the devnet: its scenario (swaps of every shape of OLO_ROUTER.md, sweeps, its
/// handover) and the swap builder it, the versions scenario and the random phase share (`Plan`, `_swap`, `_sim`, ...),
/// each swap built as the SDK builds it from a simulation of its takes.
abstract contract DevnetRouter is DevnetBase {
    /// One take of a devnet swap: the C of the version whose orders its list names, its params word, its list.
    struct Leg {
        uint256 c;
        uint256 params;
        bytes list;
    }

    /// A token and an amount: what a route kept of a leftover in the router's account.
    struct Kept {
        address token;
        uint256 amount;
    }

    /// A devnet swap: one leg goes through `swap`; several are a route chained through the router's book account
    /// (`swapRoute`), the first paid by the payer (FROM_PAYER), the last paying the recipient (TO_RECIPIENT), each
    /// other leaving its output in the router's account, `keep[i]` the most the router keeps of leg i's output.
    struct Plan {
        address tokenIn;
        address tokenOut;
        uint256 amountIn;
        uint256 amountOut;
        address recipient;
        bool unwrapOut;
        Leg[] legs;
        uint256[] keep;
    }

    /// Router swaps (when ROUTER_ARTIFACT deployed one), each built as the SDK builds it (OLO_ROUTER.md "How an SDK
    /// builds a swap") from a simulation of its takes on this chain, and each required to execute as simulated
    /// (`_swap`: charged, delivered and kept to the wei): on WETH/USDC (orders of q 10: a unit is 1e10 wei) exact in
    /// selling a base amount (E: only E is paid, the residual never leaves the payer), exact out buying an exact base
    /// amount (B': the recipient gets B', the payer pays its cost alone), exact in spending a quote amount (quote mode,
    /// FOK at the ask's stop bound: only what it pays is paid), exact out receiving an exact quote amount (a quote-mode
    /// sell of the widest budget that sells as A' does); two hops USDT -> USDC -> WETH exact in (the second auto, the
    /// USDC it leaves kept) and exact out (the first padded: the pad given back, the unpadded request's dust kept); an
    /// absorber list on USDT/USDC (exact out to the wei); native ETH in (exact in, and exact out, the unused ETH given
    /// back) and out; a permit; then sweeps by a trader to the fee recipient (the router's WETH and USDC accounts, a
    /// mis-sent WBTC in its wallet, native ETH it does not hold).
    function _routerScenario() internal {
        if (router == address(0)) return;
        _place(M1, WETH_USDC, true, E - 10, 5e18, 50, 0);
        _place(M1, WETH_USDC, false, E + 10, 5e18, 51, 0);
        _place(M2, USDT_USDC, true, U - 10, 5e9, 60, 0); // q 1
        _place(M3, USDT_USDC, false, U + 10, 5e9, 61, 0); // q 1
        _place(M4, USDT_USDC, false, U + 11, 5_000, 62, 0); // q 0: an absorber
        _approveAll(T1, router);
        _approveAll(T3, router);
        bytes memory bid = _ids(50, E - 10);
        bytes memory ask = _ids(51, E + 10);
        uint256 cw = MarketWord.unwrap(cfg[WETH_USDC]);
        uint256 cu = MarketWord.unwrap(cfg[USDT_USDC]);
        uint256 unit = _unitOf(cfg[WETH_USDC], 50); // 5e18 stores 5e8 units of 1e10 (q 10)
        require(unit == _unitOf(cfg[WETH_USDC], 51) && unit == 1e10, "devnet: the router's WETH orders, q 10");
        Kept[] memory none = new Kept[](0);

        // R1: exact in, sell 1.234567891234567891 WETH: E = 1.23456789e18 paid, the residual never pulled
        uint256 amt = 1_234_567_891_234_567_891;
        uint256 e = amt / unit * unit;
        (, uint256 out) = _sim(cfg[WETH_USDC], OloOps.fokW(false, e, 0, 0), bid);
        Plan memory p =
            _plan(a[T3], address(weth), address(usdc), amt, out, _legs1(cw, OloOps.fokW(false, e, 0, 0), bid));
        _swap(T3, 0, p, e, out, none, "R1");

        // R2: exact out, buy exactly 0.777777777777777777 WETH for another: B' the next unit up, all of it delivered,
        // the payer charged its cost alone
        amt = 777_777_777_777_777_777;
        uint256 b2 = _divUp(amt, unit) * unit;
        (uint256 bought, uint256 cost) = _sim(cfg[WETH_USDC], OloOps.fokW(true, b2, 0, b2 - amt), ask);
        p = _plan(
            a[T2],
            address(usdc),
            address(weth),
            cost + cost / 100,
            amt,
            _legs1(cw, OloOps.fokW(true, b2, 0, b2 - amt), ask)
        );
        _swap(T1, 0, p, cost, bought, none, "R2");

        // R3: exact in, spend up to 1,000.123456 USDC in quote mode, FOK at the larger of what it leaves and the ask's
        // stop bound: what it pays is charged
        amt = 1_000_123_456;
        (uint256 got, uint256 paid) = _sim(cfg[WETH_USDC], OloOps.quoteW(true, amt, 0), ask);
        p = _plan(
            a[T3],
            address(usdc),
            address(weth),
            amt,
            got,
            _legs1(
                cw,
                OloOps.takeW(
                    true, amt, OloOps.QUOTE | OloOps.FOK, _max(amt - paid, _stopOf(cfg[WETH_USDC], ask, true))
                ),
                ask
            )
        );
        _swap(T3, 0, p, paid, got, none, "R3");

        // R4: exact out, receive at least 2,000 USDC: a quote-mode sell of the widest budget, up to the request plus
        // the bid's stop bound, that sells as A' (the smallest budget receiving it) does; all it receives delivered
        amt = 2_000e6;
        (uint256 a4, uint256 sold, uint256 r4) = _sellFor(cfg[WETH_USDC], amt, bid);
        require(a4 != 0, "devnet: R4's budget");
        (a4, sold, r4) = _sellBudget(cfg[WETH_USDC], a4, amt, amt + _stopOf(cfg[WETH_USDC], bid, false), bid);
        p = _plan(
            a[T3],
            address(weth),
            address(usdc),
            sold * 2,
            amt,
            _legs1(cw, OloOps.takeW(false, a4, OloOps.QUOTE | OloOps.FOK, a4 - amt), bid)
        );
        _swap(T3, 0, p, sold, r4, none, "R4");

        _routerTwoHops(cu, cw, ask);

        // an absorber: exactly 1,234,567,891 USDT, 1,234,567,890 at the q 1 ask and the last wei at the q 0 one
        amt = 1_234_567_891;
        bytes memory both = OloOps.poolList(bytes.concat(OloOps.poolEntry(61, U + 10), OloOps.poolEntry(62, U + 11)));
        (, cost) = _sim(cfg[USDT_USDC], OloOps.fokW(true, amt, 0, 0), both);
        p = _plan(a[T1], address(usdc), address(usdt), cost + 1e6, amt, _legs1(cu, OloOps.fokW(true, amt, 0, 0), both));
        _swap(T1, 0, p, cost, amt, none, "absorber");

        _routerEth(cw, bid, ask, unit);

        // a permit: T2 never approved the router
        amt = 100e6;
        (got, paid) = _sim(cfg[WETH_USDC], OloOps.quoteW(true, amt, 0), ask);
        p = _plan(
            a[T2],
            address(usdc),
            address(weth),
            amt,
            got,
            _legs1(
                cw,
                OloOps.takeW(
                    true, amt, OloOps.QUOTE | OloOps.FOK, _max(amt - paid, _stopOf(cfg[WETH_USDC], ask, true))
                ),
                ask
            )
        );
        uint256 deadline = block.timestamp + 1 days;
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(pk[T2], usdc.digest(a[T2], router, p.amountIn, usdc.nonces(a[T2]), deadline));
        Leg memory l = p.legs[0];
        bytes memory data = abi.encodeCall(
            IOloRouter.swapWithPermit,
            (
                l.c,
                l.params,
                _amountsOf(p),
                _destOf(p),
                l.list,
                IOloRouter.Permit(address(usdc), p.amountIn, deadline, v, r, s)
            )
        );
        _swapCall(T2, 0, data, p, paid, got, none, "a permit");

        // sweeps, by a trader (anyone may), each to the book's fee recipient: the router's WETH account, a mis-sent
        // WBTC (wallet only), the USDC the routes kept, native ETH (none: the router passes on every unwrap)
        _as(T1);
        wbtc.transfer(router, 777);
        _sweep(address(weth), book.balanceOf(wethId, router), 0);
        _sweep(address(wbtc), 0, 777);
        _sweep(address(usdc), book.balanceOf(usdcId, router), 0);
        _sweep(address(0), 0, 0);
    }

    /// Two hops USDT -> USDC -> WETH: exact in (hop 0 sells the executable USDT, hop 1 buys with all the USDC in
    /// quote mode, auto, its tolerance the larger of what it is expected to leave and its stop bound, which the router
    /// keeps) and exact out (hop 1 buys B' of WETH; hop 0 sells USDT in quote mode for 1% more USDC than hop 1 needs,
    /// its budget widened up to that plus the bid's stop bound: the pad comes back to the sender, only the rounding dust
    /// of the unpadded request is kept).
    function _routerTwoHops(uint256 cu, uint256 cw, bytes memory ask) internal {
        bytes memory usdtBid = _ids(60, U - 10);
        // exact in: 1,000.123457 USDT, E = 1,000.12345 (q 1: a unit is 10 wei)
        uint256 amt = 1_000_123_457;
        uint256 unit = _unitOf(cfg[USDT_USDC], 60);
        uint256 e = amt / unit * unit;
        (, uint256 r0) = _sim(cfg[USDT_USDC], OloOps.fokW(false, e, 0, 0), usdtBid);
        (uint256 got, uint256 p1) = _sim(cfg[WETH_USDC], OloOps.quoteW(true, r0, 0), ask);
        uint256 left = r0 - p1;
        // the stop bound of a quote-mode buy at the ask: a unit's exact quote with the fee, rounded up
        uint256 stop = _stopOf(cfg[WETH_USDC], ask, true);
        uint256 maxLeft = left > stop ? left : stop;
        Leg[] memory legs = new Leg[](2);
        legs[0] = Leg(cu, OloOps.fokW(false, e, 0, 0), usdtBid);
        legs[1] = Leg(cw, OloOps.takeW(true, 0, OloOps.QUOTE | OloOps.FOK, maxLeft), ask);
        Plan memory p = _plan(a[T1], address(usdt), address(weth), amt, got, legs);
        p.keep[0] = maxLeft;
        _swap(T1, 0, p, e, got, _kept(address(usdc), left), "two hops, exact in");

        // exact out: exactly 0.333333333333333333 WETH
        amt = 333_333_333_333_333_333;
        unit = _unitOf(cfg[WETH_USDC], 51);
        uint256 b1 = _divUp(amt, unit) * unit;
        (, uint256 need) = _sim(cfg[WETH_USDC], OloOps.fokW(true, b1, 0, b1 - amt), ask);
        (uint256 a0,, uint256 r) = _sellFor(cfg[USDT_USDC], need, usdtBid);
        (uint256 padded,, uint256 rp) = _sellFor(cfg[USDT_USDC], need + need / 100, usdtBid);
        require(a0 != 0 && padded != 0 && rp > r, "devnet: the two-hop exact out's budgets");
        uint256 sold;
        (padded, sold,) = _sellBudget(
            cfg[USDT_USDC], padded, need, need + need / 100 + _stopOf(cfg[USDT_USDC], usdtBid, false), usdtBid
        );
        legs = new Leg[](2);
        legs[0] = Leg(cu, OloOps.takeW(false, padded, OloOps.QUOTE | OloOps.FOK, padded - need), usdtBid);
        legs[1] = Leg(cw, OloOps.fokW(true, b1, 0, b1 - amt), ask);
        p = _plan(a[T1], address(usdt), address(weth), sold + 1e6, amt, legs);
        p.keep[0] = r - need;
        // the pad comes back to the sender; the unpadded request's dust is kept
        _swap(T1, 0, p, sold, b1, _kept(address(usdc), r - need), "two hops, exact out");
    }

    /// Native ETH: in (exact in, the residual ETH given back), in for an exact quote amount (a quote-mode sell of the
    /// widest budget that sells as A' does, the unused ETH given back to the sender) and out (exact out, unwrapped to
    /// another address).
    function _routerEth(uint256 cw, bytes memory bid, bytes memory ask, uint256 unit) internal {
        Kept[] memory none = new Kept[](0);
        uint256 amt = 0.123456789123456789 ether;
        uint256 e = amt / unit * unit;
        (, uint256 out) = _sim(cfg[WETH_USDC], OloOps.fokW(false, e, 0, 0), bid);
        Plan memory p =
            _plan(a[T3], address(weth), address(usdc), amt, out, _legs1(cw, OloOps.fokW(false, e, 0, 0), bid));
        _swap(T3, amt, p, e, out, none, "ETH in");

        amt = 750e6;
        (uint256 budget, uint256 sold, uint256 got) = _sellFor(cfg[WETH_USDC], amt, bid);
        require(budget != 0, "devnet: the ETH-in exact out's budget");
        (budget, sold, got) = _sellBudget(cfg[WETH_USDC], budget, amt, amt + _stopOf(cfg[WETH_USDC], bid, false), bid);
        uint256 value = sold + 0.05 ether;
        p = _plan(
            a[T3],
            address(weth),
            address(usdc),
            value,
            amt,
            _legs1(cw, OloOps.takeW(false, budget, OloOps.QUOTE | OloOps.FOK, budget - amt), bid)
        );
        _swap(T3, value, p, sold, got, none, "ETH in, exact out");

        amt = 0.111111111111111111 ether;
        uint256 b = _divUp(amt, unit) * unit;
        (, uint256 cost) = _sim(cfg[WETH_USDC], OloOps.fokW(true, b, 0, b - amt), ask);
        // not the sender: its native balance grows by exactly what it receives
        p = _plan(
            a[T2], address(usdc), address(weth), cost + 1e6, amt, _legs1(cw, OloOps.fokW(true, b, 0, b - amt), ask)
        );
        p.unwrapOut = true;
        _swap(T3, 0, p, cost, b, none, "ETH out");
    }

    /// The router's sweep of `token`, by a trader (anyone may), to the book's fee recipient: `account` from its book
    /// account and `wallet` from its wallet (native ETH for token 0), both to `to`.
    function _sweep(address token, uint256 account, uint256 wallet) internal {
        address to = book.feeRecipient();
        uint256 before = token == address(0) ? 0 : IERC20Minimal(token).balanceOf(to);
        _as(T1);
        (uint256 acct, uint256 wal) = IOloRouter(router).sweepToFees(token);
        require(acct == account && wal == wallet, "devnet: a sweep takes the router's whole account and wallet");
        if (token == address(0)) {
            require(router.balance == 0, "devnet: the router's native ETH swept");
        } else {
            require(IERC20Minimal(token).balanceOf(to) - before == acct + wal, "devnet: the sweep's destination");
            uint256 id = book.tokenId(token);
            require(id == 0 || book.balanceOf(id, router) == 0, "devnet: the router's account swept");
            require(IERC20Minimal(token).balanceOf(router) == 0, "devnet: the router's wallet swept");
        }
        console2.log("router sweep: account / wallet", acct, wal);
    }

    /// 10^q of the order in a position (its word's q, 2).
    function _unitOf(MarketWord c, uint32 pos) internal view returns (uint256) {
        return 10 ** ((book.orderWord(c, pos) >> 26) & 0x7f);
    }

    /// A unit's stop bound in quote mode at an order of `q` at `tick` (OLO_INDEXING 3): with c = 10^q x P(t) the unit's
    /// exact quote, a buy's c x (1 + f) rounded up, a sell's c x (1 - f) rounded up, plus 1.
    function _unitStop(MarketWord c, uint256 q, uint256 tick, bool buy) internal pure returns (uint256) {
        uint256 d = tick / 900_000;
        uint256 ppm = c.feePpm();
        uint256 num = 10 ** q * (100_000 + tick % 900_000) * (buy ? 1e6 + ppm : 1e6 - ppm);
        uint256 den = 1e6 * (d >= 43 ? 1 : 10 ** (43 - d));
        if (d > 43) num *= 10 ** (d - 43);
        return _divUp(num, den) + (buy ? 0 : 1);
    }

    /// The stop bound of a take list (the SDK's): the largest unit stop over the orders it names that rest on the side
    /// the take consumes, each at its tick and q now (pool entries and batch groups, OLO_INDEXING 3.1).
    function _stopOf(MarketWord c, bytes memory list, bool buy) internal view returns (uint256 b) {
        uint256 i;
        while (i + 3 <= list.length) {
            uint256 j = i + 3;
            uint256 end = j + _be(list, i + 1, 2);
            if (uint8(list[i]) == 0) {
                for (; j + 8 <= end; j += 8) {
                    uint256 w = book.orderWord(c, uint32(_be(list, j, 4)));
                    if ((w >> 33) & (1 << 30) - 1 == 0 || (w >> 93) & 1 == (buy ? 1 : 0)) continue;
                    b = _max(b, _unitStop(c, (w >> 26) & 0x7f, w & (1 << 26) - 1, buy));
                }
            } else {
                while (j + 23 <= end) {
                    (uint256 w,) = book.batchOf(c, address(uint160(_be(list, j, 20))), uint16(_be(list, j + 20, 2)));
                    uint256 mask = uint8(list[j + 22]);
                    j += 23;
                    for (uint256 k; k < 4; ++k) {
                        if (mask >> k & 1 == 0) continue;
                        j += 4;
                        (uint256 tick, uint256 q, uint256 open) = BatchView.subOf(w, k);
                        if (open != 0 && (w & 1 == 1) != buy) b = _max(b, _unitStop(c, q, tick, buy));
                    }
                }
            }
            i = end;
        }
    }

    /// The budget a quote-mode sell receiving exactly `want` sends (the SDK's), from A' (`lo`, the smallest budget
    /// receiving it): the widest budget, up to `want` plus the list's stop bound, that sells as A' does, raised to
    /// `want` plus the smallest stop bound of the listed bids the walk there leaves units of (`_keptStop`) where the
    /// raised walk still receives `want` (a sell's proceeds can fall a wei as its budget grows) and sells no more base,
    /// or receives no more past it than a one-tick better price adds to its fills, so a book that moved while that bid
    /// keeps units leaves at most the tolerance (OLO_INDEXING 6); with what it sells and receives there.
    function _sellBudget(MarketWord c, uint256 lo, uint256 want, uint256 hi, bytes memory list)
        internal
        returns (uint256 budget, uint256 sold, uint256 got)
    {
        budget = _widestSell(c, lo, hi, list);
        (sold, got) = _sim(c, OloOps.quoteW(false, budget, 0), list);
        for (uint256 k; k < 4; ++k) {
            (uint256 kept, uint256 worth) = _keptStop(c, budget, list);
            if (kept == 0 || want + kept <= budget) break;
            (uint256 s, uint256 g) = _sim(c, OloOps.quoteW(false, want + kept, 0), list);
            if (s == 0 || g < want || (s > sold && g > got && (g - got) * 10 ** 43 > worth)) break;
            (budget, sold, got) = (want + kept, s, g);
        }
    }

    /// After the quote-mode sell of `budget` over `list` (the SDK's): the smallest unit stop of the listed bids it can
    /// fill (their tick at least the entry's) that keep units, 0 when there is none or the take reverts; and what a
    /// one-tick better price adds to its fills' exact quote, x 10^43 (a tick is 10^(decade - 43) a base wei).
    function _keptStop(MarketWord c, uint256 budget, bytes memory list) internal returns (uint256 b, uint256 worth) {
        (uint256[] memory before, uint256[] memory tq) = _listedBids(c, list);
        uint256 snap = vm.snapshotState();
        vm.prank(a[T2]);
        try book.take(OloOps.key(c), list, OloOps.tagW(c, OloOps.quoteW(false, budget, 0))) {
            (uint256[] memory open, uint256[] memory tqAfter) = _listedBids(c, list);
            for (uint256 i; i < open.length; ++i) {
                uint256 q = tq[i] >> 26;
                worth += (before[i] - open[i]) * 10 ** q * 10 ** ((tq[i] & (1 << 26) - 1) / 900_000);
                if (open[i] == 0) continue;
                uint256 x = _unitStop(c, tqAfter[i] >> 26, tqAfter[i] & (1 << 26) - 1, false);
                if (b == 0 || x < b) b = x;
            }
        } catch {}
        vm.revertToState(snap);
    }

    /// Every entry of `list` in list order: the open units of a bid a sell can fill there (its tick at least the
    /// entry's; 0 for anything else), and its tick | q << 26.
    function _listedBids(MarketWord c, bytes memory list)
        internal
        view
        returns (uint256[] memory open, uint256[] memory tq)
    {
        open = new uint256[](list.length / 4);
        tq = new uint256[](list.length / 4);
        uint256 n;
        uint256 i;
        while (i + 3 <= list.length) {
            uint256 j = i + 3;
            uint256 end = j + _be(list, i + 1, 2);
            if (uint8(list[i]) == 0) {
                for (; j + 8 <= end; j += 8) {
                    uint256 w = book.orderWord(c, uint32(_be(list, j, 4)));
                    uint256 tick = w & (1 << 26) - 1;
                    tq[n] = tick | ((w >> 26) & 0x7f) << 26;
                    if ((w >> 93) & 1 == 1 && tick >= _be(list, j + 4, 4)) open[n] = (w >> 33) & (1 << 30) - 1;
                    ++n;
                }
            } else {
                while (j + 23 <= end) {
                    (uint256 w,) = book.batchOf(c, address(uint160(_be(list, j, 20))), uint16(_be(list, j + 20, 2)));
                    uint256 mask = uint8(list[j + 22]);
                    j += 23;
                    for (uint256 k; k < 4; ++k) {
                        if (mask >> k & 1 == 0) continue;
                        uint256 entry = _be(list, j, 4);
                        j += 4;
                        (uint256 tick, uint256 q, uint256 o) = BatchView.subOf(w, k);
                        tq[n] = tick | q << 26;
                        if (w & 1 == 1 && tick >= entry) open[n] = o;
                        ++n;
                    }
                }
            }
            i = end;
        }
        assembly ("memory-safe") {
            mstore(open, n)
            mstore(tq, n)
        }
    }

    /// The largest quote-mode sell budget in [lo, hi] that sells and receives what `lo` does (the SDK widens A' so: a
    /// budget fills each listed order the most units it affords, in list order, so the fills hold on an interval).
    function _widestSell(MarketWord c, uint256 lo, uint256 hi, bytes memory list) internal returns (uint256) {
        (uint256 b0, uint256 q0) = _sim(c, OloOps.quoteW(false, lo, 0), list);
        while (lo < hi) {
            uint256 x = (lo + hi + 1) / 2;
            (uint256 b, uint256 q) = _sim(c, OloOps.quoteW(false, x, 0), list);
            if (b == b0 && q == q0) lo = x;
            else hi = x - 1;
        }
        return lo;
    }

    /// `n` bytes of `b` from `from`, big-endian.
    function _be(bytes memory b, uint256 from, uint256 n) internal pure returns (uint256 v) {
        for (uint256 k; k < n; ++k) {
            v = v << 8 | uint8(b[from + k]);
        }
    }

    function _max(uint256 x, uint256 y) internal pure returns (uint256) {
        return x > y ? x : y;
    }

    /// A take of the version `c` names (K and its tag) simulated as T2 (funded in every token's account) on this
    /// chain's state, undone after: what it fills and pays or receives (0, 0 when it reverts).
    function _sim(MarketWord c, uint256 params, bytes memory list) internal returns (uint256 base, uint256 quote) {
        uint256 snap = vm.snapshotState();
        vm.prank(a[T2]);
        try book.take(OloOps.key(c), list, OloOps.tagW(c, params)) returns (uint256 b, uint256 q) {
            (base, quote) = (b, q);
        } catch {}
        vm.revertToState(snap);
    }

    /// A' of OLO_INDEXING 6 over `list`: the smallest quote-mode sell budget that receives at least `want` quote wei,
    /// with the base it sells and what it receives; (0, 0, 0) when twice `want` receives less than `want` or no budget
    /// up to `want` + 100,000 does (what a sell receives is not monotone by a wei here and there: step up from `want`;
    /// a budget receives at most itself and falls short of it by less than a unit's quote at the order it stops at).
    function _sellFor(MarketWord c, uint256 want, bytes memory list)
        internal
        returns (uint256 budget, uint256 sold, uint256 got)
    {
        (, uint256 most) = _sim(c, OloOps.quoteW(false, 2 * want, 0), list);
        if (most < want) return (0, 0, 0);
        for (budget = want; budget <= want + 100_000; ++budget) {
            (sold, got) = _sim(c, OloOps.quoteW(false, budget, 0), list);
            if (got >= want) return (budget, sold, got);
        }
        return (0, 0, 0);
    }

    function _legs1(uint256 c, uint256 params, bytes memory list) internal pure returns (Leg[] memory l) {
        l = new Leg[](1);
        l[0] = Leg(c, params, list);
    }

    /// One (token, amount), none when the amount is 0.
    function _kept(address token, uint256 amount) internal pure returns (Kept[] memory k) {
        k = new Kept[](amount == 0 ? 0 : 1);
        if (amount != 0) k[0] = Kept(token, amount);
    }

    /// A swap of `legs` to `recipient`, keeping nothing of any leg's output (set `keep` for a route's).
    function _plan(
        address recipient,
        address tokenIn,
        address tokenOut,
        uint256 amountIn,
        uint256 amountOut,
        Leg[] memory legs
    ) internal pure returns (Plan memory) {
        return Plan(tokenIn, tokenOut, amountIn, amountOut, recipient, false, legs, new uint256[](legs.length));
    }

    /// A plan's `amounts`: amountIn (bits 0-127) | amountOut (bits 128-255).
    function _amountsOf(Plan memory p) internal pure returns (uint256) {
        return p.amountIn | (p.amountOut << 128);
    }

    /// A plan's `dest`: the recipient | the deadline, a day from now (bits 160-223) | UNWRAP_OUT (bit 255).
    function _destOf(Plan memory p) internal view returns (uint256) {
        return uint256(uint160(p.recipient)) | ((block.timestamp + 1 days) << 160) | (p.unwrapOut ? 1 << 255 : 0);
    }

    /// The `swapRoute` hops of a plan, packed (C | take | keep 14 bytes | the list's length 2 bytes | the list): the
    /// first leg FROM_PAYER, the last TO_RECIPIENT, each with its keep.
    function _hopsOf(Plan memory p) internal view returns (bytes memory hops) {
        uint256 n = p.legs.length;
        uint256 fromPayer = 1 << 198; // FROM_PAYER
        uint256 toRecipient = 1 << 199; // TO_RECIPIENT
        for (uint256 i; i < n; ++i) {
            Leg memory l = p.legs[i];
            uint256 take = l.params | (i == 0 ? fromPayer : 0) | (i == n - 1 ? toRecipient : 0);
            hops = bytes.concat(hops, abi.encodePacked(l.c, take, uint112(p.keep[i]), uint16(l.list.length), l.list));
        }
    }

    /// The router call of `p`: `swap` for one leg, `swapRoute` for several.
    function _callOf(Plan memory p) internal view returns (bytes memory) {
        if (p.legs.length == 1) {
            Leg memory l = p.legs[0];
            return abi.encodeCall(IOloRouter.swap, (l.c, l.params, _amountsOf(p), _destOf(p), l.list));
        }
        return abi.encodeCall(IOloRouter.swapRoute, (_amountsOf(p), _destOf(p), _hopsOf(p)));
    }

    /// `p` from `who` with `value` wei of native ETH, required to execute as simulated (`_swapCall`).
    function _swap(
        uint256 who,
        uint256 value,
        Plan memory p,
        uint256 charged,
        uint256 delivered,
        Kept[] memory kept,
        string memory label
    ) internal {
        _swapCall(who, value, _callOf(p), p, charged, delivered, kept, label);
    }

    /// The router call `data` (`p`'s swap, swapRoute or swapWithPermit) from `who` with `value` wei, required to
    /// execute as simulated (OLO_ROUTER.md: quote = execution on an unchanged book): it returns `charged` and
    /// `delivered`, logs nothing of the router's, grows the router's book account by exactly `kept` per token, its
    /// wallet and native balance untouched; the sender's wallet pays `charged` of tokenIn (none of it in native ETH,
    /// whose unused part goes back), and the recipient's wallet (its native balance when unwrapped) grows by
    /// `delivered`.
    function _swapCall(
        uint256 who,
        uint256 value,
        bytes memory data,
        Plan memory p,
        uint256 charged,
        uint256 delivered,
        Kept[] memory kept,
        string memory label
    ) internal {
        uint256 n = book.tokenCount() - idBase;
        uint256[] memory held = new uint256[](2 * n);
        for (uint256 i; i < n; ++i) {
            held[2 * i] = book.balanceOf(idBase + 1 + i, router);
            held[2 * i + 1] = IERC20Minimal(book.tokenAddr(idBase + 1 + i)).balanceOf(router);
        }
        address sender = a[who];
        uint256 inBefore = IERC20Minimal(p.tokenIn).balanceOf(sender);
        uint256 outBefore = p.unwrapOut ? p.recipient.balance : IERC20Minimal(p.tokenOut).balanceOf(p.recipient);
        vm.recordLogs();
        _as(who);
        (bool ok, bytes memory ret) = router.call{value: value}(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
        (uint256 c, uint256 r) = abi.decode(ret, (uint256, uint256));
        string memory what = string.concat("devnet: router swap ", label);
        require(c == charged && r == delivered, string.concat(what, ": charged and delivered as simulated"));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            require(logs[i].emitter != router, string.concat(what, ": the router logs nothing for a swap"));
        }
        for (uint256 j; j < n; ++j) {
            uint256 id = idBase + 1 + j;
            address t = book.tokenAddr(id);
            uint256 k;
            for (uint256 i; i < kept.length; ++i) {
                if (kept[i].token == t) k += kept[i].amount;
            }
            require(book.balanceOf(id, router) == held[2 * j] + k, string.concat(what, ": the account grows by kept"));
            require(IERC20Minimal(t).balanceOf(router) == held[2 * j + 1], string.concat(what, ": the wallet unmoved"));
        }
        require(router.balance == 0, string.concat(what, ": no native ETH stays"));
        uint256 inAfter = IERC20Minimal(p.tokenIn).balanceOf(sender);
        if (value != 0) {
            require(inAfter == inBefore, string.concat(what, ": an ETH payer's WETH unmoved"));
        } else {
            require(inBefore - inAfter == c, string.concat(what, ": the sender pays what it was charged"));
        }
        uint256 outAfter = p.unwrapOut ? p.recipient.balance : IERC20Minimal(p.tokenOut).balanceOf(p.recipient);
        if (!p.unwrapOut || p.recipient != sender) {
            require(outAfter - outBefore == r, string.concat(what, ": the recipient receives what was delivered"));
        }
        console2.log(string.concat("router swap: ", label, ", charged / received"), c, r);
    }

    /// `a / b` rounded up.
    function _divUp(uint256 a, uint256 b) internal pure returns (uint256) {
        return a / b + (a % b == 0 ? 0 : 1);
    }
}
