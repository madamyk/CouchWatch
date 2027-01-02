'use strict';
const $ = id => document.getElementById(id);
const dashboardVersion = document.currentScript?.src?.split('?v=')[1];
function updateDashboard(version) {
  if (!version || !dashboardVersion || version === dashboardVersion || player.active || startingWatch) return false;
  // Reload once per update. Keep the page usable if an old copy persists.
  try {
    if (sessionStorage.getItem('dogcam.reload') !== version) {
      sessionStorage.setItem('dogcam.reload', version);
      location.reload();
      return true;
    }
  } catch { /* Storage can be unavailable in private browsing. */ }
  notice('CouchWatch was updated. Reload this page to get the latest controls.');
  return false;
}
const clock = new Intl.DateTimeFormat('en-GB', {
  timeZone: 'Europe/Warsaw', hour: '2-digit', minute: '2-digit', second: '2-digit'
});
const warsawDay = new Intl.DateTimeFormat('en-GB', {timeZone:'Europe/Warsaw', day:'numeric'});
const time = seconds => clock.format(seconds * 1000);
const minutesOnly = seconds => time(seconds).slice(0, 5);
const rangeTime = (at, span) => span < 300 ? time(at) : minutesOnly(at);
const duration = value => {
  const s = Math.max(0, Math.floor(value));
  if (s < 60) return s + 's';
  if (s < 300 && s % 60) return Math.floor(s / 60) + 'm ' + s % 60 + 's';
  const m = Math.round(s / 60);
  if (m < 60) return m + 'm';
  return Math.floor(m / 60) + 'h' + (m % 60 ? ' ' + m % 60 + 'm' : '');
};
let status, lastContact, polling = false, generation = 0;
let pairing = false, updatingSettings = false;
let failures = 0;
function linkState(title, hint, disconnected = false) {
  if (title) renderBattery();
  const panel = $('linkState');
  panel.hidden = !title;
  $('connection').hidden = !!title;
  if (!title) {
    failures = 0;
    return;
  }
  panel.className = disconnected ? 'disconnected' : '';
  $('retryLink').hidden = !disconnected;
  $('lastContact').hidden = !lastContact;
  if (lastContact) $('lastContact').textContent = 'Last connected at ' + lastContact + ' · Warsaw';
  // Avoid repeating the same live announcement on every poll.
  if ($('linkTitle').textContent !== title) $('linkTitle').textContent = title;
  if ($('linkHint').textContent !== hint) $('linkHint').textContent = hint;
}
function renderBattery(battery) {
  const icon = $('battery');
  icon.hidden = !battery;
  $('batteryWarning').hidden = !battery?.low;
  if (!battery) return;
  icon.className = battery.low ? 'low' : '';
  icon.setAttribute('aria-label', 'Mac battery ' + battery.percent + '%');
  $('batteryLevel').textContent = 'Mac ' + battery.percent + '%';
  $('batteryFill').setAttribute('width', 13.5 * battery.percent / 100);
}
function connection(label) {
  const badge = $('connection');
  if (badge.textContent === label) return;
  badge.textContent = label;
  badge.className = label === 'Connected' ? 'connected' : '';
}
function notice(message = '') {
  $('notice').textContent = message;
  $('notice').hidden = !message;
}
async function request(path, headers, keepalive = false, body, signal) {
  const options = {cache:'no-store', credentials:'same-origin', signal:signal ?? AbortSignal.timeout(6000)};
  if (path === '/status' && dashboardVersion) options.headers = {'X-Dashboard-Version':dashboardVersion, 'X-History-Mode':'split'};
  if (headers) Object.assign(options, {
    method:'POST', headers:{'X-CSRF':status?.csrf || '', 'X-Watch':status?.watch || '', ...headers}, keepalive, body
  });
  const result = await fetch(path, options);
  if (!result.ok) throw result.status;
  return result;
}
const indicators = {
  confirmed: ['Visit confirmed', 'm6.8 12 3.5 3.5 7-7.5'],
  likelyPresent: ['Likely still here', 'M3 12Q12 -1 21 12Q12 25 3 12ZM9 12a3 3 0 1 0 6 0a3 3 0 1 0-6 0'],
  checking: ['Checking again', 'M12 6.5V12l3.8 2.3'],
  notDetected: ['Dog not detected'],
  outside: ['Dog outside marked areas', 'M12 5a7 7 0 1 0 0 14a7 7 0 1 0 0-14'],
  mic: ['Microphone', 'M9 5a3 3 0 0 1 6 0v7a3 3 0 0 1-6 0ZM5 11v1a7 7 0 0 0 14 0v-1M12 19v3'],
  bark: ['Barking', 'M3 10v4M7.5 6v12M12 2v20M16.5 7v10M21 10v4'],
  whimper: ['Whimpering', 'M5 9q3 3 0 6M10 6q6 6 0 12M15 3q9 9 0 18'],
  howl: ['Howling', 'M19 17A9 9 0 0 1 7 4a9 9 0 1 0 12 13ZM17 2v6M14 5h6M21 9v3M19.5 10.5h3'],
  clip: ['Saved clip', 'M6 4l13 8-13 8Z'],
  video: ['Video message', 'M4 5h9a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2ZM15 10l6-4v12l-6-4Z'],
  camera: ['Photo', 'M2 7h5l2-3h6l2 3h5v13H2ZM16 13a4 4 0 1 0-8 0a4 4 0 1 0 8 0'],
  unavailable: ['Detection unavailable', 'M10.3 4a2 2 0 0 1 3.4 0l8 14a2 2 0 0 1-1.7 3H4a2 2 0 0 1-1.7-3Z M12 9v5 M12 17v.1']
};
function indicatorIcon(state) {
  if (state === 'notDetected') {
    // Both layers use currentColor, including in Safari where SVG image filters can be ignored.
    const dog = document.createElement('span');
    dog.setAttribute('class', 'statusIcon notDetected');
    dog.setAttribute('aria-hidden', 'true');
    return dog;
  }
  const ns = 'http://www.w3.org/2000/svg';
  const svg = document.createElementNS(ns, 'svg');
  svg.setAttribute('class', 'statusIcon ' + state);
  svg.setAttribute('viewBox', '0 0 24 24');
  svg.setAttribute('aria-hidden', 'true');
  const path = document.createElementNS(ns, 'path');
  path.setAttribute('d', indicators[state][1]);
  svg.append(path);
  return svg;
}
let startingWatch = false;
const setupToken = data => data?.standby && !data.paused && !data.watch ? data.standby : null;
let choices = {};
function standbyPanel(data) {
  const button = $('arm');
  button.hidden = !data.standby;
  $('extend').hidden = !!data.remoteWatch || !!data.paused;
  $('pause').hidden = !data.watch;
  $('pause').disabled = false;
  if (data.paused && !data.standby) {
    $('until').textContent = 'Session paused';
    $('observation').textContent = 'Paused on Mac';
    $('last').textContent = 'Camera and microphone off · Resume on your Mac.';
    $('controls').hidden = true;
  }
  if (!data.standby) return;
  const pending = startingWatch || data.startingWatch;
  $('until').textContent = data.paused
    ? 'Session ends at ' + minutesOnly(data.standbyUntil) + ' · Warsaw'
    : '';
  $('observation').textContent = pending ? 'Starting camera…' : data.paused ? 'Paused' : 'Standby';
  $('last').textContent = pending ? '' : 'Camera and microphone off';
  button.disabled = !!pending;
  button.textContent = pending ? 'Starting…' : data.paused ? 'Resume monitoring' : 'Start monitoring';
}
const picker = $('durationPicker');
const presetMinutes = [1, 15, 30, 60, 120, 180, 240, 300, 360];
let draft;
const presetButtons = presetMinutes.map(value => {
  const button = document.createElement('button');
  button.textContent = value < 60 ? value + ' min' : value === 60 ? '1 hour' : value / 60 + ' hours';
  button.onclick = () => { draft.minutes = value; renderDuration(); };
  $('presets').append(button);
  return button;
});
// Resolve wall time against the Mac's clock, even when the phone is in another
// time zone. Walking actual minutes also skips nonexistent DST times.
function selectedEnd() {
  if (!draft.until) return status.now + draft.minutes * 60;
  const target = $('stopTime').value;
  if (!target) return null;
  const first = Math.floor(status.now / 60) * 60 + 60;
  for (let at = first; at <= status.now + 21600; at += 60) {
    if (minutesOnly(at) === target) return at;
  }
  return null;
}
function renderDuration() {
  $('fixedDuration').setAttribute('aria-pressed', String(!draft.until));
  $('untilMode').setAttribute('aria-pressed', String(draft.until));
  $('presets').hidden = draft.until;
  $('stopTime').hidden = !draft.until;
  presetButtons.forEach((button, index) => {
    button.setAttribute('aria-pressed', String(draft.minutes === presetMinutes[index]));
  });
  const end = selectedEnd();
  $('confirmStart').disabled = end == null;
  $('endHint').className = end == null ? 'invalid' : '';
  let hint = 'Choose a Warsaw time within the next six hours.';
  if (end != null) {
    const day = warsawDay.format(end * 1000) === warsawDay.format(status.now * 1000) ? 'today' : 'tomorrow';
    hint = 'Ends ' + day + ' at ' + minutesOnly(end) + ' · Warsaw time';
    if (status.tracking && end - status.now <= 2) hint += ' · There may be too little time to confirm a visit.';
  }
  if ($('endHint').textContent !== hint) $('endHint').textContent = hint;
}
function closeDuration() {
  draft = null;
  if (picker.open) picker.close();
}
$('fixedDuration').onclick = () => { draft.until = false; renderDuration(); };
$('untilMode').onclick = () => { draft.until = true; renderDuration(); };
$('stopTime').oninput = renderDuration;
$('cancelStart').onclick = closeDuration;
picker.oncancel = closeDuration;
$('arm').onclick = () => {
  if (startingWatch || !status?.standby || status.startingWatch || document.hidden || picker.open) return;
  if (status.paused) return startWatch({});
  const minutes = presetMinutes.includes(status.defaultMinutes) ? status.defaultMinutes : 180;
  draft = {token:status.standby, minutes, until:false};
  $('stopTime').value = minutesOnly(status.now + minutes * 60);
  renderDuration();
  picker.showModal();
};
$('confirmStart').onclick = () => {
  if (!draft || !picker.open || status.standby !== draft.token || status.paused) return;
  const end = selectedEnd();
  if (end == null) return renderDuration();
  const headers = draft.until ? {'X-Until':String(end)} : {'X-Minutes':String(draft.minutes)};
  for (const [key, enabled] of Object.entries(choices)) {
    headers['X-' + key[0].toUpperCase() + key.slice(1)] = enabled ? 'on' : 'off';
  }
  closeDuration();
  return startWatch(headers);
};
async function startWatch(headers) {
  if (startingWatch || !status?.standby || status.startingWatch || document.hidden) return;
  startingWatch = true;
  generation++;
  standbyPanel(status);
  renderSettings(status);
  try {
    await request('/standby/start', {'X-Standby':status.standby, ...headers});
    notice();
  } catch {
    notice(status?.paused ? 'Couldn’t resume monitoring. Check that the session is still paused.' :
      'Couldn’t start the camera. Check that the Mac is still on standby.');
  } finally {
    startingWatch = false;
    await refresh();
  }
};
const visitHints = {
  confirmed:'A visit has been confirmed in this area.',
  likelyPresent:'The shape still matches the last sighting. The visit continues while the camera checks for your dog.',
  checking:'Checking again before confirming a change.',
  notDetected:'The last camera check didn’t find a dog.',
  outside:'A dog is visible outside the marked areas.',
  unavailable:'The Mac couldn’t complete the last check.'
};
let openHint;
function hideHint() {
  openHint?.setAttribute('aria-expanded', 'false');
  openHint = null;
  $('iconHint').hidden = true;
}
function explain(button, label, description) {
  button.setAttribute('aria-label', label);
  button.setAttribute('aria-controls', 'iconHint');
  button.setAttribute('aria-expanded', 'false');
  button.setAttribute('title', description);
  button.onclick = () => {
    const closing = openHint === button;
    hideHint();
    if (closing) return;
    openHint = button;
    button.setAttribute('aria-expanded', 'true');
    $('iconHint').textContent = description;
    $('iconHint').hidden = false;
  };
}
function renderCheckRate(data) {
  const button = $('checkRate');
  const rate = data.watch && data.fresh && data.tracking && data.checkRate;
  button.hidden = !rate;
  if (!rate) {
    if (openHint === button) hideHint();
    return;
  }
  $('rateLabel').textContent = rate.label;
  $('rateEnergy').textContent = rate.energy;
  if (!button.onclick) explain(button, '', rate.detail);
  button.setAttribute('aria-label', rate.label + ', ' + rate.energy);
}
function soundStatus(data) {
  const button = $('soundStatus');
  button.hidden = !data.soundEnabled || !data.watch;
  const label = data.soundIssue ? 'Mic unavailable' : data.soundListening ? 'Listening' : 'Starting…';
  // Keep the focused button and any open explanation across status refreshes.
  const key = JSON.stringify([button.hidden, label, data.barks, data.whimpers, data.saveSoundClips]);
  if (button.badgeKey === key) return;
  button.badgeKey = key;
  if (openHint === button) hideHint();
  if (button.hidden) return;
  button.replaceChildren();
  button.append(indicatorIcon(data.soundIssue ? 'unavailable' : 'mic'), label);
  const sounds = data.barks && data.whimpers ? 'barking, whimpering and howling' :
    data.barks ? 'barking' : data.whimpers ? 'whimpering and howling' : 'dog sounds';
  const clips = data.saveSoundClips ? ' Your Mac saves up to five seconds of audio per episode.' : '';
  explain(button, label, data.soundIssue ? 'Sound detection is unavailable. Check microphone access on your Mac.' :
    data.soundListening ? 'Your Mac is listening for ' + sounds + '.' + clips :
    'The microphone is starting on your Mac.');
}
const getStatus = () => status;
const activity = createActivity({$, time, rangeTime, duration, indicatorIcon, notice, getStatus, request});
const alerts = createAlerts({$, request, refresh, getStatus});
const player = createPlayer({
  $, time, request, refresh, getStatus, notice,
  invalidate: () => ++generation,
  isCurrent: token => token === generation
});

