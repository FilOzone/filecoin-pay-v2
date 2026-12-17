import {
  type Address,
  type Chain,
  type Client,
  type ContractFunctionParameters,
  type Hex,
  hexToBigInt,
  isHex,
  pad,
  type Transport,
} from 'viem'
import { getBlockNumber, getStorageAt, simulateContract } from 'viem/actions'
import { filecoinPayV2 } from '../abi/index.ts'
import { StorageError } from '../errors/storage.ts'
import { createScript } from '../script/builder.ts'
import {
  type AccountState,
  accountSlot,
  accountStateAt,
  type Checkpoint,
  permissionsSlot,
  type Rail,
  type RailKey,
  railId,
  unpackCheckpoint,
  unpackRail,
} from './layout.ts'

type ReadOptions = {
  /** The FilecoinPayV2 contract address. */
  address: Address
  /**
   * The block to read at. Defaults to the latest block. A Filecoin null round
   * given here makes the read fail on Lotus-based nodes.
   */
  blockNumber?: bigint
}

async function readSlot(client: Client<Transport, Chain | undefined>, options: ReadOptions & { slot: Hex }) {
  const { address, blockNumber, slot } = options
  const raw = (await getStorageAt(client, { address, blockNumber, slot })) ?? '0x'
  if (!isHex(raw, { strict: true }) || raw.length > 66) {
    throw new StorageError(`Storage word must be at most 32 bytes of hex, got ${raw}`)
  }
  // Nodes may answer an empty slot with a short value.
  return pad(raw, { size: 32 })
}

async function pinBlock(client: Client<Transport, Chain | undefined>, blockNumber?: bigint): Promise<bigint> {
  return blockNumber ?? (await getBlockNumber(client, { cacheTime: 0 }))
}

export namespace readCheckpoint {
  export type OptionsType = ReadOptions & {
    /** The account's owner. */
    owner: Address
    /** The ERC-20 address, or `NATIVE_TOKEN` for native FIL. */
    token: Address
  }
}

/**
 * Reads an account's stored balance checkpoint from the chain, with one `eth_getStorageAt`.
 *
 * The checkpoint's `balance` is the raw stored one. Use
 * {@link readAccountState} for the spendable balance.
 *
 * @param client - The client to read with.
 * @param options - {@link readCheckpoint.OptionsType}
 * @returns The stored {@link Checkpoint}.
 * @throws viem's errors for an invalid address or a failed read. A {@link StorageError} if the node
 * returns a word that cannot be unpacked.
 *
 * @example
 * ```ts
 * import { readCheckpoint } from '@filoz/filecoin-pay-v2/storage'
 *
 * const checkpoint = await readCheckpoint(client, { address: filecoinPay, owner: payer, token: USDFC })
 * ```
 */
export async function readCheckpoint(
  client: Client<Transport, Chain | undefined>,
  options: readCheckpoint.OptionsType
): Promise<Checkpoint> {
  return unpackCheckpoint(await readSlot(client, { ...options, slot: accountSlot(options.owner, options.token) }))
}

export namespace readPermissions {
  export type OptionsType = ReadOptions & {
    /** The account that granted the permissions. */
    owner: Address
    /** The account that holds them. */
    operator: Address
  }
}

/**
 * Reads the permissions `owner` granted `operator` from the chain, with one `eth_getStorageAt`.
 *
 * @param client - The client to read with.
 * @param options - {@link readPermissions.OptionsType}
 * @returns The `Permissions` bits, to test with `hasPermissions`.
 * @throws viem's errors for an invalid address or a failed read. A {@link StorageError} if the node
 * returns a word that cannot be unpacked.
 *
 * @example
 * ```ts
 * import { hasPermissions, Permissions } from '@filoz/filecoin-pay-v2'
 * import { readPermissions } from '@filoz/filecoin-pay-v2/storage'
 *
 * const permissions = await readPermissions(client, { address: filecoinPay, owner: payer, operator })
 * const canCreateRails = hasPermissions(permissions, Permissions.CREATE_RAIL)
 * ```
 */
