// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {OloReplayFullTest} from "./OloReplayFull.t.sol";

/// test/OloReplayFull.t.sol's replay at 4 significant figures: every 100th tick.
contract OloReplayFull4Test is OloReplayFullTest {
    function _sigFigs() internal pure override returns (uint8) {
        return 4;
    }
}
