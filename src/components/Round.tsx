import { Suspense, useMemo, useState } from 'react'
import { Pinned } from './BannerStack'
import { BannerSlot } from './bannerSlot'
import type { FeatureCollection } from 'geojson'
import type { LobbyState, StartedRound } from '../lobby/state'
import { deriveHiding, formatClock, grownZone, hidingPeriodAt, hidingZone, positionAge, roundClock, type HidingZoneConfig } from '../hiding/state'
import type { GeoError } from '../hiding/useGeolocation'
import { isDevMode } from '../hiding/devPosition'
import { usePosition } from '../hiding/usePosition'
import { sendTrack, usePositionReporter } from '../hiding/usePositionReporter'
import { useServerNow } from '../hiding/useServerNow'
import { useWakeLock } from '../hiding/useWakeLock'
import { readLocal, writeLocal } from '../lib/storage'
import { distanceM, formatDistance } from '../map/geo'
import { questionTool } from '../play/overlays'
import { moveConstraint, shade, type HiderZone } from '../play/shading'
import { moveRunning } from '../hiding/move'
import { MoveBanner } from './MoveBanner'
import { deriveOverrides, openRequests, type OverrideRequest } from '../overrides/state'
import { optionOf } from '../overrides/catalogue'
import { describeError } from '../lobby/messages'
import { FixSomething } from './FixSomething'
import { FoundButton } from './FoundButton'
import { deriveRounds } from '../rounds/state'
import { derivePlay, questionLabel, shadable, shownEnd, type PlayState } from '../play/state'
import { useQuestionTypes } from '../play/useQuestionTypes'
import { shadingBounds, type LayerLookup } from '../play/features'
import { useCityLayers } from '../play/useCityLayers'
import { useSettleTimers } from '../play/useSettleTimers'
import { useTimelineUnseen } from '../play/useTimelineUnseen'
import {
  banKey,
  bannedSet,
  cardOf,
  deriveCards,
  evidenceFor,
  setupFor,
  liveEffects,
  lockedUntil,
  powerupAction,
  questionsBlockedBy,
  triviaWaiting,
  vetoable,
  zoneMultiplier,
  activePlagueSpots,
  drinkPerQuestion,
  type CardsState,
} from '../cards/state'
import { DrinkProofs, LockBanner } from './CardExtras'
import type { GameSync } from '../sync/engine'
import type { Presence } from '../sync/presence'
import type { GameEvent, SeekerPosition } from '../sync/types'
import { AnswerSheet } from './AnswerSheet'
import { AskPanel } from './AskPanel'
import { BarPicker } from './BarPicker'
import { HiderCountContext } from './hiderCount'
import { PrivateLabel } from './PrivateLabel'
import { DeadlineRing } from './DeadlineRing'
import { timerTone } from '../lib/timers'
import { useTimerAlert } from '../lib/useTimerAlert'
import {
  BlockedBanner,
  ConfirmClear,
  CurseCheckPrompt,
  EffectStrip,
  EffectsPanel,
  OtherBlockedBanners,
  SetupProofs,
  CountPrompts,
  TriviaPrompt,
} from './EffectsPanel'
import { ProofToast } from './ProofToast'
import { DrinkNotice } from './DrinkNotice'
import { SeekerNotices, TeamNotices } from './Notices'
import { HandPanel } from './HandPanel'
import type { MapDot } from './GameMap'
import { LazyGameMap } from './lazyMap'
import { Timeline } from './Timeline'
import { PushToggle } from './PushToggle'
import type { SyncTransport } from '../sync/transport'
import { MapsLink } from './MapsLink'
import { minutesText } from '../lib/duration'
import { ManualShadeSheet } from './ManualShadeSheet'
import { PresenceDot } from './PresenceDot'

type Tab = 'map' | 'ask' | 'hand' | 'effects' | 'log'
const TABS = {
  hiders: [
    ['map', 'Map'],
    ['hand', 'Hand'],
    ['log', 'Timeline'],
  ],
  seekers: [
    ['map', 'Map'],
    ['ask', 'Ask'],
    ['effects', 'Effects'],
    ['log', 'Timeline'],
  ],
} as const

const EMPTY: FeatureCollection = { type: 'FeatureCollection', features: [] }
const AWAKE_KEY = 'hd.keepAwake'

interface Props {
  sync: GameSync
  lobby: LobbyState
  userId: string | null
  canAct: boolean
  events: readonly GameEvent[]
  positions: readonly SeekerPosition[]
  presence: (userId: string) => Presence
  /** For the alerts toggle in the timeline tab. */
  transport?: SyncTransport
  /** The Fix something sheet (its button sits by Leave game): open (true), or carrying out a seeker host's request. */
  fix: FixState
  setFix: (f: FixState) => void
}

export type FixState = false | true | OverrideRequest

