import { describe, expect, it } from 'vitest'
import { describeCode, describeError } from './messages'

const sql = Object.values(import.meta.glob('../../supabase/migrations/*.sql', { query: '?raw', import: 'default', eager: true })) as string[]

/** Raised only by a broken client, the media functions (worded in play/media.ts) or a migration itself. */
const NOT_SHOWN = new Set([
  'client_action_id_in_use', 'client_action_id_required', 'invalid_city_pack', 'unsupported_city_pack_version', 'library_edits_append_only',
  'invalid_config', 'invalid_media_path', 'invalid_media_size', 'invalid_media_type', 'media_exists', 'media_not_allowed', 'media_too_big',
  'stale_state', // has its own message (sync/engine.ts)
])

describe('error messages', () => {
  it('every refusal a player can get from the server has words', () => {
    const codes = new Set(sql.flatMap((s) => [...s.matchAll(/raise exception '([a-z_]+)'/g)].map((m) => m[1])))
    expect(codes.size).toBeGreaterThan(100)
    expect([...codes].filter((c) => !NOT_SHOWN.has(c) && describeCode(c) === c.replace(/_/g, ' '))).toEqual([])
  })

  it('no signal reads the same on every browser', () => {
    for (const m of ['TypeError: Failed to fetch', 'Load failed', 'NetworkError when attempting to fetch resource.'])
      expect(describeError(new Error(m))).toBe(describeCode('network'))
  })
})
