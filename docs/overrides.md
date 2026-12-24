# Overrides

Rule: every decision the app makes automatically has a manual override, so a bug never stops a game.

This is the audit of `supabase/migrations/` (up to `20261219090100_rounds_scoring.sql`): every event the server writes on its own and every refusal an action can raise, with the fix for each.

## How overrides work

- **One action:** `host_override(game_id, kind, params, reason, client_action_id, last_seen_seq, request_id?)`. Game-play rules apply (idempotent, fresh view, round running; `set_host` also works in the lobby).
- **Who:** the host, for every kind. Any hider, for the hider-only kinds (below). A seeker who isn't host: none (`host_only`).
- **Reason:** required, 1 to 120 characters (`invalid_reason`). Shown to everyone.
- **Record:** a public `override` event with `override_id`, `kind`, `reason`, `by`, `summary` (one line) and `private`. It's a "Host fix" row in the timeline.
- **Hider-only kinds** (`set_bar`, `give_card`, `remove_card`, `draw_cards`, `reshuffle`, `move_player` onto the hiders, `cancel_drink`/`waive_proof` on a hiders-only drink such as a hidden card's cast cost; `20261230090000_override_fixes.sql`):
  - A hider does them directly.
  - A seeker host only files a request: public `override_requested` with the kind and reason, no details. The hiders get a banner. A hider carries it out by calling `host_override` with `request_id` and picks the details. Or they decline it (kind `decline`; the host can withdraw their own request the same way).
  - The public `override` event then says only what kind of thing changed (for example "Changed the hider's bar") with empty `params`. The details go in a hiders-only `override_detail` event. Leak test: `supabase/tests/24_host_overrides.test.sql`.
- **Undo** (kind `undo`, `params.override_id`) needs both teams to agree (`20261215090000_undo_both_teams.sql`):
  - Any player on a team asks, with a reason. That files a public `override_requested` (kind `undo`) and counts as their team's yes. One open undo request per fix (`undo_already_requested`).
  - A player on the other team agrees with `host_override` kind `confirm` and the `request_id` (`override_confirmed`), or either team says no with kind `decline`. A second yes from the same team is refused (`already_confirmed`).
  - Phones show the request as a banner with Agree / No to the team that still has to answer.
  - Once each team has said yes, the undo runs. Its `override` event records `confirmed_by` (one player per team). Undoing a hider-only fix shows seekers only its public summary, never the details.
  - Every row an override changes is captured (`override_changes`, by a trigger while `hd.override_id` is set).
  - Every event it appends carries `payload.override_id`.
  - Undo restores the rows, newest change first. It refuses `undo_conflict`, as soon as someone asks, if any of those rows has changed since, if a later fix or move touched the same thing (even if it reads the same again), or if the fix is from an earlier round (score changes aside). Then it logs `override_undone`, and a hiders-only `pile_counted` when cards moved.
  - Phones drop the undone override's events (`src/overrides/state.ts`, `effectiveEvents`). The audit row stays, struck through.
  - An undo can be undone too. A host-wide undo of ordinary actions (step 12) can build on the same capture.
- **Tables:** `game_overrides`, `override_changes`, `override_requests` and `timer_pauses` have no client access.
- **Pausing:**
  - A paused countdown's end is stored as `infinity` (the hiding period as a huge `hiding_period_s`), so every existing deadline check treats it as still running.
  - The time left is in `timer_pauses`.
  - Phones show it frozen (`shownEnd`, `hidingPeriodAt`).

## Override kinds

| Kind | Params | Does | Events |
| --- | --- | --- | --- |
| `cancel_penalty` | `question_id` | Cancels a missed-deadline shot and closes its drink proof | `penalty_cancelled`, `drink_resolved` |
| `add_penalty` | `team`, `cost` (drink/shot), `label` | Logs a penalty the app missed and opens a drink proof | `drink_due`, `penalty_added` |
| `cancel_drink` | `proof_id` | Drink not owed: proof closed, no photo (`resolution` cancelled) | `drink_resolved` |
| `waive_proof` | `proof_id` | Drunk (or curse done) without a photo: proof closed (`resolution` waived); also unblocks `clear_effect` | `drink_resolved` |
| `timer` | `timer` (hiding/answer/effect/followup/veto_lock), `id`, `op` (add/end/pause/resume), `seconds` | Changes any countdown. Hiding end = start seeking now (`timer_not_running` once seeking). A curse still waiting for the seekers' answer has none (`no_timer`). More hiding time after seeking began puts the round back in hiding | `timer_changed`, then `seeking_started` / `answer_overdue` if now due |
| `freeze` | `frozen` (true/false/null) | Forces the hider's freeze alert for the round. Null goes back to automatic | `freeze_changed` (hiders, if it changed), `freeze_forced` |
| `set_bar` (hider-only) | `venue_id`, or `name` + `lng` + `lat` | Locks in any venue the app knows (even refused, hidden, or with a bar already locked), or pins an unlisted one (round venue, revealed at round end). Finishes a pending move | `venue_added` (hiders), `bar_chosen` (hiders), `hider_moved` |
| `cancel_move` | none | Ends a pending Move: hider stays put, questions open | `move_cancelled` |
| `set_answer` | `question_id`, `answer` (free text), `draw` | Answers an open question by hand (draws the reward unless `draw` false), or edits an answer. Skips answer validation; the app offers the exact answers where there are any | `question_answered` (`by_override`), `cards_drawn` |
| `void_answer` | `question_id` | No answer, no shading, no pending question (`closed_by` void) | `question_voided` |
| `reopen_question` | `question_id`, `deadline_s` | Back to pending with a new deadline (this round's questions; refuses `question_pending` if another is open). Drops the old answer's hand shading | `question_reopened` |
| `ask_question` | `type`, `option_id`, `params` | Asks past `questions_blocked`, `question_banned`, `question_used`, `hider_moving`, `still_hiding`. If the map data can't be worked out, it's sent without it (`params.manual`) | `question_asked` (`by_override`) |
| `lift_ban` | `type`, `option_id` | Removes a question ban | `ban_lifted` |
| `set_blocking` | `effect_id`, `blocks` | A curse stops (or starts) blocking questions | `effect_changed` |
| `clear_effect` | `effect_id` | Ends any curse now. Waives its open evidence proof | `drink_resolved`, `effect_cleared` |
| `reinstate_effect` | `effect_id`, `seconds` | Puts a cleared or vetoed curse back. Timed ones restart (card time or `seconds`) | `effect_reinstated` |
| `cancel_veto` | `instance_id` | Removes the veto and its lock (next vetoes cost less again), brings the curse (back to waiting for the seekers, if it was) and its bans back, cancels the veto drink | `veto_cancelled`, `drink_resolved` |
| `set_hand_limit` | `limit` (1 to 30) | Changes `config.hand_limit` mid-game (past `hand_full`) | `hand_limit_changed` |
| `give_card` (hider-only) | `card_id` | Puts any card in the hand, past the limit. Snapshots it from the library if it isn't in the deck | `card_given` (hiders) |
| `remove_card` (hider-only) | `instance_id` | Discards a hand card | `card_removed` (hiders) |
| `draw_cards` (hider-only) | `count`, `pick` | Deals a draw from the pile | `cards_drawn` (hiders) |
| `reshuffle` (hider-only) | none | Discards back into the pile, shuffled | `deck_reshuffled` (hiders) |
| `move_player` | `user_id`, `team` | Mid-game team change. Onto the hiders is hider-only (needs a hider). Not the last hider (`last_on_team`) | `team_changed` |
| `remove_player` | `user_id` | Take a player out mid-game or between rounds (e.g. the old record of someone who rejoined). Not the host (`cannot_remove_host`), not the last on a team during a round (`last_on_team`); scores keep their name; undo restores them | `player_removed` |
| `set_host` | `user_id` | Reassigns the host | `host_changed` |
| `adjust_score` | `round` (default: the latest scored), `seconds` (non-zero, ±86400) | Adds or takes away hide time for a scored round (`game_rounds.adjust_s`). Host only, public; also between rounds | `score_adjusted` |
| `redo_round` | none | The round running (stopped now) or just found doesn't count (`voided`): back to between rounds with that round's teams, whose hiders start it again. Host only; also between rounds. Can't be undone (undo needs a round running): start it again or `adjust_score` | `team_changed`, `round_redone` |
| `undo` | `override_id` | Asks to undo; runs once both teams agree (see above) | `override_requested`, `override_confirmed`, `override_undone` |

## Automatic events

| Event | Written by | Override |
| --- | --- | --- |
| `seeking_started` | `_settle_timers` when the hiding period ends | `timer` hiding: add (seek later, even after it started), end (seek now), pause/resume |
| `answer_overdue` (+ `drink_due` shot) | `_settle_timers` when an answer deadline passes | `cancel_penalty`; `timer` answer (before it passes); `add_penalty` for one it missed |
| `drink_due` (cast cost, `params.drinks`, veto, missed deadline) | `play_card`, `veto_curse`, `_settle_timers` | `cancel_drink`, `waive_proof`, `add_penalty` |
| `proof_due` (curse evidence photo) | `play_card` for `params.proof` = photo curses | `waive_proof`, `clear_effect` |
| `proof_due` with `kind` setup (hiders' first photo/video) | `play_card`/`check_curse` for curses with `params.hider_proof` | `waive_proof`, `clear_effect` |
| `freeze_changed` | `_update_freeze` on every seeker position and bar change | `freeze` (forced value wins until set back to automatic) |
| Seeker position ignored (`ok: false`, `implausible_position`): further from their last one than 300 m + 40 m/s allows, outside playtest mode (`20261229090000_audit_fixes.sql`) | `report_position` | none needed: the next real fix within reach counts; `freeze` forces the alert meanwhile |
| `bar_chosen` `late` flag | `choose_bar` after the hiding period | `set_bar` (relocks with `late` false) |
| `question_answered` `late` flag | `answer_question` after the deadline | `set_answer` (edit), `cancel_penalty` |
| Answer reward size (modifiers multiply draw and pick) | `answer_question` | `draw_cards`, `give_card`, `remove_card` |
| `cards_drawn` (which cards, server shuffle) | `_draw_reward`, `_deal_deck` | `remove_card`, `give_card`, `reshuffle`, `draw_cards` |
| Empty pile: no reward drawn (silent) | `_draw_reward` | `reshuffle`, then `draw_cards` |
| Randomize picks the new question (only options not asked this run) | `play_card` randomize | `void_answer` the new one; `ask_question` the one wanted |
| Randomize on a thermometer (`extra.randomize_vetoes`) closes it as a veto | `play_card` randomize | `reopen_question` (back to pending), `ask_question` override |
| A seeker_confirm curse waits (`awaiting_seekers`), then starts or drops on the seekers' answer (`curse_checked`) | `play_card`, `check_curse` | `reinstate_effect` (starts it, or brings back one dropped by mistake), `clear_effect` (drops it), `timer` effect |
| Curse timer ending (`ends_at`, `followup_ends_at`) | time | `timer` effect/followup, `reinstate_effect`, `clear_effect` |
| Veto lock length and chaining | `veto_curse` (`base_lock_s + step_s × vetoes`) | `timer` veto_lock, `cancel_veto` |
| `hider_moved` | `choose_bar` after a Move with no period; `_settle_timers` when a Move period (`params.duration_s`) ends (`period_over`, no actor) | `set_bar` (completes it now), `cancel_move` (ends it now, hiders stay at the bar they hold) |
| Move period: `move_started` (old bar to everyone), seekers frozen (`hider_moving`), hide timer paused (`_move_paused_s`) | `play_card` move with `params.duration_s` | `cancel_move` or `set_bar` (end it early); `adjust_score` (pause length) |
| `hand_discarded` (hider-only, Move with `params.discard_hand`) | `play_card` move | `give_card` (put cards back) |
| Hider count's amount (`card_count_set`: floor(count / `per`) drinks, or Beer Bonus's extra cards on the next draw) | `set_card_count` | `add_penalty` / `cancel_drink` (drinks), `draw_cards` / `remove_card` (cards), `clear_effect` |
| Minefield goes off: the mined question closed as a veto, the curse blocks questions (`mine_triggered`) | `ask_question`, or a Randomize that lands on it (`play_card`, payload `randomized`) | `reopen_question` (back to pending), `set_blocking` or `clear_effect`, `ask_question` override |
| Happy Hour's drink per question (`drink_due`) | `ask_question` while a `params.drink_per_question` curse runs | `cancel_drink`, `waive_proof`; `timer` effect end, `clear_effect` |
| Plagued World spots (`plague_spot`, from `here`/`center`/`end` or the last reported position) | `ask_question` while a `params.plague_radius_m` curse runs | `timer` effect end or `clear_effect` (all spots go), `ask_question` override |
| Prosperous Home zone growth (bar circle and freeze radius × `params.zone_radius_multiplier`) | `play_card`, `_update_freeze` | `freeze` (forced value wins until set back to automatic) |
| Time Bank: time bonuses discarded (hider-only `bonuses_banked`), seekers' drinks (`card_count_set`, `drink_due`) | `play_card` with `p_choice.bonuses` | `give_card` (bonuses back), `cancel_drink` |
| Self-cleared curse (`params.self_clear`, `effect_cleared.self_cleared`) | `clear_effect` | `reinstate_effect` |
| Round score: hide time (found − seeking start), time bonuses held | `found_hider` | `adjust_score`; `redo_round` |
| Role swap at round end (`team_changed`, no actor) | `found_hider` | `set_team` between rounds (host moves anyone); `redo_round` puts that round's teams back |
| Winner (`game_ended`) | `end_game`, `end_stale_games` | none: final. Adjust scores before ending. An auto-ended game frees its code for a new one |
| Auto-end after 24 h with no events (`game_ended` reason `inactive`, no actor, no push) | `end_stale_games` (keep-alive job, every new game) | none: nothing happened for a day; start a new game |
| Abandoned or test game deleted (no scored round or answered question, or `dev_mode`; never one with media) when idle 24 h, running or ended; left out of Past games, except playtest games until then (tagged with when they go) | `end_stale_games` (`_game_worth_keeping`) | none: nothing worth keeping happened in it |
| `venues_revealed` | trigger when the round ends or changes | none needed: reveals only after the round |
| `drinks_closed` | trigger when the round ends or changes (`20261230090100_close_drinks_at_round_end.sql`): a drink or proof still owed is closed as `round_over`, one event per audience | `add_penalty` in the next round if it should still be drunk |
| `requests_closed` | trigger when the round ends or changes (`20261231090000_bug_run_fixes.sql`): a seeker host's request or an undo vote still open closes as `round_over` | none needed: ask again in the next round |
| `questions_closed` | trigger when the round ends or changes (`20261228090000_close_questions_at_round_end.sql`): an open question is closed as `round_over` | none needed: only after the round; the next round asks afresh |
| `dice_rolled`, `wheel_spun` results | server random | not game state; roll again, or `add_penalty` / `clear_effect` as agreed |
| `trivia_*` marks; a set short of `params.need_right` thrown out (`trivia_marked.reset`) | hider marks | `clear_effect` (Fix something), `reinstate_effect`; `force_clear_trivia` (host, no button any more) |
| Hiding-zone validity (`hiding_bars`, `_valid_bars`) | play area + venue edits | `set_bar` accepts any known venue or a pin |
| Suggested answers, shading | each phone, from answers | hider taps the answer (non-negotiable 6); `set_question_shading` (seekers); `set_answer`/`void_answer` |
| Lobby sweep after 24 h unused | `_sweep_stale_lobbies` | lobbies only; create a new one |
| Push alerts | `_queue_push` trigger | informational only |

## Refusals

### Game-play refusals and their override

| Refusal | Raised by | Override |
| --- | --- | --- |
| `still_hiding` | `ask_question` | `timer` hiding end, or `ask_question` override |
| `question_pending` | `ask_question`, `play_card` move | `set_answer`, `void_answer`, `timer` answer end |
| `questions_blocked` | `ask_question` | `set_blocking`, `clear_effect`, `ask_question` override |
| `question_banned` | `ask_question` | `lift_ban`, `ask_question` override |
| `question_used` (each option once per run) | `ask_question` | `ask_question` override; `void_answer` the earlier one (voided ones don't count) |
| `hider_moving` | `ask_question` | `cancel_move`, `set_bar`, `ask_question` override |
| `question_type_not_supported`, `no_map_data`, `option_not_configured`, `position_outside_map`, `invalid_distance`, `not_far_enough`, `invalid_params` | `ask_question` (`_question_params`) | `ask_question` override (sent without map data) and `set_answer` |
| `question_not_pending` | `answer_question`, `set_trivia`... | `reopen_question`, `set_answer` |
| `invalid_answer`, `photo_not_uploaded` (answers) | `answer_question` (`_check_answer`) | `set_answer` (free text) |
| `media_not_allowed`, `media_too_big`, `invalid_media_type` (uploads; R2 full sends them to Supabase, reduced videos squeezed: `docs/r2.md`) | Edge Function `media-upload-url` (`media_upload_grant`) | `set_answer` (answer without the photo), `waive_proof` (proof without it) |
| `no_pending_question`, `nothing_to_randomize` | `play_card` veto/randomize | `void_answer` (= veto), `ask_question` (= randomize) |
| `bar_already_chosen` | `choose_bar` | `set_bar` |
| `venue_not_allowed`, `venue_not_found`, `same_bar`, `too_far_to_move`, `move_over` | `choose_bar` | `set_bar` (any known venue, or a pin) |
| `venue_outside_play_area`, `too_many_venues`, `venue_outside_map_data`, `invalid_venue_name` | `add_venue` | `set_bar` with a pin (no area or count check) |
| `no_bar_yet`, `already_moving` | `play_card` move | `set_bar`, `cancel_move` |
| `not_seeking_yet`, `endgame` (a seeker inside the bar zone: `hider_bars.frozen`) | `play_card` move with a period | `timer` hiding end; `freeze` (set to not frozen), then play it |
| `hand_full` | `keep_cards` | `set_hand_limit`, `remove_card` |
| `deck_empty` | `_deal_deck` at start (lobby: fix the deck), empty pile in play | `reshuffle`, `draw_cards` |
| `draw_not_pending`, `invalid_keep`, `card_not_in_hand` | `keep_cards`, `play_card` | `give_card`, `remove_card`, `draw_cards` |
| `card_not_playable`, `card_not_configured`, `card_behaviour_not_supported`, `invalid_choice` | `play_card` | play it by hand, then `give_card`/`remove_card`, `add_penalty`, `timer` |
| `effect_not_active`, `effect_not_found`, `clear_not_requested` | `clear_effect`, `confirm_clear` | `clear_effect`, `reinstate_effect` |
| `proof_needed` | `clear_effect` | `waive_proof`, `clear_effect` |
| `count_needed`, `mine_not_triggered` | `clear_effect` | `clear_effect` (Fix something) |
| `count_already_set`, `count_not_needed`, `invalid_count` | `set_card_count` | `add_penalty` / `cancel_drink` for a wrong count; `clear_effect` |
| `plague_zone` | `ask_question` | `timer` effect end, `clear_effect`, `ask_question` override |
| `proof_not_pending` | `submit_drink_proof` | `waive_proof` / `cancel_drink` (already closed is fine) |
| `no_followup`, `followup_already_started`, `timer_still_running` | `start_followup` | `timer` effect end, then `start_followup`; `timer` followup |
| `cannot_veto`, `already_vetoed`, `curse_over`, `card_not_found` | `veto_curse` | `clear_effect` (= veto without the lock), `add_penalty`; `cancel_veto` |
| `trivia_*`, `invalid_trivia*` | trivia actions | `force_clear_trivia`, `clear_effect` |
| `effect_not_awaiting` | `check_curse` | `reinstate_effect`, `clear_effect` |
| `no_utility`, `wheel_not_configured` | `roll_dice`, `spin_wheel` | roll or spin by hand (the wheel link) |
| `invalid_shading`, `shading_too_detailed`, `question_not_answered` | `set_question_shading` | pick fewer areas; `set_answer` first |
| `hiders_only`, `seekers_only` | team checks | `move_player` |
| `host_only` | host actions | `set_host` |
| `teams_locked` | `set_team` during a round | `move_player`; between rounds `set_team` works |
| `not_seeking_yet` | `found_hider` during hiding | `timer` hiding end |
| `round_not_over` | `start_next_round` while a round runs | `redo_round` (or find them) |
| `round_not_found` | `adjust_score`, `redo_round` | none needed: nothing scored to change |
| `round_not_running` | in-round actions | none needed: there is no round to fix |
| `stale_state` | every game action | none needed: the phone resyncs and retries |
| `not_a_player` | every action | Rejoin with the saved code (existing) |
| `game_ended`, `game_not_found` | `join_game`, actions | none needed |

### Not game-blocking (no override)

These refuse bad input in the lobby or the shared library. Correcting the input is the fix, and nothing is running yet:

- Lobby: `config_locked`, `play_area_locked`, `venues_locked`, `already_started`, `players_without_team`, `needs_both_teams`, `play_area_required`, `hiding_period_required`, `invalid_config`, `invalid_deck`, `cannot_remove_host`, `player_not_found`.
- Play areas: `play_area_*`, `invalid_play_area*`.
- Card library: `invalid_card*`, `card_changed`, `category_*`, `invalid_category*`.
- Deck presets: `preset_*`, `invalid_preset_name`.
- Push: `invalid_push_subscription`.
- Plumbing: `not_signed_in`, `client_action_id_*`, `library_edits_append_only`, `invalid_city_pack`, `unsupported_city_pack_version`, `invalid_position`.

### Refusals of `host_override` itself

`invalid_reason`, `unknown_override`, `invalid_override`, `request_not_open`, `no_penalty`, `proof_not_found`, `timer_paused`, `timer_not_paused`, `timer_not_running`, `no_timer`, `veto_not_found`, `already_void`, `ban_not_found`, `effect_active`, `not_moving`, `same_team`, `already_host`, `override_not_found`, `already_undone`, `undo_conflict`, `undo_already_requested`, `already_confirmed`. Each is a "that's already the case" or "pick something else" answer. None of them blocks play.
