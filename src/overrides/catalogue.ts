/**
 * The "Fix something" menu: every host_override kind with a one-line explanation, grouped.
 * private: touches hider-only data, so a seeker host only sends a request a hider carries out.
 */
export type OverrideKind =
  | 'cancel_penalty'
  | 'add_penalty'
  | 'cancel_drink'
  | 'waive_proof'
  | 'timer'
  | 'freeze'
  | 'set_answer'
  | 'void_answer'
  | 'reopen_question'
  | 'ask_question'
  | 'lift_ban'
  | 'set_blocking'
  | 'clear_effect'
  | 'reinstate_effect'
  | 'cancel_veto'
  | 'set_hand_limit'
  | 'cancel_move'
  | 'move_player'
  | 'remove_player'
  | 'set_host'
  | 'set_bar'
  | 'give_card'
  | 'remove_card'
  | 'draw_cards'
  | 'reshuffle'
  | 'adjust_score'
  | 'redo_round'
  | 'undo'

export interface OverrideOption {
  kind: OverrideKind
  label: string
  line: string
  group: 'Penalties and drinks' | 'Timers' | 'Bar and freeze' | 'Questions' | 'Cards' | 'Players' | 'Rounds and scores' | 'Undo'
  private: boolean
}

export const OVERRIDES: readonly OverrideOption[] = [
  { kind: 'cancel_penalty', group: 'Penalties and drinks', private: false, label: 'Cancel a late-answer shot', line: 'The hiders don\'t owe the shot for a missed answer deadline.' },
  { kind: 'add_penalty', group: 'Penalties and drinks', private: false, label: 'Add a drink or shot', line: 'Log a penalty the app missed; the team is asked for a photo.' },
  { kind: 'cancel_drink', group: 'Penalties and drinks', private: false, label: 'Cancel a drink', line: 'A drink the app asked for isn\'t owed after all.' },
  { kind: 'waive_proof', group: 'Penalties and drinks', private: false, label: 'Done without a photo', line: 'They drank (or did the curse) but the photo won\'t send: close the request.' },
  { kind: 'timer', group: 'Timers', private: false, label: 'Change a countdown', line: 'Add or take away time, pause, resume or end any timer, including the hiding period.' },
  { kind: 'freeze', group: 'Bar and freeze', private: false, label: 'Force the freeze alert', line: 'Turn the hider\'s freeze alert on or off, or back to automatic.' },
  { kind: 'set_bar', group: 'Bar and freeze', private: true, label: 'Change the hider\'s bar', line: 'Lock in a different bar, even one the app refuses, or a pin for one it doesn\'t list.' },
  { kind: 'cancel_move', group: 'Bar and freeze', private: false, label: 'Cancel the hider\'s move', line: 'The hider stays at their bar and seekers can ask again.' },
  { kind: 'set_answer', group: 'Questions', private: false, label: 'Enter or change an answer', line: 'Type the answer by hand, for an open question or one already answered.' },
  { kind: 'void_answer', group: 'Questions', private: false, label: 'Void a question', line: 'No answer and no shading from it; the seekers can ask again.' },
  { kind: 'reopen_question', group: 'Questions', private: false, label: 'Reopen a question', line: 'Back to waiting for an answer, with a fresh deadline.' },
  { kind: 'ask_question', group: 'Questions', private: false, label: 'Ask past a block or ban', line: 'Send a question even while blocked, banned, still hiding or the hider is moving.' },
  { kind: 'lift_ban', group: 'Questions', private: false, label: 'Lift a question ban', line: 'The seekers can ask that question again.' },
  { kind: 'set_blocking', group: 'Questions', private: false, label: 'Unblock questions', line: 'A curse stays in force but stops blocking questions (or blocks again).' },
  { kind: 'clear_effect', group: 'Cards', private: false, label: 'Clear a curse', line: 'End any curse now, without the hider\'s confirm or a photo.' },
  { kind: 'reinstate_effect', group: 'Cards', private: false, label: 'Put a curse back', line: 'A curse cleared (or vetoed) by mistake goes back in force.' },
  { kind: 'cancel_veto', group: 'Cards', private: false, label: 'Cancel a veto', line: 'The curse comes back; the bar lock and the veto drink go away.' },
  { kind: 'set_hand_limit', group: 'Cards', private: false, label: 'Change the hand limit', line: 'Let the hider hold more (or fewer) cards than the setting.' },
  { kind: 'give_card', group: 'Cards', private: true, label: 'Give the hider a card', line: 'Put any card straight into the hider\'s hand, past the hand limit.' },
  { kind: 'remove_card', group: 'Cards', private: true, label: 'Take a card from the hand', line: 'Discard a card the hider shouldn\'t have.' },
  { kind: 'draw_cards', group: 'Cards', private: true, label: 'Draw cards for the hider', line: 'A reward the app didn\'t deal: draw some and keep some.' },
  { kind: 'reshuffle', group: 'Cards', private: true, label: 'Reshuffle the deck', line: 'Discards go back into the draw pile, shuffled (for an empty deck).' },
  { kind: 'move_player', group: 'Players', private: false, label: 'Move a player', line: 'Swap someone to the other team mid-game (onto the hiders needs a hider to agree).' },
  { kind: 'remove_player', group: 'Players', private: false, label: 'Remove a player', line: 'Take someone out of the game, e.g. an old copy of a player who rejoined on a new phone. Their scores stay.' },
  { kind: 'set_host', group: 'Players', private: false, label: 'Make someone else host', line: 'Hand the host controls to another player.' },
  { kind: 'adjust_score', group: 'Rounds and scores', private: false, label: 'Change a team\'s time', line: 'Add or take away hide time for a round already scored.' },
  { kind: 'redo_round', group: 'Rounds and scores', private: false, label: 'Redo the round', line: 'This round (or the one just found) doesn\'t count: the same hiders play it again.' },
  { kind: 'undo', group: 'Undo', private: false, label: 'Undo a fix', line: 'Put things back as they were before a fix. Both teams have to agree.' },
]

