// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity ^0.8.37;

import {Vm} from "forge-std/Vm.sol";

/// The subset of Secured Finance's DebtToken that tests reach for: ERC-20, EIP-3009, and the
/// BorrowerOperations-only mint. The deployed contract is solc 0.7.6, so it is etched, not compiled.
interface IUSDFC {
    event AuthorizationUsed(address indexed authorizer, bytes32 indexed nonce);
    event AuthorizationCanceled(address indexed authorizer, bytes32 indexed nonce);

    function initialize(address troveManager, address stabilityPool, address borrowerOperations) external;

    function name() external view returns (string memory);
    function symbol() external view returns (string memory);
    function decimals() external view returns (uint8);
    function totalSupply() external view returns (uint256);
    function balanceOf(address account) external view returns (uint256);
    function allowance(address owner, address spender) external view returns (uint256);
    function approve(address spender, uint256 amount) external returns (bool);
    function transfer(address recipient, uint256 amount) external returns (bool);
    function transferFrom(address sender, address recipient, uint256 amount) external returns (bool);

    function mint(address account, uint256 amount) external;
    function burn(address account, uint256 amount) external;

    function domainSeparator() external view returns (bytes32);
    function nonces(address owner) external view returns (uint256);
    function permit(address owner, address spender, uint256 amount, uint256 deadline, uint8 v, bytes32 r, bytes32 s)
        external;

    function TRANSFER_WITH_AUTHORIZATION_TYPEHASH() external view returns (bytes32);
    function RECEIVE_WITH_AUTHORIZATION_TYPEHASH() external view returns (bytes32);
    function CANCEL_AUTHORIZATION_TYPEHASH() external view returns (bytes32);

    function authorizationState(address authorizer, bytes32 nonce) external view returns (bool);
    function transferWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
    function receiveWithAuthorization(
        address from,
        address to,
        uint256 value,
        uint256 validAfter,
        uint256 validBefore,
        bytes32 nonce,
        uint8 v,
        bytes32 r,
        bytes32 s
    ) external;
    function cancelAuthorization(address authorizer, bytes32 nonce, uint8 v, bytes32 r, bytes32 s) external;
}

/// Puts the mainnet USDFC proxy and implementation into test state at their mainnet addresses,
/// which `src/FilecoinPayV2.sol` discounts fees for and `benchmarks/run.py` already hard-codes.
library USDFC {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    address internal constant PROXY = 0x80B98d3aa09ffff255c3ba4A241111Ff1262F045;
    address internal constant IMPLEMENTATION = 0x584C1Fa4AB299AE8f7154fCe5b1BeA7bdDACfD0B;

    /// Mainnet's privileged callers, reproduced so the recipient blacklist matches mainnet's.
    /// `initialize` only requires them to be non-zero, so none of them needs code.
    address internal constant TROVE_MANAGER = 0x5aB87c2398454125Dd424425e39c8909bBE16022;
    address internal constant STABILITY_POOL = 0x791Ad78bBc58324089D3E0A8689E7D045B9592b5;
    address internal constant BORROWER_OPERATIONS = 0x1dE3c2e21DD5AF7e5109D2502D0d570D57A1abb0;

    /// Mainnet's ProxyAdmin. The value matters only in that it is not `address(0)`: the transparent
    /// proxy routes its admin to the upgrade methods instead of the token, and an `eth_call` that
    /// names no sender comes from `address(0)`.
    address internal constant PROXY_ADMIN = 0xA3122C3eE71CbDc9E60B47F502b015c2D82F5fCc;

    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 private constant ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

    /// Etches both accounts and runs the real `initialize`, so the EIP-712 domain separator is
    /// cached against this chain id rather than mainnet's 314.
    function etch() internal returns (IUSDFC usdfc) {
        string memory json = vm.readFile("test/fixtures/usdfc.json");
        vm.etch(IMPLEMENTATION, vm.parseJsonBytes(json, ".implementation.code"));
        vm.etch(PROXY, vm.parseJsonBytes(json, ".proxy.code"));
        vm.store(PROXY, IMPLEMENTATION_SLOT, bytes32(uint256(uint160(IMPLEMENTATION))));
        vm.store(PROXY, ADMIN_SLOT, bytes32(uint256(uint160(PROXY_ADMIN))));

        vm.label(PROXY, "USDFC");
        vm.label(IMPLEMENTATION, "USDFC_impl");
        vm.label(BORROWER_OPERATIONS, "USDFC_minter");

        usdfc = IUSDFC(PROXY);
        usdfc.initialize(TROVE_MANAGER, STABILITY_POOL, BORROWER_OPERATIONS);
    }

    /// Mints as BorrowerOperations, the only minter USDFC has.
    function mint(address to, uint256 amount) internal {
        vm.prank(BORROWER_OPERATIONS);
        IUSDFC(PROXY).mint(to, amount);
    }
}
