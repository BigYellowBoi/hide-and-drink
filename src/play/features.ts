import bbox from '@turf/bbox'
import booleanPointInPolygon from '@turf/boolean-point-in-polygon'
import difference from '@turf/difference'
import { featureCollection, lineString, point } from '@turf/helpers'
import pointToLineDistance from '@turf/point-to-line-distance'
import union from '@turf/union'
import voronoi from '@turf/voronoi'
import type { BBox, Feature, Geometry, Point, Position } from 'geojson'
import { destination, distanceM, type LngLat } from '../map/geo'
import type { AreaCollection } from '../map/playArea'
import { projector, type Area } from './geo'

/**
 * Geometry against city pack features, for the questions that use them (matching,
 * tentacles, bonus count rules). Distances in metres.
 */

export type PackFeature = Feature<Geometry, { name?: string; [k: string]: unknown }>

/** Features by layer id (city pack). */
export type LayerLookup = (layer: string) => readonly PackFeature[]

export function layerLookup(features: readonly PackFeature[]): LayerLookup {
  const byLayer = new Map<string, PackFeature[]>()
  for (const f of features) {
    const layer = String(f.properties?.layer ?? '')
    let list = byLayer.get(layer)
    if (!list) byLayer.set(layer, (list = []))
    list.push(f)
  }
  return (layer) => byLayer.get(layer) ?? []
}

export const featureId = (f: PackFeature) => String(f.id ?? f.properties?.feature_id ?? '')

const M = { units: 'meters' as const }

function linesOf(g: Geometry): Position[][] {
  switch (g.type) {
    case 'LineString':
      return [g.coordinates]
    case 'MultiLineString':
    case 'Polygon':
      return g.coordinates
    case 'MultiPolygon':
      return g.coordinates.flat()
    default:
      return []
  }
}

const isArea = (g: Geometry) => g.type === 'Polygon' || g.type === 'MultiPolygon'

/** Shortest distance from a point to a feature (0 inside an area). */
export function distanceTo(p: LngLat, g: Geometry): number {
  if (g.type === 'Point') return distanceM(p, g.coordinates as LngLat)
  if (g.type === 'MultiPoint') return Math.min(...g.coordinates.map((c) => distanceM(p, c as LngLat)))
  if (isArea(g) && booleanPointInPolygon(p, g as Area['geometry'])) return 0
  let best = Infinity
  for (const line of linesOf(g)) {
    if (line.length >= 2) best = Math.min(best, pointToLineDistance(p, lineString(line), M))
  }
  return best
}

/** The point of a feature nearest to p (p itself inside an area). */
export function closestPoint(p: LngLat, g: Geometry): LngLat {
  if (g.type === 'Point') return g.coordinates as LngLat
  if (g.type === 'MultiPoint') {
    let best = g.coordinates[0] as LngLat
    for (const c of g.coordinates) if (distanceM(p, c as LngLat) < distanceM(p, best)) best = c as LngLat
    return best
  }
  if (isArea(g) && booleanPointInPolygon(p, g as Area['geometry'])) return p
  const proj = projector(p)
  let best: [number, number] | null = null
  let bestD = Infinity
  for (const line of linesOf(g)) {
    for (let i = 0; i + 1 < line.length; i++) {
      const [ax, ay] = proj.toXY(line[i])
      const [bx, by] = proj.toXY(line[i + 1])
      const dx = bx - ax
      const dy = by - ay
      const len2 = dx * dx + dy * dy
      const t = len2 ? Math.max(0, Math.min(1, -(ax * dx + ay * dy) / len2)) : 0
      const c: [number, number] = [ax + t * dx, ay + t * dy]
      const d = Math.hypot(c[0], c[1])
      if (d < bestD) [best, bestD] = [c, d]
    }
  }
  return best ? proj.toLngLat(best) : p
}