/** What every view of the round shares: question state, shading, the tool to draw. */
interface Shared {
  play: PlayState
  cards: CardsState
  /** Every seeker but this phone, with name tags (both teams see them). */
  seekerDots: MapDot[]
  goMap: () => void
  goHand: () => void
  goEffects: () => void
  /** The host (Fix something requests). */
  isHost: boolean
  /** The open question's tool (radar circle, thermometer line). */
  tool: FeatureCollection | undefined
  tab: Tab
  now: number
  nameOf: (userId: string | null) => string
  layer: LayerLookup | null
  /** Dev/playtest mode: positions come from long-pressing the map, not GPS. */
  dev: boolean
  userId: string | null
}

/**
 * A running round. Bottom tabs, map first. Anything that needs action (the hider's answer
 * sheet, a freeze) sits on top until handled.
 */
export function Round({ sync, lobby, userId, canAct, events, positions, presence, transport, fix, setFix }: Props) {
  const started = lobby.started
  const now = useServerNow(sync)
  const play = useMemo(() => derivePlay(events), [events])
  const cards = useMemo(() => deriveCards(events), [events])
  // Prosperous Home grows the bar circle and the freeze radius (the server's freeze does the same).
  const growth = zoneMultiplier(cards)
  const zone = useMemo(() => grownZone(hidingZone(lobby.config), growth), [lobby.config, growth])
  // This round only: earlier rounds' entries belong to other teams' views and would show
  // times against this round's clock (the replay shows every round).
  const roundFrom = useMemo(() => events.reduce((n, e) => (e.type === 'game_started' ? e.seq : n), 0), [events])
  const log = useMemo(
    () => [...play.log, ...cards.log].filter((l) => l.seq >= roundFrom).sort((a, b) => a.seq - b.seq),
    [play.log, cards.log, roundFrom],
  )
  const overrides = useMemo(() => deriveOverrides(events), [events])
  const [voteErr, setVoteErr] = useState<{ id: string; msg: string } | null>(null)
  const team = lobby.players.find((p) => p.userId === userId)?.team ?? null
  const tabs = team ? TABS[team] : TABS.seekers
  const [wantedTab, setTab] = useState<Tab>('map')
  // Moved to the other team mid-game: its tabs may not include the one that was open.
  const tab = tabs.some(([id]) => id === wantedTab) ? wantedTab : 'map'
  /** The pinned banner stack's element; banners portal into it (BannerStack). */
  const [bannerSlot, setBannerSlot] = useState<HTMLDivElement | null>(null)
  const logUnseen = useTimelineUnseen(sync.gameId, log, userId, tab === 'log')
  /** A past question shown on the map from the timeline (its tool, candidates and distances). */
  const [shownId, setShownId] = useState<string | null>(null)
  /** The answered question the seekers are shading by hand. */
  const [shadeId, setShadeId] = useState<string | null>(null)
  const questionTypes = useQuestionTypes(lobby.city)
  useSettleTimers(sync, play, canAct, now)

  const playArea = started?.playArea ?? null
  const answered = useMemo(() => shadable(play), [play])
  const layer = useCityLayers(lobby.city, lobby.venues)
  const ctx = useMemo(
    () => (layer && playArea ? { layer, bounds: shadingBounds(playArea), barRadiusM: zone.barRadiusM } : undefined),
    [layer, playArea, zone.barRadiusM],
  )
  // Seekers only: the hiders never see what the seekers have narrowed down.
  // After a Move the hider is near the old bar: the map starts again from that circle.
  const moveKeep = useMemo(() => moveConstraint(play.move, zone.barRadiusM), [play.move, zone.barRadiusM])
  const shading = useMemo(
    () => (playArea && team === 'seekers' ? shade(playArea, answered, ctx, moveKeep ? [moveKeep] : []) : null),
    [playArea, answered, ctx, team, moveKeep],
  )
  // While a question is open, or one picked from the timeline: otherwise the white outline of
  // what's left says it all.
  const shownQ = play.pending ?? play.questions.find((q) => q.id === shownId) ?? null
  const tool = useMemo(() => (shownQ ? questionTool(shownQ, layer) : undefined), [shownQ, layer])
  const shadeQ = play.questions.find((q) => q.id === shadeId) ?? null

  const remaining = useMemo<FeatureCollection | undefined>(
    () =>
      shading?.remaining && shading.ruledOut.features.length
        ? { type: 'FeatureCollection', features: [shading.remaining] }
        : undefined,
    [shading],
  )
  const round = started?.round
  // Ages on the tags only need to move every few seconds, not on every clock tick.
  const ageTick = Math.floor(now / 5000) * 5000
  const seekerDots = useMemo<MapDot[]>(() => {
    const seekers = new Map(lobby.players.filter((p) => p.team === 'seekers').map((p) => [p.userId, p.name]))
    return positions
      .filter((p) => p.userId !== userId && p.round === round && seekers.has(p.userId))
      .map((p) => {
        const age = positionAge(p.at, ageTick, zone.locationIntervalS)
        const name = seekers.get(p.userId) ?? 'Seeker'
        return { id: p.userId, lng: p.lng, lat: p.lat, team: 'seekers' as const, name: age ? `${name} · ${age}` : name, stale: !!age }
      })
  }, [positions, userId, round, lobby.players, ageTick, zone.locationIntervalS])

  if (!started) return null
  const hiderCount = lobby.players.filter((p) => p.team === 'hiders').length
  const clock = roundClock(started.startedAt, hidingPeriodAt(started, now), now, started.pauses)
  const nameOf = (id: string | null) => lobby.players.find((p) => p.userId === id)?.name ?? 'a seeker'
  const shared: Shared = {
    play,
    cards,
    seekerDots,
    goMap: () => setTab('map'),
    goHand: () => setTab('hand'),
    goEffects: () => setTab('effects'),
    isHost: !!userId && userId === lobby.hostId,
    tool,
    tab,
    now,
    nameOf,
    layer,
    dev: isDevMode(lobby.config),
    userId,
  }

  const requests = openRequests(overrides).filter((r) => r.kind !== 'undo')
  const undos = openRequests(overrides).filter((r) => r.kind === 'undo')
  const vote = (id: string, kind: 'confirm' | 'decline') => {
    setVoteErr(null)
    sync
      .action('host_override', { p_kind: kind, p_params: null, p_reason: null, p_request_id: id })
      .catch((e: unknown) => setVoteErr({ id, msg: describeError(e) }))
  }

  return (
    <HiderCountContext.Provider value={hiderCount}>
      <BannerSlot.Provider value={bannerSlot}>
      <div className="banner-stack" ref={setBannerSlot} />
      <Pinned>
      {team === 'hiders' &&
        requests.map((r) => (
          <div key={r.id} className="blocked-banner fix-request" role="status">
            <strong>The host asks: {optionOf(r.kind)?.label ?? r.kind}</strong>
            <p>“{r.reason}”. Only your team sees the details.</p>
            <button className="small" disabled={!canAct} onClick={() => setFix(r)}>
              Open
            </button>
          </div>
        ))}
      {team !== 'hiders' && shared.isHost &&
        requests.map((r) => (
          <div key={r.id} className="blocked-banner fix-request" role="status">
            <strong>Waiting for a hider: {optionOf(r.kind)?.label ?? r.kind}</strong>
            <p>A hider does this one. You'll see that it happened.</p>
          </div>
        ))}
      {undos.map((r) => {
        const mine = team !== null && r.confirmed[team]
        return (
          <div key={r.id} className="blocked-banner fix-request" role="status">
            <strong>{mine ? 'Waiting for the other team: ' : 'Undo? '}{r.summary ?? 'a host fix'}</strong>
            <p>
              {nameOf(r.by)} asks: “{r.reason}”. Both teams have to agree.
            </p>
            {voteErr?.id === r.id && <p className="bad">{voteErr.msg}</p>}
            {!mine && team && (
              <div className="row">
                <button className="small" disabled={!canAct} onClick={() => vote(r.id, 'confirm')}>
                  Agree
                </button>
                <button className="small secondary" disabled={!canAct} onClick={() => vote(r.id, 'decline')}>
                  No
                </button>
              </div>
            )}
          </div>
        )
      })}
      </Pinned>
      {team && <DrinkNotice gameId={sync.gameId} cards={cards} team={team} now={now} />}
      {team && <TeamNotices gameId={sync.gameId} events={events} cards={cards} team={team} userId={userId} now={now} />}
      {team === 'seekers' && <SeekerNotices sync={sync} play={play} cards={cards} now={now} canAct={canAct} />}
      <ProofToast cards={cards} team={team} now={now} nameOf={nameOf} />
      {fix && (
        <FixSomething
          sync={sync}
          lobby={lobby}
          play={play}
          cards={cards}
          overrides={overrides}
          userId={userId}
          team={team}
          canAct={canAct}
          layer={layer}
          request={fix === true ? null : fix}
          rounds={deriveRounds(events).rounds}
          onClose={() => setFix(false)}
        />
      )}
      {tab === 'map' && !play.pending && shownQ && (
        <div className="shown-chip" role="status">
          <span>
            Showing <strong>{questionLabel(shownQ)}</strong>
          </span>
          <button className="small secondary" onClick={() => setShownId(null)}>
            Hide
          </button>
        </div>
      )}

      {team === 'hiders' ? (
        <HiderView sync={sync} lobby={lobby} started={started} zone={zone} canAct={canAct} events={events} clock={clock} {...shared} />
      ) : team === 'seekers' ? (
        <SeekerView
          sync={sync}
          lobby={lobby}
          started={started}
          zone={zone}
          canAct={canAct}
          clock={clock}
          ruled={shading?.ruledOut ?? EMPTY}
          remaining={remaining}
          {...shared}
        />
      ) : (
        <section className="card">
          <p className="muted">You are not on a team this round.</p>
        </section>
      )}

      {tab === 'effects' && team && (
        <EffectsPanel sync={sync} cards={cards} team={team} canAct={canAct} now={now} config={lobby.config} nameOf={nameOf} />
      )}

      {tab === 'log' && (
        <>
          <Timeline
            questions={play.questions}
            log={log}
            cards={cards}
            now={now}
            lobby={lobby}
            types={questionTypes}
            team={team}
            round={started.round}
            canAct={canAct}
            shownId={shownQ?.id ?? null}
            nameOf={nameOf}
            onShow={(q) => {
              setShownId(q.id)
              setTab('map')
            }}
            onShade={(q) => setShadeId(q.id)}
          />
          {transport && (
            <section className="card">
              <PushToggle transport={transport} />
            </section>
          )}
          <section className="card">
            <p className="muted">
              Round {started.round} · {started.playAreaName ?? 'Play area'}
            </p>
            <ul className="started-teams">
              {(['hiders', 'seekers'] as const).map((t) => (
                <li key={t}>
                  <strong className={`team-label-${t}`}>{t === 'hiders' ? 'Hiders' : 'Seekers'}</strong>{' '}
                  {lobby.players
                    .filter((p) => p.team === t)
                    .map((p) => (
                      <span key={p.userId} className="started-player">
                        <PresenceDot online={presence(p.userId)} />
                        {p.name}
                      </span>
                    ))}
                </li>
              ))}
            </ul>
          </section>
        </>
      )}

      {shadeQ && team === 'seekers' && (
        <ManualShadeSheet
          sync={sync}
          question={shadeQ}
          city={lobby.city}
          playArea={playArea}
          ruled={shading?.ruledOut ?? EMPTY}
          layer={layer}
          canAct={canAct}
          onClose={() => setShadeId(null)}
        />
      )}

      <nav className="tabbar" aria-label="Game sections">
        {tabs.map(([id, label]) => (
          <button key={id} className={tab === id ? 'on' : ''} aria-current={tab === id} onClick={() => setTab(id)}>
            {label}
            {id === 'log' && ((team === 'hiders' && play.pending) || logUnseen) && (
              <span className="tab-dot" aria-label={team === 'hiders' && play.pending ? 'needs answer' : 'new in the timeline'} />
            )}
            {id === 'hand' && (cards.draws.length > 0 || triviaWaiting(cards, 'hiders').length > 0) && (
              <span className="tab-dot" aria-label="cards to act on" />
            )}
            {id === 'effects' &&
              (liveEffects(cards, now).length > 0 || cards.played.some((p) => vetoable(cards, p, now))) && (
                <span className="tab-dot" aria-label="curses in play" />
              )}
          </button>
        ))}
      </nav>
      </BannerSlot.Provider>
    </HiderCountContext.Provider>
  )
}

