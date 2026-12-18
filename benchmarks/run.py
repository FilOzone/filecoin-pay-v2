#!/usr/bin/env python3
"""Measure FilecoinPayV2 operation gas against any Ethereum JSON-RPC node.

Reported gas is whatever unit the node charges: EVM gas on anvil, Filecoin gas on fvm-anvil.
Against fvm-anvil the runner also records filecoin_getGasBreakdown and filecoin_getGasTrace,
aggregating each trace by ref-FVM charge name.
"""

from __future__ import annotations

import argparse
import http.client
import itertools
import json
import os
import subprocess
import sys
import urllib.parse
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import ballast

REPO = Path(__file__).resolve().parents[1]
MNEMONIC = "test test test test test test test test test test test junk"
NATIVE_TOKEN = 0

# src/lib/Script.sol opcodes
POP, PUSH, RESET, SUDO, SETTOKEN, AUTHORIZE = 0, 1, 2, 3, 4, 5
SETRAIL, CREATERAIL, SETTLERAIL = 6, 7, 8
WITHDRAW, DEPOSIT, WITHDRAWTO, DEPOSITTO = 9, 10, 11, 12
TRANSFER, TRANSFERFROM, TRANSFERALL = 13, 14, 15
INCREASERATE, DECREASERATE, SETRATE = 16, 17, 18
DISBURSEALL, DISBURSE, PAY, LOCK, UNLOCK, SETAVAILABLE = 19, 20, 21, 22, 23, 24
TERMINATERAIL, TERMINATERAILBY, EXTSLOAD = 25, 26, 27
NATIVE = "0x" + "00" * 20
# canonical Filecoin mainnet tokens; the constructor only records them, so neither is deployed here
WFIL = "0x60E1773636CF5E4A227d9AC24F20fEca034ee25A"
USDFC = "0x80B98d3aa09ffff255c3ba4A241111Ff1262F045"
# src/lib/Permissions.sol, suffixed so no permission reads as one of the opcodes above
ALL_PERMISSION = (1 << 256) - 1
TRANSFER_PERMISSION = 1 << 2
CREATE_RAIL_PERMISSION = 1 << 4
TERMINATE_RAIL_PERMISSION = 1 << 5

# test/Auth.t.sol:testPushSudoDepositPopDeposit
SUDO_DEPOSIT = 100
SELF_DEPOSIT = 30
# the token entry points and the script that moves balances around with every move op
TOKEN_DEPOSIT = 100
TOKEN_DEPOSIT_TO = 50
TOKEN_MOVE = 10
# what the heaviest holder can send out of their own wallet across a whole sequence
TOKEN_MINT = SUDO_DEPOSIT + SELF_DEPOSIT + TOKEN_DEPOSIT + 2 * TOKEN_DEPOSIT_TO
# Rail.t.sol amounts, scaled so per-block drain cannot outrun the payer between transactions
RAIL_DEPOSIT = 10**6
RAIL_RATE = 50
RAIL_RATE_REPRICED = 40
RAIL_LOCK = 50
RAIL_DISBURSE = 25
RAIL_WITHDRAW = 100
# the native fee is amount/50, so under 50 the auction's credit rewrites a balance and prices nothing
RAIL_PAY = 100
# the lockup script leaves room to disburse and unlock before it empties the lockup
RAIL_AVAILABLE = 200
RAIL_UNLOCK = 75
# less than the lockup leaves, so terminateRail still has one to forfeit
RAIL_UNLOCK_PARTIAL = 10
RAIL_RATE_DELTA = 25
RAIL_RATE_FINAL = 10
# a rate the rail is not already at, so the batched SETRATE settles rather than short-circuits
RAIL_RATE_BATCHED = 30
# the rail the external-entry-point steps operate on
RAIL_NONCE = 0
# the first sale takes half the lot, so the second is priced against a memory above the balance
AUCTION_LOT = 200
# what the auction holds in WFIL, distinct from the lot so the two balances never read alike
AUCTION_WRAPPED = 300
AUCTION_BITE = 100
# the unit the opening accept prices against, which stays in the auction beside the lot
AUCTION_OPEN = 1
# the ceiling is 80 doublings and the decay is quadratic, so 2^14*sqrt(80) epochs of silence
# spend it; one doubling further leaves both bites under 200 attoFIL again
AUCTION_OPEN_EPOCHS = 9 << 14
# both bites ask the curve for under 200 attoFIL, and the buyer pays what it offers
AUCTION_OFFER = 10**4
AUCTION_BUDGET = 10**6
# the rails sequence ends on a terminated RAIL_NONCE, so the script creates a rail that never existed
SCRIPT_RAIL_NONCE = 1
# the operator-side terminate ends a rail of its own, so it opens one no other step holds
TERMINATE_RAIL_NONCE = 2
# src/lib/RailId.sol: settles through the operator's IRailV2 callback rather than to the recipient
FLAG_CALLBACK = 1 << 63
CALLBACK_RAIL_NONCE = FLAG_CALLBACK | 3
# the two paradigms compared through executeScript: one rail each, since a terminate consumes it
IMPLICIT_RAIL_NONCE = FLAG_CALLBACK | 4
BATCHED_RAIL_NONCE = FLAG_CALLBACK | 5


