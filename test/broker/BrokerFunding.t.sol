// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {Acts, BrokerSig, Op, Ops} from "./BrokerTestLib.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {Broker} from "../../src/broker/Broker.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {IBroker, OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {MarketLib} from "olobook/src/types/Market.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";

using MarketLib for MarketWord;

/// The owner's ERC-20 allowance to the clone is the one limit on pulls from that wallet: the owner's own calls and
/// every delegate's draw on it, and the clone keeps no cap of its own. Book inventory is not a pull.
contract BrokerFundingTest is BrokerFixture {
    address internal a = address(0xA1);
    address internal b = address(0xB2);

    function _bid(uint32 pos) internal pure returns (uint256) {
        return OloOps.placeW(true, T, LOT, pos, SettleFlags.AUTO);
    }

    function _need() internal pure returns (uint256) {
        return _escrow(OloOps.placeW(true, T, LOT, 1, 0));
    }

    function _seat(address who) internal {
        vm.prank(account);
        broker.addDelegate(who, true, Acts.ALL, uint64(block.timestamp + 7 days));
    }

    function _place(address who, uint32 pos) internal {
        vm.prank(who);
        broker.place(OloOps.key(c), _bid(pos));
    }

    function _expectPlace(address who, uint32 pos, bytes4 sel) internal {
        uint256 wallet = quote.balanceOf(account);
        uint256 allowance = quote.allowance(account, address(broker));
        vm.prank(who);
        vm.expectRevert(sel);
        broker.place(OloOps.key(c), _bid(pos));
        assertEq(quote.balanceOf(account), wallet);
        assertEq(quote.allowance(account, address(broker)), allowance);
    }

    function _op(uint32 pos) internal view returns (Op[] memory ops) {
        ops = new Op[](1);
        ops[0] = Op(OpKind.Place, MarketWord.unwrap(OloOps.key(c)), _bid(pos), 0, 0, "");
    }

    function _sign(uint256 pk, Broker on, Op[] memory ops, uint64 generation, uint256 nonce, uint64 deadline)
        internal
        view
        returns (bytes memory)
    {
        bytes32 digest = BrokerSig.digest(on, Settlement.Internal, ops, generation, nonce, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, digest);
        return abi.encodePacked(r, s, v);
    }

    function _relay(uint256 pk, Op[] memory ops, uint64 generation, uint256 nonce) internal {
        bytes memory sig = _sign(pk, broker, ops, generation, nonce, type(uint64).max);
        vm.prank(address(0xCAFE));
        broker.relayBulk(Settlement.Internal, Ops.pack(ops), generation, type(uint64).max, nonce, sig);
    }

    function _relayExpect(uint256 pk, Op[] memory ops, uint64 generation, uint256 nonce, bytes4 sel) internal {
        bytes memory sig = _sign(pk, broker, ops, generation, nonce, type(uint64).max);
        vm.prank(address(0xCAFE));
        vm.expectRevert(sel);
        broker.relayBulk(Settlement.Internal, Ops.pack(ops), generation, type(uint64).max, nonce, sig);
    }

    /// Two delegates draw one allowance: what one pulls the other cannot, and neither pulls past it.
    function test_twoDelegatesShareOneAllowance() public {
        uint256 need = _need();
        _seat(a);
        _seat(b);
        vm.prank(account);
        quote.approve(address(broker), 3 * need);

        _place(a, 10);
        assertEq(quote.allowance(account, address(broker)), 2 * need);
        _place(b, 12);
        _place(b, 13);
        assertEq(quote.allowance(account, address(broker)), 0);
        _expectPlace(b, 14, IBroker.AllowanceShort.selector);
        _expectPlace(a, 11, IBroker.AllowanceShort.selector);

        vm.prank(account);
        quote.approve(address(broker), need);
        _place(a, 15);
        assertEq(quote.allowance(account, address(broker)), 0);
        _expectPlace(b, 16, IBroker.AllowanceShort.selector);
        _noResidue();
    }

    /// A finite allowance falls by the pull. The maximum does not. One below the pull refuses it, nothing spent.
    function test_finiteAllowanceDecreasesAndMaxDoesNot() public {
        address who = address(0xD5);
        _seat(who);
        uint256 need = _need();
        assertEq(quote.allowance(account, address(broker)), type(uint256).max);
        _place(who, 30);
        assertEq(quote.allowance(account, address(broker)), type(uint256).max);

        vm.prank(account);
        quote.approve(address(broker), 2 * need);
        _place(who, 31);
        assertEq(quote.allowance(account, address(broker)), need);
        _place(who, 32);
        assertEq(quote.allowance(account, address(broker)), 0);
        _expectPlace(who, 33, IBroker.AllowanceShort.selector);

        vm.prank(account);
        quote.approve(address(broker), need - 1);
        _expectPlace(who, 34, IBroker.AllowanceShort.selector);
        assertEq(quote.allowance(account, address(broker)), need - 1);
        _noResidue();
    }

    /// Quote already in the book is not a wallet pull: an allowance of one still places, and only the shortfall draws
    /// on the allowance.
    function test_bookBalanceDrawsNothingOnTheAllowance() public {
        _seat(a);
        uint256 need = _need();
        vm.startPrank(account);
        broker.depositToBook(address(quote), need);
        quote.approve(address(broker), 1);
        vm.stopPrank();
        uint256 wallet = quote.balanceOf(account);
        _place(a, 40);
        assertEq(quote.balanceOf(account), wallet);
        assertEq(quote.allowance(account, address(broker)), 1);
        _expectPlace(a, 41, IBroker.AllowanceShort.selector);

        uint256 shortfall = need - need / 2;
        vm.startPrank(account);
        quote.approve(address(broker), need / 2);
        broker.depositToBook(address(quote), need / 2);
        quote.approve(address(broker), shortfall);
        vm.stopPrank();
        wallet = quote.balanceOf(account);
        _place(a, 41);
        assertEq(wallet - quote.balanceOf(account), shortfall);
        assertEq(quote.allowance(account, address(broker)), 0);
        _noResidue();
    }

    /// Pause, expiry, market and action bind every delegate. The owner is not paused.
    function test_pauseExpiryMarketAndActionBindEitherDelegate() public {
        _seat(a);
        _seat(b);
        vm.prank(account);
        broker.setPaused(true);
        _expectPlace(a, 70, IBroker.Paused.selector);
        _expectPlace(b, 71, IBroker.Paused.selector);
        vm.prank(account);
        broker.place(OloOps.key(c), _bid(72));
        vm.prank(account);
        broker.setPaused(false);

        uint64 exp = uint64(block.timestamp + 7 days);
        vm.startPrank(account);
        broker.updateDelegate(a, true, actClaim, exp);
        broker.updateDelegate(b, true, actClaim, exp);
        vm.stopPrank();
        _expectPlace(a, 73, IBroker.ActionDenied.selector);
        _expectPlace(b, 74, IBroker.ActionDenied.selector);

        vm.startPrank(account);
        broker.updateDelegate(a, false, actDefault, exp);
        broker.updateDelegate(b, false, actDefault, exp);
        vm.stopPrank();
        _expectPlace(a, 75, IBroker.MarketDenied.selector);
        _expectPlace(b, 76, IBroker.MarketDenied.selector);

        vm.startPrank(account);
        broker.allowMarket(a, c.marketId(), true);
        broker.allowMarket(b, c.marketId(), true);
        vm.stopPrank();
        _place(a, 75);
        _place(b, 76);

        vm.warp(uint256(exp) + 1);
        _expectPlace(a, 77, IBroker.DelegateExpired.selector);
        _expectPlace(b, 78, IBroker.DelegateExpired.selector);
        _noResidue();
    }

    /// A signed bulk spends the allowance, and the same gates refuse it without spending the nonce.
    function test_signedRelayHonorsTheAllowanceAndGates() public {
        uint256 pk = 0xBEEF;
        address signer = vm.addr(pk);
        uint256 need = _need();
        uint64 exp = uint64(block.timestamp + 3 days);
        vm.startPrank(account);
        broker.addDelegate(signer, true, Acts.ALL, exp);
        quote.approve(address(broker), 2 * need);
        vm.stopPrank();

        _relay(pk, _op(80), 1, 0);
        assertEq(quote.allowance(account, address(broker)), need);
        assertEq(broker.signedNonce(signer), 1);
        _relay(pk, _op(81), 1, 1);
        assertEq(quote.allowance(account, address(broker)), 0);
        assertEq(broker.signedNonce(signer), 2);

        _relayExpect(pk, _op(82), 1, 2, IBroker.AllowanceShort.selector);
        assertEq(broker.signedNonce(signer), 2);

        vm.startPrank(account);
        quote.approve(address(broker), need);
        broker.setPaused(true);
        vm.stopPrank();
        _relayExpect(pk, _op(82), 1, 2, IBroker.Paused.selector);
        vm.prank(account);
        broker.setPaused(false);

        vm.prank(account);
        broker.updateDelegate(signer, false, actDefault, exp);
        _relayExpect(pk, _op(82), 1, 2, IBroker.MarketDenied.selector);
        vm.prank(account);
        broker.allowMarket(signer, c.marketId(), true);

        vm.prank(account);
        broker.updateDelegate(signer, true, actClaim, exp);
        _relayExpect(pk, _op(82), 1, 2, IBroker.ActionDenied.selector);
        vm.prank(account);
        broker.updateDelegate(signer, true, actDefault, exp);

        uint64 deadline = uint64(block.timestamp);
        bytes memory sig = _sign(pk, broker, _op(82), 1, 2, deadline);
        vm.warp(uint256(deadline) + 1);
        vm.prank(address(0xCAFE));
        vm.expectRevert(IBroker.Expired.selector);
        broker.relayBulk(Settlement.Internal, Ops.pack(_op(82)), 1, deadline, 2, sig);

        vm.prank(account);
        broker.updateDelegate(signer, true, actDefault, uint64(block.timestamp + 1 hours));
        vm.warp(block.timestamp + 2 hours);
        _relayExpect(pk, _op(82), 1, 2, IBroker.DelegateExpired.selector);
        assertEq(broker.signedNonce(signer), 2);
        assertEq(quote.allowance(account, address(broker)), need, "a refused bulk spends nothing");
        _noResidue();
    }

    /// An owner-signed bulk (generation 0) draws on the same allowance as a delegate's pull: what it spends a delegate
    /// cannot pull after it.
    function test_ownerRelayDrawsOnTheOneAllowance() public {
        uint256 pk = 0xA11CE;
        address owner = vm.addr(pk);
        Broker owned = Broker(factory.create(owner));
        quote.mint(owner, 1e30);
        vm.startPrank(owner);
        quote.approve(address(owned), _need());
        owned.addDelegate(a, true, Acts.ALL, uint64(block.timestamp + 2 days));
        vm.stopPrank();
        Op[] memory ops = _op(90);
        bytes memory sig = _sign(pk, owned, ops, 0, 0, type(uint64).max);
        vm.prank(address(0xCAFE));
        owned.relayBulk(Settlement.Internal, Ops.pack(ops), 0, type(uint64).max, 0, sig);
        assertEq(owned.signedNonce(owner), 1);
        assertEq(quote.allowance(owner, address(owned)), 0);
        vm.prank(a);
        vm.expectRevert(IBroker.AllowanceShort.selector);
        owned.place(OloOps.key(c), _bid(91));
        assertEq(quote.balanceOf(address(owned)), 0);
    }

    // ------------------------------------------- the nonce in the seat

    /// A delegate's nonce sits in its seat's word. Every owner write to the seat (renewal, scope, pause, market)
    /// leaves it where the relay put it, so a spent bulk stays spent, and the relay leaves the seat's other fields.
    function test_seatWritesKeepTheNonceSoASpentBulkStaysSpent() public {
        uint256 pk = 0xBEEF;
        address signer = vm.addr(pk);
        uint64 exp = uint64(block.timestamp + 3 days);
        vm.prank(account);
        broker.addDelegate(signer, true, Acts.ALL, exp);
        bytes32 seat = _seatOf(signer);
        _relay(pk, _op(80), 1, 0);
        assertEq(broker.signedNonce(signer), 1);
        assertEq(_seatOf(signer) & ~_NONCE_FIELD, seat, "the relay moves no other field");
        assertEq(_seatOf(signer) & _NONCE_FIELD, bytes32(uint256(1) << 176), "the nonce at bits 176-239");

        vm.startPrank(account);
        broker.updateDelegate(signer, false, actClaim, exp + 1 days);
        broker.allowMarket(signer, c.marketId(), true);
        broker.setPaused(true);
        broker.setPaused(false);
        broker.updateDelegate(signer, true, actDefault, exp + 2 days);
        vm.stopPrank();
        assertEq(broker.signedNonce(signer), 1);
        _relayExpect(pk, _op(80), 1, 0, IBroker.BadNonce.selector);
        _relay(pk, _op(81), 1, 1);
        assertEq(broker.signedNonce(signer), 2);
        (uint64 expiry, uint64 generation, uint16 actions,, bool active, bool allMarkets) = broker.delegateOf(signer);
        assertEq(expiry, exp + 2 days);
        assertEq(generation, 1);
        assertEq(actions, actDefault);
        assertTrue(active);
        assertTrue(allMarkets);
        _noResidue();
    }

    /// A new seating is a new generation: the old bulks fail on it, and the nonce runs on from where it was.
    function test_aNewSeatingVoidsOldBulksAndTheNonceRunsOn() public {
        uint256 pk = 0xBEEF;
        address signer = vm.addr(pk);
        vm.prank(account);
        broker.addDelegate(signer, true, Acts.ALL, uint64(block.timestamp + 3 days));
        _relay(pk, _op(80), 1, 0);
        vm.startPrank(account);
        broker.revokeDelegate(signer);
        broker.addDelegate(signer, true, Acts.ALL, uint64(block.timestamp + 3 days));
        vm.stopPrank();
        assertEq(broker.signedNonce(signer), 1);
        _relayExpect(pk, _op(81), 1, 1, IBroker.BadGeneration.selector);
        _relay(pk, _op(81), 2, 1);
        assertEq(broker.signedNonce(signer), 2);
        _noResidue();
    }

    /// The owner's nonce shares slot 0 with the delegate count and the pause, and neither side moves the other.
    function test_theOwnersNonceAndSlotZeroLeaveEachOtherAlone() public {
        uint256 pk = 0xA11CE;
        address owner = vm.addr(pk);
        Broker owned = _ownedBy(owner);
        _relayOn(owned, pk, 0, 0, 90);
        assertEq(owned.signedNonce(owner), 1);
        vm.startPrank(owner);
        owned.addDelegate(a, true, Acts.ALL, uint64(block.timestamp + 2 days));
        owned.addDelegate(b, true, Acts.ALL, uint64(block.timestamp + 2 days));
        owned.setPaused(true);
        vm.stopPrank();
        assertEq(owned.signedNonce(owner), 1);
        // the owner is never paused: its bulk runs, and the nonce it writes leaves the pause and the count
        _relayOn(owned, pk, 0, 1, 91);
        assertEq(owned.signedNonce(owner), 2);
        assertTrue(owned.paused());
        assertEq(owned.activeDelegates().length, 2);
        vm.prank(owner);
        owned.invalidateNonces(10);
        assertTrue(owned.paused());
        assertEq(owned.activeDelegates().length, 2);
        vm.prank(owner);
        owned.revokeDelegate(a);
        assertEq(owned.signedNonce(owner), 10);
        // a delegate's nonce is its own: the owner's moves did not touch it
        assertEq(owned.signedNonce(b), 0);
    }

    /// A nonce is 64 bits. Its last value, 2^64 - 1, may be set and relays nothing; past it, nothing may be set.
    function test_aNonceStopsAtTheTopOf64Bits() public {
        uint256 max = type(uint64).max;
        uint256 pk = 0xBEEF;
        address signer = vm.addr(pk);
        vm.prank(account);
        broker.addDelegate(signer, true, Acts.ALL, uint64(block.timestamp + 3 days));
        bytes32 seat = _seatOf(signer);
        vm.prank(signer);
        vm.expectRevert(IBroker.BadNonce.selector);
        broker.invalidateNonces(max + 1);
        vm.prank(signer);
        broker.invalidateNonces(max);
        assertEq(broker.signedNonce(signer), max);
        assertEq(_seatOf(signer) & ~_NONCE_FIELD, seat, "the nonce field alone moved");
        _relayExpect(pk, _op(80), 1, max, IBroker.BadNonce.selector);
        _relayExpect(pk, _op(80), 1, max + 1, IBroker.BadNonce.selector);
        vm.prank(signer);
        vm.expectRevert(IBroker.BadNonce.selector);
        broker.invalidateNonces(max);

        // the owner's, in slot 0, the same
        uint256 ownerPk = 0xA11CE;
        address owner = vm.addr(ownerPk);
        Broker owned = _ownedBy(owner);
        vm.prank(owner);
        vm.expectRevert(IBroker.BadNonce.selector);
        owned.invalidateNonces(max + 1);
        vm.prank(owner);
        owned.invalidateNonces(max);
        bytes memory sig = _sign(ownerPk, owned, _op(90), 0, max, type(uint64).max);
        vm.expectRevert(IBroker.BadNonce.selector);
        owned.relayBulk(Settlement.Internal, Ops.pack(_op(90)), 0, type(uint64).max, max, sig);
        assertEq(owned.signedNonce(owner), max);
        assertFalse(owned.paused());
    }

    /// An address with no seat may move its own nonce; the field waits in its empty seat for a later seating.
    function test_anUnseatedNonceCarriesIntoALaterSeat() public {
        uint256 pk = 0xBEEF;
        address signer = vm.addr(pk);
        vm.prank(signer);
        broker.invalidateNonces(3);
        assertEq(broker.signedNonce(signer), 3);
        (, uint64 generation,,, bool active,) = broker.delegateOf(signer);
        assertEq(generation, 0);
        assertFalse(active);
        _relayExpect(pk, _op(80), 0, 3, IBroker.BadGeneration.selector);
        vm.prank(account);
        broker.addDelegate(signer, true, Acts.ALL, uint64(block.timestamp + 3 days));
        assertEq(broker.signedNonce(signer), 3);
        _relayExpect(pk, _op(80), 1, 0, IBroker.BadNonce.selector);
        _relay(pk, _op(80), 1, 3);
        assertEq(broker.signedNonce(signer), 4);
    }

    /// The nonce's bits in the seat's word: expiry 0-63, generation 64-127, actions 128-143, index 144-151, active 152,
    /// allMarkets 160, paused 168, nonce 176-239.
    bytes32 internal constant _NONCE_FIELD = bytes32(uint256(type(uint64).max) << 176);

    /// `who`'s seat word, read raw: `_delegates` is the mapping at slot 1 (slot 0 holds the count, the pause and the
    /// owner's nonce).
    function _seatOf(address who) internal view returns (bytes32) {
        return vm.load(address(broker), keccak256(abi.encode(who, uint256(1))));
    }

    function _ownedBy(address owner) internal returns (Broker owned) {
        owned = Broker(factory.create(owner));
        quote.mint(owner, 1e30);
        vm.prank(owner);
        quote.approve(address(owned), type(uint256).max);
    }

    function _relayOn(Broker on, uint256 pk, uint64 generation, uint256 nonce, uint32 pos) internal {
        bytes memory sig = _sign(pk, on, _op(pos), generation, nonce, type(uint64).max);
        vm.prank(address(0xCAFE));
        on.relayBulk(Settlement.Internal, Ops.pack(_op(pos)), generation, type(uint64).max, nonce, sig);
    }
}