type Clock = ReturnType<typeof roundClock>

/**
 * Main clock for the top bar: hiding countdown, then time spent seeking (server time). On the
 * hider's phone only, bonusS is the time bonus held in hand, shown as "+X min".
 */
export function TopbarClock({ sync, started, bonusS = 0 }: { sync: GameSync; started: StartedRound; bonusS?: number }) {
  const now = useServerNow(sync)
  const clock = roundClock(started.startedAt, hidingPeriodAt(started, now), now, started.pauses)
  const hidingLeft = clock.phase === 'hiding' ? clock.ms : started.startedAt + hidingPeriodAt(started, now) * 1000 - now
  // Buzz a minute before seeking starts and when it does (every phone, both teams).
  useTimerAlert(`hiding:${started.round}`, hidingLeft)
  const tone = clock.phase === 'hiding' ? timerTone(clock.ms) : 'ok'
  // Flash "Seeking" for the first few seconds after the hiding period ends.
  const justStarted = clock.phase === 'seeking' && clock.ms < 5000
  return (
    <span className={`topbar-clock topbar-${tone}${justStarted ? ' topbar-flash' : ''}`} role="timer">
      <span className="topbar-label">{clock.phase === 'hiding' ? 'Hiding' : 'Seeking'}</span>
      <span className="topbar-time">
        {formatClock(clock.ms, { up: clock.phase === 'seeking' })}
        {bonusS > 0 && <span className="topbar-bonus"> +{minutesText(bonusS)}</span>}
      </span>
    </span>
  )
}

