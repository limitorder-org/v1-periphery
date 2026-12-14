// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {OloOps} from "olobook/test/OloOps.sol";
import {SettleFlags} from "olobook/src/libraries/Flags.sol";
import {TAG_CARRIED} from "olobook/src/types/Market.sol";
import {OloParams} from "../src/libraries/OloParams.sol";

/// OloParams names the book's params layout once for the periphery, copying offsets the core keeps as private and
/// internal constants of its own contracts (OloBook, OloBookOrders, OloBookTakes, OloBookBatches), which no other
/// contract can read. These tests pin each copy to the constant the core's source declares, read from the pinned
/// core's files, and the two words OloParams builds or reads to the core's own encoders (OloOps, which the core's
/// tests hold to the book). A core whose layout moved fails here before a periphery entry sends a word the book reads
/// another way.
contract OloParamsLayoutTest is Test {
    string internal constant CORE = "lib/v1-core/src/";
    /// The core's PROBE_SHIFT, read once: the fuzzed place words put their probes where the core reads them.
    uint256 internal coreProbeShift;

    function setUp() public {
        coreProbeShift = _core("base/OloBookOrders.sol", "PROBE_SHIFT");
    }

    /// The value `file` declares for `name` (`constant <name> = <value>;`, decimal or hex), declared exactly once.
    function _core(string memory file, string memory name) internal view returns (uint256) {
        string[] memory parts =
            vm.split(vm.readFile(string.concat(CORE, file)), string.concat(" constant ", name, " = "));
        require(parts.length == 2, string.concat(name, ": not declared once in ", file));
        return vm.parseUint(vm.trim(vm.split(parts[1], ";")[0]));
    }

    function test_placeCancelClaimModifyAndTheRestAreOloBooks() public view {
        assertEq(OloParams.PLACE_TICK, _core("OloBook.sol", "PLACE_TICK"), "PLACE_TICK");
        assertEq(OloParams.PLACE_AMOUNT, _core("OloBook.sol", "PLACE_AMOUNT"), "PLACE_AMOUNT");
        assertEq(OloParams.PLACE_POS, _core("OloBook.sol", "PLACE_POS"), "PLACE_POS");
        assertEq(OloParams.PLACE_FLAGS, _core("OloBook.sol", "PLACE_FLAGS"), "PLACE_FLAGS");
        assertEq(OloParams.ORDER_FLAGS, _core("OloBook.sol", "ORDER_FLAGS"), "ORDER_FLAGS");
        assertEq(OloParams.MODIFY_TICK, _core("OloBook.sol", "MODIFY_TICK"), "MODIFY_TICK");
        assertEq(OloParams.MODIFY_AMOUNT, _core("OloBook.sol", "MODIFY_AMOUNT"), "MODIFY_AMOUNT");
        assertEq(OloParams.MODIFY_FLAGS, _core("OloBook.sol", "MODIFY_FLAGS"), "MODIFY_FLAGS");
        assertEq(OloParams.REST_TICK, _core("OloBook.sol", "REST_TICK"), "REST_TICK");
        assertEq(OloParams.REST_POS, _core("OloBook.sol", "REST_POS"), "REST_POS");
    }

    /// A place's flags: the probes from PROBE_SHIFT, 4 bits of them; the low nibble the book's, SettleFlags but bit 0.
    function test_aPlacesFlagsAreOloBookOrders() public view {
        uint256 shift = _core("base/OloBookOrders.sol", "PROBE_SHIFT");
        assertEq(OloParams.PROBE_SHIFT, shift, "PROBE_SHIFT");
        assertEq(OloParams.MAX_PROBES, 0xff >> shift, "MAX_PROBES: the flags byte above the shift");
        assertEq(
            OloParams.PLACE_UNUSED_FLAGS,
            _core("base/OloBookOrders.sol", "NOT_PLACE_FLAGS") & ~uint256(SettleFlags.MASK),
            "PLACE_UNUSED_FLAGS"
        );
    }

    function test_aTakesFieldsAndModeBitsAreOloBookTakes() public view {
        string memory f = "base/OloBookTakes.sol";
        assertEq(OloParams.TAKE_AMOUNT, _core(f, "TAKE_AMOUNT"), "TAKE_AMOUNT");
        assertEq(OloParams.TAKE_MODE, _core(f, "TAKE_MODE"), "TAKE_MODE");
        assertEq(OloParams.TAKE_WALLET, _core(f, "TAKE_WALLET"), "TAKE_WALLET");
        assertEq(OloParams.TAKE_QUOTE, _core(f, "TAKE_QUOTE"), "TAKE_QUOTE");
        assertEq(OloParams.TAKE_CALLBACK, _core(f, "TAKE_CALLBACK"), "TAKE_CALLBACK");
        assertEq(OloParams.TAKE_CALLBACK, SettleFlags.CALLBACK, "TAKE_CALLBACK: SettleFlags.CALLBACK");
        assertEq(OloParams.TAKE_PROBES, _core(f, "TAKE_PROBES"), "TAKE_PROBES");
        assertEq(OloParams.TAKE_FOK, _core(f, "TAKE_FOK"), "TAKE_FOK");
        // the reserved byte: from maxLeft's end up to the tag
        uint256 maxLeftMask = _core(f, "MAX_LEFT_MASK");
        uint256 end = _core(f, "TAKE_MAX_LEFT");
        while (maxLeftMask != 0) {
            maxLeftMask >>= 1;
            ++end;
        }
        assertEq(end + 8, TAG_CARRIED, "maxLeft's end and the tag a byte apart");
        assertEq(OloParams.TAKE_RESERVED, uint256(0xff) << end, "TAKE_RESERVED");
        // a takeThenRest's limitTick sits where a take's maxLeft starts
        assertEq(OloParams.REST_TICK, _core(f, "TAKE_MAX_LEFT"), "REST_TICK at TAKE_MAX_LEFT");
    }

    function test_aBatchsFieldsAndKindsAreOloBookBatches() public view {
        string memory f = "base/OloBookBatches.sol";
        assertEq(OloParams.BP_KIND_MASK, _core(f, "BP_KIND_MASK"), "BP_KIND_MASK");
        assertEq(OloParams.BP_SLOT, _core(f, "BP_SLOT"), "BP_SLOT");
        assertEq(OloParams.BP_FLAGS, _core(f, "BP_FLAGS"), "BP_FLAGS");
        assertEq(OloParams.BP_MASK, _core(f, "BP_MASK"), "BP_MASK");
        assertEq(OloParams.BP_TICKS, _core(f, "BP_TICKS"), "BP_TICKS");
        assertEq(OloParams.BP_TICK_BITS, _core(f, "BP_TICK_BITS"), "BP_TICK_BITS");
        assertEq(OloParams.BP_SIDES, _core(f, "BP_SIDES"), "BP_SIDES");
        assertEq(OloParams.BP_AMOUNT_BITS, _core(f, "BP_AMOUNT_BITS"), "BP_AMOUNT_BITS");
        assertEq(OloParams.BATCH_POST, _core(f, "BATCH_POST"), "BATCH_POST");
        assertEq(OloParams.BATCH_REPLACE, _core(f, "BATCH_REPLACE"), "BATCH_REPLACE");
        assertEq(OloParams.BATCH_MODIFY, _core(f, "BATCH_MODIFY"), "BATCH_MODIFY");
        assertEq(OloParams.BATCH_CANCEL, _core(f, "BATCH_CANCEL"), "BATCH_CANCEL");
        assertEq(OloParams.BATCH_CLAIM, _core(f, "BATCH_CLAIM"), "BATCH_CLAIM");
    }

    /// `placeWord` is the core's place word, its probes in the flags' high nibble.
    function testFuzz_placeWordIsTheCoresPlace(bool isBid, uint256 tick, uint256 amount, uint32 pos, uint8 probes)
        public
        view
    {
        tick = bound(tick, 0, (1 << 26) - 1);
        amount = bound(amount, 0, (1 << 112) - 1);
        probes = uint8(bound(probes, 0, OloParams.MAX_PROBES));
        assertEq(
            OloParams.placeWord(isBid, tick, amount, pos, probes),
            OloOps.placeW(isBid, tick, amount, pos, uint8(uint256(probes) << coreProbeShift))
        );
    }

    /// `takeAmount` and `takeMode` read back what the core's take and takeThenRest words carry.
    function testFuzz_takeAmountAndModeReadTheCoresTake(
        bool buy,
        uint256 amount,
        uint8 mode,
        uint256 maxLeft,
        uint256 tick,
        uint32 pos
    ) public pure {
        amount = bound(amount, 0, (1 << 112) - 1);
        maxLeft = bound(maxLeft, 0, (1 << 77) - 1);
        tick = bound(tick, 0, (1 << 26) - 1);
        uint256 take = OloOps.takeW(buy, amount, mode, maxLeft);
        assertEq(OloParams.takeAmount(take), amount, "take: amount");
        assertEq(OloParams.takeMode(take), mode, "take: mode");
        assertEq(take & OloParams.TAKE_RESERVED, 0, "take: nothing in the reserved byte");
        uint256 rest = OloOps.restW(buy, amount, tick, mode, pos);
        assertEq(OloParams.takeAmount(rest), amount, "takeThenRest: amount");
        assertEq(OloParams.takeMode(rest), mode, "takeThenRest: mode");
        assertEq((rest >> OloParams.REST_TICK) & ((1 << 26) - 1), tick, "takeThenRest: limitTick");
        assertEq(uint32(rest >> OloParams.REST_POS), pos, "takeThenRest: pos");
    }
}
