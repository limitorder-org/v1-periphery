// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {BrokerFixture} from "./BrokerFixture.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {Acts, BrokerSig, Op, Ops} from "./BrokerTestLib.sol";
import {Broker} from "../../src/broker/Broker.sol";
import {IBroker, OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {IOloBook} from "olobook/src/interfaces/IOloBook.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {MarketLib} from "olobook/src/types/Market.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";

using MarketLib for MarketWord;

/// Random calls on one clone by its owner, a delegate and a relayer: places, claims and cancels with either settlement,
/// deposits, a tick off the grid, expiry and extension, a regrant after a revoke, and stale signatures.
/// Each call checks what it should have moved; `violations` counts what it should not have. A refusal is fine only
/// when it is one the call can expect (`_expect`).
contract BrokerHandler is Test {
    uint256 internal constant LOT = 1e6;
    uint256 internal constant TICK = 34_200_000;

    Broker public broker;
    IOloBook public book;
    MockERC20 public base;
    MockERC20 public quote;
    MarketWord public market;
    uint256 internal baseId;
    address public trader = address(0xB0B);
    uint256 internal signerKey = 0x51A6E;
    address internal signer;
    uint256 internal signerNonce;
    uint32 public cursor = 1;
    uint16 internal actDefault;

    uint256 public attempts;
    uint256 public successes;
    uint256 public expectedFails;
    uint256 public violations;

    constructor(Broker broker_, IOloBook book_, MockERC20 base_, MockERC20 quote_, MarketWord market_) {
        broker = broker_;
        book = book_;
        base = base_;
        quote = quote_;
        market = market_;
        baseId = book_.tokenId(address(base_));
        signer = vm.addr(signerKey);
        actDefault = Acts.ALL;
    }

    // ----------------------------------------------------------------- owner

    function deposit(uint96 amount) external {
        attempts++;
        amount = uint96(bound(amount, 1, 5_000_000));
        vm.prank(broker.owner());
        try broker.depositToBook(address(quote), amount) {
            successes++;
        } catch {
            violations++;
        }
    }

    function ownerPlace(uint96 raw) external {
        attempts++;
        uint256 amount = 100_000 + bound(raw, 0, 400_000);
        vm.prank(broker.owner());
        try broker.place(OloOps.key(market), OloOps.placeW(true, TICK, amount, cursor++, SettleFlags.AUTO)) {
            successes++;
        } catch {
            violations++;
        }
        _noResidue();
    }

    /// A claim of any position placed so far, either settlement.
    function claim(uint32 pos, bool toOwner) external {
        attempts++;
        pos = uint32(bound(pos, 1, cursor == 1 ? 1 : cursor - 1));
        vm.prank(broker.owner());
        try broker.claim(OloOps.key(market), OloOps.tagW(market, OloOps.posW(pos, 0)), _settlement(toOwner)) {
            successes++;
        } catch (bytes memory reason) {
            _expect(reason);
        }
        _noResidue();
    }

    /// A cancel of any position placed so far, either settlement.
    function cancel(uint32 pos, bool toOwner) external {
        attempts++;
        pos = uint32(bound(pos, 1, cursor == 1 ? 1 : cursor - 1));
        vm.prank(broker.owner());
        try broker.cancel(OloOps.key(market), OloOps.tagW(market, OloOps.posW(pos, 0)), _settlement(toOwner)) {
            successes++;
        } catch (bytes memory reason) {
            _expect(reason);
        }
        _noResidue();
    }

    /// An ask placed and cancelled: OwnerWallet pays the owner the release alone, Internal keeps it in the book.
    function askThenCancel(bool toOwner) external {
        attempts++;
        address who = broker.owner();
        uint256 freeBefore = book.balanceOf(baseId, address(broker));
        uint32 pos = cursor++;
        vm.prank(who);
        try broker.place(OloOps.key(market), OloOps.placeW(false, TICK, LOT, pos, SettleFlags.AUTO)) {
            uint256 freeAfterPlace = book.balanceOf(baseId, address(broker));
            uint256 wallet = base.balanceOf(who);
            vm.prank(who);
            try broker.cancel(OloOps.key(market), OloOps.tagW(market, OloOps.posW(pos, 0)), _settlement(toOwner)) {
                successes++;
                if (toOwner) {
                    if (book.balanceOf(baseId, address(broker)) != freeAfterPlace) violations++;
                    if (base.balanceOf(who) != wallet + LOT) violations++;
                    if (freeAfterPlace > freeBefore) violations++;
                } else {
                    if (book.balanceOf(baseId, address(broker)) != freeAfterPlace + LOT) violations++;
                    if (base.balanceOf(who) != wallet) violations++;
                }
            } catch {
                violations++;
            }
        } catch {
            violations++;
        }
        _noResidue();
    }

    // -------------------------------------------------------------- delegate

    /// A delegate's place: what it pulls leaves the owner's wallet, and the owner's allowance to the clone, the one
    /// bound, drops by the same amount (a finite one: the fixture's). A refused place moves neither.
    function delegatePlace(uint96 raw) external {
        attempts++;
        uint256 amount = 100_000 + bound(raw, 0, 400_000);
        address who = broker.owner();
        uint256 walletBefore = quote.balanceOf(who);
        uint256 allowanceBefore = quote.allowance(who, address(broker));
        vm.prank(trader);
        try broker.place(OloOps.key(market), OloOps.placeW(true, TICK, amount, cursor++, SettleFlags.AUTO)) {
            successes++;
            uint256 drop = walletBefore - quote.balanceOf(who);
            uint256 allowanceAfter = quote.allowance(who, address(broker));
            if (allowanceBefore != type(uint256).max && allowanceBefore - allowanceAfter != drop) violations++;
        } catch (bytes memory reason) {
            _expect(reason);
            if (quote.balanceOf(who) != walletBefore) violations++;
            if (quote.allowance(who, address(broker)) != allowanceBefore) violations++;
        }
        _noResidue();
    }

    /// A delegate's place at a tick no maker may use: refused, nothing pulled.
    function badTick() external {
        attempts++;
        address who = broker.owner();
        uint256 walletBefore = quote.balanceOf(who);
        uint256 allowanceBefore = quote.allowance(who, address(broker));
        vm.prank(trader);
        try broker.place(OloOps.key(market), OloOps.placeW(true, 1, LOT, cursor++, SettleFlags.AUTO)) {
            violations++;
        } catch (bytes memory reason) {
            _expect(reason);
        }
        if (quote.balanceOf(who) != walletBefore || quote.allowance(who, address(broker)) != allowanceBefore) {
            violations++;
        }
    }

    /// A revoked delegate seated again starts a new generation: the old generation's market allowlist does not carry.
    function regrantStaleAllowlist() external {
        attempts++;
        uint64 life = uint64(block.timestamp + 20 days);
        (, uint64 oldGen,,, bool active,) = broker.delegateOf(trader);
        vm.startPrank(broker.owner());
        if (active) {
            broker.updateDelegate(trader, false, actDefault, life);
            broker.allowMarket(trader, market.marketId(), true);
            broker.revokeDelegate(trader);
        }
        broker.addDelegate(trader, false, actDefault, life);
        vm.stopPrank();
        (, uint64 newGen,,,,) = broker.delegateOf(trader);
        if (broker.marketAllowed(trader, newGen, market.marketId())) violations++;
        if (oldGen != 0 && active && !broker.marketAllowed(trader, oldGen, market.marketId())) violations++;
        uint256 walletBefore = quote.balanceOf(broker.owner());
        vm.prank(trader);
        try broker.place(OloOps.key(market), OloOps.placeW(true, TICK, LOT, cursor++, SettleFlags.AUTO)) {
            violations++;
        } catch (bytes memory reason) {
            _expectOnly(reason, IBroker.MarketDenied.selector);
        }
        if (quote.balanceOf(broker.owner()) != walletBefore) violations++;
    }

    /// A delegate past its expiry is refused; extended, it trades again.
    function expireThenExtend() external {
        attempts++;
        uint64 soon = uint64(block.timestamp + 1 hours);
        uint64 later = uint64(block.timestamp + 20 days);
        (,,,, bool active,) = broker.delegateOf(trader);
        if (!active) {
            vm.prank(broker.owner());
            broker.addDelegate(trader, true, Acts.ALL, later);
        }
        vm.prank(broker.owner());
        broker.updateDelegate(trader, true, actDefault, soon);
        vm.warp(uint256(soon) + 1);
        vm.prank(trader);
        try broker.place(OloOps.key(market), OloOps.placeW(true, TICK, LOT, cursor++, SettleFlags.AUTO)) {
            violations++;
        } catch (bytes memory reason) {
            _expectOnly(reason, IBroker.DelegateExpired.selector);
        }
        vm.prank(broker.owner());
        broker.updateDelegate(trader, true, actDefault, later);
        vm.prank(trader);
        try broker.place(OloOps.key(market), OloOps.placeW(true, TICK, 100_000, cursor++, SettleFlags.AUTO)) {
            successes++;
        } catch {
            violations++;
        }
    }

    /// A bulk a revoked delegate signed cannot be relayed.
    function staleSignature() external {
        attempts++;
        uint64 life = uint64(block.timestamp + 20 days);
        (,,,, bool active,) = broker.delegateOf(signer);
        if (!active) {
            vm.prank(broker.owner());
            broker.addDelegate(signer, true, Acts.ALL, life);
        }
        (, uint64 gen,,,,) = broker.delegateOf(signer);
        vm.prank(broker.owner());
        broker.revokeDelegate(signer);
        bytes memory sig = _sign(gen, signerNonce);
        vm.prank(address(0xCAFE));
        try broker.relayBulk(Settlement.Internal, Ops.pack(_onePlace()), gen, type(uint64).max, signerNonce, sig) {
            violations++;
        } catch (bytes memory reason) {
            _expectOnly(reason, IBroker.BadGeneration.selector);
        }
    }

    // --------------------------------------------------------------- helpers

    function _settlement(bool toOwner) internal pure returns (Settlement) {
        return toOwner ? Settlement.OwnerWallet : Settlement.Internal;
    }

    function _noResidue() internal {
        if (base.balanceOf(address(broker)) != 0 || quote.balanceOf(address(broker)) != 0) violations++;
    }

    function _onePlace() internal view returns (Op[] memory ops) {
        ops = new Op[](1);
        ops[0] = Op(
            OpKind.Place,
            MarketWord.unwrap(OloOps.key(market)),
            OloOps.placeW(true, TICK, 100_000, cursor, SettleFlags.AUTO),
            0,
            0,
            ""
        );
    }

    function _sign(uint64 gen, uint256 nonce) internal view returns (bytes memory) {
        bytes32 digest = BrokerSig.digest(broker, Settlement.Internal, _onePlace(), gen, nonce, type(uint64).max);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, digest);
        return abi.encodePacked(r, s, v);
    }

    /// A refusal the call can expect: the delegate's scope, expiry, seat or generation, or the book's own
    /// refusal of the order (another clone's, nothing to claim, no order, a tick off the grid, a frozen market).
    function _expect(bytes memory reason) internal {
        bytes4 sel = _sel(reason);
        if (
            sel == IBroker.MarketDenied.selector || sel == IBroker.DelegateExpired.selector
                || sel == IBroker.NotAuthorized.selector || sel == IBroker.NotActive.selector
                || sel == IBroker.BadGeneration.selector || sel == IOloBookBase.NotOrderOwner.selector
                || sel == IOloBookBase.TickOutOfRange.selector || sel == IOloBookBase.NothingToClaim.selector
                || sel == IOloBookBase.NoOrder.selector || sel == IOloBookBase.MarketFrozen.selector
        ) expectedFails++;
        else violations++;
    }

    function _expectOnly(bytes memory reason, bytes4 expected) internal {
        if (_sel(reason) == expected) expectedFails++;
        else violations++;
    }

    function _sel(bytes memory reason) internal pure returns (bytes4 sel) {
        if (reason.length >= 4) {
            assembly ("memory-safe") {
                sel := mload(add(reason, 32))
            }
        }
    }
}

