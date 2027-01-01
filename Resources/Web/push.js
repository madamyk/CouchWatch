// Take over from the original test worker without caching any dashboard data.
self.addEventListener('install', event => event.waitUntil(self.skipWaiting()));
self.addEventListener('activate', event => event.waitUntil(self.clients.claim()));
// Keep the plain text payload readable by older installed workers.
const dogTag = 'couchwatch-dog';
let pendingDog = Promise.resolve();
async function showDog(body) {
  const id = crypto.randomUUID();
  await self.registration.showNotification('CouchWatch', {
    body, tag: dogTag, renotify: false, data: {dogAlert: id}
  });
  // Some iOS versions stack notifications despite a shared tag. Only
  // remove our own previous alerts once the new one is visible.
  try {
    const visible = await self.registration.getNotifications();
    if (!visible.some(item => item.data?.dogAlert === id)) return;
    for (const item of visible) {
      if (item.data?.dogAlert && item.data.dogAlert !== id) item.close();
    }
  } catch { /* Notification management is optional. */ }
}
self.addEventListener('push', event => {
  const body = event.data?.text();
  if (!body || body.startsWith('Test notification received.') || body.startsWith('Mac battery low (')) {
    event.waitUntil(self.registration.showNotification('CouchWatch', {
      body: body || 'New activity detected. Open CouchWatch to check in.'
    }));
    return;
  }
  const task = pendingDog.then(() => showDog(body));
  pendingDog = task.catch(() => {});
  event.waitUntil(task);
});
self.addEventListener('notificationclick', event => {
  event.notification.close();
  event.waitUntil(self.clients.matchAll({type:'window', includeUncontrolled:true}).then(windows => {
    const dashboard = windows.find(client => new URL(client.url).pathname === '/');
    return dashboard ? dashboard.focus() : self.clients.openWindow('/');
  }));
});
