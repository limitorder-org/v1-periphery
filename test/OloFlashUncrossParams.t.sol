// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {UncrossBase} from "./UncrossBase.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";
import {OloFlashUncross} from "../src/uncross/OloFlashUncross.sol";
import {IOloFlashUncross} from "../src/uncross/IOloFlashUncross.sol";

/// `_paramsIn` exposed, beside `abi.decode` of the same bytes, and once more under junk memory.
contract ParamsInHarness is OloFlashUncross {
    constructor(address book_) OloFlashUncross(book_) {}

    function paramsIn(bytes calldata data) external pure returns (UncrossParams memory) {
        return _paramsIn(data);
    }

    function decoded(bytes calldata data) external pure returns (UncrossParams memory) {
        return abi.decode(data, (UncrossParams));
    }

    /// Junk in the scratch space and past the free memory pointer, the pointer misaligned, then the read.
    function paramsInUnderJunk(bytes calldata data, bytes32 junk) external pure returns (UncrossParams memory) {
        assembly ("memory-safe") {
            mstore(0x00, junk)
            mstore(0x20, not(junk))
            let free := mload(0x40)
            for { let i := 0 } lt(i, 0x400) { i := add(i, 0x20) } { mstore(add(free, i), xor(junk, i)) }
            mstore(0x40, add(free, 0x0b))
        }
        return _paramsIn(data);
    }
}

