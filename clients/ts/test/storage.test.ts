import { readFileSync } from 'node:fs'
import {
  type Address,
  createClient,
  custom,
  decodeFunctionData,
  encodeFunctionData,
  encodeFunctionResult,
  type Hex,
  IntegerOutOfRangeError,
  InvalidAddressError,
  maxUint256,
  numberToHex,
} from 'viem'
import { multicall, readContract } from 'viem/actions'
import { describe, expect, expectTypeOf, it } from 'vitest'
import { filecoinPayV2 } from '../src/abi/index.ts'
import { hasPermissions, Permissions } from '../src/constants.ts'
import { isFilecoinPayError, StorageError } from '../src/errors/index.ts'
import { createScript, decodeScript } from '../src/script/index.ts'
import {
  accountSlot,
  accountStateAt,
  extsloadCall,
  permissionsSlot,
  railId,
  readAccountState,
  readAccountStates,
  readCheckpoint,
  readPermissions,
  readRail,
  readSlots,
  unpackCheckpoint,
  unpackRail,
  userSlot,
} from '../src/storage/index.ts'

const VECTORS = new URL('../../../vectors/storage.json', import.meta.url)

type CheckpointVector = { word: Hex; balance: Hex; drainRate: Hex; modifiedEpoch: Hex }
type StreamVector = { word: Hex; incomingRate: Hex; settledUpTo: Hex; available: Hex }
type AccountVector = CheckpointVector & { owner: Address; token: Address; slot: Hex; balanceOf: Hex }
type RailVector = StreamVector & {
  operator: Address
  from: Address
  token: Address
  recipient: Address
  nonce: Hex
  railId: Hex
}
const vectors = JSON.parse(readFileSync(VECTORS, 'utf8')) as {
  block: Hex
  users: { owner: Address; slot: Hex }[]
  accounts: AccountVector[]
  permissions: { owner: Address; operator: Address; slot: Hex; word: Hex; permissions: Hex }[]
  rails: RailVector[]
  packing: { checkpoints: CheckpointVector[]; streams: StreamVector[] }
}
const block = BigInt(vectors.block)

function thrown(fn: () => unknown): unknown {
  try {
    fn()
  } catch (error) {
    return error
  }
  throw new Error('expected a throw')
}
const railKey = (rail: RailVector) => ({ ...rail, nonce: BigInt(rail.nonce) })

const PAY = '0x00000000000000000000000000000000000000fa'

// A client over the vectors' storage that records every request it answers.
function stubClient(storageAnswer?: string, wordCount?: number) {
  const words = new Map<Hex, Hex>([
    ...vectors.accounts.map(({ slot, word }) => [slot, word] as const),
    ...vectors.permissions.map(({ slot, word }) => [slot, word] as const),
    ...vectors.rails.map(({ railId, word }) => [railId, word] as const),
  ])
  const requests: { method: string; params: unknown[] }[] = []
  const client = createClient({
    transport: custom({
      request: async ({ method, params }) => {
        requests.push({ method, params })
        if (method === 'eth_blockNumber') return vectors.block
        if (method === 'eth_getStorageAt') return storageAnswer ?? words.get(params[1])
        if (method !== 'eth_call' || params[0].to !== PAY) throw new Error(`unexpected ${method}`)
        const { functionName, args } = decodeFunctionData({ abi: filecoinPayV2, data: params[0].data })
        if (functionName !== 'executeScript' || args.length !== 1) throw new Error(`unexpected ${functionName}`)
        const slots = decodeScript(args[0]).map((op) => {
          if (op.op !== 'extsload') throw new Error(`unexpected op ${op.op}`)
          return op.args.slot
        })
        const answered = wordCount === undefined ? slots : Array.from({ length: wordCount }, (_, i) => slots[i])
        return encodeFunctionResult({
          abi: filecoinPayV2,
          functionName: 'executeScript',
          result: answered.map((slot) => words.get(slot) ?? numberToHex(0, { size: 32 })),
        })
      },
    }),
  })
  return { client, requests }
}

