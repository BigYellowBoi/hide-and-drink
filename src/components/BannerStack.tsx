import { useContext, type ReactNode } from 'react'
import { createPortal } from 'react-dom'
import { BannerSlot } from './bannerSlot'

/** Renders its children in the round's banner stack (`BannerSlot`), or in place when there is none. */
export function Pinned({ children }: { children: ReactNode }) {
  const slot = useContext(BannerSlot)
  return slot ? createPortal(children, slot) : <>{children}</>
}