function showActivity(visible) {
  $('activityPanel').hidden = !visible;
  $('toggleActivity').setAttribute('aria-expanded', String(visible));
  $('activityLabel').textContent = visible ? 'Hide activity' : 'Show activity';
  if (!visible) activity.hide();
}
$('toggleActivity').onclick = () => {
  if (!setupToken(status)) return;
  showActivity($('activityPanel').hidden);
  if (!$('activityPanel').hidden) return activity.render(status);
};

function show(data) {
  const setup = !!setupToken(data);
  if (!status || setupToken(status) !== setupToken(data)) {
    choices = {};
    showActivity(!setup);
    $('sessions').value = '';
    $('trackingRow').open = setup;
  }
  $('toggleActivity').hidden = !setup;
  $('restingDog').hidden = !setup;
  $('until').hidden = setup;
  $('monitor').className = setup ? 'setup' : '';
  if (status?.savePending && !data.savePending) notice();
  if (status?.watch !== data.watch) {
    hideHint();
    $('trackingRow').open = setup;
  }
  if (data.icon && data.icon !== status?.icon) {
    for (const id of ['touchIcon', 'tabIcon']) {
      const link = $(id);
      if (link.getAttribute('href') !== data.icon) link.setAttribute('href', data.icon);
    }
  }
  status = data;
  if (draft) {
    if (data.standby !== draft.token || data.paused || data.startingWatch || data.watch) closeDuration();
    else renderDuration();
  }
  alerts.render(data);
  lastContact = time(data.now);
  linkState();
  connection('Connected');
  renderBattery(data.battery);
  $('pair').hidden = true;
  $('dashboard').hidden = false;
  const root = document.documentElement;
  root.setAttribute('data-theme', data.theme === 'light' ? 'light' : 'dark');
  if (data.accent) root.style.setProperty('--accent', data.accent);
  root.style.setProperty('--fill', data.fill || data.accent || '#82EBC4');
  root.style.setProperty('--on-fill', data.onFill || '#101116');
  const cameraOnly = data.tracking === false && !data.soundEnabled;
  renderSettings(data);
  $('until').textContent = data.watch ? (cameraOnly ? 'Camera on until ' : 'Watching until ') + minutesOnly(data.until) : 'Camera stopped';
  $('disarm').textContent = 'End session';
  $('observation').textContent = data.observation;
  const icon = $('visitIndicator');
  const state = data.watch && data.fresh && data.tracking ? data.visitIndicator : null;
  icon.hidden = !Object.hasOwn(indicators, state);
  const name = state === 'notDetected' && data.dogName?.trim();
  const label = name ? data.observation : indicators[state]?.[0];
  const changed = icon.className !== state || icon.getAttribute('aria-label') !== label;
  if (openHint === icon && (icon.hidden || changed)) hideHint();
  if (icon.hidden) {
    icon.className = '';
    icon.removeAttribute('aria-label');
  } else if (changed) {
    icon.className = state;
    explain(icon, label, name ? `The last camera check didn’t find ${name}.` : visitHints[state]);
    icon.replaceChildren();
    icon.append(indicatorIcon(state));
  }
  $('last').textContent = data.savePending ? 'Choose Retry save on your Mac before quitting.' :
    data.lastDetection ? 'Last check ' + minutesOnly(data.lastDetection) + ' · Warsaw' :
    data.last ? 'Last frame ' + minutesOnly(data.last) + ' · Warsaw' : 'Set up standby on your Mac to start from this iPhone.';
  $('controls').hidden = !data.watch && (!data.paused || data.startingWatch);
  $('extend').disabled = !data.canExtend;
  $('disarm').disabled = false;
  renderCheckRate(data);
  soundStatus(data);
  $('version').textContent = data.version ? 'CouchWatch · ' + data.version : '';
  standbyPanel(data);
  player.render(data);
  $('title').textContent = data.title;
  if (!$('activityPanel').hidden) activity.render(data);
}
async function refresh() {
  if (polling || pairing || player.starting || startingWatch || document.hidden) return;
  polling = true;
  const token = generation;
  let received = false;
  try {
    const response = await request('/status');
    received = true;
    const data = await response.json();
    if (token !== generation || document.hidden) return;
    if ($('connection').textContent !== 'Connected') notice();
    if (updateDashboard(data.dashboardVersion)) return;
    show(data);
    player.resume(data);
  } catch (e) {
    if (token !== generation) return;
    closeDuration();
    if (received || e === 401 || e === 403) player.cancelResume();
    player.end();
    activity.hide();
    $('dashboard').hidden = true;
    $('pair').hidden = e !== 401;
    notice();
    if (received) {
      activity.invalidate();
      connection('Dashboard error');
      linkState('Couldn’t load the dashboard', 'Retrying automatically. Reload this page if the problem continues.', true);
    } else if (e === 401) {
      linkState();
      connection('Pairing required');
    } else if (e === 403) {
      connection('Access denied');
      linkState('Access denied', 'Check your Tailscale login and the dashboard address.', true);
    } else {
      failures++;
      connection(typeof e === 'number' ? 'Mac unavailable' : 'Offline');
      if (failures < 3 && navigator.onLine !== false) {
        linkState(lastContact ? 'Reconnecting…' : 'Connecting…', 'Looking for your Mac.');
      } else {
        linkState('Mac disconnected', navigator.onLine === false
          ? 'Check your internet connection. We’ll keep trying.'
          : 'Make sure your Mac is awake and running CouchWatch and Tailscale. We’ll keep trying.', true);
      }
    }
    alerts.hide();
    renderBattery();
    status = null;
  } finally { polling = false; }
}
$('code').oninput = () => {
  if (/^[0-9]{8}$/.test($('code').value)) $('pair').requestSubmit();
};
$('pair').onsubmit = async event => {
  event.preventDefault();
  const code = $('code').value;
  if (!/^[0-9]{8}$/.test(code)) return;
  $('code').value = '';
  await pairBrowser({'X-Pair-Code':code});
};
async function pairBrowser(headers) {
  if (pairing) return;
  pairing = true;
  try {
    await request('/pair', headers);
    notice();
  } catch {
    notice('Pairing failed. Scan a new QR code or use the manual code.');
  } finally { pairing = false; }
  await refresh();
}
function openDashboard() {
  const match = /^#pair=([A-Za-z0-9_-]{43})$/.exec(location.hash);
  if (!match) return refresh();
  // Remove the one-time fragment before the user bookmarks the dashboard.
  history.replaceState(null, '', '/');
  return pairBrowser({'X-Pair-Token': match[1]});
}
const saveWarning = 'Camera stopped. The session couldn’t be saved. Choose Retry save on your Mac before quitting.';
async function control(path, headers = {}) {
  try {
    await request(path, headers);
    if (path !== '/extend') player.end(false);
    notice();
    await refresh();
  } catch (error) {
    if (error === 507) {
      player.end(false);
      await refresh();
      notice(saveWarning);
    } else notice('Could not update this watch. Check the current status.');
  }
}
$('extend').onclick = () => { $('extend').disabled = true; control('/extend'); };
$('pause').onclick = () => {
  $('pause').disabled = true;
  return control('/pause');
};
$('disarm').onclick = () => {
  if ($('disarm').disabled || !status || status.startingWatch) return;
  const {watch, paused, standby} = status;
  if (paused ? !standby : !watch) return;
  $('disarm').disabled = true;
  return paused ? control('/standby/new', {'X-Standby':standby}) :
    control('/return-to-standby', {'X-Watch':watch});
};
$('barkIcon').append(indicatorIcon('bark'));
$('whimperIcon').append(indicatorIcon('whimper'));
// Keep the switches in place across status polls so keyboard focus survives.
let entryLayout;
const entryInputs = new Map();
async function saveEntryAlert(id, input) {
  const token = setupToken(status);
  if (!token || input.disabled) return;
  const enabled = input.checked;
  input.disabled = true;
  input.setAttribute('aria-busy', 'true');
  try {
    await request('/standby/entry-alert', {
      'X-Standby':token, 'X-Area':id, 'X-Enabled':enabled ? 'on' : 'off'
    });
    if (setupToken(status) !== token) return;
    const area = status.entryAlerts.find(item => item.id === id);
    if (area) area.enabled = enabled;
    notice();
  } catch {
    if (setupToken(status) === token) notice('Couldn’t save the entry alert. Try again.');
  } finally {
    input.removeAttribute('aria-busy');
    if (setupToken(status) === token) {
      renderSettings(status);
      await refresh();
    }
  }
}