/** Host-only fixes handled by _override_round: they also work between rounds. */
export const ROUND_KINDS: ReadonlySet<OverrideKind> = new Set(['adjust_score', 'redo_round'])

export const optionOf = (kind: string) => OVERRIDES.find((o) => o.kind === kind) ?? null

/**
 * What this phone may do: the host everything, other hiders the hider-only fixes, and anyone
 * on a team can ask for an undo (both teams must agree).
 */
export function availableOverrides(isHost: boolean, isHider: boolean, onTeam = isHider, betweenRounds = false): OverrideOption[] {
  // Between rounds only the round fixes and removing a player work (host only).
  if (betweenRounds) return isHost ? OVERRIDES.filter((o) => ROUND_KINDS.has(o.kind) || o.kind === 'remove_player') : []
  if (isHost) return [...OVERRIDES]
  return OVERRIDES.filter((o) => (isHider && o.private) || (onTeam && o.kind === 'undo'))
}

/** A seeker host's hider-only fix goes to the hiders as a request instead. */
export const needsHiderApproval = (o: Pick<OverrideOption, 'private' | 'kind'>, isHider: boolean, params: Record<string, unknown> = {}) =>
  o.kind !== 'undo' && !isHider && (o.private || params.team === 'hiders')

/** What the form shows before anything is touched: sent as shown, so "Do it" does what it says. */
export function withShownDefaults(kind: OverrideKind, params: Record<string, unknown>, handLimit: number): Record<string, unknown> {
  const shown: Partial<Record<OverrideKind, Record<string, unknown>>> = {
    add_penalty: { cost: 'shot' },
    timer: { op: 'add', seconds: 300 },
    freeze: { frozen: null },
    reopen_question: { deadline_s: 300 },
    set_blocking: { blocks: false },
    set_hand_limit: { limit: handLimit },
    draw_cards: { count: 1, pick: 1 },
  }
  const given = Object.fromEntries(Object.entries(params).filter(([, v]) => v !== undefined))
  return { ...shown[kind], ...given }
}

/** What each fix can't go without. */
const NEEDS: Partial<Record<OverrideKind, readonly string[]>> = {
  cancel_penalty: ['question_id'],
  add_penalty: ['team'],
  cancel_drink: ['proof_id'],
  waive_proof: ['proof_id'],
  timer: ['timer'],
  set_answer: ['question_id', 'answer'],
  void_answer: ['question_id'],
  reopen_question: ['question_id'],
  ask_question: ['type', 'option_id'],
  lift_ban: ['type', 'option_id'],
  set_blocking: ['effect_id'],
  clear_effect: ['effect_id'],
  reinstate_effect: ['effect_id'],
  cancel_veto: ['instance_id'],
  move_player: ['user_id', 'team'],
  remove_player: ['user_id'],
  set_host: ['user_id'],
  give_card: ['card_id'],
  remove_card: ['instance_id'],
  adjust_score: ['round', 'seconds'],
  undo: ['override_id'],
}

/**
 * Whether everything a fix needs has been picked. Sent half filled in, the server refuses with
 * a reason that reads like something else ("That fix is not in this game").
 */
export function readyToSend(kind: OverrideKind, params: Record<string, unknown>): boolean {
  const given = (k: string) => {
    const v = params[k]
    return typeof v === 'string' ? v.trim() !== '' : k === 'seconds' ? typeof v === 'number' && v !== 0 : v !== undefined && v !== null
  }
  if (!(NEEDS[kind] ?? []).every(given)) return false
  if (kind === 'timer') return (params.timer === 'hiding' || given('id')) && (params.op !== 'add' || given('seconds'))
  if (kind === 'set_bar') return given('venue_id') || given('name')
  if (kind === 'draw_cards') return Number(params.pick) <= Number(params.count)
  return true
}
