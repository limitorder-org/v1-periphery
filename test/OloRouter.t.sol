// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Vm} from "forge-std/Vm.sol";
import {RouterBase} from "./RouterBase.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {MockPermitERC20} from "../script/olo/MockPermitERC20.sol";
import {MockWETH} from "../script/olo/MockWETH.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {ReentrantToken} from "olobook/test/utils/HostileTokens.sol";
import {OloRouter} from "../src/router/OloRouter.sol";
import {IOloRouter} from "../src/router/IOloRouter.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {MarketLib, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;

/// A token whose transfer fee can be switched on after the book took it in (USDT has such a switch); transferFrom
/// stays fee-free, so the book's pulls pass its fee-on-transfer check.
contract SwitchFeeToken {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    uint8 public constant decimals = 6;
    uint256 public feeBps;

    function setFee(uint256 bps) external {
        feeBps = bps;
    }

    function mint(address to, uint256 a) external {
        balanceOf[to] += a;
    }

    function approve(address s, uint256 a) external returns (bool) {
        allowance[msg.sender][s] = a;
        return true;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        uint256 f = a * feeBps / 10_000;
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a - f;
        return true;
    }

    function transferFrom(address f, address to, uint256 a) external returns (bool) {
        uint256 al = allowance[f][msg.sender];
        if (al != type(uint256).max) allowance[f][msg.sender] = al - a;
        balanceOf[f] -= a;
        balanceOf[to] += a;
        return true;
    }
}

