// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

import {Test} from "forge-std/Test.sol";

import {V3Quoter} from "../src/V3Quoter.sol";

/// artifacts/V3Quoter.runtime.hex is what consumers (greekfi/maker) put at an address by eth_call state
/// override. It must be exactly what this source builds to with this foundry.toml.
contract ArtifactsTest is Test {
    function test_quoterArtifactIsTheBuild() public view {
        bytes memory published = vm.parseBytes(vm.readFile("artifacts/V3Quoter.runtime.hex"));
        assertEq(
            published, type(V3Quoter).runtimeCode, "re-run: forge inspect src/V3Quoter.sol:V3Quoter deployedBytecode"
        );
    }
}