/** Features sorted by distance from p (nearest first), with the distance. */
export function byDistance(p: LngLat, features: readonly PackFeature[]): { feature: PackFeature; distanceM: number }[] {
  return features
    .filter((f) => f.geometry)
    .map((f) => ({ feature: f, distanceM: distanceTo(p, f.geometry) }))
    .sort((a, b) => a.distanceM - b.distanceM)
}

const bboxes = new WeakMap<Geometry, BBox>()
const bboxOf = (g: Geometry): BBox => {
  let b = bboxes.get(g)
  if (!b) bboxes.set(g, (b = bbox(g) as BBox))
  return b
}

/** A lower bound on the distance from p to anything inside box b (0 inside). */
export function boxDistanceM(p: LngLat, b: BBox): number {
  const dx = Math.max(b[0] - p[0], 0, p[0] - b[2])
  const dy = Math.max(b[1] - p[1], 0, p[1] - b[3])
  const lat = Math.max(Math.abs(b[1]), Math.abs(b[3]), Math.abs(p[1])) // widest latitude: fewest metres per degree
  return Math.hypot(dx * 111_000 * Math.cos((Math.min(lat, 89) * Math.PI) / 180), dy * 110_500)
}

export function nearest(p: LngLat, features: readonly PackFeature[]): { feature: PackFeature; distanceM: number } | null {
  let best: { feature: PackFeature; distanceM: number } | null = null
  for (const f of features) {
    if (!f.geometry) continue
    if (best && f.geometry.type !== 'Point' && boxDistanceM(p, bboxOf(f.geometry)) > best.distanceM) continue
    const d = distanceTo(p, f.geometry)
    if (!best || d < best.distanceM) best = { feature: f, distanceM: d }
  }
  return best
}

/** The centre plus n points on the edge of a circle (for "does the answer hold everywhere here?"). */
export function samplePoints(center: LngLat, radiusM: number, n = 12): LngLat[] {
  const out: LngLat[] = [center]
  if (radiusM > 0) for (let i = 0; i < n; i++) out.push(destination(center, radiusM, (360 * i) / n))
  return out
}

/** Bonus count rule: a venue with at least at_least others of the layer within within_m. */
export interface CountRule {
  layer: string
  within_m: number
  at_least: number
}

export function qualifies(rule: CountRule, venue: PackFeature, all: readonly PackFeature[]): boolean {
  if (venue.geometry?.type !== 'Point') return false
  const at = venue.geometry.coordinates as LngLat
  let n = 0
  for (const v of all) {
    if (v === venue || v.geometry?.type !== 'Point') continue
    if (distanceM(at, v.geometry.coordinates as LngLat) <= rule.within_m && ++n >= rule.at_least) return true
  }
  return false
}

export function isCountRule(v: unknown): v is CountRule {
  if (typeof v !== 'object' || v === null) return false
  const r = v as Record<string, unknown>
  return typeof r.layer === 'string' && typeof r.within_m === 'number' && typeof r.at_least === 'number'
}

// ------------------------------------------------------------------ nearest-feature regions

/**
 * Lines are split up by points along them: every ~40 m far away, every ~6 m around the
 * feature asked about. 40 m alone put corner bars on the wrong street: a street 12 m away can
 * have its nearest sample 23 m away.
 */
const COARSE_STEP_M = 40
const FINE_STEP_M = 6

const boxesOverlap = (a: BBox, b: BBox) => a[0] <= b[2] && b[0] <= a[2] && a[1] <= b[3] && b[1] <= a[3]

/** Where to sample closely: ~100 m squares touching the rough region (long streets: not their whole box). */
class NearGrid {
  private readonly squares = new Set<string>()
  readonly box: BBox = [Infinity, Infinity, -Infinity, -Infinity]
  private static readonly SIZE = 0.001 // degrees, about 100 m

