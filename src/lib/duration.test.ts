import { describe, expect, it } from 'vitest'
import { minutesText } from './duration'

describe('minutesText', () => {
  it('never rounds a card to a time it does not last', () => {
    expect([600, 90, 45, 5400, 61, 0].map(minutesText)).toEqual(['10 min', '1 min 30 s', '45 s', '90 min', '1 min 1 s', '0 s'])
  })
})