/// OloRouter paid by callback: `swap` (one take) and `swapRoute` (hops chained through the router's book account),
/// their permit entries, validation, native ETH, versions, sweep and ownership. Every swap that runs goes through
/// `_swapAs` or `_routeAs`, which check it against the balances: the payer pays what the router charged, the recipient
/// gets what it received, the router's wallets do not move, its book account only by a route's signed keep, and the
/// router logs nothing.
contract OloRouterTest is RouterBase {
    /// A sell of base into oBid in whole lots (q 4): it receives 2,602,452 quote at the bid's 50 ppm.
    uint256 constant E = 1_110_000;
    uint256 constant E_OUT = 2_602_452;

    function setUp() public {
        _setUpRouter();
    }

    function _sellE() internal view returns (Swap memory) {
        return _sw(address(base), address(quote), E, E_OUT, c, _fok(false, E, 0, 0), _l(oBid));
    }

    // ================================================================ swap

    /// Exact in, a base-mode sell: the payer pays exactly what the take sold, the recipient gets the bid's quote.
    function test_swap_sell_exact_in() public {
        (uint256 charged, uint256 received) = _swapAs(alice, _sellE(), 0);
        assertEq(charged, E);
        assertEq(received, E_OUT);
    }

    /// An auto amount (0) sells amountIn.
    function test_swap_auto_amount_is_amountIn() public {
        Swap memory s = _sellE();
        s.take = _fok(false, 0, 0, 0);
        (uint256 charged, uint256 received) = _swapAs(alice, s, 0);
        assertEq(charged, E);
        assertEq(received, E_OUT);
    }

    /// Exact out, a base-mode buy: the recipient gets exactly the base bought, the payer pays its cost and no more (the
    /// callback pulls what the take paid, so nothing is left to refund).
    function test_swap_buy_exact_out_pulls_only_the_cost() public {
        uint256 bp = 2e12;
        (uint256 charged, uint256 received) =
            _swapAs(alice, _sw(address(quote), address(base), 1e30, bp, c, _fok(true, bp, 0, 0), _l(oAsk)), 0);
        assertEq(received, bp);
        assertGt(charged, 0);
    }

    /// Quote mode both ways: a buy spending a quote budget, and a sell sized by the quote it receives.
    function test_swap_quote_modes() public {
        (uint256 charged, uint256 received) =
            _swapAs(alice, _sw(address(quote), address(base), E_OUT, 1, c, OloOps.takeW(true, E_OUT, QM), _l(oAsk)), 0);
        assertLe(charged, E_OUT);
        assertGt(received, 0);
        (charged, received) = _swapAs(
            alice, _sw(address(base), address(quote), 1e30, 1, c, OloOps.takeW(false, 2_000_000, QM), _l(oBid)), 0
        );
        assertGt(charged, 0);
        assertGt(received, 0);
    }

    /// Fill-or-kill with maxLeft: what is left of the amount within maxLeft passes, beyond it reverts.
    function test_swap_fill_or_kill() public {
        Swap memory s = _sellE();
        s.amountIn = E + 5_000;
        s.take = _fok(false, E + 5_000, 0, 5_000); // the unit is 10,000 wei: 5,000 stays unsold
        (uint256 charged,) = _swapAs(alice, s, 0);
        assertEq(charged, E);
        s.take = _fok(false, E + 5_000, 0, 4_999);
        vm.prank(alice);
        vm.expectRevert(IOloBookBase.FokNotFilled.selector);
        _send(router, _swapData(s), 0);
    }

    function test_swap_charge_above_amountIn_reverts() public {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.HopOverspent.selector, 0));
        _send(router, _swapData(_sw(address(quote), address(base), 1, 2e12, c, _fok(true, 2e12, 0, 0), _l(oAsk))), 0);
    }

    /// The minimum output is what the take delivered (the book's amount); exact out below its amount is the same check.
    function test_swap_below_amountOut_reverts() public {
        Swap memory s = _sellE();
        s.amountOut = E_OUT + 1;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.InsufficientOutput.selector, E_OUT, E_OUT + 1));
        _send(router, _swapData(s), 0);
        s = _sw(address(quote), address(base), 1e30, E + 10_000, c, OloOps.takeW(true, E, 0), _l(oAsk));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.InsufficientOutput.selector, E, E + 10_000));
        _send(router, _swapData(s), 0);
    }

    /// Native ETH in pays WETH only: a take whose input is base, sent with msg.value == amountIn, is refused when the
    /// book asks for base.
    function test_swap_eth_in_pays_weth_only() public {
        Swap memory s = _sellE();
        vm.deal(alice, E);
        vm.prank(alice);
        vm.expectRevert(IOloRouter.BadCallback.selector);
        _send(router, _swapData(s), E);
    }

    /// The packed words: amountOut in amounts' top 128 bits, dest's bits 224-254 not read, the deadline in bits
    /// 160-223 (block.timestamp itself passes).
    function test_swap_packed_words() public {
        Swap memory s = _sellE();
        bytes memory data = abi.encodeCall(
            IOloRouter.swap,
            (
                s.c,
                s.take,
                _amounts(E, E_OUT),
                _dest(rcpt, block.timestamp, false) | (uint256(0x7fffffff) << 224),
                s.list
            )
        );
        uint256 q0 = quote.balanceOf(rcpt);
        vm.prank(alice);
        (uint256 charged, uint256 received) = _send(router, data, 0);
        assertEq(charged, E);
        assertEq(received, E_OUT);
        assertEq(quote.balanceOf(rcpt) - q0, E_OUT);
    }

    /// The callback answers only the book, only inside a swap.
    function test_callback_only_from_the_book_inside_a_swap() public {
        vm.prank(alice);
        vm.expectRevert(IOloRouter.BadCallback.selector);
        router.oloPayCallback(address(base), 1);
        vm.prank(address(book));
        vm.expectRevert(IOloRouter.BadCallback.selector);
        router.oloPayCallback(address(base), 1);
    }

    /// The lock is released after each swap: two in one transaction.
    function test_swap_twice() public {
        _swapAs(alice, _sellE(), 0);
        _swapAs(alice, _sellE(), 0);
    }

    /// amountIn 0 with an auto amount is a take of nothing: the book refuses it.
    function test_swap_zero_amount_in() public {
        Swap memory s = _sellE();
        (s.amountIn, s.amountOut, s.take) = (0, 0, OloOps.takeW(false, 0, 0));
        vm.prank(alice);
        vm.expectRevert(IOloBookBase.ZeroSize.selector);
        _send(router, _swapData(s), 0);
    }

    /// Tokens sent to the router's wallet, and a standing balance in its book account, are never what a swap spends.
    function test_router_balances_are_left_alone() public {
        base.mint(address(router), 5e6);
        quote.mint(address(router), 5e6);
        _deposit(address(base), 3e6);
        _swapAs(alice, _sellE(), 0);
        _routeAs(alice, _twoHops(0), 0);
    }

    /// OLO_ROUTER.md's recipes, to the wei (an ask and a bid of 5e12, q 4, at P 2.34567 and 2.34467, 50 ppm): exact in
    /// selling 1,111,000 B pays E = 1,110,000; exact out buying exactly 1,111,000 B buys B' = 1,120,000 for 2,627,283
    /// Q, all of it delivered; spending 1,111,000 Q in quote mode pays its fixed point 1,102,521 for 470,000 B;
    /// receiving 1,111,000 Q from a quote-mode sell of the budget 1,134,447 sells 480,000 B for 1,125,384 Q.
    function test_recipes() public {
        (uint256 charged, uint256 received) = _swapAs(
            alice, _sw(address(base), address(quote), 1_111_000, 0, c, _fok(false, 1_110_000, 0, 0), _l(oBid)), 0
        );
        assertEq(charged, 1_110_000);
        assertEq(received, 2_602_452);
        (charged, received) = _swapAs(
            alice,
            _sw(address(quote), address(base), 2_700_000, 1_111_000, c, _fok(true, 1_120_000, 0, 9_000), _l(oAsk)),
            0
        );
        assertEq(charged, 2_627_283);
        assertEq(received, 1_120_000);
        (charged, received) = _swapAs(
            alice, _sw(address(quote), address(base), 1_111_000, 0, c, _fok(true, 1_111_000, QM, 23_458), _l(oAsk)), 0
        );
        assertEq(charged, 1_102_521);
        assertEq(received, 470_000);
        (charged, received) = _swapAs(
            alice,
            _sw(address(base), address(quote), 500_000, 1_111_000, c, _fok(false, 1_134_447, QM, 23_447), _l(oBid)),
            0
        );
        assertEq(charged, 480_000);
        assertEq(received, 1_125_384);
    }

    // ================================================================ native ETH

    /// ETH in: the book takes what the take sold, wrapped as it pays; the rest of msg.value goes back as ETH.
    function test_swap_eth_in_refunds_what_the_book_did_not_take() public {
        uint256 v = 1_234_567_890_123_456_789;
        uint256 take = 1_234_567_890_000_000_000;
        (uint256 charged, uint256 received) =
            _swapAs(alice, _sw(address(weth), address(quote), v, 1, cW, _fok(false, take, 0, 0), _l(oWB)), v);
        assertEq(charged, take);
        assertGt(received, 0);
    }

    /// ETH out: the recipient gets exactly the WETH bought, as ETH.
    function test_swap_eth_out() public {
        uint256 wp = 1_234_567_900_000_000_000;
        Swap memory s = _sw(address(quote), address(weth), 1e30, wp, cW, _fok(true, wp, 0, 0), _l(oWA));
        s.unwrapOut = true;
        (, uint256 received) = _swapAs(alice, s, 0);
        assertEq(received, wp);
    }

    /// A route paid in ETH: ETH -> Q -> C; the ETH the first hop does not take goes back.
    function test_route_eth_in() public {
        uint256 v = 2e18;
        Route memory r = _rt(
            address(weth),
            address(tokC),
            v,
            1,
            _hops(
                _rh(cW, OloOps.takeW(false, 1e18, 0), true, false, 0, _l(oWB)),
                _rh(cN, OloOps.takeW(true, 0, QM), false, true, 0, _l(oC))
            )
        );
        (uint256 charged,) = _routeAs(alice, r, v);
        assertGt(charged, 0);
        assertLe(charged, 1e18);
    }

    /// A route delivering ETH: C -> Q -> ETH, unwrapped.
    function test_route_eth_out() public {
        Rest memory bidC = _rest(cN, true, TC - 1_000, 5e12);
        Route memory r = _rt(
            address(tokC),
            address(weth),
            1e12,
            1,
            _hops(
                _rh(cN, OloOps.takeW(false, 1e12, 0), true, false, 0, _l(bidC)),
                _rh(cW, OloOps.takeW(true, 0, QM), false, true, 0, _l(oWA))
            )
        );
        r.unwrapOut = true;
        (, uint256 received) = _routeAs(alice, r, 0);
        assertGt(received, 0);
    }

    function test_no_weth_router() public {
        OloRouter r = _newRouter(address(0));
        assertEq(r.weth(), address(0));
        assertEq(r.book(), address(book));
        Swap memory s = _sellE();
        s.unwrapOut = true;
        vm.prank(alice);
        vm.expectRevert(IOloRouter.BadUnwrap.selector);
        _send(r, _swapData(s), 0);
        s.unwrapOut = false;
        vm.prank(alice);
        vm.expectRevert(IOloRouter.BadValue.selector);
        _send(r, _swapData(s), 1);
        (bool ok, bytes memory ret) = address(r).call{value: 1}("");
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(IOloRouter.NotWeth.selector));
        vm.expectRevert(IOloRouter.BadAddress.selector);
        new OloRouter(address(0), address(weth));
        vm.expectRevert(IOloRouter.BadAddress.selector);
        new OloRouter(alice, address(weth));
    }

    /// A router with WETH reads WETH's registry id at its construction: a WETH no listing registered yet is
    /// WethNotListed, and the router it would have been deploys once a market of it is listed.
    function test_a_router_needs_its_weth_listed() public {
        MockWETH fresh = new MockWETH();
        vm.expectRevert(IOloRouter.WethNotListed.selector);
        _newRouter(address(fresh));
        _list(address(fresh), address(quote), 300, 6, 1e6);
        OloRouter r = _newRouter(address(fresh));
        assertEq(r.weth(), address(fresh));
    }

    /// ETH from anyone but WETH is refused.
    function test_receive_only_from_weth() public {
        vm.prank(alice);
        (bool ok, bytes memory ret) = address(router).call{value: 1}("");
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(IOloRouter.NotWeth.selector));
    }

    // ================================================================ a recipient of 0: the sender

    /// What `data` sent by `who` to router `r` moves: `who`'s balance of `token` (0: ETH) after less before, and the
    /// router's returns.
    function _forSender(OloRouter r, address who, bytes memory data, address token)
        internal
        returns (uint256 gained, uint256 charged, uint256 got)
    {
        uint256 before = token == address(0) ? who.balance : MockERC20(token).balanceOf(who);
        vm.prank(who);
        (charged, got) = _send(r, data, 0);
        gained = (token == address(0) ? who.balance : MockERC20(token).balanceOf(who)) - before;
    }

    /// `zero` (a recipient of 0) does from the same state what `named` (`who` named) does, sent by `who` to router `r`:
    /// the same charge and output, all of it to `who`, nothing to address(0).
    function _zeroIsSender(OloRouter r, address who, bytes memory named, bytes memory zero, address token) internal {
        uint256 snap = vm.snapshotState();
        (uint256 gained, uint256 charged, uint256 got) = _forSender(r, who, named, token);
        vm.revertToState(snap);
        uint256 atZero = token == address(0) ? address(0).balance : MockERC20(token).balanceOf(address(0));
        (uint256 gained0, uint256 charged0, uint256 got0) = _forSender(r, who, zero, token);
        assertEq(charged0, charged, "charged");
        assertEq(got0, got, "received");
        assertEq(gained0, gained, "to the sender");
        assertGt(gained0, 0);
        assertEq(
            token == address(0) ? address(0).balance : MockERC20(token).balanceOf(address(0)), atZero, "nothing to 0"
        );
        vm.revertToState(snap);
    }

    function _zeroIsAlice(bytes memory named, bytes memory zero, address token) internal {
        _zeroIsSender(router, alice, named, zero, token);
    }

    /// A recipient of 0 is the sender on every entry, on a router with WETH and on one without (WETH 0, the deploy
    /// script's default), 16 cases: `swap`, `swapWithPermit`, `swapRoute` and `swapRouteWithPermit`, each sent with
    /// the sender named and with 0, deliver the same to the sender. A recipient compared with a router's WETH of 0
    /// would refuse every 0 there (BadRecipient).
    function test_aRecipientOf0IsTheSenderOnEveryEntry() public {
        MockPermitERC20 pt = new MockPermitERC20("Permit", "PRM", 6);
        MarketWord cp = _list(address(pt), address(quote), 50, 6, 1);
        Rest memory bid = _rest(cp, true, TB, 5e12);
        (address signer, uint256 pk) = makeAddrAndKey("signer");
        pt.mint(signer, 1e12);
        uint256 take = _fok(false, E, 0, 0);
        bytes memory hops = _packHops(_hops(_rh(cp, take, true, true, 0, _l(bid))));
        uint256 amounts = _amounts(E, E_OUT);
        OloRouter[2] memory routers = [router, _newRouter(address(0))];
        for (uint256 i; i < 2; ++i) {
            OloRouter r = routers[i];
            // the permit entries first, on a permit alone (nonce 0: each run starts from the same state)
            (uint8 v, bytes32 rs, bytes32 ss) = vm.sign(pk, pt.digest(signer, address(r), E, 0, block.timestamp));
            IOloRouter.Permit memory p = IOloRouter.Permit(address(pt), E, block.timestamp, v, rs, ss);
            bytes[2] memory data;
            for (uint256 k; k < 2; ++k) {
                uint256 dest = _dest(k == 0 ? signer : address(0), block.timestamp, false);
                data[k] =
                    abi.encodeCall(IOloRouter.swapWithPermit, (MarketWord.unwrap(cp), take, amounts, dest, _l(bid), p));
            }
            _zeroIsSender(r, signer, data[0], data[1], address(quote));
            for (uint256 k; k < 2; ++k) {
                data[k] = abi.encodeCall(
                    IOloRouter.swapRouteWithPermit,
                    (amounts, _dest(k == 0 ? signer : address(0), block.timestamp, false), hops, p)
                );
            }
            _zeroIsSender(r, signer, data[0], data[1], address(quote));
            // then the plain entries, on an approval
            uint256 snap = vm.snapshotState();
            vm.prank(signer);
            pt.approve(address(r), type(uint256).max);
            for (uint256 k; k < 2; ++k) {
                uint256 dest = _dest(k == 0 ? signer : address(0), block.timestamp, false);
                data[k] = abi.encodeCall(IOloRouter.swap, (MarketWord.unwrap(cp), take, amounts, dest, _l(bid)));
            }
            _zeroIsSender(r, signer, data[0], data[1], address(quote));
            for (uint256 k; k < 2; ++k) {
                data[k] = abi.encodeCall(
                    IOloRouter.swapRoute, (amounts, _dest(k == 0 ? signer : address(0), block.timestamp, false), hops)
                );
            }
            _zeroIsSender(r, signer, data[0], data[1], address(quote));
            vm.revertToState(snap);
        }
    }

    /// A recipient of 0 is the sender: a swap, a swap to native ETH and a route deliver to alice as when she names
    /// herself.
    function test_aRecipientOf0IsTheSender() public {
        Swap memory s = _sellE();
        s.recipient = alice;
        bytes memory named = _swapData(s);
        s.recipient = address(0);
        _zeroIsAlice(named, _swapData(s), address(quote));

        uint256 wp = 1_234_567_900_000_000_000;
        s = _sw(address(quote), address(weth), 1e30, wp, cW, _fok(true, wp, 0, 0), _l(oWA));
        s.unwrapOut = true;
        s.recipient = alice;
        named = _swapData(s);
        s.recipient = address(0);
        _zeroIsAlice(named, _swapData(s), address(0));

        Route memory r = _twoHops(0);
        r.recipient = alice;
        named = _routeData(r);
        r.recipient = address(0);
        _zeroIsAlice(named, _routeData(r), address(tokC));
    }

    // ================================================================ validation

    function test_validation() public {
        Swap memory s = _sellE();
        vm.startPrank(alice);
        s.deadline = block.timestamp - 1;
        vm.expectRevert(IOloRouter.Expired.selector);
        _send(router, _swapData(s), 0);
        s.deadline = block.timestamp;
        address[3] memory recipients = [address(router), address(book), address(weth)];
        for (uint256 k; k < 3; ++k) {
            s.recipient = recipients[k];
            vm.expectRevert(IOloRouter.BadRecipient.selector);
            _send(router, _swapData(s), 0);
        }
        s.recipient = rcpt;
        // an unwrap of a take that delivers quote: the router's WETH did not grow by what the book delivered
        s.unwrapOut = true;
        vm.expectRevert(IOloRouter.BadUnwrap.selector);
        _send(router, _swapData(s), 0);
        s.unwrapOut = false;
        vm.expectRevert(IOloRouter.BadValue.selector);
        _send(router, _swapData(s), 1); // amountIn != msg.value
        vm.stopPrank();
    }

    /// Take words the router refuses: a mode bit but QUOTE and FOK, a probe bit, an auto amount on the wrong side's
    /// mode, a tag (the router writes it), an auto amount past the take's amount field.
    function test_bad_takes() public {
        uint256[5] memory bad = [
            OloOps.takeW(false, E, OloOps.WALLET),
            OloOps.takeW(false, E, 0x10),
            OloOps.takeW(false, 0, QM), // an auto sell in quote mode
            OloOps.tagW(c, OloOps.takeW(false, E, 0)),
            OloOps.takeW(false, E, 0x04) // AUTO: the router sets the take's settlement itself
        ];
        Swap memory s = _sellE();
        for (uint256 k; k < bad.length; ++k) {
            s.take = bad[k];
            vm.prank(alice);
            vm.expectRevert(abi.encodeWithSelector(IOloRouter.BadHop.selector, 0));
            _send(router, _swapData(s), 0);
        }
        s = _sw(address(quote), address(base), 1e6, 0, c, OloOps.takeW(true, 0, 0), _l(oAsk)); // an auto buy in base mode
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.BadHop.selector, 0));
        _send(router, _swapData(s), 0);
        MockERC20 x = new MockERC20("X", "X", 18);
        MarketWord cx = _list(address(x), address(quote), 50, 6, 1);
        s = _sw(address(x), address(quote), 1 << 112, 0, cx, OloOps.takeW(false, 0, 0), "");
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.BadHop.selector, 0));
        _send(router, _swapData(s), 0);
    }

    // ================================================================ hostile tokens

    /// A fee switched on after listing: the book's transfer to the recipient delivers 1% less. The router reports, and
    /// bounds by amountOut, the amount the book sent (Uniswap's V3 and V4 routers take their pools' the same way): the
    /// recipient's balance is not measured.
    function test_swap_reports_what_the_book_sent() public {
        SwitchFeeToken f = new SwitchFeeToken();
        MarketWord cf = _list(address(f), address(quote), 50, 6, 1);
        address mk = _restMaker();
        f.mint(mk, 5e12);
        vm.prank(mk);
        f.approve(address(book), type(uint256).max);
        uint32 pos = _pos();
        vm.prank(mk);
        book.place(OloOps.key(cf), OloOps.placeW(false, TK, 5e12, pos, 0x02));
        bytes memory list = OloOps.poolList(OloOps.poolEntry(pos, TK));
        f.setFee(100);
        uint256 bp = 2e12;
        vm.prank(alice);
        (, uint256 received) =
            _send(router, _swapData(_sw(address(quote), address(f), 1e30, bp, cf, _fok(true, bp, 0, 0), list)), 0);
        assertEq(received, bp, "what the book sent");
        assertEq(f.balanceOf(rcpt), bp - bp / 100, "what arrived");
    }

    /// A token whose transferFrom (the payer's payment, in the callback) re-enters `swap`, and whose transfer (the
    /// book's push to the recipient) calls `sweepToFees`: each inner call reverts Locked, the swap goes on.
    function test_reentry_is_locked() public {
        ReentrantToken rt = new ReentrantToken();
        MarketWord cr = _list(address(rt), address(quote), 50, 6, 1);
        Rest memory bid = _rest(cr, true, TB, 5e12);
        Rest memory ask = _rest(cr, false, TK, 5e12);
        rt.mint(alice, 1e12);
        _approve(alice, address(rt), address(router));
        Swap memory s = _sw(address(rt), address(quote), E, 1, cr, _fok(false, E, 0, 0), _l(bid));
        rt.arm(address(router), _swapData(s));
        vm.prank(alice);
        _send(router, _swapData(s), 0);
        assertEq(rt.attempts(), 1);
        assertEq(rt.lastRevert(), abi.encodeWithSelector(IOloRouter.Locked.selector), "swap from the payment");
        rt.arm(address(router), abi.encodeCall(router.sweepToFees, (address(rt))));
        vm.prank(alice);
        _send(router, _swapData(_sw(address(quote), address(rt), 1e30, E, cr, _fok(true, E, 0, 0), _l(ask))), 0);
        assertEq(rt.attempts(), 2);
        assertEq(rt.lastRevert(), abi.encodeWithSelector(IOloRouter.Locked.selector), "sweep from the push");
    }

    // ================================================================ permit

    /// The permit entry unwraps as `swap` does: its C and take are its call data's first two words too, which an unwrap
    /// reads for the output token's id (`_unwrapSwap`). A sell of a permit token into a WETH bid (the output C's
    /// quote), delivered as ETH.
    function test_permit_unwrap() public {
        MockPermitERC20 pt = new MockPermitERC20("Permit", "PRM", 6);
        MarketWord cp = _list(address(pt), address(weth), 50, 6, 1);
        Rest memory bid = _rest(cp, true, TB, 5e12);
        (address signer, uint256 pk) = makeAddrAndKey("signer");
        pt.mint(signer, 1e12);
        Swap memory sw = _sw(address(pt), address(weth), E, 1, cp, _fok(false, E, 0, 0), _l(bid));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, pt.digest(signer, address(router), E, 0, block.timestamp));
        uint256 eth0 = rcpt.balance;
        uint256 weth0 = weth.balanceOf(address(router));
        vm.prank(signer);
        (uint256 charged, uint256 received) = router.swapWithPermit(
            sw.c,
            sw.take,
            _amounts(E, 1),
            _dest(rcpt, block.timestamp, true),
            sw.list,
            IOloRouter.Permit(address(pt), E, block.timestamp, v, r, s)
        );
        assertEq(charged, E);
        assertGt(received, 0);
        assertEq(rcpt.balance - eth0, received, "delivered as ETH");
        assertEq(weth.balanceOf(address(router)), weth0, "no WETH kept or taken");
    }

    /// swapWithPermit and swapRouteWithPermit: a permit below amountIn is InsufficientAllowance; a front-run permit
    /// still swaps on the allowance it set.
    function test_permit() public {
        MockPermitERC20 pt = new MockPermitERC20("Permit", "PRM", 6);
        MarketWord cp = _list(address(pt), address(quote), 50, 6, 1);
        Rest memory bid = _rest(cp, true, TB, 5e12);
        (address signer, uint256 pk) = makeAddrAndKey("signer");
        pt.mint(signer, 1e12);
        Swap memory sw = _sw(address(pt), address(quote), E, E_OUT, cp, _fok(false, E, 0, 0), _l(bid));
        uint256 amounts = _amounts(E, E_OUT);
        uint256 dest = _dest(rcpt, block.timestamp, false);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, pt.digest(signer, address(router), E - 1, 0, block.timestamp));
        vm.prank(signer);
        vm.expectRevert(IOloRouter.InsufficientAllowance.selector);
        router.swapWithPermit(
            sw.c, sw.take, amounts, dest, sw.list, IOloRouter.Permit(address(pt), E - 1, block.timestamp, v, r, s)
        );
        (v, r, s) = vm.sign(pk, pt.digest(signer, address(router), E, 0, block.timestamp));
        pt.permit(signer, address(router), E, block.timestamp, v, r, s); // front-run: the router's own permit fails
        vm.prank(signer);
        (uint256 charged, uint256 received) = router.swapWithPermit(
            sw.c, sw.take, amounts, dest, sw.list, IOloRouter.Permit(address(pt), E, block.timestamp, v, r, s)
        );
        assertEq(charged, E);
        assertEq(received, E_OUT);
        assertEq(pt.balanceOf(signer), 1e12 - E);
        // the route entry, with a fresh permit
        Route memory rt =
            _rt(address(pt), address(quote), E, E_OUT, _hops(_rh(cp, _fok(false, E, 0, 0), true, true, 0, _l(bid))));
        (v, r, s) = vm.sign(pk, pt.digest(signer, address(router), E, 1, block.timestamp));
        vm.prank(signer);
        (charged, received) = router.swapRouteWithPermit(
            amounts, dest, _packHops(rt.hops), IOloRouter.Permit(address(pt), E, block.timestamp, v, r, s)
        );
        assertEq(charged, E);
        assertEq(received, E_OUT);
    }

    // ================================================================ versions

    /// A swap naming an older version's C fills that version's orders at its fee: after a fee change and a share
    /// change (version 3), the bid resting in version 1 fills at 50 ppm, to the wei.
    function test_older_version_fills_at_its_fee() public {
        book.setMarketFee(m, 100, 0);
        book.setMarketMakerShare(m, 2_500);
        assertEq(book.configOf(m).version(), 3);
        (, uint256 received) = _swapAs(alice, _sellE(), 0);
        assertEq(received, E_OUT);
    }

    /// A swap naming another version than its orders' fills nothing: FOK reverts, a plain take moves nothing.
    function test_another_version_fills_nothing() public {
        book.setMarketFee(m, 100, 0);
        MarketWord c2 = book.configOf(m);
        Swap memory s = _sw(address(base), address(quote), E, 0, c2, _fok(false, E, 0, 0), _l(oBid));
        vm.prank(alice);
        vm.expectRevert(IOloBookBase.FokNotFilled.selector);
        _send(router, _swapData(s), 0);
        s.take = OloOps.takeW(false, E, 0);
        (uint256 charged, uint256 received) = _swapAs(alice, s, 0);
        assertEq(charged + received, 0);
    }

    /// The current version after a change fills at its own fee.
    function test_current_version_after_a_change() public {
        book.setMarketFee(m, 100, 0);
        MarketWord c2 = book.configOf(m);
        Rest memory b2 = _rest(c, true, TB, 5e12);
        assertEq(MarketWord.unwrap(b2.c), MarketWord.unwrap(c2));
        (, uint256 received) =
            _swapAs(alice, _sw(address(base), address(quote), E, 1, c2, _fok(false, E, 0, 0), _l(b2)), 0);
        assertEq(received, 2_602_322);
    }

    // ================================================================ swapRoute

    /// base -> quote -> C: the first hop's quote stays in the router's account for the second, which spends all of
    /// it; what that leaves, the router keeps up to the first hop's keep.
    function _twoHops(uint256 keepQ) internal view returns (Route memory) {
        return _rt(
            address(base),
            address(tokC),
            E,
            1,
            _hops(
                _rh(c, _fok(false, E, 0, 0), true, false, keepQ, _l(oBid)),
                _rh(cN, _fok(true, 0, QM, 7_322), false, true, 0, _l(oC))
            )
        );
    }

    function test_route_two_hops_keeps_the_leftover_within_keep() public {
        uint256 acctQ = _acct(address(quote));
        uint256 qAlice = quote.balanceOf(alice);
        (uint256 charged, uint256 received) = _routeAs(alice, _twoHops(type(uint112).max), 0);
        assertEq(charged, E);
        assertGt(received, 0);
        assertEq(quote.balanceOf(alice), qAlice, "nothing refunded");
        assertGt(_acct(address(quote)), acctQ, "the leftover stays");
    }

    function test_route_refunds_the_leftover_beyond_keep() public {
        uint256 acctQ = _acct(address(quote));
        uint256 qAlice = quote.balanceOf(alice);
        _routeAs(alice, _twoHops(0), 0);
        assertEq(_acct(address(quote)), acctQ, "nothing kept");
        assertGt(quote.balanceOf(alice), qAlice, "the leftover back to the sender");
    }

    /// The router's standing balance (dust kept by earlier routes) is never spent: a hop from the account that no
    /// earlier hop of the route filled.
    function test_route_cannot_spend_the_routers_balance() public {
        _deposit(address(quote), 1e12);
        Route memory r =
            _rt(address(base), address(tokC), E, 0, _hops(_rh(cN, _fok(true, 1e6, QM, 1e6), false, true, 0, _l(oC))));
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.HopOverspent.selector, 0));
        _send(router, _routeData(r), 0);
    }

    function test_route_charge_above_amountIn_reverts() public {
        Route memory r = _twoHops(0);
        r.amountIn = E - 1;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.HopOverspent.selector, 0));
        _send(router, _routeData(r), 0);
    }

    /// A split: two takes from the payer to the recipient, the second sized by what is left of amountIn.
    function test_route_split() public {
        Rest memory b2 = _rest(c, true, TB - 1, 5e12);
        Route memory r = _rt(
            address(base),
            address(quote),
            2 * E + 2_000,
            0,
            _hops(
                _rh(c, OloOps.takeW(false, E, 0), true, true, 0, _l(oBid)),
                _rh(c, _fok(false, 0, 0, 2_000), true, true, 0, _l(b2))
            )
        );
        (uint256 charged,) = _routeAs(alice, r, 0);
        assertEq(charged, 2 * E, "the auto take sells whole lots: what it cannot sell is never pulled");
    }

    /// A hop whose auto amount finds amountIn spent is skipped.
    function test_route_skips_a_hop_with_nothing_left() public {
        Route memory r = _rt(
            address(base),
            address(quote),
            E,
            0,
            _hops(
                _rh(c, _fok(false, E, 0, 0), true, true, 0, _l(oBid)),
                _rh(c, _fok(false, 0, 0, 0), true, true, 0, _l(oBid))
            )
        );
        (uint256 charged,) = _routeAs(alice, r, 0);
        assertEq(charged, E);
    }

    /// Split then merge: base -> quote on two versions of M into the router's account, then one take of quote -> C
    /// spends all of it.
    function test_route_split_then_merge() public {
        book.setMarketFee(m, 100, 0);
        MarketWord c2 = book.configOf(m);
        Rest memory b2 = _rest(c, true, TB, 5e12);
        Route memory r = _rt(
            address(base),
            address(tokC),
            2 * E,
            1,
            _hops(
                _rh(c, _fok(false, E, 0, 0), true, false, 1e5, _l(oBid)),
                _rh(c2, _fok(false, 0, 0, 0), true, false, 1e5, _l(b2)),
                _rh(cN, _fok(true, 0, QM, 1e5), false, true, 0, _l(oC))
            )
        );
        (uint256 charged,) = _routeAs(alice, r, 0);
        assertEq(charged, 2 * E);
    }

    /// The last hop must pay the recipient; a route needs a hop.
    function test_route_shape_refusals() public {
        Route memory r = _twoHops(0);
        r.hops[1].take &= ~TO_RECIPIENT;
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.BadHop.selector, 1));
        _send(router, _routeData(r), 0);
        // a hop whose list runs past the end of the hops: its length says one byte more than there is
        r = _twoHops(0);
        bytes memory hops = _packHops(r.hops);
        assembly ("memory-safe") {
            mstore(hops, sub(mload(hops), 1))
        }
        bytes memory data = abi.encodeCall(
            IOloRouter.swapRoute, (_amounts(r.amountIn, r.amountOut), _dest(rcpt, block.timestamp, false), hops)
        );
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.BadHop.selector, 1));
        _send(router, data, 0);
        r.hops = new RouteHop[](0);
        vm.prank(alice);
        vm.expectRevert(IOloRouter.NoHops.selector);
        _send(router, _routeData(r), 0);
    }

    /// Every FROM_PAYER hop pays one token: a second paying C after a first paying base is refused before it runs.
    function test_route_pays_one_token() public {
        Rest memory bidC = _rest(cN, true, TC - 1_000, 5e12);
        Route memory r = _rt(
            address(base),
            address(quote),
            2 * E,
            0,
            _hops(
                _rh(c, _fok(false, E, 0, 0), true, true, 0, _l(oBid)),
                _rh(cN, _fok(false, 1e6, 0, 0), true, true, 0, _l(bidC))
            )
        );
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.BadHop.selector, 1));
        _send(router, _routeData(r), 0);
    }

    /// Every TO_RECIPIENT hop delivers one token: a second delivering C after a first delivering quote is refused.
    function test_route_delivers_one_token() public {
        Route memory r = _rt(
            address(base),
            address(quote),
            E,
            0,
            _hops(
                _rh(c, _fok(false, E, 0, 0), true, true, 0, _l(oBid)),
                _rh(cN, _fok(true, 0, QM, 0), false, true, 0, _l(oC))
            )
        );
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IOloRouter.BadHop.selector, 1));
        _send(router, _routeData(r), 0);
    }

    /// A route that pays and delivers one token (base -> quote -> base) is refused, once its hops have named both.
    function test_route_same_token() public {
        Route memory r = _rt(
            address(base),
            address(base),
            E,
            0,
            _hops(
                _rh(c, _fok(false, E, 0, 0), true, false, 0, _l(oBid)),
                _rh(c, OloOps.takeW(true, 0, QM), false, true, 0, _l(oAsk))
            )
        );
        vm.prank(alice);
        vm.expectRevert(IOloRouter.SameToken.selector);
        _send(router, _routeData(r), 0);
    }

    /// WETH sent to the router by mistake is never delivered: an unwrap is the book's amount of a take whose output is
    /// WETH (its registry id). A take delivering quote with UNWRAP_OUT reverts BadUnwrap, even with an amountOut of 0,
    /// rather than leave the quote in the router; the stray WETH stays for a sweep.
    function test_unwrap_delivers_only_what_the_takes_added() public {
        _give(address(router), address(weth), 5e18);
        Swap memory s = _sellE();
        (s.amountOut, s.unwrapOut) = (0, true);
        uint256 eth0 = rcpt.balance;
        vm.prank(alice);
        vm.expectRevert(IOloRouter.BadUnwrap.selector);
        _send(router, _swapData(s), 0);
        assertEq(rcpt.balance, eth0);
        assertEq(weth.balanceOf(address(router)), 5e18, "the stray WETH stays");
        assertEq(quote.balanceOf(address(router)), 0, "no quote left in the router");
        // a WETH take beside it delivers exactly what it bought
        uint256 wp = 1_234_567_900_000_000_000;
        s = _sw(address(quote), address(weth), 1e30, wp, cW, _fok(true, wp, 0, 0), _l(oWA));
        s.unwrapOut = true;
        vm.prank(alice);
        (, uint256 received) = _send(router, _swapData(s), 0);
        assertEq(received, wp);
        assertEq(rcpt.balance - eth0, wp);
        assertEq(weth.balanceOf(address(router)), 5e18);
    }

    /// The same for a route: two hops whose last delivers C, sent with UNWRAP_OUT and an amountOut of 0, revert
    /// BadUnwrap rather than leave C in the router.
    function test_route_unwrap_of_another_token_reverts() public {
        Route memory r = _twoHops(0);
        (r.amountOut, r.unwrapOut) = (0, true);
        vm.prank(alice);
        vm.expectRevert(IOloRouter.BadUnwrap.selector);
        _send(router, _routeData(r), 0);
        assertEq(tokC.balanceOf(address(router)), 0, "no C left in the router");
    }

    // ================================================================ sweep, no owner

    /// Anyone sweeps the router's book account and wallet, always to the book's fee recipient, read at the call.
    function test_sweepToFees() public {
        _deposit(address(base), 1_000);
        vm.recordLogs();
        vm.prank(alice);
        (uint256 account, uint256 wallet) = router.sweepToFees(address(base));
        _sweepLogged(vm.getRecordedLogs(), address(base), FEE_TO, 1_000, 0);
        assertEq(account, 1_000);
        assertEq(wallet, 0);
        assertEq(base.balanceOf(FEE_TO), 1_000);
        assertEq(_acct(address(base)), 0);
        // the account and a mis-sent wallet balance
        _deposit(address(base), 1_000);
        base.mint(address(router), 777);
        vm.prank(bob);
        (account, wallet) = router.sweepToFees(address(base));
        assertEq(account, 1_000);
        assertEq(wallet, 777);
        assertEq(base.balanceOf(FEE_TO), 2_777);
        // nothing left: (0, 0), still logged
        vm.recordLogs();
        (account, wallet) = router.sweepToFees(address(base));
        assertEq(account + wallet, 0);
        _sweepLogged(vm.getRecordedLogs(), address(base), FEE_TO, 0, 0);
        // the fee recipient is the book's at the call
        _deposit(address(quote), 8_479);
        book.setFeeRecipient(bob);
        router.sweepToFees(address(quote));
        assertEq(quote.balanceOf(bob), 8_479);
    }

    /// A token the book never registered (wallet only) and native ETH (token 0).
    function test_sweepToFees_unregistered_token_and_eth() public {
        MockERC20 x = new MockERC20("X", "X", 18);
        x.mint(address(router), 42);
        vm.prank(alice);
        (uint256 account, uint256 wallet) = router.sweepToFees(address(x));
        assertEq(account, 0);
        assertEq(wallet, 42);
        assertEq(x.balanceOf(FEE_TO), 42);
        vm.deal(address(router), 3 ether);
        vm.prank(alice);
        (, wallet) = router.sweepToFees(address(0));
        assertEq(wallet, 3 ether);
        assertEq(FEE_TO.balance, 3 ether);
    }

    /// The router has no owner and no admin entry: no owner to read, no transfer to call.
    function test_noOwner() public {
        (bool ok,) = address(router).call(abi.encodeWithSignature("owner()"));
        assertFalse(ok, "no owner()");
        (ok,) = address(router).call(abi.encodeWithSignature("transferOwnership(address)", bob));
        assertFalse(ok, "no transferOwnership");
        (ok,) = address(router).call(abi.encodeWithSignature("sweep(address,bool)", address(base), true));
        assertFalse(ok, "no sweep to an owner");
    }

    // ================================================================ fuzz

    /// Any sell of base into the bid, explicit or auto: the balance checks hold, and only whole lots (q 4) are paid.
    function testFuzz_swap_sell(uint256 amount, bool auto_) public {
        amount = bound(amount, 1, 5e12);
        Swap memory s =
            _sw(address(base), address(quote), amount, 0, c, OloOps.takeW(false, auto_ ? 0 : amount, 0), _l(oBid));
        (uint256 charged,) = _swapAs(alice, s, 0);
        assertLe(charged, amount);
        assertEq(charged % 1e4, 0, "whole lots");
    }

    /// Any two-hop route base -> quote -> C, any keep: the balance checks hold.
    function testFuzz_route_two_hops(uint256 amount, uint256 keepQ) public {
        amount = bound(amount, 1e4, 4e12);
        keepQ = bound(keepQ, 0, 1e13);
        Route memory r = _rt(
            address(base),
            address(tokC),
            amount,
            0,
            _hops(
                _rh(c, OloOps.takeW(false, amount, 0), true, false, keepQ, _l(oBid)),
                _rh(cN, OloOps.takeW(true, 0, QM), false, true, 0, _l(oC))
            )
        );
        (uint256 charged,) = _routeAs(alice, r, 0);
        assertLe(charged, amount);
    }

    // ================================================================ helpers

    /// A standing balance in the router's book account, as dust kept by earlier routes builds up.
    function _deposit(address token, uint256 amount) internal {
        _give(address(router), token, amount);
        vm.startPrank(address(router));
        MockERC20(token).approve(address(book), amount);
        book.deposit(token, amount);
        vm.stopPrank();
    }

    /// The sweep's only router log: Swept(token, to, account, wallet).
    function _sweepLogged(Vm.Log[] memory logs, address token, address to, uint256 account, uint256 wallet)
        internal
        view
    {
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(router)) continue;
            ++n;
            assertEq(logs[i].topics[0], IOloRouter.Swept.selector);
            assertEq(address(uint160(uint256(logs[i].topics[1]))), token);
            assertEq(address(uint160(uint256(logs[i].topics[2]))), to);
            assertEq(logs[i].data, abi.encode(account, wallet));
        }
        assertEq(n, 1, "one Swept");
    }
}