function renderEntryAlerts(data, busy) {
  const areas = setupToken(data) ? data.entryAlerts || [] : [];
  $('entryAlerts').hidden = !areas.length;
  const layout = JSON.stringify([setupToken(data), areas.map(a => [a.id, a.name, a.color, a.icon])]);
  if (entryLayout !== layout) {
    entryLayout = layout;
    entryInputs.clear();
    $('entryRows').replaceChildren();
    for (const area of areas) {
      const row = document.createElement('label');
      row.className = 'setting';
      const name = document.createElement('span');
      name.textContent = area.name;
      const input = document.createElement('input');
      input.type = 'checkbox';
      input.setAttribute('switch', '');
      input.setAttribute('role', 'switch');
      input.onchange = () => saveEntryAlert(area.id, input);
      entryInputs.set(area.id, input);
      row.append(areaIcon(area), name, input);
      $('entryRows').append(row);
    }
  }
  for (const area of areas) {
    const input = entryInputs.get(area.id);
    if (input.getAttribute('aria-busy') === 'true') continue;
    input.checked = area.enabled;
    input.disabled = busy || data.tracking === false;
  }
  const hint = data.tracking === false ? 'Turn on Track area visits to use entry alerts.' :
    data.pushMuted ? 'Notifications are muted.' :
    data.pushEnabled === false ? 'Use the bell to enable notifications on this iPhone.' : '';
  $('entryHint').hidden = !hint;
  $('entryHint').textContent = hint;
}