describe('slots', () => {
  it.each(vectors.users)('user $owner', ({ owner, slot }) => {
    expect(userSlot(owner)).toBe(slot)
  })

  it.each(vectors.accounts)('account $owner $token', ({ owner, token, slot }) => {
    expect(accountSlot(owner, token)).toBe(slot)
  })

  it.each(vectors.permissions)('permissions $owner $operator', ({ owner, operator, slot }) => {
    expect(permissionsSlot(owner, operator)).toBe(slot)
  })

  it.each(vectors.rails)('rail $from $recipient $nonce', (rail) => {
    expect(railId(railKey(rail))).toBe(rail.railId)
  })
})

describe('unpack', () => {
  it.each([...vectors.accounts, ...vectors.packing.checkpoints])('checkpoint $word', (vector) => {
    expect(unpackCheckpoint(vector.word)).toEqual({
      balance: BigInt(vector.balance),
      drainRate: BigInt(vector.drainRate),
      modifiedEpoch: BigInt(vector.modifiedEpoch),
    })
  })

  it.each([...vectors.rails, ...vectors.packing.streams])('rail $word', (vector) => {
    expect(unpackRail(vector.word)).toEqual({
      incomingRate: BigInt(vector.incomingRate),
      settledUpTo: BigInt(vector.settledUpTo),
      available: BigInt(vector.available),
      exists: BigInt(vector.settledUpTo) !== 0n,
    })
  })

  it.each(['0x', '0x00', `0x${'0'.repeat(63)}`, `0x${'00'.repeat(33)}`, `0x${'zz'.repeat(32)}`])(
    'rejects the word %s',
    (word) => {
      expect(() => unpackCheckpoint(word as Hex)).toThrow(StorageError)
      expect(() => unpackRail(word as Hex)).toThrow(StorageError)
    }
  )
})

describe('accountStateAt', () => {
  it.each(vectors.accounts)('matches balanceOf for $owner $token', ({ word, balanceOf }) => {
    expect(accountStateAt(unpackCheckpoint(word), block).balance).toBe(BigInt(balanceOf))
  })

  it('reports the underfunded account as in debt', () => {
    const underfunded = vectors.accounts.filter(({ balanceOf }) => BigInt(balanceOf) === 0n)
    expect(underfunded).toHaveLength(1)
    const checkpoint = unpackCheckpoint(underfunded[0].word)
    expect(checkpoint.balance).toBeGreaterThan(0n)
    expect(checkpoint.drainRate).toBeGreaterThan(0n)
    const state = accountStateAt(checkpoint, block)
    expect(state.balance).toBe(0n)
    expect(state.debt).toBeGreaterThan(0n)
    expect(state.runway).toBe(0n)
    expect(state.fundedUntil).toBeLessThan(block)
  })

  const checkpoint = { balance: 100n, drainRate: 30n, modifiedEpoch: 1000n }

  it('has no limit without a drain rate', () => {
    expect(accountStateAt({ balance: 100n, drainRate: 0n, modifiedEpoch: 0n }, 5000n)).toEqual({
      balance: 100n,
      drainRate: 0n,
      fundedUntil: maxUint256,
      runway: maxUint256,
      debt: 0n,
      epoch: 5000n,
    })
  })

  it('is funded up to fundedUntil and in debt one epoch later', () => {
    expect(accountStateAt(checkpoint, 1001n)).toEqual({
      balance: 70n,
      drainRate: 30n,
      fundedUntil: 1003n,
      runway: 2n,
      debt: 0n,
      epoch: 1001n,
    })
    expect(accountStateAt(checkpoint, 1003n)).toMatchObject({ balance: 10n, runway: 0n, debt: 0n })
    expect(accountStateAt(checkpoint, 1004n)).toMatchObject({ balance: 0n, runway: 0n, debt: 20n })
    expect(accountStateAt({ ...checkpoint, balance: 90n }, 1004n)).toMatchObject({ balance: 0n, debt: 30n })
  })

  it('rejects an epoch before the checkpoint', () => {
    expect(() => accountStateAt(checkpoint, 999n)).toThrow(StorageError)
  })
})

