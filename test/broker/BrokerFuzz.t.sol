// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {BrokerFixture} from "./BrokerFixture.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {OloMath} from "olobook/src/libraries/OloMath.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";

/// A place's on-chain escrow against the book's own debit: from an empty account, the clone pulls exactly what the book
/// escrows, so the account is empty again after the place. 1,000 reproducible cases, the seed is the loop index.
contract BrokerPlaceFuzzTest is BrokerFixture {
    function test_placePullsTheBooksEscrow_1000() public {
        for (uint256 i; i < 1_000; ++i) {
            uint256 amount = 10_000 + uint256(keccak256(abi.encode(i, "amount"))) % (1 << 60);
            uint256 tick = T - 10_000 + (uint256(keccak256(abi.encode(i, "tick"))) % 20_000);
            bool bid = i % 2 == 0;
            uint256 params = OloOps.placeW(bid, tick, amount, uint32(10_000 + i), SettleFlags.AUTO);
            (uint256 q, uint256 units) = OloMath.toUnits(amount);
            uint256 stored = units * OloMath.pow10(q);
            uint256 escrow = bid ? PriceGrid.quoteUp(stored, tick) : stored;
            assertEq(_escrow(params), escrow);
            uint256 baseWallet = base.balanceOf(account);
            uint256 quoteWallet = quote.balanceOf(account);
            vm.prank(account);
            broker.place(OloOps.key(c), params);
            assertEq(quoteWallet - quote.balanceOf(account), bid ? escrow : 0);
            assertEq(baseWallet - base.balanceOf(account), bid ? 0 : escrow);
            assertEq(book.balanceOf(quoteId, address(broker)), 0);
            assertEq(book.balanceOf(baseId, address(broker)), 0);
        }
        _noResidue();
    }
}

/// Takes paid from the owner's wallet against the book. One deployment, seeded slices of one resting order. The ask is
/// larger than 2^30 wei, so the book fills whole units of 10^q and `baseOut` can be below the requested amount. From an
/// empty account a take without AUTO reverts with nothing moved; with AUTO the wallet pays exactly the input and the
/// account is left empty. Seed is the loop index.
contract BrokerTakeFuzzTest is BrokerFixture {
    uint256 internal constant AUTO_TAKE = uint256(SettleFlags.AUTO) << 113;

    function test_takeFromTheWallet_seedA() public {
        _slices(0xA11, 400);
    }

    function test_takeFromTheWallet_seedB() public {
        _slices(0xB22, 400);
    }

    function test_takeFromTheWallet_seedC() public {
        _slices(0xC33, 400);
    }

    function _slices(uint256 seed, uint256 n) internal {
        address maker = _plain(T, false, 8_000 * LOT);
        bytes memory list = OloOps.poolList(OloOps.poolEntry(posOf[maker], T));
        for (uint256 i; i < n; ++i) {
            uint256 amount = 10_000 + uint256(keccak256(abi.encode(i, seed))) % (2 * LOT);
            uint256 params = OloOps.tagW(c, OloOps.takeW(true, amount, SettleFlags.AUTO));
            uint256 pull = _walletPull(abi.encodeCall(broker.take, (OloOps.key(c), list, params)));
            assertEq(uint128(pull), 0, "a buy pulls no base");
            uint256 wallet = quote.balanceOf(account);
            vm.prank(account);
            vm.expectRevert();
            broker.take(OloOps.key(c), list, params & ~AUTO_TAKE);
            assertEq(quote.balanceOf(account), wallet, "the account alone moves nothing");
            vm.prank(account);
            (uint256 baseOut, uint256 quoteIn) = broker.take(OloOps.key(c), list, params);
            assertLe(baseOut, amount);
            assertGt(baseOut, 0);
            assertEq(pull >> 128, quoteIn);
            assertEq(wallet - quote.balanceOf(account), quoteIn);
            assertEq(book.balanceOf(quoteId, address(broker)), 0);
            assertEq(quote.balanceOf(address(broker)), 0);
        }
    }

    function test_eightOrdersFromTheWallet() public {
        bytes memory entries;
        for (uint256 i; i < 8; ++i) {
            address maker = _plain(T + i, false, LOT);
            entries = bytes.concat(entries, OloOps.poolEntry(posOf[maker], T + i));
        }
        bytes memory list = OloOps.poolList(entries);
        uint256 params = OloOps.tagW(c, OloOps.takeW(true, 8 * LOT, SettleFlags.AUTO));
        uint256 pull = _walletPull(abi.encodeCall(broker.take, (OloOps.key(c), list, params)));
        uint256 wallet = quote.balanceOf(account);
        vm.prank(account);
        (uint256 baseOut, uint256 quoteIn) = broker.take(OloOps.key(c), list, params);
        assertEq(baseOut, 8 * LOT);
        assertEq(uint128(pull), 0);
        assertEq(pull >> 128, quoteIn);
        assertEq(wallet - quote.balanceOf(account), quoteIn);
        assertEq(book.balanceOf(quoteId, address(broker)), 0);
        _noResidue();
    }

    function test_sellsFromTheWallet_300() public {
        address maker = _plain(T, true, 2_000 * LOT);
        bytes memory list = OloOps.poolList(OloOps.poolEntry(posOf[maker], T));
        for (uint256 i; i < 300; ++i) {
            uint256 amount = 10_000 + uint256(keccak256(abi.encode(i, uint256(0x5E11)))) % LOT;
            uint256 params = OloOps.tagW(c, OloOps.takeW(false, amount, SettleFlags.AUTO));
            uint256 pull = _walletPull(abi.encodeCall(broker.take, (OloOps.key(c), list, params)));
            assertEq(pull >> 128, 0, "a sell pulls no quote");
            uint256 wallet = base.balanceOf(account);
            vm.prank(account);
            vm.expectRevert();
            broker.take(OloOps.key(c), list, params & ~AUTO_TAKE);
            vm.prank(account);
            (uint256 baseOut, uint256 quoteIn) = broker.take(OloOps.key(c), list, params);
            assertEq(uint128(pull), baseOut);
            assertGt(quoteIn, 0);
            assertEq(wallet - base.balanceOf(account), baseOut);
            assertEq(book.balanceOf(baseId, address(broker)), 0);
            assertEq(base.balanceOf(address(broker)), 0);
        }
    }
}