function renderSettings(data) {
  const setup = !!setupToken(data);
  const busy = updatingSettings || (setup && (startingWatch || !!data.startingWatch));
  if (setup) data = {...data, ...choices};
  renderEntryAlerts(data, busy);
  $('trackingRow').hidden = (!setup && !data.watch) || !data.canTrack;
  if ($('trackingRow').hidden) return;
  $('tracking').disabled = busy;
  if (!updatingSettings) $('tracking').checked = data.tracking !== false;
  $('trackingNote').hidden = data.tracking === false;
  $('permissionHint').hidden = !!data.microphoneAuthorized;
  for (const key of ['barks','whimpers']) {
    if (!updatingSettings) $(key).checked = !!data[key];
    $(key).disabled = busy || (!setup && !data.canChangeSound) || (!data.microphoneAuthorized && !data[key]);
  }
}
async function updateSetting(key, path, headers) {
  if (setupToken(status)) {
    choices[key] = $(key).checked;
    renderSettings(status);
    return;
  }
  if (updatingSettings || !status?.watch || !status.canTrack) return;
  updatingSettings = true;
  renderSettings(status);
  try {
    await request(path, headers);
    notice();
  } catch (error) {
    if (error === 507) player.end(false);
    notice(error === 507 ? saveWarning : 'Couldn’t change detection. Check the current watch and Mac permissions.');
  } finally {
    updatingSettings = false;
    await refresh();
    if (status) renderSettings(status);
  }
}
$('tracking').onchange = () => updateSetting('tracking', '/tracking', {'X-Tracking':$('tracking').checked ? 'on' : 'off'});
for (const key of ['barks','whimpers']) {
  $(key).onchange = () => updateSetting(key, '/sound-detection', {'X-Detector':key, 'X-Enabled':$(key).checked ? 'on' : 'off'});
}
function hide() {
  closeDuration();
  connection('Connecting');
  if ($('pair').hidden) linkState('Connecting to your Mac…', 'Checking the camera status.');
  player.suspend();
  activity.hide();
  alerts.hide();
  $('dashboard').hidden = true;
}
function foreground() {
  alerts.foreground();
  return refresh();
}
document.addEventListener('visibilitychange', () => document.hidden ? hide() : foreground());
window.addEventListener('pagehide', hide);
window.addEventListener('pageshow', foreground);
window.addEventListener('hashchange', openDashboard);
window.addEventListener('focus', foreground);
window.addEventListener('online', foreground);
$('retryLink').onclick = () => {
  failures = 0;
  linkState('Reconnecting to your Mac…', 'Checking the connection.');
  return refresh();
};
// An open bookmark may still show the form while another tab scans the QR.
setInterval(refresh, 2000);
openDashboard();
