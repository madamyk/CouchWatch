// Take over from the original test worker without caching any dashboard data.
self.addEventListener('install', event => event.waitUntil(self.skipWaiting()));
self.addEventListener('activate', event => event.waitUntil(self.clients.claim()));
self.addEventListener('push', event => {
  event.waitUntil(self.registration.showNotification('CouchWatch', {
    body: event.data?.text() || 'New activity detected. Open CouchWatch to check in.'
  }));
});
self.addEventListener('notificationclick', event => {
  event.notification.close();
  event.waitUntil(self.clients.matchAll({type:'window', includeUncontrolled:true}).then(windows => {
    const dashboard = windows.find(client => new URL(client.url).pathname === '/');
    return dashboard ? dashboard.focus() : self.clients.openWindow('/');
  }));
});