def command(args: list[str], *, cwd: Path | None = None) -> str:
    completed = subprocess.run(
        args, cwd=cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False
    )
    if completed.returncode != 0:
        raise RuntimeError(
            f"command failed ({completed.returncode}): {' '.join(args[:4])}\n"
            f"stdout:\n{completed.stdout}\nstderr:\n{completed.stderr}"
        )
    return completed.stdout.strip()


def quantity(value: str | int) -> int:
    if isinstance(value, str) and value.startswith("0x"):
        return int(value, 16)
    return int(value)


def artifact_bytecode(name: str) -> str:
    return _artifact(name)["bytecode"]["object"]


def artifact_runtime(name: str) -> str:
    return _artifact(name)["deployedBytecode"]["object"]


def _artifact(name: str) -> dict[str, Any]:
    path = REPO / "out" / f"{name}.sol" / f"{name}.json"
    if not path.exists():
        raise RuntimeError(f"missing artifact {path}; run forge build")
    return json.loads(path.read_text())


class Runner:
    def __init__(self, args: argparse.Namespace) -> None:
        self.rpc_url = args.rpc_url
        self.output = args.output.resolve()
        self.snapshot_path = args.snapshot.resolve()
        url = urllib.parse.urlsplit(self.rpc_url)
        opener = http.client.HTTPSConnection if url.scheme == "https" else http.client.HTTPConnection
        self.connection = opener(url.hostname, url.port)
        self.rpc_path = url.path or "/"
        self.calls = itertools.count(1)
        self.keys = [
            command(
                ["cast", "wallet", "private-key", "--mnemonic", MNEMONIC, "--mnemonic-index", str(index)]
            )
            for index in range(4)
        ]
        self.accounts = [command(["cast", "wallet", "address", "--private-key", key]) for key in self.keys]
        self.operator, self.alice, self.bob, self.carol = self.accounts

        self.filecoin = True
        self.sequence = "setup"
        self.result: dict[str, Any] = {
            "schemaVersion": 1,
            "createdAt": datetime.now(timezone.utc).isoformat(),
            "configuration": {
                "rpcUrl": self.rpc_url,
                "chainId": quantity(self.rpc("eth_chainId")),
                "clientVersion": self.rpc("web3_clientVersion"),
                "blockGasLimit": quantity(
                    self.rpc("eth_getBlockByNumber", "latest", False)["gasLimit"]
                ),
                "operator": self.operator,
                "alice": self.alice,
                "bob": self.bob,
                "carol": self.carol,
                "revision": command(["git", "describe", "--tags", "--always", "--dirty"], cwd=REPO),
            },
            "steps": [],
        }

    def cast(self, *args: str) -> str:
        return command(["cast", *args])

    def rpc(self, method: str, *params: Any) -> Any:
        """Kept-alive HTTP rather than `cast rpc`: the prefill alone makes thousands of calls."""
        self.connection.request(
            "POST",
            self.rpc_path,
            json.dumps({"jsonrpc": "2.0", "id": next(self.calls), "method": method, "params": params}),
            {"Content-Type": "application/json"},
        )
        answer = json.loads(self.connection.getresponse().read())
        if "error" in answer:
            raise RuntimeError(f"{method} failed: {json.dumps(answer['error'])}")
        return answer["result"]

    def try_rpc(self, method: str, *params: Any) -> Any | None:
        try:
            return self.rpc(method, *params)
        except RuntimeError:
            return None

    def call(self, to: str, signature: str, *arguments: str) -> str:
        return self.cast("call", "--rpc-url", self.rpc_url, to, signature, *arguments)

    def balance_of(self, owner: str, token: int) -> int:
        return int(self.call(self.pay, "balanceOf(address,uint256)(uint256)", owner, str(token)).split()[0])

    def snapshot(self) -> str:
        """Snapshots are consumed by the revert that uses them, so each revert re-takes one."""
        return self.rpc("evm_snapshot")

    def revert(self, snapshot: str) -> str:
        if not self.rpc("evm_revert", snapshot):
            raise RuntimeError(f"revert to {snapshot} refused")
        return self.snapshot()

    def step(
        self,
        name: str,
        sender: str,
        *,
        measured: bool = True,
        prerequisites: list[str] | None = None,
        to: str | None = None,
        signature: str | None = None,
        arguments: list[str] | None = None,
        value: int | None = None,
        creation_code: str | None = None,
    ) -> dict[str, Any]:
        args = [
            "send",
            "--rpc-url",
            self.rpc_url,
            "--private-key",
            self.keys[self.accounts.index(sender)],
        ]
        if value is not None:
            args.extend(["--value", str(value)])
        if creation_code is not None:
            args.extend(["--create", creation_code])
        else:
            args.append(to or self.pay)
            args.append(signature or "")
            args.extend(arguments or [])
        args.append("--json")
        receipt = json.loads(self.cast(*args))
        if receipt.get("status") != "0x1":
            raise RuntimeError(f"{name} failed: {json.dumps(receipt)}")
        if not measured:
            return receipt

        transaction_hash = receipt["transactionHash"]
        record: dict[str, Any] = {
            "sequence": self.sequence,
            "name": name,
            "sender": sender,
            "transactionHash": transaction_hash,
            "blockNumber": quantity(receipt["blockNumber"]),
            "gasUsed": quantity(receipt["gasUsed"]),
        }
        if receipt.get("contractAddress"):
            record["contractAddress"] = receipt["contractAddress"]
        if prerequisites is not None:
            record["prerequisites"] = prerequisites
        if self.filecoin:
            breakdown = self.try_rpc("filecoin_getGasBreakdown", transaction_hash)
            trace = self.try_rpc("filecoin_getGasTrace", transaction_hash)
            if breakdown is None or trace is None:
                self.filecoin = False
            else:
                record["gasBreakdown"] = {key: quantity(entry) for key, entry in breakdown.items()}
                record["traceSummary"] = self.summarize(trace, record["gasUsed"], transaction_hash)
                record["trace"] = trace

        print(f"{name:40s} {record['gasUsed']:>15,}", file=sys.stderr, flush=True)
        self.result["steps"].append(record)
        self.write()
        return record

    def summarize(self, trace: dict[str, Any], receipt_gas: int, transaction_hash: str) -> dict[str, Any]:
        if quantity(trace["exitCode"]) != 0:
            raise RuntimeError(f"gas trace reports failure for {transaction_hash}")
        if quantity(trace["gasUsed"]) != receipt_gas:
            raise RuntimeError(
                f"trace gas {quantity(trace['gasUsed'])} differs from receipt gas {receipt_gas}"
            )
        totals: dict[str, dict[str, int]] = {}
        charged = 0

        def add(charge: dict[str, Any]) -> None:
            nonlocal charged
            target = totals.setdefault(
                charge["name"],
                {"count": 0, "computeMilligas": 0, "otherMilligas": 0, "totalMilligas": 0},
            )
            target["count"] += 1
            for field in ("computeMilligas", "otherMilligas", "totalMilligas"):
                target[field] += quantity(charge[field])
            charged += quantity(charge["totalMilligas"])

        def walk(call: dict[str, Any]) -> None:
            for charge in call.get("gasCharges", []):
                add(charge)
            for subcall in call.get("subcalls", []):
                walk(subcall)

        for charge in trace.get("gasCharges", []):
            add(charge)
        for call in trace.get("calls", []):
            walk(call)
        return {
            "gasUsed": quantity(trace["gasUsed"]),
            "chargedMilligas": charged,
            "chargesByName": dict(sorted(totals.items())),
        }

    def write_snapshot(self) -> None:
        """One sorted `key (gas: n)` line per measurement, diffable like forge's .gas-snapshot."""
        lines = {}
        for step in self.result["steps"]:
            key = f"{step['sequence']}:{step['name']}"
            if key in lines:
                raise RuntimeError(f"duplicate snapshot key {key}")
            lines[key] = f"{key} (gas: {step['gasUsed']})"
        self.snapshot_path.write_text("\n".join(sorted(lines.values())) + "\n")
        print(f"wrote {self.snapshot_path}", file=sys.stderr)

    def write(self) -> None:
        self.output.parent.mkdir(parents=True, exist_ok=True)
        temporary = self.output.with_suffix(self.output.suffix + ".tmp")
        temporary.write_text(json.dumps(self.result, indent=2, sort_keys=True) + "\n")
        os.replace(temporary, self.output)

    def check(self) -> None:
        if self.balance_of(self.alice, int(self.token_id)) != SUDO_DEPOSIT:
            raise RuntimeError("executeScript did not credit the sudo deposit")
        if self.balance_of(self.bob, int(self.token_id)) != SELF_DEPOSIT:
            raise RuntimeError("executeScript did not credit the self deposit")

    def deploy(self) -> None:
        self.pay = self.step(
            "deploy FilecoinPayV2", self.operator,
            creation_code=artifact_bytecode("FilecoinPayV2")
            + self.cast("abi-encode", "constructor(address,address)", WFIL, USDFC).removeprefix("0x"),
        )["contractAddress"]
        self.token = self.step(
            "deploy MockERC20", self.operator, creation_code=artifact_bytecode("MockERC20")
        )["contractAddress"]
        self.token_id = str(int(self.token, 16))
        # a callback rail settles into IRailV2, so its operator cannot be one of the EOAs above
        self.callback_operator = self.step(
            "deploy MockRailOperator", self.operator,
            creation_code=artifact_bytecode("MockRailOperator")
            + self.cast("abi-encode", "constructor(address)", self.pay).removeprefix("0x"),
        )["contractAddress"]
        # the constructor creates it and keeps the address private, so derive it from the nonce
        self.auction = self.cast("compute-address", self.pay, "--nonce", "1")
        self.result["configuration"]["filecoinPay"] = self.pay
        self.result["configuration"]["mockERC20"] = self.token
        self.result["configuration"]["mockRailOperator"] = self.callback_operator
        self.result["configuration"]["auction"] = self.auction

    def erc20_setup(self) -> None:
        total = str(TOKEN_MINT)
        for label, holder in (("alice", self.alice), ("bob", self.bob)):
            self.step(
                f"MockERC20.mint({label})", self.operator, to=self.token,
                signature="mint(address,uint256)", arguments=[holder, total],
            )
        for label, holder in (("alice", self.alice), ("bob", self.bob)):
            self.step(
                f"MockERC20.approve({label})", holder, to=self.token,
                signature="approve(address,uint256)", arguments=[self.pay, str((1 << 256) - 1)],
            )

    def wfil_setup(self) -> None:
        """Put WFIL at the mainnet address the Auction holds, so `unwrap` has a token to answer it.

        The constructor only records WFIL, so nothing here deploys one; its runtime code is
        written directly. `recoveryTimelock` is the one immutable this leaves unresolved,
        and no path here reads it. Alice wraps and approves off the measured rows because this is
        plumbing for a mainnet contract, not an operation of the contract under test.
        """
        self.rpc("anvil_setCode", WFIL, artifact_runtime("WFIL"))
        self.step(
            "WFIL.deposit(alice)", self.alice, measured=False, to=WFIL,
            signature="deposit()", value=AUCTION_WRAPPED,
        )
        self.step(
            "WFIL.approve(alice)", self.alice, measured=False, to=WFIL,
            signature="approve(address,uint256)", arguments=[self.pay, str((1 << 256) - 1)],
        )

    def prefill(self) -> None:
        """Write the ballast accounts, so no measured write walks a nearly empty state tree.

        The first owner is funded by a real deposit, which proves the recorded slots still
        match the contract's layout; the rest are written into the actor's storage directly,
        since 2048 transactions take minutes to leave the same bytes behind. Those balances
        would otherwise be unbacked, so the contract is credited for the ones not deposited.
        """
        accounts = ballast.accounts()
        canary, proof = accounts[0]
        self.step(
            "ballast depositTo", self.operator, measured=False, value=ballast.BALANCE,
            signature="depositTo(address)", arguments=["0x%040x" % canary],
        )
        deposited = quantity(self.rpc("eth_getStorageAt", self.pay, hex(proof), "latest"))
        if deposited != ballast.BALANCE:
            raise RuntimeError(f"depositTo left {deposited} in the recorded slot of owner {canary}")
        word = "0x" + ballast.BALANCE.to_bytes(32, "big").hex()
        for _, slot in accounts[1:]:
            self.rpc("anvil_setStorageAt", self.pay, hex(slot), word)
        held = quantity(self.rpc("eth_getBalance", self.pay, "latest"))
        self.rpc("anvil_setBalance", self.pay, hex(held + (len(accounts) - 1) * ballast.BALANCE))
        self.result["configuration"]["ballast"] = {
            "accounts": len(accounts),
            "prefixBits": ballast.PREFIX_BITS,
            "balance": ballast.BALANCE,
        }
        print(
            f"prefilled {len(accounts)} accounts, {ballast.PER_BUCKET} in each of"
            f" {ballast.BUCKETS} KAMT buckets",
            file=sys.stderr, flush=True,
        )

    def open_auction(self) -> None:
        """Open the token's auction the way anyone can, then wait out its descent.

        It opens at the price ceiling, where a unit costs more FIL than any funded account
        holds, so nothing sells until the decay has run. An empty accept prices against one
        unit, pays its attoFIL as value, and dates the auction; the epochs after it spend the
        ceiling. Carol opens it because alice's grant and deposit are themselves measured, and
        bob's lot then lands in a balance the auction already holds.
        """
        self.step(
            "depositTo (opening unit)", self.bob, measured=False,
            signature="depositTo(address,address,uint256)",
            arguments=[self.token, self.auction, str(AUCTION_OPEN)],
        )
        self.step(
            "accept (opening)", self.carol, to=self.auction, measured=False, value=1,
            signature="accept(address,uint128,uint128)", arguments=[self.token, "0", "1"],
        )
        self.rpc("anvil_mine", hex(AUCTION_OPEN_EPOCHS))

    def script(self) -> str:
        return "0x" + b"".join(
            (
                bytes([SETTOKEN]),
                bytes.fromhex(self.token[2:]),
                bytes([PUSH, SUDO]),
                bytes.fromhex(self.alice[2:]),
                bytes([DEPOSIT]),
                SUDO_DEPOSIT.to_bytes(16, "big"),
                bytes([POP, DEPOSIT]),
                SELF_DEPOSIT.to_bytes(16, "big"),
            )
        ).hex()

    def create_rail_script(self, nonce: int) -> str:
        """OperatorLibrary.createRail, the one restored call that opens its own rail."""
        return "0x" + b"".join(
            (
                bytes([CREATERAIL]),
                bytes.fromhex(self.alice[2:]),
                bytes.fromhex(self.bob[2:]),
                nonce.to_bytes(8, "big"),
            )
        ).hex()

    def rail(self, nonce: int) -> bytes:
        """What OperatorLibrary puts before a rail op: the far side of the rail and its nonce.

        A script starts on the native token, so none of these restored calls carries SETTOKEN.
        """
        return b"".join(
            (
                bytes([SETRAIL]),
                bytes.fromhex(self.alice[2:]),
                bytes.fromhex(self.bob[2:]),
                nonce.to_bytes(8, "big"),
            )
        )

    def rate_script(self, nonce: int, rate: int) -> str:
        """OperatorLibrary.modifyRate."""
        return "0x" + (self.rail(nonce) + bytes([SETRATE]) + rate.to_bytes(11, "big")).hex()

    def amount_script(self, nonce: int, op: int, amount: int) -> str:
        """OperatorLibrary.lock, unlock and disburse, which differ only in the op."""
        return "0x" + (self.rail(nonce) + bytes([op]) + amount.to_bytes(16, "big")).hex()

    def rate_and_lockup_script(self, nonce: int) -> str:
        """A reprice and a lockup change on one rail, in one script.

        Read against the modifyRate (accrued) and lock rows, which are these two ops one send each.
        """
        return "0x" + (
            self.rail(nonce)
            + bytes([SETRATE])
            + RAIL_RATE_BATCHED.to_bytes(11, "big")
            + bytes([LOCK])
            + RAIL_LOCK.to_bytes(16, "big")
        ).hex()

    def terminate_script(self, nonce: int) -> str:
        """OperatorLibrary.terminateRail, which the operator's own identity derives the rail for."""
        return "0x" + (self.rail(nonce) + bytes([TERMINATERAIL])).hex()

    def terminate_by_script(self, nonce: int) -> str:
        """OperatorLibrary.terminateRailBy, the payer's exit, which names the operator instead."""
        return "0x" + (self.rail(nonce) + bytes([TERMINATERAILBY]) + bytes.fromhex(self.operator[2:])).hex()

    def authorize_script(self) -> str:
        """The script op, granting every permission bit the scope it runs under allows."""
        return "0x" + b"".join(
            (
                bytes([AUTHORIZE]),
                bytes.fromhex(self.carol[2:]),
                bytes([0xFF]),
            )
        ).hex()

    def extsload_script(self) -> str:
        """Two reads of the account words the token steps above funded, so each op pays for a
        populated slot. Nothing is written, so the row prices the op and the result it returns."""
        return "0x" + b"".join(
            (
                bytes([EXTSLOAD]),
                ballast.slot(int(self.alice, 16), int(self.token, 16)).to_bytes(32, "big"),
                bytes([EXTSLOAD]),
                ballast.slot(int(self.carol, 16), int(self.token, 16)).to_bytes(32, "big"),
            )
        ).hex()

    def move_ops_script(self) -> str:
        """Every op that moves a balance. Bob runs it: he is alice's operator, so TRANSFERFROM
        needs no allowance, and TRANSFERALL goes last because it empties him."""
        return "0x" + b"".join(
            (
                bytes([SETTOKEN]),
                bytes.fromhex(self.token[2:]),
                bytes([DEPOSITTO]),
                TOKEN_DEPOSIT_TO.to_bytes(16, "big"),
                bytes.fromhex(self.alice[2:]),
                bytes([TRANSFER]),
                bytes.fromhex(self.carol[2:]),
                TOKEN_MOVE.to_bytes(16, "big"),
                bytes([TRANSFERFROM]),
                bytes.fromhex(self.carol[2:]),
                TOKEN_MOVE.to_bytes(16, "big"),
                bytes.fromhex(self.alice[2:]),
                bytes([WITHDRAW]),
                TOKEN_MOVE.to_bytes(16, "big"),
                bytes([WITHDRAWTO]),
                TOKEN_MOVE.to_bytes(16, "big"),
                bytes.fromhex(self.carol[2:]),
                bytes([TRANSFERALL]),
                bytes.fromhex(self.alice[2:]),
            )
        ).hex()

    def rate_ops_script(self) -> str:
        """The three rate ops against the rail SETRAIL names, each settling at the same block."""
        return "0x" + b"".join(
            (
                self.rail(SCRIPT_RAIL_NONCE),
                bytes([INCREASERATE]),
                RAIL_RATE.to_bytes(11, "big"),
                bytes([DECREASERATE]),
                RAIL_RATE_DELTA.to_bytes(11, "big"),
                bytes([SETRATE]),
                RAIL_RATE_FINAL.to_bytes(11, "big"),
            )
        ).hex()

    def lockup_ops_script(self) -> str:
        """Every lockup op, ordered so the lockup never runs dry before DISBURSEALL empties it."""
        return "0x" + b"".join(
            (
                self.rail(SCRIPT_RAIL_NONCE),
                bytes([SETAVAILABLE]),
                RAIL_AVAILABLE.to_bytes(16, "big"),
                bytes([DISBURSE]),
                RAIL_DISBURSE.to_bytes(16, "big"),
                bytes([UNLOCK]),
                RAIL_UNLOCK.to_bytes(16, "big"),
                bytes([DISBURSEALL]),
            )
        ).hex()

    def pay_script(self) -> str:
        """PAY is the one rail op that draws on the payer's balance instead of the lockup."""
        return "0x" + b"".join(
            (
                self.rail(SCRIPT_RAIL_NONCE),
                bytes([PAY]),
                RAIL_PAY.to_bytes(16, "big"),
            )
        ).hex()

    def settle_reset_script(self) -> str:
        """SETTLERAIL names its rail outright, so the nested frame it runs in is thrown away."""
        return "0x" + b"".join(
            (
                bytes([PUSH, SETTLERAIL]),
                bytes.fromhex(self.alice[2:]),
                bytes.fromhex(self.bob[2:]),
                SCRIPT_RAIL_NONCE.to_bytes(8, "big"),
                bytes.fromhex(self.operator[2:]),
                bytes([POP, RESET]),
            )
        ).hex()

    def terminate_ops_script(self) -> str:
        """Both terminate ops. The operator ends a rail it opens here, then authenticates as the
        payer to end the one the earlier script created, which is the only side that names it."""
        return "0x" + b"".join(
            (
                bytes([CREATERAIL]),
                bytes.fromhex(self.alice[2:]),
                bytes.fromhex(self.bob[2:]),
                TERMINATE_RAIL_NONCE.to_bytes(8, "big"),
                bytes([TERMINATERAIL]),
                bytes([SUDO]),
                bytes.fromhex(self.alice[2:]),
                bytes([SETRAIL]),
                bytes.fromhex(self.alice[2:]),
                bytes.fromhex(self.bob[2:]),
                SCRIPT_RAIL_NONCE.to_bytes(8, "big"),
                bytes([TERMINATERAILBY]),
                bytes.fromhex(self.operator[2:]),
            )
        ).hex()

    def callback_rails_script(self) -> str:
        """Open and rate both rails the paradigm comparison terminates, in one transaction."""
        return "0x" + b"".join(
            (
                bytes([CREATERAIL]),
                bytes.fromhex(self.alice[2:]),
                bytes.fromhex(self.bob[2:]),
                IMPLICIT_RAIL_NONCE.to_bytes(8, "big"),
                bytes([SETRATE]),
                RAIL_RATE.to_bytes(11, "big"),
                bytes([CREATERAIL]),
                bytes.fromhex(self.alice[2:]),
                bytes.fromhex(self.bob[2:]),
                BATCHED_RAIL_NONCE.to_bytes(8, "big"),
                bytes([SETRATE]),
                RAIL_RATE.to_bytes(11, "big"),
            )
        ).hex()

    def settle_terminate_callback_script(self) -> str:
        """The paradigm without a mandatory callback: SETTLERAIL settles explicitly, so the
        terminate's settle covers no blocks and returns before it reads FLAG_CALLBACK.

        SETTLERAIL names its own rail and operator, so the rail is spelled out twice: that
        redundancy is part of what the batched form costs.
        """
        return "0x" + b"".join(
            (
                self.rail(BATCHED_RAIL_NONCE),
                bytes([SETTLERAIL]),
                bytes.fromhex(self.alice[2:]),
                bytes.fromhex(self.bob[2:]),
                BATCHED_RAIL_NONCE.to_bytes(8, "big"),
                bytes.fromhex(self.callback_operator[2:]),
                bytes([TERMINATERAIL]),
            )
        ).hex()

    def perform(self, signature: str, *arguments: str) -> dict[str, Any]:
        """Forward a call through the mock operator, so FilecoinPayV2 sees it as the sender.

        A callback rail's operator has to be a contract, so these rows carry one extra frame
        and compare to each other rather than to the EOA rows above them.
        """
        return {
            "to": self.callback_operator,
            "signature": "perform(bytes)",
            "arguments": [self.cast("calldata", signature, *arguments)],
        }

    def sequences(self) -> dict[str, list[dict[str, Any]]]:
        """Ordered operations per scenario; each step's predecessors are its prerequisites."""
        rail = [self.alice, self.bob, str(RAIL_NONCE), str(NATIVE_TOKEN)]
        auction_bite = [self.token, str(AUCTION_BITE), str(AUCTION_OFFER)]
        return {
            "auction": [
                # the auction pulls the payment itself, so the buyer grants it and funds the grant
                {"name": "setOperator(auction)", "sender": self.alice,
                 "signature": "setOperator(address,bool)", "arguments": [self.auction, "true"]},
                {"name": "deposit (native)", "sender": self.alice,
                 "signature": "deposit()", "value": AUCTION_BUDGET},
                # how fees reach the auction: a credit it never asked for
                {"name": "depositTo (lot)", "sender": self.bob,
                 "signature": "depositTo(address,address,uint256)",
                 "arguments": [self.token, self.auction, str(AUCTION_LOT)]},
                # the first sale takes the lot from the balance, with no memory above it yet
                {"name": "accept (first sale)", "sender": self.alice, "to": self.auction,
                 "signature": "accept(address,uint128,uint128)", "arguments": auction_bite},
                # and the next sale prices against a remembered lot above the balance, which is
                # the only path that pays for exp2 twice
                {"name": "accept (remembered lot)", "sender": self.alice, "to": self.auction,
                 "signature": "accept(address,uint128,uint128)", "arguments": auction_bite},
                # last: it sweeps what the sales above paid in, and anyone may call it
                {"name": "burn", "sender": self.carol, "to": self.auction, "signature": "burn()"},
                # how fees reach the auction in a wrapped token, which it holds rather than burns
                {"name": "depositTo (wrapped lot)", "sender": self.alice,
                 "signature": "depositTo(address,address,uint256)",
                 "arguments": [WFIL, self.auction, str(AUCTION_WRAPPED)]},
                # Auction.unwrap is the only consumer of the plain `withdraw` entry point, and the
                # only one that pays for it from another contract's frame. It follows burn rather
                # than preceding it, which is the lifecycle order, because burn would otherwise
                # send the native FIL this frees and stop measuring the balance it measures now
                {"name": "unwrap", "sender": self.carol, "to": self.auction,
                 "signature": "unwrap()"},
            ],
            "erc6909": [
                {"name": "authorize(bob, ALL)", "sender": self.alice,
                 "signature": "authorize(address,uint256)",
                 "arguments": [self.bob, str(ALL_PERMISSION)]},
                {"name": "executeScript/pushSudoDepositPopDeposit", "sender": self.bob,
                 "signature": "executeScript(bytes)", "arguments": [self.script()],
                 "check": self.check},
                {"name": "transfer", "sender": self.bob,
                 "signature": "transfer(address,uint256,uint256)",
                 "arguments": [self.alice, self.token_id, "10"]},
                {"name": "approve", "sender": self.alice,
                 "signature": "approve(address,uint256,uint256)",
                 "arguments": [self.carol, self.token_id, "50"]},
                {"name": "transferFrom", "sender": self.carol,
                 "signature": "transferFrom(address,address,uint256,uint256)",
                 "arguments": [self.alice, self.carol, self.token_id, "10"]},
                {"name": "setOperator", "sender": self.alice,
                 "signature": "setOperator(address,bool)", "arguments": [self.carol, "true"]},
                {"name": "executeScript/authorize", "sender": self.alice,
                 "signature": "executeScript(bytes)", "arguments": [self.authorize_script()]},
                # the same script through the scoped entry point, to price the scope argument.
                # the scope has to narrow the grant, or the write repeats the step before it and
                # the FVM flushes nothing, which costs 14M less and compares against nothing
                {"name": "executeScript(scope)/authorize", "sender": self.alice,
                 "signature": "executeScript(uint256,bytes)",
                 "arguments": [str(ALL_PERMISSION ^ TRANSFER_PERMISSION), self.authorize_script()]},
                {"name": "deposit (token)", "sender": self.alice,
                 "signature": "deposit(address,uint256)",
                 "arguments": [self.token, str(TOKEN_DEPOSIT)]},
                {"name": "depositTo (token)", "sender": self.alice,
                 "signature": "depositTo(address,address,uint256)",
                 "arguments": [self.token, self.bob, str(TOKEN_DEPOSIT_TO)]},
                {"name": "withdraw (token)", "sender": self.alice,
                 "signature": "withdraw(address,uint256)",
                 "arguments": [self.token, str(TOKEN_MOVE)]},
                {"name": "withdrawTo (token)", "sender": self.alice,
                 "signature": "withdrawTo(address,address,uint256)",
                 "arguments": [self.token, self.carol, str(TOKEN_MOVE)]},
                {"name": "executeScript/moveOps", "sender": self.bob,
                 "signature": "executeScript(bytes)", "arguments": [self.move_ops_script()]},
                {"name": "executeScript/extsload", "sender": self.bob,
                 "signature": "executeScript(bytes)", "arguments": [self.extsload_script()]},
            ],
            "rails": [
                # TERMINATE_RAIL for the sudoed TERMINATERAILBY in terminate_ops_script
                {"name": "authorize(operator, CREATE_RAIL | TERMINATE_RAIL)", "sender": self.alice,
                 "signature": "authorize(address,uint256)",
                 "arguments": [self.operator, str(CREATE_RAIL_PERMISSION | TERMINATE_RAIL_PERMISSION)]},
                {"name": "executeScript/createRail", "sender": self.operator,
                 "signature": "executeScript(bytes)", "arguments": [self.create_rail_script(RAIL_NONCE)]},
                {"name": "deposit (native)", "sender": self.alice,
                 "signature": "deposit()", "value": RAIL_DEPOSIT},
                {"name": "executeScript/modifyRate", "sender": self.operator,
                 "signature": "executeScript(bytes)",
                 "arguments": [self.rate_script(RAIL_NONCE, RAIL_RATE)]},
                {"name": "settleRail", "sender": self.operator,
                 "signature": "settleRail(address,address,address,uint64,uint256)",
                 "arguments": [self.operator] + rail},
                # repricing an accruing rail credits the recipient; the row above, from rate zero, cannot
                {"name": "executeScript/modifyRate (accrued)", "sender": self.operator,
                 "signature": "executeScript(bytes)",
                 "arguments": [self.rate_script(RAIL_NONCE, RAIL_RATE_REPRICED)]},
                {"name": "executeScript/lock", "sender": self.operator,
                 "signature": "executeScript(bytes)",
                 "arguments": [self.amount_script(RAIL_NONCE, LOCK, RAIL_LOCK)]},
                {"name": "executeScript/disburse", "sender": self.operator,
                 "signature": "executeScript(bytes)",
                 "arguments": [self.amount_script(RAIL_NONCE, DISBURSE, RAIL_DISBURSE)]},
                {"name": "executeScript/unlock", "sender": self.operator,
                 "signature": "executeScript(bytes)",
                 "arguments": [self.amount_script(RAIL_NONCE, UNLOCK, RAIL_UNLOCK_PARTIAL)]},
                # what an operator actually sends: the modifyRate (accrued) and lock rows batched
                {"name": "executeScript/rateAndLockup", "sender": self.operator,
                 "signature": "executeScript(bytes)",
                 "arguments": [self.rate_and_lockup_script(RAIL_NONCE)]},
                # only the payer forfeits a lockup: any other terminator settles to the current
                # epoch, so it owes nothing and the credit never happens
                {"name": "executeScript/terminateRailBy", "sender": self.alice,
                 "signature": "executeScript(bytes)", "arguments": [self.terminate_by_script(RAIL_NONCE)]},
                # the row above ends that rail, so the grouped scripts below open one of their own
                {"name": "executeScript/createRail (script rail)", "sender": self.operator,
                 "signature": "executeScript(bytes)", "arguments": [self.create_rail_script(SCRIPT_RAIL_NONCE)]},
                {"name": "depositTo (native)", "sender": self.alice,
                 "signature": "depositTo(address)", "arguments": [self.bob], "value": RAIL_DEPOSIT},
                {"name": "withdraw (native)", "sender": self.alice,
                 "signature": "withdraw(address,uint256)",
                 "arguments": [NATIVE, str(RAIL_WITHDRAW)]},
                {"name": "executeScript/rateOps", "sender": self.operator,
                 "signature": "executeScript(bytes)", "arguments": [self.rate_ops_script()]},
                {"name": "executeScript/lockupOps", "sender": self.operator,
                 "signature": "executeScript(bytes)", "arguments": [self.lockup_ops_script()]},
                {"name": "executeScript/pay", "sender": self.operator,
                 "signature": "executeScript(bytes)", "arguments": [self.pay_script()]},
                {"name": "executeScript/settleReset", "sender": self.operator,
                 "signature": "executeScript(bytes)", "arguments": [self.settle_reset_script()]},
                # it ends the rail the steps above operate on
                {"name": "executeScript/terminateOps", "sender": self.operator,
                 "signature": "executeScript(bytes)", "arguments": [self.terminate_ops_script()]},
                # a rail of its own, on the only operator that can receive a settlement callback
                {"name": "authorize(callback, CREATE_RAIL)", "sender": self.alice,
                 "signature": "authorize(address,uint256)",
                 "arguments": [self.callback_operator, str(CREATE_RAIL_PERMISSION)]},
                {"name": "executeScript/createRail (callback)", "sender": self.operator,
                 **self.perform("executeScript(bytes)", self.create_rail_script(CALLBACK_RAIL_NONCE))},
                # settling one block at rate zero: the cheapest call that reaches the callback
                {"name": "executeScript/modifyRate (callback)", "sender": self.operator,
                 **self.perform("executeScript(bytes)", self.rate_script(CALLBACK_RAIL_NONCE, RAIL_RATE))},
                # last: the operator terminates, so FLAG_CALLBACK survives and the settle calls back.
                # The callback returns no script, which prices the callback rather than its ops
                {"name": "executeScript/terminateRail (callback)", "sender": self.operator,
                 **self.perform("executeScript(bytes)", self.terminate_script(CALLBACK_RAIL_NONCE))},
                # the paradigm comparison: both settle once and both go through executeScript,
                # so the rows differ only in whether the callback is implicit or batched
                {"name": "executeScript/createCallbackRails", "sender": self.operator,
                 **self.perform("executeScript(bytes)", self.callback_rails_script())},
                # today's paradigm: the terminate's own settle is what reaches the callback
                {"name": "executeScript/terminateCallback", "sender": self.operator,
                 **self.perform("executeScript(bytes)", self.terminate_script(IMPLICIT_RAIL_NONCE))},
                {"name": "executeScript/settleTerminateCallback", "sender": self.operator,
                 **self.perform("executeScript(bytes)", self.settle_terminate_callback_script())},
            ],
        }

    def send(self, pending: dict[str, Any], **overrides: Any) -> dict[str, Any]:
        pending = dict(pending)
        check = pending.pop("check", None)
        receipt = self.step(pending.pop("name"), pending.pop("sender"), **pending, **overrides)
        if check is not None:
            check()
        return receipt

    def isolated(self, sequence: list[dict[str, Any]]) -> None:
        """Measure each step from the shared baseline, replaying only its own prerequisites."""
        for index, pending in enumerate(sequence):
            for earlier in sequence[:index]:
                self.send(earlier, measured=False)
            self.send(pending, prerequisites=[earlier["name"] for earlier in sequence[:index]])
            self.baseline = self.revert(self.baseline)

    def cumulative(self, sequence: list[dict[str, Any]]) -> None:
        """Measure the sequence as one run, so each step also carries its predecessors' storage."""
        for pending in sequence:
            self.send(pending)

    def run(self, isolate: bool) -> None:
        self.deploy()
        self.erc20_setup()
        self.wfil_setup()
        self.prefill()
        self.baseline = self.snapshot()
        self.result["configuration"]["isolated"] = isolate
        sequences = self.sequences()
        # opening the auction moves the chain weeks ahead, which would widen every epoch field the
        # other scenarios write, so it goes last and measures from a baseline of its own
        sequences["auction"] = sequences.pop("auction")
        for name, sequence in sequences.items():
            self.sequence = name
            print(f"\n[{name}]", file=sys.stderr, flush=True)
            if name == "auction":
                self.open_auction()
                self.baseline = self.snapshot()
            (self.isolated if isolate else self.cumulative)(sequence)
        self.result["configuration"]["filecoinDiagnostics"] = self.filecoin
        self.write()
        print(f"\nwrote {self.output}", file=sys.stderr)
        # a cumulative run measures different state, and an EVM run is forge snapshot's job
        if self.filecoin and isolate:
            self.write_snapshot()
def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rpc-url", default="http://127.0.0.1:8545")
    parser.add_argument(
        "--output", type=Path, default=Path(__file__).resolve().parent / "results" / "gas.json"
    )
    parser.add_argument("--snapshot", type=Path, default=REPO / ".filecoin-gas-snapshot")
    parser.add_argument(
        "--cumulative",
        action="store_true",
        help="measure one linear run instead of isolating each step from the baseline snapshot",
    )
    args = parser.parse_args()
    Runner(args).run(isolate=not args.cumulative)
    return 0


if __name__ == "__main__":
    sys.exit(main())
