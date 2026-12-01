import { createContext } from 'react'

/**
 * The round's one pinned strip of banners (freeze, moving, blocked, locked, host requests).
 * Each banner used to be sticky on its own at the same top, so two at once sat on top of each
 * other; now `Round` renders one sticky `.banner-stack` and banners portal into it with `Pinned`.
 */
export const BannerSlot = createContext<HTMLElement | null>(null)
