/** A length of time in words, exact: "10 min", "1 min 30 s", "45 s" (cards can last any time). */
export function minutesText(seconds: number): string {
  const total = Math.max(0, Math.round(seconds))
  const min = Math.floor(total / 60)
  const sec = total % 60
  if (!min) return `${sec} s`
  return sec ? `${min} min ${sec} s` : `${min} min`
}
