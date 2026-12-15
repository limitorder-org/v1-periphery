// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {OloReplayFullTest} from "./OloReplayFull.t.sol";

/// test/OloReplayFull.t.sol's replay at 5 significant figures: every maker tick a multiple of 10.
contract OloReplayFull5Test is OloReplayFullTest {
    function _sigFigs() internal pure override returns (uint8) {
        return 5;
    }
}
