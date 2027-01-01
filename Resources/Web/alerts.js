'use strict';

function createAlerts({$, request, refresh, getStatus}) {
  const bell = $('bell'), enableAlerts = $('enableAlerts'), disableAlerts = $('disableAlerts'), sendTest = $('sendPushTest');
  const limit = $('limitDogAlerts');
  const muteShort = $('muteShort'), muteHour = $('muteHour'), muteSession = $('muteSession'), unmute = $('unmute');
  let pushKey, registration, subscription, pushBusy = false, pushState, pushResult;
  let pushCheck = 0, pushHealth, repairShown = false;
  let dismissed = false;
  try { dismissed = localStorage.getItem('couchwatch.alerts.dismissed') === '1'; } catch {}

  function alertPanel(open) {
    $('alerts').hidden = !open;
    bell.setAttribute('aria-expanded', String(open));
    if (!open) {
      dismissed = true;
      try { localStorage.setItem('couchwatch.alerts.dismissed', '1'); } catch {}
    }
  }
  function alertFeedback(message) {
    $('alertResult').textContent = message || '';
    $('alertResult').hidden = !message;
  }
  function pushKeyBytes(key) {
    const base64 = key.replace(/-/g, '+').replace(/_/g, '/');
    return Uint8Array.from(atob(base64.padEnd(Math.ceil(base64.length / 4) * 4, '=')), c => c.charCodeAt(0));
  }
  function pushSupported() {
    const installed = navigator.standalone || window.matchMedia?.('(display-mode: standalone)').matches;
    return installed && navigator.serviceWorker && window.PushManager && window.Notification;
  }
  function subscriptionHeaders(current) {
    const {endpoint, keys} = current.toJSON();
    return {'X-Push-Endpoint':endpoint, 'X-Push-Receiver':keys.p256dh, 'X-Push-Auth':keys.auth};
  }
  function renderAlerts() {
    const saved = !!getStatus()?.pushEnabled;
    const blocked = window.Notification?.permission === 'denied';
    const supported = pushSupported();
    const enabled = saved && supported && !blocked && pushHealth === 'verified';
    const repair = saved && supported && !blocked && pushHealth === 'missing';
    const failed = pushHealth === 'failed';
    const muted = enabled && !!getStatus().pushMuted;
    const mutedTitle = muted && getStatus().pushMutedUntil
      ? 'Muted until ' + new Date(getStatus().pushMutedUntil * 1000).toLocaleTimeString('en-GB', {hour:'2-digit', minute:'2-digit'})
      : 'Muted for this session';
    bell.className = muted ? 'muted' : enabled ? 'on' : '';
    bell.setAttribute('aria-label', muted ? 'Notifications · ' + mutedTitle : repair ? 'Reconnect notifications' : 'Notifications');
    $('alertTitle').textContent = muted ? mutedTitle : enabled ? 'Notifications on' :
      repair ? 'Notifications disconnected' : failed ? 'Couldn’t check notifications' :
      saved && supported && !blocked ? 'Checking notifications…' : 'Get notified';
    $('alertHelp').textContent = muted ? 'Monitoring and Activity continue. Missed alerts won’t be replayed.' :
      !supported ? 'Open CouchWatch from your Home Screen on iOS 16.4 or later. In Safari, use Share → Add to Home Screen.' :
      blocked ? 'Allow notifications in iPhone Settings → Notifications → CouchWatch.' :
      failed ? 'Check the Mac connection and try again.' :
      repair ? 'Reconnect to send alerts to this iPhone instead of the previous registration.' :
      enabled ? 'Choose sounds and area entries in Settings → Monitoring on your Mac.' :
      saved ? 'Verifying this iPhone with your Mac.' :
      'Get alerts for barking, whimpering and howling when detection is on. Choose areas on your Mac.';
    enableAlerts.textContent = failed ? 'Check again' : repair ? 'Reconnect notifications' : 'Enable notifications';
    enableAlerts.hidden = !supported || blocked || (saved && !repair && !failed);
    $('limitRow').hidden = !enabled;
    limit.disabled = pushBusy;
    if (!pushBusy) limit.checked = !!getStatus()?.limitDogAlerts;
    $('muteChoices').hidden = !enabled || muted;
    muteSession.hidden = !getStatus()?.pushSession;
    unmute.hidden = !muted;
    muteShort.disabled = muteHour.disabled = muteSession.disabled = unmute.disabled = pushBusy;
    sendTest.hidden = !enabled || muted;
    disableAlerts.hidden = !saved;
    enableAlerts.disabled = pushBusy || (!registration && !failed);
    disableAlerts.disabled = sendTest.disabled = pushBusy;
  }
  async function prepareAlerts() {
    const check = ++pushCheck, key = pushKey, saved = getStatus()?.pushEnabled;
    registration = null;
    pushHealth = 'checking';
    renderAlerts();
    if (!pushSupported() || window.Notification.permission === 'denied') return;
    try {
      await navigator.serviceWorker.register('/push.js');
      const active = await navigator.serviceWorker.ready;
      let existing = await active.pushManager.getSubscription();
      if (check !== pushCheck) return;
      if (existing?.options?.applicationServerKey) {
        const previous = new Uint8Array(existing.options.applicationServerKey);
        const current = pushKeyBytes(key);
        if (previous.length !== current.length || !current.every((b,i) => previous[i] === b)) {
          // A subscription bound to an old Mac key prevents subscribing on the next tap.
          await existing.unsubscribe();
          if (check !== pushCheck) return;
          existing = null;
        }
      }
      let verified = false;
      if (saved && existing && window.Notification.permission === 'granted') {
        try {
          await request('/push/check', {'X-Push-Key':key, ...subscriptionHeaders(existing)});
          verified = true;
        } catch (error) {
          if (error !== 409) throw error;
        }
      }
      if (check !== pushCheck) return;
      registration = active;
      subscription = existing;
      pushHealth = verified ? 'verified' : 'missing';
      if (saved && !verified && !repairShown) {
        repairShown = true;
        alertPanel(true);
      }
      if (verified) repairShown = false;
    } catch {
      if (check !== pushCheck) return;
      pushHealth = 'failed';
    }
    renderAlerts();
  }
  function updateAlerts(data) {
    bell.hidden = !data.pushKey;
    if (!data.pushKey) { $('alerts').hidden = true; return; }
    const state = [data.pushKey, data.pushEnabled, data.pushID, window.Notification?.permission].join('/');
    if (state !== pushState) {
      pushState = state;
      const initial = !pushKey;
      pushKey = data.pushKey;
      subscription = null;
      if (initial && !dismissed && !data.pushEnabled && window.Notification?.permission !== 'denied') alertPanel(true);
      prepareAlerts();
    } else {
      renderAlerts();
    }
    if (data.pushResult !== pushResult) {
      pushResult = data.pushResult;
      alertFeedback(pushResult);
    }
  }
  bell.onclick = () => {
    alertPanel($('alerts').hidden);
    if (!$('alerts').hidden && !pushBusy && pushHealth !== 'checking') prepareAlerts();
  };
  $('dismissAlerts').onclick = () => { alertPanel(false); bell.focus?.(); };

  async function changeAlerts(action, duration) {
    if (pushBusy || !getStatus()?.pushKey || pushKey !== getStatus().pushKey) return;
    const key = pushKey, headers = {'X-Push-Key': key};
    if (action === 'limit') headers['X-Push-Limit'] = limit.checked ? 'on' : 'off';
    if (action === 'mute') {
      headers['X-Push-Mute'] = duration;
      if (duration === 'session') headers['X-Push-Session'] = getStatus().pushSession;
    }
    pushBusy = true;
    renderAlerts();
    alertFeedback('');
    try {
      if (action === 'enable') {
        if (pushHealth === 'failed') return await prepareAlerts();
        if (!registration || pushHealth !== 'missing') return;
        if (getStatus().pushEnabled) headers['X-Push-Replace'] = getStatus().pushID;
        // Keep the permission request in the tap handler, before any network call.
        const current = await registration.pushManager.subscribe({userVisibleOnly:true, applicationServerKey:pushKeyBytes(key)});
        if (key !== getStatus()?.pushKey) throw new Error('Dashboard changed');
        subscription = current;
        Object.assign(headers, subscriptionHeaders(current));
      }
      const previous = subscription;
      await request('/push/' + action, headers);
      if (action === 'disable') {
        alertPanel(false);
        if (previous) await previous.unsubscribe().catch(() => {});
      }
      if (action === 'test') alertFeedback('Test scheduled. Lock your iPhone now.');
      if (action === 'enable' || action === 'disable') pushState = undefined;
      await refresh();
    } catch (error) {
      alertFeedback(error === 429 ? 'Wait 30 seconds between tests.' :
        error?.name === 'NotAllowedError' ? 'Notifications are off. You can change this in iPhone Settings.' :
        'Couldn’t update notifications. Check the Mac connection and try again.');
    } finally { pushBusy = false; renderAlerts(); }
  }
  enableAlerts.onclick = () => changeAlerts('enable');
  disableAlerts.onclick = () => changeAlerts('disable');
  sendTest.onclick = () => changeAlerts('test');
  limit.onchange = () => changeAlerts('limit');
  muteShort.onclick = () => changeAlerts('mute', '15');
  muteHour.onclick = () => changeAlerts('mute', '60');
  muteSession.onclick = () => changeAlerts('mute', 'session');
  unmute.onclick = () => changeAlerts('mute', 'off');

  return {
    render: updateAlerts,
    foreground() { if (!pushBusy) pushState = undefined; },
    hide() {
      bell.hidden = true;
      ++pushCheck;
      pushState = undefined;
    }
  };
}