it('slot functions pass on viem errors for inputs they do not validate', () => {
  const [{ owner }] = vectors.users
  const badChecksum = owner.replace('A11c', 'a11C') as Address
  for (const slot of [
    () => userSlot(badChecksum),
    () => accountSlot(badChecksum, owner),
    () => permissionsSlot(owner, badChecksum),
    () => railId({ ...railKey(vectors.rails[0]), from: badChecksum }),
  ]) {
    const error = thrown(slot)
    expect(error).toBeInstanceOf(InvalidAddressError)
    expect(isFilecoinPayError(error)).toBe(false)
  }

  const error = thrown(() => railId({ ...railKey(vectors.rails[0]), nonce: 1n << 64n }))
  expect(error).toBeInstanceOf(IntegerOutOfRangeError)
  expect(isFilecoinPayError(error)).toBe(false)
})

it('hasPermissions needs every required bit', () => {
  expect(hasPermissions(Permissions.DEPOSIT_TO, Permissions.TRANSFER)).toBe(true)
  expect(hasPermissions(Permissions.DEPOSIT_TO, Permissions.DEPOSIT | Permissions.TRANSFER)).toBe(true)
  expect(hasPermissions(Permissions.DEPOSIT_TO, Permissions.TRANSFER | Permissions.CREATE_RAIL)).toBe(false)
  expect(hasPermissions(Permissions.NONE, Permissions.NONE)).toBe(true)
})