/// forge-config: default.invariant.runs = 128
/// forge-config: default.invariant.depth = 100
contract BrokerInvariantTest is BrokerFixture {
    BrokerHandler internal handler;

    function setUp() public override {
        super.setUp();
        address next = address(0xB0B2);
        base.mint(next, 1e30);
        quote.mint(next, 1e30);
        vm.startPrank(next);
        base.approve(address(broker), type(uint256).max);
        quote.approve(address(broker), type(uint256).max);
        vm.stopPrank();
        vm.startPrank(account);
        broker.addDelegate(address(0xB0B), true, Acts.ALL, uint64(block.timestamp + 30 days));
        // a finite allowance, far past what a run pulls: each pull is checked against its drop
        quote.approve(address(broker), 1e30);
        vm.stopPrank();
        handler = new BrokerHandler(broker, book, base, quote, c);
        targetContract(address(handler));
    }

    /// Every action once, so a refactor that breaks one fails here and not only in a random run.
    function test_eachActionReturns() public {
        handler.deposit(1);
        handler.ownerPlace(1);
        handler.claim(1, false);
        handler.cancel(1, true);
        handler.askThenCancel(true);
        handler.askThenCancel(false);
        handler.delegatePlace(1);
        handler.badTick();
        handler.regrantStaleAllowlist();
        handler.expireThenExtend();
        handler.staleSignature();
        assertEq(handler.violations(), 0);
        assertGt(handler.successes(), 0);
        assertGt(handler.expectedFails(), 0);
    }

    /// No call moved what it should not have, the clone never holds a token, and at most ten delegates are seated.
    /// Past a hundred calls, some succeeded and some were refused, so a run is not vacuous.
    function invariant_authPullsAndCustody() public view {
        assertEq(handler.violations(), 0);
        assertEq(base.balanceOf(address(handler.broker())), 0);
        assertEq(quote.balanceOf(address(handler.broker())), 0);
        assertLe(handler.broker().activeDelegates().length, 10);
        if (handler.attempts() >= 100) {
            assertGt(handler.successes(), 0);
            assertGt(handler.expectedFails(), 0);
        }
    }
}
