// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Artifacts} from "../../script/olo/Artifacts.sol";

/// The periphery's shipping contracts reserve no memory for stack values (the core's OloNoSpill, for this repo). A
/// function whose values do not fit via-IR's reachable stack slots has some moved to memory, which the compiler then
/// reserves from 0x80 for the whole contract: every entry's free memory pointer starts past it, so one function's
/// spill costs every call of the contract (on the router, 40 to 60 gas a swap, as measured). A change that
/// brings a spill back fails here. Read from the shipping builds (script/build.sh), each only if it is fresh.
contract PeripheryNoSpillTest is Test {
    /// The runtime code opens with mstore(0x40, 0x80): PUSH1 0x80, a DUP1 where the compiler keeps the value, PUSH1
    /// 0x40, MSTORE. A reserve makes the first push a larger value.
    function _noReserve(string memory art) internal view {
        require(vm.exists(art), string.concat(art, " missing: run `script/build.sh` first"));
        Artifacts.requireFresh(art, "");
        bytes memory code = vm.getDeployedCode(art);
        bool plain = bytes5(code) == bytes5(0x6080604052) || bytes6(code) == bytes6(0x608080604052);
        assertTrue(plain, string.concat(art, ": the free memory pointer starts past 0x80 (a stack spill)"));
    }

    function test_router_reserves_no_memory_for_stack_values() public view {
        _noReserve(Artifacts.ROUTER_ART);
    }

    function test_uncross_reserves_no_memory_for_stack_values() public view {
        _noReserve("out-hirun/OloFlashUncross.sol/OloFlashUncross.json");
    }

    function test_broker_and_its_factory_reserve_no_memory_for_stack_values() public view {
        _noReserve("out-broker/Broker.sol/Broker.json");
        _noReserve(Artifacts.BROKER_FACTORY_ART);
    }

    function test_flip_and_its_factory_reserve_no_memory_for_stack_values() public view {
        _noReserve("out-broker/FlipStrategy.sol/FlipStrategy.json");
        _noReserve(Artifacts.FLIP_FACTORY_ART);
    }
}
