// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {DeployTestToken} from "../script/olo/DeployTestToken.s.sol";
import {MockPermitERC20} from "../script/olo/MockPermitERC20.sol";

/// The testnet's test token: anyone mints it, it takes permits, and it is refused on a chain with value.
contract DeployTestTokenTest is Test {
    DeployTestToken script;
    address constant DEPLOYER = address(0xD3E9);

    function setUp() public {
        script = new DeployTestToken();
    }

    /// A keyless run records the deployer's one transaction; the token is named as asked, and anyone mints it.
    function test_a_test_token_anyone_mints() public {
        uint256[3] memory ids = [uint256(97), 11155111, 31337];
        for (uint256 i; i < 3; ++i) {
            vm.chainId(ids[i]);
            uint256 nonce = vm.getNonce(DEPLOYER);
            MockPermitERC20 t = MockPermitERC20(script.deployToken("Test Tether USD", "tUSDT", 6, 0, DEPLOYER));
            assertEq(vm.getNonce(DEPLOYER), nonce + 1, "the deployer's transaction");
            assertEq(t.name(), "Test Tether USD");
            assertEq(t.symbol(), "tUSDT");
            assertEq(t.decimals(), 6);
            vm.prank(address(0xA11CE));
            t.mint(address(0xB0B), 1e6);
            assertEq(t.balanceOf(address(0xB0B)), 1e6, "anyone mints");
        }
        vm.chainId(31337);
    }

    /// Never on a chain whose tokens have value, whatever the deployer: refused before anything is sent.
    function test_refused_off_the_testnets() public {
        uint256[5] memory ids = [uint256(1), 56, 8453, 42161, 10];
        for (uint256 i; i < 5; ++i) {
            vm.chainId(ids[i]);
            vm.expectRevert(
                bytes(
                    "a test token, which anyone mints, only on a testnet: BSC testnet, Sepolia, Base Sepolia, Arbitrum Sepolia or a local chain"
                )
            );
            script.deployToken("Test Tether USD", "tUSDT", 6, 0, DEPLOYER);
        }
        vm.chainId(31337);
        vm.expectRevert(bytes("TOKEN_DECIMALS above 36"));
        script.deployToken("Big", "BIG", 37, 0, DEPLOYER);
    }
}