export async function readPermissions(
  client: Client<Transport, Chain | undefined>,
  options: readPermissions.OptionsType
): Promise<bigint> {
  return hexToBigInt(await readSlot(client, { ...options, slot: permissionsSlot(options.owner, options.operator) }))
}

export namespace readRail {
  export type OptionsType = ReadOptions & RailKey
}

/**
 * Reads a rail's stored state from the chain, with one `eth_getStorageAt`.
 *
 * @param client - The client to read with.
 * @param options - {@link readRail.OptionsType}
 * @returns The stored {@link Rail}. `exists` is false for a rail never created or already terminated.
 * @throws viem's errors for an invalid address, a nonce outside `uint64` or a failed read. A
 * {@link StorageError} if the node returns a word that cannot be unpacked.
 *
 * @example
 * ```ts
 * import { readRail } from '@filoz/filecoin-pay-v2/storage'
 *
 * const rail = await readRail(client, {
 *   address: filecoinPay,
 *   operator,
 *   from: payer,
 *   token: USDFC,
 *   recipient: provider,
 *   nonce: 1n,
 * })
 * ```
 */
export async function readRail(
  client: Client<Transport, Chain | undefined>,
  options: readRail.OptionsType
): Promise<Rail> {
  return unpackRail(await readSlot(client, { ...options, slot: railId(options) }))
}

export namespace readAccountState {
  export type OptionsType = readCheckpoint.OptionsType
}

/**
 * Reads an account's state from the chain: its checkpoint, projected to the block it was read at.
 *
 * Without `blockNumber`, the latest block number is fetched first and the
 * storage read is pinned to it, so the state and its `epoch` always match.
 * Pass a block number you already hold to skip that extra call.
 *
 * @param client - The client to read with.
 * @param options - {@link readAccountState.OptionsType}
 * @returns The {@link AccountState} at that block.
 * @throws viem's errors for an invalid address or a failed read. A {@link StorageError} if the node
 * returns a word that cannot be unpacked.
 *
 * @example
 * ```ts
 * import { readAccountState } from '@filoz/filecoin-pay-v2/storage'
 *
 * const state = await readAccountState(client, { address: filecoinPay, owner: payer, token: USDFC })
 * console.log(state.balance, state.runway)
 * ```
 */
export async function readAccountState(
  client: Client<Transport, Chain | undefined>,
  options: readAccountState.OptionsType
): Promise<AccountState> {
  const slot = accountSlot(options.owner, options.token)
  const blockNumber = await pinBlock(client, options.blockNumber)
  const word = await readSlot(client, { address: options.address, blockNumber, slot })
  return accountStateAt(unpackCheckpoint(word), blockNumber)
}

export namespace extsloadCall {
  export type OptionsType = {
    /** The FilecoinPayV2 contract address. */
    address: Address
    /** The slot to read, e.g. from `accountSlot`, `permissionsSlot` or `railId`. */
    slot: Hex
  }

  export type OutputType = ContractFunctionParameters<typeof filecoinPayV2, 'view', 'extsload'>
}

/**
 * Creates a call to the contract's `extsload` for one slot. No network call.
 *
 * Use it with viem's `multicall` or `readContract`, to read Filecoin Pay
 * slots next to calls to other contracts. To read only Filecoin Pay slots,
 * {@link readSlots} costs less gas.
 *
 * @param options - {@link extsloadCall.OptionsType}
 * @returns The call parameters {@link extsloadCall.OutputType}. The call returns the 32-byte word.
 *
 * @example
 * ```ts
 * import { accountSlot, extsloadCall, unpackCheckpoint } from '@filoz/filecoin-pay-v2/storage'
 * import { erc20Abi } from 'viem'
 * import { multicall } from 'viem/actions'
 *
 * const [word, walletBalance] = await multicall(client, {
 *   allowFailure: false,
 *   contracts: [
 *     extsloadCall({ address: filecoinPay, slot: accountSlot(payer, USDFC) }),
 *     { address: USDFC, abi: erc20Abi, functionName: 'balanceOf', args: [payer] },
 *   ],
 * })
 * const checkpoint = unpackCheckpoint(word)
 * ```
 */