/// The callback reads `uncross`'s params where they lie in calldata (`OloFlashUncross._paramsIn`: Solidity slices
/// `data` at the tuple's offset, one assembly line names the slice's start, Solidity's accessors read the fields),
/// held to its plain statement: `abi.decode` of the same bytes. The tuple may sit anywhere its offset says, with any
/// bytes around it, as an ABI decoder allows. The one difference is the padding after `data`: a list declared into it
/// reads zeros where `abi.decode` reverts.
contract OloFlashUncrossParamsTest is UncrossBase {
    ParamsInHarness internal harness;

    function setUp() public override {
        super.setUp();
        harness = new ParamsInHarness(address(book));
    }

    /// Any params, behind any number of junk words (the head's offset moved past them) and before any tail: the
    /// in-place read is `abi.decode`'s, and both are the params encoded, clean and under junk memory.
    function testFuzz_paramsIn_is_abi_decode(
        uint256 seed,
        bytes memory list1,
        bytes memory list2,
        uint8 junkWords,
        bytes memory tail,
        bytes32 junk
    ) public view {
        IOloFlashUncross.UncrossParams memory p = _random(seed, list1, list2);
        bytes memory data = _moved(abi.encode(p), junkWords % 8, seed, tail);
        _same(harness.paramsIn(data), harness.decoded(data));
        _same(harness.paramsIn(data), p);
        _same(harness.paramsInUnderJunk(data, junk), p);
    }

    /// A second list declared 5 bytes past `data`'s end, into the padding the call adds after it: `abi.decode` reverts,
    /// the in-place read gives those 5 bytes as zeros. Declared past the padding too, the in-place read reverts.
    function test_aListIntoThePaddingReadsZeros() public {
        bytes memory list2 = hex"0a0b0c0d0e0f1011121314";
        IOloFlashUncross.UncrossParams memory p = _random(1, hex"0102", list2);
        bytes memory data = abi.encode(p);
        // drop the second list's own padding (32 - 11 bytes): `data` ends with the list's last byte
        _truncate(data, data.length - 21);
        _setSecondListLength(data, 11 + 5);
        vm.expectRevert();
        harness.decoded(data);
        assertEq(harness.paramsIn(data).second.list, bytes.concat(list2, bytes5(0)));
        // the call pads `data` with 21 zero bytes: one more is past the calldata
        _setSecondListLength(data, 11 + 22);
        vm.expectRevert();
        harness.paramsIn(data);
    }

    /// The same through `uncross`: its second leg's list runs 5 bytes into the padding the book's callback adds. The
    /// callback reads them as zeros and the book takes that list as given, as it would from any taker sending it: here
    /// the trailing zeros change nothing, and the uncross pays what the list as encoded pays.
    function test_anUncrossWhoseListRunsIntoThePaddingIsTheListItNames() public {
        (bytes memory ask, bytes memory bid) = _cross(T, T + 100, LOT);
        IOloFlashUncross.UncrossParams memory p = _params(
            address(quote),
            PriceGrid.quoteUp(LOT, T) * 2,
            address(quote),
            1,
            _leg(true, LOT, 0, ask),
            _leg(false, LOT, 0, bid)
        );
        bytes memory data = abi.encode(p);
        uint256 pad = 32 - bid.length % 32;
        _truncate(data, data.length - pad);
        _setSecondListLength(data, bid.length + 5);
        uint256 snap = vm.snapshotState();
        uint256 encodedProfit = exec.uncross(p);
        uint256 recipientQuote = quote.balanceOf(recipient);
        assertGt(encodedProfit, 0);
        vm.revertToState(snap);
        (bool ok, bytes memory ret) = address(exec).call(bytes.concat(IOloFlashUncross.uncross.selector, data));
        assertTrue(ok);
        assertEq(abi.decode(ret, (uint256)), encodedProfit);
        assertEq(quote.balanceOf(recipient), recipientQuote);
        _executorEmpty();
    }

    // ------------------------------------------------------------------ helpers

    function _random(uint256 seed, bytes memory list1, bytes memory list2)
        internal
        pure
        returns (IOloFlashUncross.UncrossParams memory)
    {
        return IOloFlashUncross.UncrossParams(
            address(uint160(_h(seed, 0))),
            _h(seed, 1),
            address(uint160(_h(seed, 2))),
            _h(seed, 3),
            address(uint160(_h(seed, 4))),
            _h(seed, 5),
            IOloFlashUncross.Leg(_h(seed, 6), _h(seed, 7), list1),
            IOloFlashUncross.Leg(_h(seed, 8), _h(seed, 9), list2)
        );
    }

    function _h(uint256 seed, uint256 i) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(seed, i)));
    }

    /// `encoded` (abi.encode of one tuple: its offset word, then the tuple) with `k` junk words between the offset and
    /// the tuple, the offset moved past them, and `tail` after.
    function _moved(bytes memory encoded, uint256 k, uint256 seed, bytes memory tail)
        internal
        pure
        returns (bytes memory data)
    {
        data = abi.encode(32 + 32 * k);
        for (uint256 i; i < k; ++i) {
            data = bytes.concat(data, bytes32(_h(seed, 100 + i)));
        }
        bytes memory tuple = new bytes(encoded.length - 32);
        for (uint256 i; i < tuple.length; ++i) {
            tuple[i] = encoded[32 + i];
        }
        data = bytes.concat(data, tuple, tail);
    }

    function _truncate(bytes memory b, uint256 length) internal pure {
        assembly ("memory-safe") {
            mstore(b, length)
        }
    }

    /// The second leg's list length word in a canonical encoding: tuple at 32, the second leg's offset its 8th word,
    /// the list's offset the leg's 3rd.
    function _setSecondListLength(bytes memory data, uint256 length) internal pure {
        assembly ("memory-safe") {
            let tuple := add(data, 64)
            let leg := add(tuple, mload(add(tuple, 224)))
            mstore(add(leg, mload(add(leg, 64))), length)
        }
    }

    function _same(IOloFlashUncross.UncrossParams memory a, IOloFlashUncross.UncrossParams memory b) internal pure {
        assertEq(a.token, b.token, "token");
        assertEq(a.amount, b.amount, "amount");
        assertEq(a.profitToken, b.profitToken, "profitToken");
        assertEq(a.minProfit, b.minProfit, "minProfit");
        assertEq(a.recipient, b.recipient, "recipient");
        assertEq(a.deadline, b.deadline, "deadline");
        assertEq(a.first.c, b.first.c, "first.c");
        assertEq(a.first.params, b.first.params, "first.params");
        assertEq(a.first.list, b.first.list, "first.list");
        assertEq(a.second.c, b.second.c, "second.c");
        assertEq(a.second.params, b.second.params, "second.params");
        assertEq(a.second.list, b.second.list, "second.list");
    }
}