  add(b: BBox): void {
    const z = NearGrid.SIZE
    for (let x = Math.floor(b[0] / z) - 1; x <= Math.floor(b[2] / z) + 1; x++)
      for (let y = Math.floor(b[1] / z) - 1; y <= Math.floor(b[3] / z) + 1; y++) {
        this.squares.add(`${x},${y}`)
        this.box[0] = Math.min(this.box[0], x * z)
        this.box[1] = Math.min(this.box[1], y * z)
        this.box[2] = Math.max(this.box[2], (x + 1) * z)
        this.box[3] = Math.max(this.box[3], (y + 1) * z)
      }
  }

  has(c: Position): boolean {
    return this.squares.has(`${Math.floor(c[0] / NearGrid.SIZE)},${Math.floor(c[1] / NearGrid.SIZE)}`)
  }
}

/** Points standing in for a feature when splitting space by nearest feature, closer together near `fine`. */
function samplesOf(f: PackFeature, fine: NearGrid | null): Position[] {
  const g = f.geometry
  if (!g) return []
  if (g.type === 'Point') return [g.coordinates]
  if (g.type === 'MultiPoint') return g.coordinates
  const near = fine !== null && boxesOverlap(bboxOf(g), fine.box)
  const out: Position[] = []
  for (const line of linesOf(g)) {
    for (let i = 0; i < line.length; i++) {
      out.push(line[i])
      if (i === line.length - 1) break
      const [a, b] = [line[i], line[i + 1]]
      const seg: BBox = [Math.min(a[0], b[0]), Math.min(a[1], b[1]), Math.max(a[0], b[0]), Math.max(a[1], b[1])]
      const close = near && boxesOverlap(seg, fine.box)
      const len = distanceM(a as LngLat, b as LngLat)
      // Coarse pieces, each split further where it runs through the close squares.
      const pieces = Math.floor(len / COARSE_STEP_M) + 1
      const splits = close ? Math.ceil(len / pieces / FINE_STEP_M) : 1
      for (let k = 1; k < pieces * splits; k++) {
        const t = k / (pieces * splits)
        const c: Position = [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t]
        if (k % splits === 0 || (close && fine.has(c))) out.push(c)
      }
    }
  }
  return out
}

export const expandBox = (b: BBox, m: number): BBox => {
  const dLat = m / 111_320
  const dLon = m / (111_320 * Math.cos((((b[1] + b[3]) / 2) * Math.PI) / 180))
  return [b[0] - dLon, b[1] - dLat, b[2] + dLon, b[3] + dLat]
}

/** Bounds for splitting space: the play area plus a margin. */
export const shadingBounds = (playArea: AreaCollection): BBox => expandBox(bbox(playArea) as BBox, 3000)

function unionAll(areas: Area[]): Area | null {
  if (areas.length === 0) return null
  if (areas.length === 1) return areas[0]
  return union(featureCollection(areas)) as Area | null
}

/** Who gets a point two features share (a crossing): as close to one as to the other. */
type Shared = 'mine' | 'others'

/**
 * Voronoi cells of the feature's sample points, unioned. Computed on a local metre grid
 * (nearest-by-degrees is wrong away from the equator, and small numbers keep the Voronoi
 * maths stable).
 */
function cellsWithin(features: readonly PackFeature[], id: string, bounds: BBox, fine: NearGrid | null, shared: Shared): Area[] | null {
  const [w, s, e, n] = bounds
  const lon0 = (w + e) / 2
  const lat0 = (s + n) / 2
  const ky = 111_320
  const kx = ky * Math.cos((lat0 * Math.PI) / 180)
  const fwd = (c: Position): Position => [Math.round((c[0] - lon0) * kx * 10) / 10, Math.round((c[1] - lat0) * ky * 10) / 10]
  const back = (c: Position): Position => [c[0] / kx + lon0, c[1] / ky + lat0]

  const seen = new Map<string, Feature<Point, { mine: boolean }>>()
  for (const f of features) {
    const mine = featureId(f) === id
    for (const c of samplesOf(f, fine)) {
      if (c[0] < w || c[0] > e || c[1] < s || c[1] > n) continue
      const xy = fwd(c)
      const key = `${xy[0]},${xy[1]}`
      const old = seen.get(key)
      if (!old) seen.set(key, point(xy, { mine }))
      else if (old.properties.mine !== mine) old.properties.mine = shared === 'mine'
    }
  }
  const pts = [...seen.values()]
  if (!pts.some((p) => p.properties.mine)) return null
  const [x0, y0] = fwd([w, s])
  const [x1, y1] = fwd([e, n])
  const cells = voronoi(featureCollection(pts), { bbox: [x0, y0, x1, y1] })
  const own: Area[] = []
  cells.features.forEach((cell, i) => {
    if (!cell || !pts[i]?.properties.mine) return
    own.push({ type: 'Feature', properties: {}, geometry: { type: 'Polygon', coordinates: cell.geometry.coordinates.map((r) => r.map(back)) } })
  })
  return own
}