// ------------------------------------------------------------------ hider

interface HiderProps extends Shared {
  sync: GameSync
  lobby: LobbyState
  started: StartedRound
  zone: HidingZoneConfig
  canAct: boolean
  events: readonly GameEvent[]
  clock: Clock
}

function HiderView({
  sync,
  lobby,
  started,
  zone,
  canAct,
  events,
  clock,
  play,
  cards,
  seekerDots,
  goMap,
  goHand,
  tool,
  tab,
  now,
  nameOf,
  layer,
  dev,
  userId,
}: HiderProps) {
  // Hider GPS (or playtest point) never reaches the seekers: it sorts bars, suggests answers and
  // draws "you" on the map here, and goes to the server only for the end-of-game replay track.
  const { fix, error, place } = usePosition(dev, sync.gameId, userId)
  usePositionReporter(sync, fix, canAct, zone.locationIntervalS, true, sendTrack)
  const hiding = useMemo(() => deriveHiding(events, started.round), [events, started.round])
  const bar = hiding.bar
  const picking = !bar || hiding.moving
  const hiderNames = useMemo(
    () => new Map(lobby.players.filter((p) => p.team === 'hiders').map((p) => [p.userId, p.name])),
    [lobby.players],
  )
  // Veto / Randomize in hand: offered right on the answer sheet.
  const powerups = cards.hand.flatMap((c) => {
    const def = cardOf(cards, c.cardId)
    const a = powerupAction(def)
    return a === 'veto' || a === 'randomize' ? [{ instanceId: c.instanceId, name: def.name, action: a }] : []
  })
  const overlay = useMemo(
    () => ({
      zone: bar ? { lng: bar.lng, lat: bar.lat, radiusM: bar.radiusM, team: 'hiders' as const } : null,
      dots: [...seekerDots, ...(fix ? [{ id: 'me', lng: fix.lng, lat: fix.lat, team: 'hiders' as const, me: true }] : [])],
      tool,
    }),
    [bar, fix, seekerDots, tool],
  )
  const focus = useMemo(() => (bar ? { lng: bar.lng, lat: bar.lat } : null), [bar])
  // For suggested answers. Computed here, never sent anywhere.
  const answerZone: HiderZone = useMemo(
    () => ({
      bar: bar ? { point: [bar.lng, bar.lat], radiusM: bar.radiusM } : null,
      gps: fix ? { point: [fix.lng, fix.lat], accuracyM: fix.accuracyM ?? 0 } : null,
    }),
    [bar, fix],
  )

  const hiderBlocked = questionsBlockedBy(cards, now)
  const fromBar = fix && bar ? distanceM([fix.lng, fix.lat], [bar.lng, bar.lat]) : null
  return (
    <>
      <Pinned>
        {hiding.frozen && (
          <div className="freeze-banner" role="alert">
            <strong>Freeze</strong>
            <p>A seeker is within {formatDistance(zone.freezeRadiusM)} of your bar. Don't move until this clears.</p>
          </div>
        )}
        <MoveBanner move={play.move} team="hiders" now={now} />
        {hiding.moving && !moveRunning(play.move, now) && (
          <div className="blocked-banner" role="status">
            <strong>Moving</strong>
            <p>Pick your new bar on the Map tab. Seekers can't ask until you lock it in.</p>
          </div>
        )}
        <LockBanner cards={cards} team="hiders" now={now} />
        {/* What the curses block, where the hiders deal with cards (it used to sit in EffectsPanel). */}
        {(tab === 'hand' || tab === 'effects') && hiderBlocked.length > 0 && <BlockedBanner effects={hiderBlocked} team="hiders" />}
        {(tab === 'hand' || tab === 'effects') && <OtherBlockedBanners cards={cards} team="hiders" now={now} />}
      </Pinned>
      <DrinkProofs sync={sync} cards={cards} team="hiders" canAct={canAct} />
      {play.pending && (
        <AnswerSheet
          key={play.pending.id}
          powerups={powerups}
          rewardMultiplier={cards.nextRewardMultiplier}
          sync={sync}
          question={play.pending}
          askerName={nameOf(play.pending.askedBy)}
          city={lobby.city}
          playArea={started.playArea}
          zone={answerZone}
          seekers={seekerDots}
          canAct={canAct}
          now={now}
          layer={layer ?? undefined}
          venues={lobby.venues}
        />
      )}
      <SetupProofs sync={sync} cards={cards} canAct={canAct} />
      <CountPrompts sync={sync} cards={cards} canAct={canAct} now={now} />
      {cards.effects
        .filter((e) => e.status === 'clear_requested')
        .map((e) => (
          <ConfirmClear
            key={e.id}
            sync={sync}
            effect={e}
            canAct={canAct}
            proofPath={evidenceFor(cards, e.id)?.path ?? null}
            setupPath={setupFor(cards, e.id)?.path ?? null}
          />
        ))}
      {tab !== 'hand' && <TriviaPrompt effects={triviaWaiting(cards, 'hiders')} team="hiders" onOpen={goHand} />}
      {cards.draws.length > 0 && tab !== 'hand' && (
        <section className="card pick-prompt">
          <div>
            <PrivateLabel />
            <h2>
              Keep {cards.draws[0].pick} of {cards.draws[0].cards.length} card{cards.draws[0].cards.length === 1 ? '' : 's'}
            </h2>
          </div>
          <button className="small" onClick={goHand}>
            Pick
          </button>
        </section>
      )}
      {tab === 'hand' && (
        <>
          <HandPanel
            sync={sync}
            cards={cards}
            canAct={canAct}
            ctx={{
              city: lobby.city,
              pendingQuestion: !!play.pending,
              barChosen: !!bar,
              seeking: clock.phase === 'seeking',
              frozen: hiding.frozen,
              drinkProofs: lobby.config.photo_proof_for_drinks !== false,
              used: new Set(
                play.questions.filter((q) => q.round === started.round && q.closedBy !== 'void').map((q) => banKey(q.type, q.optionId)),
              ),
            }}
          />
          <EffectsPanel
            sync={sync}
            cards={cards}
            team="hiders"
            canAct={canAct}
            now={now}
            config={lobby.config}
            nameOf={nameOf}
          />
        </>
      )}
      {picking && tab !== 'map' && (
        <section className="card pick-prompt">
          <div>
            <PrivateLabel />
            <h2>{hiding.moving ? 'Pick your new bar' : 'Pick your bar'}</h2>
            <p className="muted small">
              {hiding.moving
                ? moveRunning(play.move, now)
                  ? `You are moving: ${formatClock(play.move.endsAt - now)} left.`
                  : 'You are moving.'
                : clock.phase === 'hiding'
                  ? `${formatClock(clock.ms)} left to hide`
                  : 'Hiding is over. Lock one in now.'}
            </p>
          </div>
          <button className="small" onClick={goMap}>
            Pick
          </button>
        </section>
      )}

      {tab === 'map' && picking && <GeoNote error={error} waiting={!fix} dev={dev} />}
      {tab === 'map' &&
        (picking || !bar ? (
          <BarPicker
            seekers={seekerDots}
            venues={lobby.venues}
            sync={sync}
            city={lobby.city}
            started={started}
            zone={zone}
            canAct={canAct}
            fix={fix}
            onLongPress={place}
            moving={hiding.moving}
            within={
              hiding.moving && moveRunning(play.move, now) && play.move.radiusM !== null
                ? { lng: play.move.from.lng, lat: play.move.from.lat, radiusM: play.move.radiusM }
                : null
            }
            current={hiding.moving ? (bar?.venueId ?? null) : null}
            userId={userId}
            hiderNames={hiderNames}
            late={clock.phase === 'seeking' && !hiding.moving}
            timeNote={
              hiding.moving
                ? moveRunning(play.move, now)
                  ? `Moving from ${play.move.from.name} · ${formatClock(play.move.endsAt - now)} left${bar && (bar.lng !== play.move.from.lng || bar.lat !== play.move.from.lat) ? ` · picked ${bar.name}` : ''}`
                  : `Moving from ${bar?.name ?? 'your bar'}`
                : `${formatClock(clock.ms)} left to hide`
            }
          />
        ) : (
          <>
            <section className="card">
              <PrivateLabel />
              <h2 className="bar-title">{bar.name}</h2>
              <p className="muted">
                Hide inside or within {formatDistance(bar.radiusM)} of it.
                {fromBar !== null && (
                  <>
                    {' '}
                    You are{' '}
                    <strong className={fromBar > bar.radiusM ? 'picker-late' : 'ok'}>{formatDistance(fromBar)}</strong>{' '}
                    from it.
                  </>
                )}
              </p>
              {!hiding.frozen && (
                <p className="ok small-note">Clear: no seeker within {formatDistance(zone.freezeRadiusM)}.</p>
              )}
              <MapsLink point={[bar.lng, bar.lat]} />
              <GeoNote error={error} waiting={!fix} dev={dev} />
            </section>
            <EffectStrip cards={cards} now={now} />
            <section className="card map-card">
              <Suspense fallback={<div className="game-map play-map" />}>
                <LazyGameMap
                  city={lobby.city}
                  playArea={started.playArea}
                  className="play-map"
                  overlay={overlay}
                  focus={focus}
                  onLongPress={place}
                  venues={lobby.venues}
                />
              </Suspense>
              <p className="muted small">
                {seekerDots.length ? 'Tap a seeker for their distance.' : 'No seeker positions yet.'}
              </p>
            </section>
          </>
        ))}
    </>
  )
}

