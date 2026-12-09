/* Push alerts in the service worker (imported by the generated sw.js, see vite.config.ts).
 * The payload is { title, body, tag, game_id } from supabase/functions/send-push.
 * Every push shows a notification: iPhones (and Chrome) cancel the subscription after pushes
 * that show nothing. While the app is open and on screen it already shows everything live, so
 * then the notification is silent and closed again straight away. */

self.addEventListener('push', (event) => {
  let data = {}
  try {
    data = event.data ? event.data.json() : {}
  } catch {
    data = { title: 'Hide + Drink', body: event.data ? event.data.text() : '' }
  }
  const base = self.registration.scope
  event.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((windows) => {
      const onScreen = windows.some((w) => w.visibilityState === 'visible' && w.focused)
      const shown = self.registration.showNotification(data.title || 'Hide + Drink', {
        body: data.body || '',
        // On screen: quiet, and closed again at once (the app already shows it live).
        tag: onScreen ? 'hd-quiet' : data.tag,
        renotify: !onScreen && !!data.tag,
        silent: onScreen,
        icon: base + 'pwa-192.png',
        badge: base + 'mark.svg',
        vibrate: onScreen ? undefined : [200, 100, 200],
        data: { url: base },
      })
      if (!onScreen) return shown
      return shown
        .then(() => self.registration.getNotifications({ tag: 'hd-quiet' }))
        .then((list) => list.forEach((n) => n.close()))
    }),
  )
})

self.addEventListener('notificationclick', (event) => {
  event.notification.close()
  const url = (event.notification.data && event.notification.data.url) || self.registration.scope
  event.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((windows) => {
      const open = windows.find((w) => w.url.startsWith(self.registration.scope))
      return open ? open.focus() : self.clients.openWindow(url)
    }),
  )
})