const LOCAL_WINDOW_M = 1500

/**
 * Everywhere closer to feature `id` than to any other feature of the list (for lines and
 * areas, by points sampled along them), clipped to bounds. Computed first in a window around
 * the feature, which is fast for dense layers like streets; if the result reaches the window's
 * edge it may extend further, so it is recomputed over the full bounds. Lines are then done
 * again with close samples around that rough region. `shared` decides crossings, so a region
 * that is kept errs on the large side and one that is ruled out on the small side.
 */
export function nearestRegion(features: readonly PackFeature[], id: string, bounds: BBox, shared: Shared = 'mine'): Area | null {
  const mine = features.filter((f) => featureId(f) === id && f.geometry)
  if (mine.length === 0) return null
  const win = expandBox(bbox(featureCollection(mine)) as BBox, LOCAL_WINDOW_M)
  const local: BBox = [Math.max(win[0], bounds[0]), Math.max(win[1], bounds[1]), Math.min(win[2], bounds[2]), Math.min(win[3], bounds[3])]
  if (local[0] >= local[2] || local[1] >= local[3]) return null
  let used: BBox = local
  let cells = cellsWithin(features, id, local, null, shared)
  if (!cells || reaches(cells, local, bounds)) {
    used = bounds
    cells = cellsWithin(features, id, bounds, null, shared)
  }
  if (!cells) return null
  if (mine.some((f) => linesOf(f.geometry).length > 0)) {
    const near = new NearGrid()
    for (const c of cells) near.add(bbox(c) as BBox)
    cells = cellsWithin(features, id, used, near, shared) ?? cells
  }
  return unionAll(cells)
}

/** Whether cells touch an edge of their window that isn't also the edge of the bounds. */
function reaches(cells: Area[], window: BBox, bounds: BBox): boolean {
  const rb = bbox(featureCollection(cells)) as BBox
  const eps = 1e-6
  return (
    (rb[0] <= window[0] + eps && window[0] > bounds[0]) ||
    (rb[1] <= window[1] + eps && window[1] > bounds[1]) ||
    (rb[2] >= window[2] - eps && window[2] < bounds[2]) ||
    (rb[3] >= window[3] - eps && window[3] < bounds[3])
  )
}

/**
 * Everywhere whose nearest area is `id`: the area itself plus the ground no area covers but
 * this one is nearest to (suburbs stop at the river bank, so a floating bar is in none).
 */
export function nearestAreaRegion(features: readonly PackFeature[], id: string, bounds: BBox): Area | null {
  const mine = features.find((f) => featureId(f) === id)
  if (!mine?.geometry || !isArea(mine.geometry)) return null
  const own = mine as Area
  const cell = nearestRegion(features, id, bounds)
  if (!cell) return own
  const box = bbox(cell) as BBox
  const others = features.filter((f) => f !== mine && f.geometry && isArea(f.geometry) && boxesOverlap(bboxOf(f.geometry), box)) as Area[]
  const gap = others.length ? (difference(featureCollection([cell, ...others])) as Area | null) : cell
  return gap ? unionAll([own, gap]) : own
}

export { unionAll }