export function extsloadCall(options: extsloadCall.OptionsType): extsloadCall.OutputType {
  return {
    abi: filecoinPayV2,
    address: options.address,
    functionName: 'extsload',
    args: [options.slot],
  }
}

export namespace readSlots {
  export type OptionsType = ReadOptions & {
    /** The slots to read, e.g. from `accountSlot`, `permissionsSlot` or `railId`. */
    slots: readonly Hex[]
  }
}

/**
 * Reads several storage words from the chain at one block, with one `eth_call`
 * to `executeScript` running one `extsload` op per slot.
 *
 * Without `blockNumber`, the latest block number is fetched first and the
 * call is pinned to it; pass one you already hold to skip that extra call.
 * Any number of slots goes out as one request. An empty list makes no
 * request. It needs no Multicall3, and works with a client that has no account.
 *
 * @param client - The client to read with.
 * @param options - {@link readSlots.OptionsType}
 * @returns The 32-byte words, in the order of `slots`.
 * @throws A `ScriptError` before any request if a slot is not 32 bytes of hex. A
 * {@link StorageError} if the node answers with a different number of words. viem's errors for a
 * failed read.
 *
 * @example
 * ```ts
 * import { accountSlot, railId, readSlots, unpackCheckpoint, unpackRail } from '@filoz/filecoin-pay-v2/storage'
 *
 * const [railWord, payerWord] = await readSlots(client, {
 *   address: filecoinPay,
 *   slots: [railId(rail), accountSlot(rail.from, rail.token)],
 * })
 * const state = unpackRail(railWord)
 * const payer = unpackCheckpoint(payerWord)
 * ```
 */
export async function readSlots(
  client: Client<Transport, Chain | undefined>,
  options: readSlots.OptionsType
): Promise<Hex[]> {
  if (options.slots.length === 0) return []
  const script = options.slots.reduce((builder, slot) => builder.extsload(slot), createScript()).build()
  const { result } = await simulateContract(client, {
    address: options.address,
    abi: filecoinPayV2,
    functionName: 'executeScript',
    args: [script],
    blockNumber: await pinBlock(client, options.blockNumber),
  })
  if (result.length !== options.slots.length) {
    throw new StorageError(`Expected ${options.slots.length} storage words, got ${result.length}`)
  }
  return [...result]
}

export namespace readAccountStates {
  export type OptionsType = ReadOptions & {
    /** The accounts' owner. */
    owner: Address
    /** The tokens to read the owner's account for. `NATIVE_TOKEN` is native FIL. */
    tokens: readonly Address[]
  }
}

/**
 * Reads the state of one owner's accounts for several tokens from the chain, with one {@link readSlots}.
 *
 * Without `blockNumber`, the latest block number is fetched once and the
 * read is pinned to it; pass one you already hold to skip that extra call.
 * An empty list makes no request.
 *
 * @param client - The client to read with.
 * @param options - {@link readAccountStates.OptionsType}
 * @returns One {@link AccountState} per token, in the order of `tokens`.
 * @throws viem's errors for an invalid address or a failed read. A {@link StorageError} if the node
 * answers as {@link readSlots} rejects.
 *
 * @example
 * ```ts
 * import { NATIVE_TOKEN } from '@filoz/filecoin-pay-v2'
 * import { readAccountStates } from '@filoz/filecoin-pay-v2/storage'
 *
 * const [fil, usdfc] = await readAccountStates(client, {
 *   address: filecoinPay,
 *   owner: payer,
 *   tokens: [NATIVE_TOKEN, USDFC],
 * })
 * ```
 */
export async function readAccountStates(
  client: Client<Transport, Chain | undefined>,
  options: readAccountStates.OptionsType
): Promise<AccountState[]> {
  if (options.tokens.length === 0) return []
  const slots = options.tokens.map((token) => accountSlot(options.owner, token))
  const blockNumber = await pinBlock(client, options.blockNumber)
  const words = await readSlots(client, {
    address: options.address,
    blockNumber,
    slots,
  })
  return words.map((word) => accountStateAt(unpackCheckpoint(word), blockNumber))
}