describe('readers', () => {
  const account = vectors.accounts[1]
  const rail = vectors.rails[0]
  const grant = vectors.permissions[0]

  it('read one slot each with eth_getStorageAt at the given block', async () => {
    const { client, requests } = stubClient()
    const at = { address: PAY, blockNumber: 1055n } as const

    expect(await readCheckpoint(client, { ...at, ...account })).toEqual(unpackCheckpoint(account.word))
    expect(await readPermissions(client, { ...at, ...grant })).toBe(BigInt(grant.permissions))
    expect(await readRail(client, { ...at, ...railKey(rail) })).toEqual(unpackRail(rail.word))
    expect(requests).toEqual(
      [account.slot, grant.slot, rail.railId].map((slot) => ({
        method: 'eth_getStorageAt',
        params: [PAY, slot, numberToHex(1055n)],
      }))
    )
  })

  it('read an empty slot as zero', async () => {
    const { client } = stubClient()
    expect(await readRail(client, { address: PAY, ...railKey(rail), nonce: 99n })).toMatchObject({ exists: false })
  })

  it.each([
    ['0x0', 0n],
    ['0x1', 1n],
  ])('pad the short answer %s', async (answer, value) => {
    const { client } = stubClient(answer)
    expect(await readCheckpoint(client, { address: PAY, ...account })).toEqual({
      balance: value,
      drainRate: 0n,
      modifiedEpoch: 0n,
    })
    expect(await readRail(client, { address: PAY, ...railKey(rail) })).toMatchObject({ incomingRate: value })
    expect(await readPermissions(client, { address: PAY, ...grant })).toBe(value)
  })

  it.each([`0x${'00'.repeat(33)}`, '0xzzzz'])('reject the answer %s', async (answer) => {
    const { client } = stubClient(answer)
    await expect(readCheckpoint(client, { address: PAY, ...account })).rejects.toThrow(StorageError)
    await expect(readRail(client, { address: PAY, ...railKey(rail) })).rejects.toThrow(StorageError)
    await expect(readPermissions(client, { address: PAY, ...grant })).rejects.toThrow(StorageError)
    await expect(readPermissions(client, { address: PAY, ...grant })).rejects.toThrow(answer)
  })

  it('a given blockNumber is not fetched again', async () => {
    const { client, requests } = stubClient()
    const at = { address: PAY, owner: account.owner, blockNumber: 1055n } as const
    expect((await readAccountState(client, { ...at, token: account.token })).epoch).toBe(1055n)
    expect((await readAccountStates(client, { ...at, tokens: [account.token] }))[0].epoch).toBe(1055n)
    expect(requests.map(({ method }) => method)).toEqual(['eth_getStorageAt', 'eth_call'])
  })

  it('an invalid address makes no request', async () => {
    const { client, requests } = stubClient()
    const owner = account.owner.replace('A11c', 'a11C') as Address
    expect(owner).not.toBe(account.owner)
    await expect(readAccountState(client, { address: PAY, owner, token: account.token })).rejects.toThrow(
      InvalidAddressError
    )
    await expect(readAccountStates(client, { address: PAY, owner, tokens: [account.token] })).rejects.toThrow(
      InvalidAddressError
    )
    expect(requests).toEqual([])
  })

  it('readAccountState pins the storage read to the block it fetched', async () => {
    const { client, requests } = stubClient()
    const state = await readAccountState(client, { address: PAY, owner: account.owner, token: account.token })
    expect(state).toEqual(accountStateAt(unpackCheckpoint(account.word), block))
    expect(state.balance).toBe(BigInt(account.balanceOf))
    expect(requests).toEqual([
      { method: 'eth_blockNumber', params: undefined },
      { method: 'eth_getStorageAt', params: [PAY, account.slot, numberToHex(block)] },
    ])
  })

  const executeScriptCall = (slots: Hex[], blockNumber: bigint) => ({
    method: 'eth_call',
    params: [
      {
        to: PAY,
        data: encodeFunctionData({
          abi: filecoinPayV2,
          functionName: 'executeScript',
          args: [slots.reduce((script, slot) => script.extsload(slot), createScript()).build()],
        }),
      },
      numberToHex(blockNumber),
    ],
  })

  it('readSlots returns the words in order from one executeScript call with no from', async () => {
    const { client, requests } = stubClient()
    const slots = [rail.railId, account.slot, grant.slot, rail.railId]
    const words = await readSlots(client, { address: PAY, slots, blockNumber: 1055n })
    expect(words).toEqual([rail.word, account.word, grant.word, rail.word])
    expect(requests).toEqual([executeScriptCall(slots, 1055n)])
  })

  it('readSlots pins the call to the block it fetched', async () => {
    const { client, requests } = stubClient()
    await readSlots(client, { address: PAY, slots: [rail.railId] })
    expect(requests).toEqual([
      { method: 'eth_blockNumber', params: undefined },
      executeScriptCall([rail.railId], block),
    ])
  })

  it.each([1, 3])('readSlots rejects an answer of %i words for 2 slots', async (wordCount) => {
    const { client } = stubClient(undefined, wordCount)
    const slots = [rail.railId, account.slot]
    await expect(readSlots(client, { address: PAY, slots, blockNumber: 1055n })).rejects.toThrow(
      new StorageError(`Expected 2 storage words, got ${wordCount}`)
    )
  })

  it('readAccountStates fetches the block once and keeps the order of tokens', async () => {
    const { client, requests } = stubClient()
    const [alice, token] = [vectors.accounts[0].owner, vectors.accounts[1].token]
    const states = await readAccountStates(client, {
      address: PAY,
      owner: alice,
      tokens: [token, vectors.accounts[0].token],
    })
    expect(states.map((state) => state.balance)).toEqual(
      [vectors.accounts[1], vectors.accounts[0]].map(({ balanceOf }) => BigInt(balanceOf))
    )
    expect(states.every((state) => state.epoch === block)).toBe(true)
    expect(requests).toEqual([
      { method: 'eth_blockNumber', params: undefined },
      executeScriptCall([accountSlot(alice, token), accountSlot(alice, vectors.accounts[0].token)], block),
    ])
  })

  it('an empty list makes no request', async () => {
    const { client, requests } = stubClient()
    expect(await readSlots(client, { address: PAY, slots: [] })).toEqual([])
    expect(await readAccountStates(client, { address: PAY, owner: account.owner, tokens: [] })).toEqual([])
    expect(requests).toEqual([])
  })

  it('extsloadCall returns the parameters of an extsload call', () => {
    expect(extsloadCall({ address: PAY, slot: rail.railId })).toEqual({
      abi: filecoinPayV2,
      address: PAY,
      functionName: 'extsload',
      args: [rail.railId],
    })
  })

  it('extsloadCall.OutputType reads as a word', () => {
    const { client } = stubClient()
    const call: extsloadCall.OutputType = extsloadCall({ address: PAY, slot: rail.railId })
    expectTypeOf(() => readContract(client, call)).returns.resolves.toEqualTypeOf<Hex>()
    expectTypeOf(() => multicall(client, { allowFailure: false, contracts: [call] })).returns.resolves.toEqualTypeOf<
      [Hex]
    >()
  })
})
