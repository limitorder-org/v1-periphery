// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {console2} from "forge-std/Script.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {DeployConfig} from "../deploy/DeployConfig.sol";
import {MockPermitERC20} from "./MockPermitERC20.sol";

/// @notice A testnet's test token, for markets whose tokens a chain does not have: the devnet's MockPermitERC20, which
///         anyone mints in any amount (`mint(to, amount)`) and which takes EIP-2612 permits. Never on a chain with
///         value: only on the testnets DeployOlo knows and a local chain. TOKEN_NAME, TOKEN_SYMBOL and TOKEN_DECIMALS
///         name it; the deployer is DeployOlo's (DEPLOYER_PRIVATE_KEY, or DEPLOYER for a dry run whose one transaction
///         the deployer's wallet sends: docs/DEPLOY_OLO.md, section 3, "Deploy from a wallet").
///
///         TOKEN_NAME="Test Tether USD" TOKEN_SYMBOL=tUSDT TOKEN_DECIMALS=6 DEPLOYER=0x... \
///           forge script script/olo/DeployTestToken.s.sol --rpc-url $RPC_URL
contract DeployTestToken is DeployConfig {
    function run() external returns (address) {
        bool live = vm.isContext(VmSafe.ForgeContext.ScriptBroadcast) || vm.isContext(VmSafe.ForgeContext.ScriptResume);
        (uint256 pk, address deployer) =
            signer(vm.envOr("DEPLOYER_PRIVATE_KEY", string("")), vm.envOr("DEPLOYER", string("")), live);
        return deployToken(
            vm.envString("TOKEN_NAME"), vm.envString("TOKEN_SYMBOL"), vm.envUint("TOKEN_DECIMALS"), pk, deployer
        );
    }

    /// @notice The token, sent by the key `pk` or, with none, recorded as `deployer`'s; refused on any chain but a
    /// testnet or a local one, before anything is sent.
    function deployToken(string memory name, string memory symbol, uint256 decimals, uint256 pk, address deployer)
        public
        returns (address token)
    {
        uint256 id = block.chainid;
        require(
            id == 97 || id == 11155111 || id == 84532 || id == 421614 || id == LOCAL_CHAIN,
            "a test token, which anyone mints, only on a testnet: BSC testnet, Sepolia, Base Sepolia, Arbitrum Sepolia or a local chain"
        );
        require(decimals <= 36, "TOKEN_DECIMALS above 36");
        if (pk != 0) vm.startBroadcast(pk);
        else vm.startBroadcast(deployer);
        token = address(new MockPermitERC20(name, symbol, uint8(decimals)));
        vm.stopBroadcast();
        console2.log(string.concat(symbol, " (", name, ")"), token);
    }
}
