import type { SupabaseClient } from '@supabase/supabase-js'
import { describe, expect, it } from 'vitest'
import { callWithRetry } from './actions'
import { supabaseTransport } from './supabaseTransport'

describe('supabaseTransport.call', () => {
  it('gives up on a request that hangs, and the retry keeps the same action id', async () => {
    const ids: unknown[] = []
    const client = {
      rpc: (_fn: string, args: { p_client_action_id: string }) => ({
        abortSignal: () => {
          ids.push(args.p_client_action_id)
          return ids.length === 1 ? new Promise(() => {}) : Promise.resolve({ data: { seq: 7 }, error: null, status: 200 })
        },
      }),
    } as unknown as SupabaseClient
    const res = await callWithRetry(supabaseTransport(client, 20), 'ask_question', { p_client_action_id: 'x' }, { retryDelayMs: 1 })
    expect(res).toEqual({ seq: 7 })
    expect(ids).toEqual(['x', 'x'])
  })
})
