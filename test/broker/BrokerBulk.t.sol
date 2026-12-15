// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {Acts, BrokerSig, Op, Ops} from "./BrokerTestLib.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {Broker} from "../../src/broker/Broker.sol";
import {IBroker, OpKind, Settlement} from "../../src/broker/IBroker.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {C_KEY_MASK} from "olobook/src/types/Market.sol";
import {MarketWord} from "olobook/src/interfaces/MarketWord.sol";
import {IOwned2Step} from "olobook/src/interfaces/IOwned2Step.sol";

/// The bulk entries: `runBulk`, the owner's `listOpenAndRun` (a listing and its orders in one transaction, or neither)
/// and `relayBulk` (a signed bulk's deadline and nonces).
contract BrokerBulkTest is BrokerFixture {
    address internal delegate = address(0xD11);
    address internal third = address(0x3333);

    function test_anEmptyBulkIsEmptyBulk() public {
        vm.prank(account);
        vm.expectRevert(IBroker.EmptyBulk.selector);
        broker.runBulk(Settlement.Internal, Ops.pack(new Op[](0)));
        vm.expectRevert(IBroker.EmptyBulk.selector);
        broker.relayBulk(Settlement.Internal, Ops.pack(new Op[](0)), 0, type(uint64).max, 0, "");
    }

    function test_listOpenAndRunIsOneTransaction() public {
        MockERC20 base2 = new MockERC20("Base 2", "B2", 6);
        MockERC20 quote2 = new MockERC20("Quote 2", "Q2", 6);
        base2.mint(account, 10 * LOT);
        vm.prank(account);
        base2.approve(address(broker), type(uint256).max);
        book.setCurrentListingFee(1_000);
        vm.deal(account, 1_000);
        Op[] memory ops = new Op[](1);
        // The market word in the op is ignored. The key is taken from the listing this call just made.
        ops[0] = Op(OpKind.Place, 0, OloOps.placeW(false, T, LOT, 7, SettleFlags.AUTO), 0, 0, "");
        uint32 before = book.marketCount();
        vm.prank(account);
        (uint32 id, MarketWord k) = broker.listOpenAndRun{value: 1_000}(
            address(base2), address(quote2), 50, 6, 1, 0, Ops.pack(ops), Settlement.Internal
        );
        assertEq(book.marketCount(), before + 1);
        assertEq(id, before + 1);
        MarketWord cur = book.configOf(id);
        assertEq(MarketWord.unwrap(cur) & C_KEY_MASK, MarketWord.unwrap(k));
        (,,,, address maker) = book.orderOf(cur, 7);
        assertEq(maker, address(broker));
        assertEq(base2.balanceOf(address(broker)), 0);
        assertEq(quote2.balanceOf(address(broker)), 0);
        assertEq(address(broker).balance, 0);
        assertEq(address(book).balance, 1_000);
    }

    function test_listOpenAndRunRevertsTogether() public {
        MockERC20 base2 = new MockERC20("Base 3", "B3", 6);
        MockERC20 quote2 = new MockERC20("Quote 3", "Q3", 6);
        base2.mint(account, 10 * LOT);
        vm.prank(account);
        base2.approve(address(broker), type(uint256).max);
        book.setCurrentListingFee(1_000);
        vm.deal(account, 2_000);
        Op[] memory ops = new Op[](1);
        ops[0] = Op(OpKind.Place, 0, OloOps.placeW(false, 1, LOT, 8, SettleFlags.AUTO), 0, 0, "");
        uint32 before = book.marketCount();
        vm.prank(account);
        vm.expectRevert();
        broker.listOpenAndRun{value: 1_000}(
            address(base2), address(quote2), 50, 6, 1, 0, Ops.pack(ops), Settlement.Internal
        );
        assertEq(book.marketCount(), before);
        assertEq(address(book).balance, 0);

        ops[0] = Op(OpKind.Place, 0, OloOps.placeW(false, T, LOT, 8, SettleFlags.AUTO), 0, 0, "");
        vm.prank(account);
        vm.expectRevert();
        broker.listOpenAndRun{value: 1}(
            address(base2), address(quote2), 50, 6, 1, 0, Ops.pack(ops), Settlement.Internal
        );
        assertEq(book.marketCount(), before);
    }

    function test_anEmptyListingBulkListsNothing() public {
        uint32 before = book.marketCount();
        vm.prank(account);
        vm.expectRevert(IBroker.EmptyBulk.selector);
        broker.listOpenAndRun(address(base), address(quote), 3_000, 6, 1, 0, Ops.pack(new Op[](0)), Settlement.Internal);
        assertEq(book.marketCount(), before);
    }

    function test_onlyTheOwnerListsAndBulks() public {
        Op[] memory ops = new Op[](1);
        ops[0] = Op(OpKind.Place, 0, OloOps.placeW(true, T, LOT, 72, SettleFlags.AUTO), 0, 0, "");
        vm.deal(address(factory), 1 ether);
        vm.prank(address(factory));
        vm.expectRevert(IOwned2Step.NotOwner.selector);
        broker.listOpenAndRun{value: 1 ether}(
            address(base), address(quote), 3_000, 6, 1, 0, Ops.pack(ops), Settlement.Internal
        );
        vm.prank(account);
        broker.addDelegate(delegate, true, Acts.ALL, uint64(block.timestamp + 30 days));
        vm.prank(delegate);
        vm.expectRevert(IOwned2Step.NotOwner.selector);
        broker.listOpenAndRun(address(base), address(quote), 3_000, 6, 1, 0, Ops.pack(ops), Settlement.Internal);
    }

    function test_aSignedBulkExpiresAtItsDeadline() public {
        uint256 pk = 0xB0B;
        address signer = vm.addr(pk);
        Broker owned = Broker(factory.create(signer));
        quote.mint(signer, 1e30);
        vm.prank(signer);
        quote.approve(address(owned), type(uint256).max);
        Op[] memory ops = _onePlace(81);
        uint64 deadline = uint64(block.timestamp + 1 hours);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, BrokerSig.digest(owned, Settlement.Internal, ops, 0, 0, deadline));
        bytes memory sig = abi.encodePacked(r, s, v);
        // the deadline is signed: relayed with another one, the signature recovers someone with no seat
        vm.expectRevert(IBroker.BadGeneration.selector);
        owned.relayBulk(Settlement.Internal, Ops.pack(ops), 0, deadline + 1, 0, sig);
        vm.warp(uint256(deadline) + 1);
        vm.expectRevert(IBroker.Expired.selector);
        owned.relayBulk(Settlement.Internal, Ops.pack(ops), 0, deadline, 0, sig);
        vm.warp(deadline);
        owned.relayBulk(Settlement.Internal, Ops.pack(ops), 0, deadline, 0, sig);
        assertEq(owned.signedNonce(signer), 1);
    }

    function test_aSignerInvalidatesItsOwnOutstandingBulks() public {
        uint256 pk = 0x0A11CE;
        address signer = vm.addr(pk);
        Broker owned = Broker(factory.create(signer));
        quote.mint(signer, 1e30);
        vm.prank(signer);
        quote.approve(address(owned), type(uint256).max);
        Op[] memory ops = new Op[](1);
        ops[0] = Op(
            OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, T, LOT, 71, SettleFlags.AUTO), 0, 0, ""
        );
        (uint8 v, bytes32 r, bytes32 s) =
            vm.sign(pk, BrokerSig.digest(owned, Settlement.Internal, ops, 0, 0, type(uint64).max));
        bytes memory signed0 = abi.encodePacked(r, s, v);
        // only the signer's own nonce moves, and only forward
        vm.prank(third);
        owned.invalidateNonces(5);
        assertEq(owned.signedNonce(signer), 0);
        vm.prank(signer);
        owned.invalidateNonces(1);
        assertEq(owned.signedNonce(signer), 1);
        vm.prank(signer);
        vm.expectRevert(IBroker.BadNonce.selector);
        owned.invalidateNonces(1);
        // the bulk signed at nonce 0 can no longer be relayed; one signed at 1 can
        vm.prank(address(0xCAFE));
        vm.expectRevert(IBroker.BadNonce.selector);
        owned.relayBulk(Settlement.Internal, Ops.pack(ops), 0, type(uint64).max, 0, signed0);
        (v, r, s) = vm.sign(pk, BrokerSig.digest(owned, Settlement.Internal, ops, 0, 1, type(uint64).max));
        vm.prank(address(0xCAFE));
        owned.relayBulk(Settlement.Internal, Ops.pack(ops), 0, type(uint64).max, 1, abi.encodePacked(r, s, v));
        assertEq(owned.signedNonce(signer), 2);
    }

    function _onePlace(uint32 pos) internal view returns (Op[] memory ops) {
        ops = new Op[](1);
        ops[0] = Op(
            OpKind.Place, MarketWord.unwrap(OloOps.key(c)), OloOps.placeW(true, T, LOT, pos, SettleFlags.AUTO), 0, 0, ""
        );
    }
}