// ------------------------------------------------------------------ seekers

interface SeekerProps extends Shared {
  sync: GameSync
  lobby: LobbyState
  started: StartedRound
  zone: HidingZoneConfig
  canAct: boolean
  clock: Clock
  ruled: FeatureCollection
  /** Outline of where the hider can still be, once anything is ruled out. */
  remaining: FeatureCollection | undefined
}

function SeekerView({
  sync,
  lobby,
  started,
  zone,
  canAct,
  clock,
  play,
  cards,
  ruled,
  remaining,
  seekerDots,
  tool,
  tab,
  goEffects,
  now,
  nameOf,
  layer,
  dev,
  userId,
}: SeekerProps) {
  // Mounted for the whole round, whatever the tab, so everyone keeps getting this phone's position
  // (in playtest mode, the point long-pressed on the map).
  const { fix, error, place } = usePosition(dev, sync.gameId, userId)
  const lastSent = usePositionReporter(sync, fix, canAct, zone.locationIntervalS, true)
  // Web apps get no GPS in the background, so sharing needs the app open with the screen on.
  const [keepAwake, setKeepAwake] = useState(() => readLocal(AWAKE_KEY) !== 'off')
  const wake = useWakeLock(keepAwake)
  // The bar the hiders left with Move (public): the new one is near it.
  const moveFrom = play.move?.from ?? null
  // Plagued World: where questions can't be asked, and how far this phone is from leaving.
  // Keyed on the spots, not the clock, so the map isn't redrawn every second.
  const plagueKey = activePlagueSpots(cards, now).map((x) => `${x.lng},${x.lat},${x.radiusM}`).join(';')
  const plague = useMemo(
    () => (plagueKey ? plagueKey.split(';').map((k) => k.split(',').map(Number)).map(([lng, lat, radiusM]) => ({ lng, lat, radiusM })) : []),
    [plagueKey],
  )
  // The card's own name: the library can rename it.
  const plagueName = [...new Set(activePlagueSpots(cards, now).map((x) => cards.effects.find((e) => e.id === x.effectId)?.card.name))].filter(Boolean).join(' and ')
  const plagueLeft = fix
    ? Math.max(0, ...plague.map((x) => x.radiusM - distanceM([fix.lng, fix.lat], [x.lng, x.lat])))
    : 0
  const happyHour = drinkPerQuestion(cards, now)
  const overlay = useMemo(
    () => ({
      dots: [
        ...seekerDots,
        ...(fix ? [{ id: 'me', lng: fix.lng, lat: fix.lat, team: 'seekers' as const, me: true }] : []),
        ...(moveFrom ? [{ id: 'move-from', lng: moveFrom.lng, lat: moveFrom.lat, team: 'hiders' as const, name: `Left: ${moveFrom.name}` }] : []),
      ],
      ruled,
      remaining,
      tool,
      plague,
    }),
    [seekerDots, fix, ruled, remaining, tool, moveFrom, plague],
  )
  const frozen = moveRunning(play.move, now)
  const pending = play.pending
  const blocked = questionsBlockedBy(cards, now)
  const banned = useMemo(() => bannedSet(cards), [cards])
  // Each question once per run (the server refuses question_used); host-voided ones don't count.
  const used = useMemo(
    () => new Set(play.questions.filter((q) => q.round === started.round && q.closedBy !== 'void').map((q) => banKey(q.type, q.optionId))),
    [play.questions, started.round],
  )
  const locked = lockedUntil(cards, now)

  return (
    <>
      <Pinned>
        {/* On the Effects tab itself there is nothing to open. */}
        {blocked.length > 0 && <BlockedBanner effects={blocked} team="seekers" onOpen={tab !== 'effects' ? goEffects : undefined} />}
        <OtherBlockedBanners cards={cards} team="seekers" now={now} onOpen={tab !== 'effects' ? goEffects : undefined} />
        <LockBanner cards={cards} team="seekers" now={now} />
        <MoveBanner move={play.move} team="seekers" now={now} />
        {cards.moving && !frozen && (
          <div className="blocked-banner" role="status">
            <strong>Hider is moving</strong>
            <p>Stay put: questions open once they lock in a new bar.</p>
          </div>
        )}
      </Pinned>
      <DrinkProofs sync={sync} cards={cards} team="seekers" canAct={canAct} />
      {pending && (
        <section className="card waiting">
          <div>
            <p className="eyebrow">Waiting for the hiders</p>
            <h2>{questionLabel(pending)}</h2>
            <p className="muted small">Asked by {nameOf(pending.askedBy)}</p>
            {now > pending.deadlineAt && !pending.penaltyCancelled && <p className="flag">Deadline missed: hiders take a shot.</p>}
            {pending.pausedLeftMs !== null && <p className="muted small">Deadline paused by the host.</p>}
          </div>
          <DeadlineRing endsAt={shownEnd(pending.deadlineAt, pending.pausedLeftMs, now)} totalS={pending.deadlineS} now={now} />
        </section>
      )}

      {tab !== 'effects' && <CurseCheckPrompt sync={sync} cards={cards} canAct={canAct} />}
      {tab !== 'effects' && <TriviaPrompt effects={triviaWaiting(cards, 'seekers')} team="seekers" onOpen={goEffects} />}
      {tab === 'map' && <EffectStrip cards={cards} now={now} />}
      {tab === 'map' && (
        <section className="card map-card">
          <Suspense fallback={<div className="game-map play-map" />}>
            <LazyGameMap
              city={lobby.city}
              playArea={started.playArea}
              className="play-map"
              overlay={overlay}
              onLongPress={place}
              // Bar dots are for the hider only; seekers work it out from the answers.
              hideVenues
            />
          </Suspense>
          <p className="muted small">
            {clock.phase === 'hiding' ? 'Questions open when the clock hits zero. ' : ''}
            Hatched: ruled out by answers. Suggestions, not rulings.
            {fix && lastSent ? ` Sharing your location every ${Math.round(zone.locationIntervalS)} s.` : ''}
          </p>
          <GeoNote error={error} seeker dev={dev} waiting={dev && !fix} />
          <label className="toggle awake-toggle">
            <input
              type="checkbox"
              checked={keepAwake}
              disabled={wake === 'unsupported'}
              onChange={(e) => {
                setKeepAwake(e.target.checked)
                writeLocal(AWAKE_KEY, e.target.checked ? 'on' : 'off')
              }}
            />
            <span>
              Keep screen on
              <span className="muted small">
                {' '}
                {wake === 'unsupported'
                  ? "This browser can't. Keep the app open and the screen unlocked to share your location."
                  : wake === 'failed'
                    ? "The phone refused (low power mode?). Your location stops when the screen locks."
                    : keepAwake
                      ? 'Your location only shares while the app is open, so one phone per group should keep this on (plug it into a power bank).'
                      : 'Your location stops sharing when the screen locks or you switch apps.'}
              </span>
            </span>
          </label>
        </section>
      )}

      {tab === 'map' && clock.phase === 'seeking' && <FoundButton sync={sync} canAct={canAct} />}

      {tab === 'ask' && happyHour.length > 0 && (
        <p className="flag" role="status">
          {happyHour[0].card.name}: every question you ask costs you a {String(happyHour[0].card.params.drink_per_question)}. The app asks
          for the photo when you send it.
        </p>
      )}
      {tab === 'ask' && plague.length > 0 && (
        <p className={plagueLeft > 0 ? 'flag' : 'ok small-note'} role="status">
          {plagueLeft > 0
            ? `${plagueName}: you're inside a no-question circle. Move ${Math.ceil(plagueLeft)} m further out (dashed yellow on the map).`
            : `${plagueName}: you are clear of the no-question circles (dashed yellow on the map).`}
        </p>
      )}
      {tab === 'ask' && (
        <AskPanel
          sync={sync}
          // Per round: a thermometer start marked in one round is no use in the next.
          gameId={`${sync.gameId}.${started.round}`}
          city={lobby.city}
          playArea={started.playArea}
          ruled={ruled}
          remaining={remaining}
          used={used}
          canAct={canAct}
          seekingAt={clock.phase === 'hiding' ? now + clock.ms : null}
          pending={!!pending}
          blocked={
            blocked.length
              ? `Questions are blocked until you complete ${blocked.map((e) => e.card.name).join(' and ')}.`
              : plagueLeft > 0
                ? `${plagueName}: move ${Math.ceil(plagueLeft)} m further from where you asked.`
              : frozen
                ? 'You are frozen while the hiders move. Questions open when the time is up.'
                : cards.moving
                  ? 'The hider is moving. Questions open once they lock in a new bar.'
                  : null
          }
          banned={banned}
          locked={!!locked}
          now={now}
          fix={fix}
          geoError={error}
          onLongPress={place}
          layer={layer}
        />
      )}
    </>
  )
}


function GeoNote({
  error,
  seeker = false,
  waiting = false,
  dev = false,
}: {
  error: GeoError | null
  seeker?: boolean
  waiting?: boolean
  dev?: boolean
}) {
  if (dev) {
    return (
      <p className={`${waiting ? 'dev-note' : 'muted'} small-note`}>
        {waiting
          ? 'Playtest mode: long-press the map to set your position.'
          : 'Playtest mode: long-press the map to move yourself.'}
      </p>
    )
  }
  if (!error) {
    return waiting ? <p className="muted small-note">Waiting for GPS: you'll appear on the map once it has a fix.</p> : null
  }
  const why = seeker
    ? " Nobody can see you and the hider's freeze alert can't use your position."
    : " You won't appear on the map and answer suggestions can't use your position."
  const text =
    error === 'denied'
      ? `Location is blocked. Allow it for this app in your browser settings.${why}`
      : error === 'unsupported'
        ? `This browser has no location.${why}`
        : `Can't get a GPS fix right now.${why}`
  return <p className="bad small-note">{text}</p>
}
