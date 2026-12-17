// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Script } from "forge-std/Script.sol";
import { Vm } from "forge-std/Vm.sol";

/**
 * @title Utils
 * @notice Shared helpers for the deployment scripts.
 */
contract Utils is Script {
    /// @notice Cleans the `out` directory and rebuilds what `forge script` compiles before it runs `script`: `src`
    /// and the script itself. The Upgrades library validates against that build info alone. The tests stay out of
    /// it: the validator reads each build info file into one string, and with the tests the file outgrows the
    /// longest string Node.js can hold. A broadcast run that follows a simulation can set `TOOLBOX_REUSE_BUILD_INFO` to
    /// the build info the simulation just built: the rebuild is skipped, and the call reverts unless that file is still
    /// the
    /// only one in `out/build-info`. Before that run, forge compiles the same sources again, into a build info of
    /// the same name, while a source edited since compiles into another.
    /// @param script The running script, relative to the project root.
    function cleanAndBuildContracts(string calldata script) external {
        string memory reused = vm.envOr("TOOLBOX_REUSE_BUILD_INFO", string(""));
        if (bytes(reused).length != 0) {
            _requireSoleBuildInfo(reused);
            return;
        }
        _cleanOutDir();
        _buildContracts(script);
    }

    /**
     * @notice Runs an external command with ffi, reverting if the command fails.
     * @param inputs The command to run.
     * @return stdout_ The command output.
     */
    function runFfiCommand(string[] memory inputs) public returns (bytes memory stdout_) {
        Vm.FfiResult memory result = vm.tryFfi(inputs);

        if (result.exitCode != 0) {
            revert(string(abi.encodePacked("failed to run command: ", result.stdout)));
        }
        stdout_ = result.stdout;
    }

    function _cleanOutDir() internal {
        string[] memory inputs = new string[](3);
        inputs[0] = "rm";
        inputs[1] = "-rf";
        inputs[2] = "./out";
        runFfiCommand(inputs);
    }

    /// @param script The running script, relative to the project root.
    function _buildContracts(string memory script) internal {
        string[] memory inputs = new string[](4);
        inputs[0] = "forge";
        inputs[1] = "build";
        inputs[2] = "src";
        inputs[3] = script;
        runFfiCommand(inputs);
    }

    /// @param name The file name of the build info the simulation run built.
    function _requireSoleBuildInfo(string memory name) internal view {
        // forge recompiles a source edited since the simulation into a second build info, or replaces this one:
        // the broadcast would then deploy bytecode the simulation never ran, validated against mixed build info
        if (!vm.isFile(string.concat("out/build-info/", name)) || vm.readDir("out/build-info").length != 1) {
            revert(
                string.concat(
                    "out/build-info no longer holds only ",
                    name,
                    ", the build the simulation ran: a source changed since, run the driver again"
                )
            );
        }
    }
}
