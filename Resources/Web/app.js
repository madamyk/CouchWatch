'use strict';
const $ = id => document.getElementById(id);
const video = $('video');
const dashboardVersion = document.currentScript?.src?.split('?v=')[1];
function updateDashboard(version) {
  if (!version || !dashboardVersion || version === dashboardVersion || view || startingWatch) return false;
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
const reasons = {paused:'Paused', open:'In progress', exit:'Left area', interrupted:'Interrupted', stopped:'Watch ended', trackingOff:'Tracking turned off'};
let status, view, lastContact, polling = false, starting = false, generation = 0;
let picture, historyKey, pairing = false, updatingSettings = false;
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
async function request(path, headers, keepalive = false) {
  const options = {cache:'no-store', credentials:'same-origin', signal:AbortSignal.timeout(6000)};
  if (path === '/status' && dashboardVersion) options.headers = {'X-Dashboard-Version':dashboardVersion};
  if (headers) Object.assign(options, {
    method:'POST', headers:{'X-CSRF':status?.csrf || '', 'X-Watch':status?.watch || '', ...headers}, keepalive
  });
  const result = await fetch(path, options);
  if (!result.ok) throw result.status;
  return result;
}
function closePhoto() {
  $('photo').close();
  $('evidence').removeAttribute('src');
  picture = null;
}
$('close').onclick = closePhoto;
$('evidence').onerror = () => { closePhoto(); notice('This photo is no longer available.'); };
const visitDate = new Intl.DateTimeFormat('en-GB', {timeZone:'Europe/Warsaw', day:'numeric', month:'short'});
const dated = (seconds, span) => visitDate.format(seconds * 1000) + ' · ' + rangeTime(seconds, span);
const describe = v => v.area + ' · ' + time(v.start) + ' – ' + (v.end ? time(v.end) : 'now') + ' · ' + duration(v.duration);
const entryTitle = v => v.entryTitle || 'Entered ' + v.area;
const outcome = v => v.outcome || (v.reason === 'lost' ? v.area + ' · Last sighting' : reasons[v.reason]) || 'Visit ended';
let reviewSession, reviewVisits = [], previewID, menuKey, selectedSound, scrubbing = false;
function openPhoto(v) {
  picture = v.id;
  $('caption').textContent = entryTitle(v) + ' · ' + time(v.start) + ' · ' + duration(v.duration);
  $('evidence').src = '/photo/' + v.id;
  $('photo').showModal();
}
function hideSnapshot() {
  previewID = null;
  $('snapshot').hidden = true;
  $('snapshot').removeAttribute('src');
  $('snapshot').onclick = null;
}
const clip = $('clip');
let clipID;
function selectClip(sound) {
  for (const button of $('soundTimes').children) {
    button.setAttribute('aria-pressed', String(button.episode === sound?.time));
  }
  for (const marker of $('soundTrack').children) {
    marker.setAttribute('aria-pressed', String(marker.episodes.some(s => s.time === sound?.time)));
  }
  if (clipID === sound?.clip) return;
  clipID = sound?.clip;
  clip.pause();
  clip.hidden = !clipID;
  if (clipID) {
    clip.setAttribute('aria-label', sound.label + ' · ' + time(sound.time));
    clip.src = '/sound-clip/' + clipID;
  } else {
    clip.removeAttribute('src');
    clip.load();
  }
}
clip.onerror = () => { if (clipID) notice('This sound clip is unavailable.'); };
function resetPreview() {
  scrubbing = false;
  selectClip();
  selectedSound = null;
  hideSnapshot();
  $('change').textContent = 'Slide through the session.';
}
// Mirror VisitTimeline's active-time axis. Keep the underlying timestamps for photos and labels.
function activeSeconds(chart, at) {
  const end = Math.min(at, chart.end);
  let seconds = end - chart.start;
  for (const [from, to] of chart.pauses || []) {
    if (from >= end) break;
    seconds -= Math.min(to, end) - from;
  }
  return Math.max(0, seconds);
}
function wallTime(chart, seconds) {
  let at = chart.start + seconds;
  for (const [from, to] of chart.pauses || []) {
    if (from > at || to >= chart.end) break;
    at += to - from;
  }
  return Math.min(chart.end, at);
}
function scrub() {
  if (!reviewSession) return;
  scrubbing = true;
  const at = wallTime(reviewSession, Number($('slider').value));
  const sound = reviewSession.sounds?.find(s => s.time === selectedSound);
  selectClip(sound);
  if (sound) {
    const caption = sound.label + ' · ' + time(sound.time) + (sound.photo ? ' · Photo ' + time(sound.captured) : '');
    $('change').textContent = caption;
    $('slider').setAttribute('aria-valuetext', caption);
    if (!sound.photo) return hideSnapshot();
    if (previewID !== sound.photo) {
      previewID = sound.photo;
      const path = '/bark-photo/' + sound.photo;
      $('snapshot').alt = 'Dog during a barking episode';
      $('snapshot').src = path;
      $('snapshot').hidden = false;
      $('snapshot').onclick = () => {
        picture = sound.photo;
        $('caption').textContent = caption;
        $('evidence').src = path;
        $('photo').showModal();
      };
    }
    return;
  }
  const v = reviewVisits.find(item => item.start <= at && (!item.end || item.end >= at));
  const ending = v && at === v.end;
  const paused = reviewSession.pauses?.some(([start, end]) => start <= at && at < end);
  const gap = paused ? 'Paused' : !reviewSession.outside ? 'No recorded visit' :
    reviewSession.outside.some(([start, end]) => start <= at && at < end) ? 'Other place' : 'Not detected';
  const label = !v ? gap : ending ? outcome(v) : entryTitle(v) + ' · Entry ' + time(v.start);
  $('change').textContent = time(at) + ' · ' + label;
  $('slider').setAttribute('aria-valuetext', $('change').textContent);
  if (!v || ending) {
    hideSnapshot();
  } else if (previewID !== v.id) {
    previewID = v.id;
    $('snapshot').alt = 'Visit entry photo';
    $('snapshot').src = '/photo/' + v.id;
    $('snapshot').hidden = false;
    $('snapshot').onclick = () => openPhoto(v);
  }
}
$('slider').oninput = () => { selectedSound = null; scrub(); };
$('snapshot').onerror = hideSnapshot;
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
const soundKind = sound => ({Barking:'bark', Whimpering:'whimper', Howling:'howl'}[sound.label] || 'bark');
function chooseSound(sound) {
  selectedSound = sound.time;
  $('slider').value = String(activeSeconds(reviewSession, sound.time));
  scrub();
}

function drawSoundTrack(chart, sounds) {
  const track = $('soundTrack');
  track.hidden = !sounds.length;
  if (!sounds.length) return track.replaceChildren();
  const width = track.clientWidth || 320;
  const span = Math.max(.001, activeSeconds(chart, chart.end));
  const groups = [];
  for (const sound of sounds) {
    const x = Math.min(width - 22, Math.max(22, width * activeSeconds(chart, sound.time) / span));
    const previous = groups.at(-1);
    if (previous && x - previous.x < 44) previous.episodes.push(sound);
    else groups.push({x, episodes:[sound]});
  }
  // Keep the tap targets and keyboard focus stable as a running session grows.
  if (track.children.length !== groups.length) {
    track.replaceChildren();
    for (let i = 0; i < groups.length; i++) track.append(document.createElement('button'));
  }
  groups.forEach(({x, episodes}, i) => {
    const button = track.children[i];
    button.style.left = x + 'px';
    button.episodes = episodes;
    const first = episodes[0];
    const kind = episodes.every(s => s.label === first.label) ? soundKind(first) : 'bark';
    button.className = kind;
    button.replaceChildren();
    button.append(indicatorIcon(kind));
    let label = first.label + ' · ' + time(first.time);
    if (episodes.length > 1) {
      const badge = document.createElement('span');
      badge.textContent = String(episodes.length);
      button.append(badge);
      label = episodes.length + ' sounds starting at ' + time(first.time) + '. Tap repeatedly to cycle.';
    }
    button.setAttribute('aria-label', label);
    button.setAttribute('aria-pressed', String(episodes.some(s => s.time === selectedSound)));
    button.onclick = () => {
      const index = episodes.findIndex(s => s.time === selectedSound);
      chooseSound(episodes[(index + 1) % episodes.length]);
    };
  });
}
window.addEventListener('resize', () => {
  if (reviewSession) drawSoundTrack(reviewSession, reviewSession.sounds);
});

function graph(visits, chart) {
  $('timeline').hidden = !chart;
  $('bars').replaceChildren();
  $('totals').replaceChildren();
  if (!chart) return drawSoundTrack(null, []);
  const span = chart.end - chart.start;
  const endLabel = chart.paused ? 'Paused' : chart.active ? 'Now' : rangeTime(chart.end, span);
  $('sessionTime').textContent = dated(chart.start, span) + ' – ' + endLabel + ' · Warsaw';
  for (const item of chart.areas) {
    if (item.seconds < 1) continue;
    const row = document.createElement('div'), label = document.createElement('strong'), detail = document.createElement('span');
    if (item.id === 'unknown' && chart.outside) {
      label.className = 'withIcon';
      label.append(indicatorIcon('notDetected'), item.name);
    } else {
      label.textContent = item.name;
    }
    if (item.color) row.style.setProperty('--area', item.color);
    const percent = item.fraction > 0 && item.fraction < .01 ? '<1' : Math.round(item.fraction * 100);
    detail.textContent = duration(item.seconds) + (item.fraction < 0 ? '' : ' · ' + percent + '%');
    row.append(label, detail);
    $('totals').append(row);
  }
  $('totals').hidden = !$('totals').children.length;
  const sounds = chart.sounds;
  drawSoundTrack(chart, sounds);
  $('sounds').hidden = !sounds.length;
  $('soundCount').textContent = 'Sounds · ' + sounds.length + (sounds.length === 1 ? ' episode' : ' episodes');
  $('soundCount').append(indicatorIcon('bark'));
  const times = $('soundTimes');
  const key = chart.id + JSON.stringify(sounds);
  if (times.datasetKey !== key) {
    times.datasetKey = key;
    times.replaceChildren();
    for (const sound of [...sounds].reverse()) {
      const button = document.createElement('button');
      button.episode = sound.time;
      const kind = soundKind(sound);
      const text = document.createElement('span');
      text.textContent = sound.label;
      const stamp = document.createElement('time');
      stamp.textContent = time(sound.time);
      button.append(indicatorIcon(kind), text);
      if (sound.photo) button.append(indicatorIcon('camera'));
      if (sound.clip) button.append(indicatorIcon('clip'));
      button.append(stamp);
      button.setAttribute('aria-label', sound.label + ' · ' + stamp.textContent + (sound.clip ? ' · Clip' : '') + (sound.photo ? ' · Photo' : ''));
      button.onclick = () => chooseSound(sound);
      times.append(button);
    }
  }
  const active = activeSeconds(chart, chart.end);
  $('from').textContent = rangeTime(chart.start, active);
  $('through').textContent = rangeTime(wallTime(chart, active), active);
  const scale = 360 / Math.max(0.001, active);
  for (const [start, end] of chart.outside || []) {
    const rect = document.createElementNS('http://www.w3.org/2000/svg', 'rect');
    const left = activeSeconds(chart, start);
    const attrs = {x:left * scale, width:(activeSeconds(chart, end) - left) * scale, y:4, height:36, rx:3,
                   fill:chart.outsideColor, 'aria-label':'Other place · ' + time(start) + ' – ' + time(end)};
    for (const [name,value] of Object.entries(attrs)) rect.setAttribute(name, value);
    $('bars').append(rect);
  }
  for (const v of visits) {
    const rect = document.createElementNS('http://www.w3.org/2000/svg', 'rect');
    const width = Math.max(4, v.width * 360);
    const attrs = {x:Math.min(360 - width, v.offset * 360), width, y:4, height:36, rx:3,
                   fill:v.color, tabindex:0, role:'button', 'aria-label':describe(v)};
    for (const [name,value] of Object.entries(attrs)) rect.setAttribute(name, value);
    rect.onclick = () => openPhoto(v);
    rect.onkeydown = event => {
      if (event.key === 'Enter' || event.key === ' ') { event.preventDefault(); openPhoto(v); }
    };
    $('bars').append(rect);
  }
  for (const [start, end] of chart.pauses || []) {
    const x = Math.min(350, Math.max(10, activeSeconds(chart, start) * scale));
    const mark = document.createElementNS('http://www.w3.org/2000/svg', 'path');
    mark.setAttribute('d', 'M0 -10a10 10 0 1 0 0 20a10 10 0 1 0 0 -20M-4 -4h3v8h-3ZM1 -4h3v8H1Z');
    mark.setAttribute('fill-rule','evenodd');
    mark.setAttribute('fill','var(--accent)');
    mark.setAttribute('transform', 'translate(' + x + ' 22)');
    mark.setAttribute('aria-label','Paused · ' + time(start) + (end > start ? ' – ' + time(end) : ''));
    $('bars').append(mark);
  }
}
function timeline(data) {
  const sessions = data.sessions;
  const key = JSON.stringify(sessions.map(s => [s.id, s.active]));
  const select = $('sessions');
  if (key !== menuKey) {
    menuKey = key;
    const previous = select.value;
    select.replaceChildren();
    sessions.forEach((s, i) => {
      const option = document.createElement('option');
      option.value = i ? s.id : '';
      option.textContent = s.active ? 'Current session' : i ? dated(s.start, s.end - s.start) : 'Latest session';
      select.append(option);
    });
    select.value = sessions.slice(1).some(s => s.id === previous) ? previous : '';
    select.hidden = !sessions.length;
  }
  const session = sessions.find(s => s.id === select.value) || sessions[0];
  const visits = data.visits.filter(v => v.session === session?.id);
  if (picture && !visits.some(v => v.id === picture) && !session?.sounds?.some(s => s.photo === picture)) closePhoto();
  if (session) session.sounds ??= (session.barks || []).map(time => ({time, label:'Barking'}));
  const next = JSON.stringify([session, visits, data.dogName]);
  if (next === historyKey) return;
  historyKey = next;
  graph(visits, session);
  const switched = session?.id !== reviewSession?.id;
  reviewSession = session;
  reviewVisits = visits;
  const span = session ? activeSeconds(session, session.end) : 0;
  $('scrub').hidden = span === 0;
  $('slider').max = String(span);
  if (switched || !span) {
    $('slider').value = '0';
    $('slider').removeAttribute('aria-valuetext');
    resetPreview();
  } else if (scrubbing) {
    scrub();
  }
  $('visits').replaceChildren();
  if (!session) {
    const empty = document.createElement('p');
    empty.textContent = 'No sessions yet.';
    $('visits').append(empty);
  }
  for (const [index, v] of visits.entries()) {
    const row = document.createElement('article'), description = document.createElement('div');
    const label = document.createElement('strong'), detail = document.createElement('p');
    label.textContent = v.area + ' · ' + duration(v.duration);
    const range = rangeTime(v.start, v.duration) + ' – ' + (v.end ? rangeTime(v.end, v.duration) : 'Now');
    const result = document.createElement('p');
    detail.textContent = range;
    result.textContent = outcome(v);
    result.className = 'outcome';
    row.style.setProperty('--area', v.color);
    description.append(label, detail);
    if (!v.move && v.reason !== 'lost') description.append(result);
    row.append(description);
    const button = document.createElement('button');
    button.textContent = 'Entry';
    button.setAttribute('aria-label', entryTitle(v) + ' photo');
    button.onclick = () => openPhoto(v);
    row.append(button);
    $('visits').append(row);
    const previous = visits[index + 1];
    if (previous?.move) {
      const move = document.createElement('button');
      move.className = 'between transfer';
      move.setAttribute('aria-label', entryTitle(v) + ' photo');
      move.onclick = () => openPhoto(v);
      for (const zone of [previous, v]) {
        if (zone === v) {
          const direction = document.createElement('span');
          direction.textContent = 'to';
          move.append(direction);
        }
        const name = document.createElement('span');
        name.style.setProperty('--area', zone.color);
        name.textContent = zone.area;
        move.append(name);
      }
      $('visits').append(move);
    } else if (previous && v.gapDuration) {
      const gap = document.createElement('div');
      gap.className = 'between gap';
      const name = data.dogName?.trim();
      if (name) {
        const dog = document.createElement('span');
        dog.textContent = name;
        gap.append(dog);
      }
      const elapsed = document.createElement('strong');
      elapsed.textContent = v.gapDuration;
      gap.append(name ? ' away for ' : 'Away for ', elapsed);
      $('visits').append(gap);
    }
  }
}
$('sessions').onchange = () => { if (status) timeline(status); };
let startingWatch = false;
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
  $('until').textContent = data.sessionSeconds && !data.paused
    ? 'Session length · ' + duration(data.sessionSeconds)
    : 'Session ends at ' + minutesOnly(data.standbyUntil) + ' · Warsaw';
  $('observation').textContent = pending ? 'Starting camera…' : data.paused ? 'Paused' : 'Ready to start';
  $('last').textContent = data.paused ? 'Camera and microphone off' : data.tracking
    ? 'Uses the areas selected on your Mac.'
    : 'Camera only · Visit tracking is off.';
  button.disabled = !!pending;
  button.textContent = pending ? 'Starting…' : data.paused ? 'Resume monitoring' : data.tracking ? 'Start monitoring' : 'Start camera';
}
$('arm').onclick = async () => {
  if (startingWatch || !status?.standby || status.startingWatch || document.hidden) return;
  startingWatch = true;
  generation++;
  standbyPanel(status);
  try {
    await request('/standby/start', {'X-Standby':status.standby});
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
function soundStatus(data) {
  const panel = $('soundStatus');
  panel.hidden = !data.soundEnabled || !(data.watch || data.standby);
  const label = !data.watch ? 'Mic off' : data.soundListening ? 'Listening' : data.soundIssue ? 'Mic unavailable' : 'Starting…';
  // Keep the focused button and any open explanation across status refreshes.
  const key = JSON.stringify([panel.hidden, label, data.soundIssue, data.barks, data.whimpers, data.saveSoundClips]);
  if (panel.badgeKey === key) return;
  panel.badgeKey = key;
  if (openHint && openHint !== $('visitIndicator')) hideHint();
  panel.replaceChildren();
  if (panel.hidden) return;
  const badge = (symbol, text, name, description) => {
    const item = document.createElement('button');
    item.append(indicatorIcon(symbol));
    if (text) item.append(text);
    explain(item, name, description);
    panel.append(item);
  };
  badge(data.soundIssue ? 'unavailable' : 'mic', label, label,
    !data.watch ? 'The microphone is off until monitoring starts.' :
    data.soundIssue ? 'Sound detection is unavailable. Check microphone access on your Mac.' :
    data.soundListening ? 'Your Mac is listening for dog sounds. Live audio is controlled separately.' :
    'The microphone is starting on your Mac.');
  if (data.barks) badge('bark', '', 'Barking', 'Barking detection is enabled.');
  if (data.whimpers) {
    badge('whimper', '', 'Whimpering', 'Whimpering detection is enabled.');
    badge('howl', '', 'Howling', 'Howling detection is enabled.');
  }
  if (data.saveSoundClips && !data.soundIssue) badge('clip', '5s', 'Saved clips', 'Your Mac saves up to five seconds of audio per episode.');
}
function show(data) {
  if (ending && !sameSession(data)) dismissEnd();
  if (status?.watch !== data.watch) hideHint();
  if (data.icon && data.icon !== status?.icon) {
    for (const id of ['touchIcon', 'tabIcon']) {
      const link = $(id);
      if (link.getAttribute('href') !== data.icon) link.setAttribute('href', data.icon);
    }
  }
  status = data;
  lastContact = time(data.now);
  connection('Connected');
  $('pair').hidden = true;
  $('dashboard').hidden = false;
  const root = document.documentElement;
  root.setAttribute('data-theme', data.theme === 'light' ? 'light' : 'dark');
  if (data.accent) root.style.setProperty('--accent', data.accent);
  root.style.setProperty('--fill', data.fill || data.accent || '#82EBC4');
  root.style.setProperty('--on-fill', data.onFill || '#101116');
  const cameraOnly = data.tracking === false;
  renderSettings(data);
  $('until').textContent = data.watch ? (cameraOnly ? 'Camera on until ' : 'Watching until ') + minutesOnly(data.until) : 'Camera stopped';
  $('disarm').textContent = 'End session';
  $('observation').textContent = data.observation;
  const icon = $('visitIndicator');
  const state = data.watch && data.fresh && !cameraOnly ? data.visitIndicator : null;
  icon.hidden = !Object.hasOwn(indicators, state);
  if (openHint === icon && (icon.hidden || icon.className !== state)) hideHint();
  if (icon.hidden) {
    icon.className = '';
    icon.removeAttribute('aria-label');
  } else if (icon.className !== state) {
    icon.className = state;
    explain(icon, indicators[state][0], visitHints[state]);
    icon.replaceChildren();
    icon.append(indicatorIcon(state));
  }
  $('last').textContent = data.lastDetection ? 'Last dog check ' + minutesOnly(data.lastDetection) + ' · Warsaw' :
    data.last ? 'Last frame ' + minutesOnly(data.last) + ' · Warsaw' : 'On your Mac, choose Prepare camera, then Standby.';
  if (view && (data.live !== view.id || !data.fresh)) end(false);
  $('watch').hidden = !data.watch || !!view || starting;
  $('watch').disabled = !data.fresh;
  $('controls').hidden = !data.watch && (!data.paused || data.startingWatch);
  $('extend').disabled = !data.canExtend;
  $('disarm').disabled = false;
  soundStatus(data);
  $('version').textContent = data.version ? 'CouchWatch · ' + data.version : '';
  standbyPanel(data);
  if (view) updatePlayer(data);
  $('title').textContent = data.title;
  timeline(data);
}
async function refresh() {
  if (polling || pairing || starting || startingWatch || document.hidden) return;
  polling = true;
  const token = generation;
  try {
    const data = await (await request('/status')).json();
    if (token !== generation || document.hidden) return;
    if ($('connection').textContent !== 'Connected') notice();
    if (updateDashboard(data.dashboardVersion)) return;
    show(data);
  } catch (e) {
    if (token !== generation) return;
    end(true);
    closePhoto();
    resetPreview();
    $('dashboard').hidden = true;
    $('pair').hidden = e !== 401;
    connection(e === 401 ? 'Pairing required' : 'Offline');
    if (e !== 401) notice(e === 403 ? 'Check your Tailscale login and address.' :
      'Mac unreachable' + (lastContact ? ' · Last contact ' + lastContact : ''));
    dismissEnd();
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
async function control(path, headers = {}) {
  try {
    await request(path, headers);
    if (path !== '/extend') end(false);
    notice();
    await refresh();
  } catch { notice('Could not update this watch. Check the current status.'); }
}
$('extend').onclick = () => { $('extend').disabled = true; control('/extend'); };
$('pause').onclick = () => {
  $('pause').disabled = true;
  return control('/pause');
};
let ending = null;
function sameSession(data) {
  return data && ending && !data.startingWatch && data.watch === ending.watch &&
    data.standby === ending.standby && data.csrf === ending.csrf;
}
function dismissEnd() {
  ending = null;
  if ($('finish').open) $('finish').close();
}
$('finish').oncancel = dismissEnd;
$('finishCancel').onclick = dismissEnd;
$('disarm').onclick = () => {
  if (!status || (!status.watch && !(status.paused && status.standby)) || status.startingWatch) return;
  ending = status;
  $('finishStandby').disabled = !(status.nextSessionSeconds || status.nextSessionUntil);
  $('nextSession').textContent = status.nextSessionSeconds
    ? 'Start a new ' + duration(status.nextSessionSeconds) + ' session with the same settings. Standby has no time limit.'
    : status.nextSessionUntil
      ? 'Start again with the same settings. Monitoring still ends at ' + minutesOnly(status.nextSessionUntil) + ' · Warsaw.'
      : 'Standby is unavailable. Check your Mac.';
  $('finish').showModal();
};
async function finishSession(standby) {
  if (!sameSession(status)) return dismissEnd();
  const {watch, paused, standby:token} = ending;
  dismissEnd();
  $('disarm').disabled = true;
  if (paused) return control(standby ? '/standby/new' : '/standby/end', {'X-Standby':token});
  return control(standby ? '/return-to-standby' : '/disarm', {'X-Watch':watch});
}
$('finishStandby').onclick = () => finishSession(true);
$('finishOff').onclick = () => finishSession(false);
const intervals = [2, 5, 10, 15, 30].map(seconds => {
  const button = document.createElement('button');
  button.textContent = seconds + 's';
  button.setAttribute('aria-label', 'Every ' + seconds + ' seconds');
  button.onclick = () => updateSetting('/tracking', {'X-Tracking':String(seconds)});
  $('intervals').append(button);
  return {button, seconds};
});
$('barkIcon').append(indicatorIcon('bark'));
$('whimperIcon').append(indicatorIcon('whimper'));
function renderSettings(data) {
  $('trackingRow').hidden = !data.watch || !data.canTrack;
  if ($('trackingRow').hidden) return;
  $('tracking').disabled = updatingSettings;
  if (!updatingSettings) $('tracking').checked = data.tracking !== false;
  $('intervals').hidden = data.tracking === false;
  $('trackingNote').hidden = data.tracking === false;
  for (const {button, seconds} of intervals) {
    button.disabled = updatingSettings;
    button.setAttribute('aria-pressed', String(data.interval === seconds));
  }
  $('permissionHint').hidden = !!data.microphoneAuthorized;
  for (const key of ['barks','whimpers']) {
    if (!updatingSettings) $(key).checked = !!data[key];
    $(key).disabled = updatingSettings || !data.canChangeSound || (!data.microphoneAuthorized && !data[key]);
  }
}
async function updateSetting(path, headers) {
  if (updatingSettings || !status?.watch || !status.canTrack) return;
  updatingSettings = true;
  renderSettings(status);
  try {
    await request(path, headers);
    notice();
  } catch {
    notice('Couldn’t change detection. Check the current watch and Mac permissions.');
  } finally {
    updatingSettings = false;
    await refresh();
    if (status) renderSettings(status);
  }
}
$('tracking').onchange = () => updateSetting('/tracking', {'X-Tracking':$('tracking').checked ? String(status.interval) : 'off'});
for (const key of ['barks','whimpers']) {
  $(key).onchange = () => updateSetting('/sound-detection', {'X-Detector':key, 'X-Enabled':$(key).checked ? 'on' : 'off'});
}
function release(id) {
  return request('/end', {'X-View':id}, true).catch(() => {});
}
function end(send = true) {
  const old = view;
  generation++;
  starting = false;
  view = null;
  if (old) {
    clearInterval(old.heartbeat);
    if (send) release(old.id);
    video.pause();
    video.removeAttribute('src');
    video.load();
    video.muted = true;
    $('still').removeAttribute('src');
  }
  $('player').hidden = video.hidden = $('still').hidden = $('sound').hidden = true;
  $('watch').hidden = !status?.watch;
}
$('end').onclick = () => end();
async function still(active) {
  if (active.loading) return;
  active.loading = true;
  try {
    const response = await request(active.base + 'still.jpg');
    const blob = await response.blob();
    if (active !== view || active.playing) return;
    const url = URL.createObjectURL(blob);
    const image = $('still');
    image.onload = image.onerror = () => URL.revokeObjectURL(url);
    image.src = url;
    image.hidden = false;
    $('playback').textContent = 'Still at ' + time(Number(response.headers.get('X-Captured'))) +
      (active.fallback ? ' · Video unavailable' : ' · Starting video…');
  } catch {
    if (active === view && !active.playing) $('playback').textContent = 'Waiting for a fresh frame…';
  } finally { active.loading = false; }
}
$('watch').onclick = async () => {
  if (starting || view || document.hidden) return;
  notice();
  const token = ++generation;
  starting = true;
  $('watch').hidden = true;
  $('player').hidden = false;
  $('playback').textContent = 'Requesting live view…';
  $('mic').textContent = '';
  try {
    const {id} = await (await request('/live', {})).json();
    if (token !== generation || document.hidden) { release(id); return; }
    const active = view = {id, base:'/media/' + id + '/', playing:false};
    active.heartbeat = setInterval(async () => {
      if (active !== view || document.hidden) return;
      try { await request('/renew', {'X-View':id}); }
      catch { if (active === view) { end(); notice('Live check disconnected.'); } }
    }, 5000);
    still(active);
    starting = false;
    refresh();
  } catch {
    if (token === generation) { end(); notice('Could not start live view.'); }
  }
};
function updatePlayer(data) {
  const active = view;
  active.fallback = data.fallback;
  $('mic').textContent = data.audio ? 'Mac microphone on · Muting only silences this phone.' :
    data.soundListening ? 'Video only · Mic used locally for dog sounds' : 'Microphone off · Video only';
  if (data.fallback) {
    if (active.loaded) { video.pause(); video.hidden = true; }
    active.playing = false;
    $('sound').hidden = true;
    still(active);
    return;
  }
  if (!data.ready) return;
  if (active.loaded && active.audio === data.audio) return;
  active.loaded = true;
  active.audio = data.audio;
  active.playing = false;
  video.hidden = false;
  video.muted = true;
  video.src = active.base + 'master.m3u8';
  $('sound').hidden = !data.audio;
  $('sound').textContent = 'Tap for sound';
  video.play().catch(() => {
    if (active !== view) return;
    $('sound').hidden = false;
    $('sound').textContent = 'Tap to play';
  });
}
video.onplaying = () => {
  if (!view || view.fallback) return;
  view.playing = true;
  $('still').hidden = true;
  $('playback').textContent = 'Live · A few seconds behind';
};
video.onwaiting = () => {
  if (view && !view.fallback) $('playback').textContent = 'Buffering…';
};
video.onerror = () => {
  if (!view || view.fallback) return;
  end();
  notice('Video playback failed. Check your connection and try again in Safari.');
};
$('sound').onclick = async () => {
  video.muted = view?.audio ? !video.muted : true;
  try {
    await video.play();
    $('sound').hidden = !view?.audio;
    $('sound').textContent = video.muted ? 'Tap for sound' : 'Mute';
  } catch { notice('Playback is unavailable. Try restarting the live check.'); }
};
function hide() {
  dismissEnd();
  connection('Connecting');
  end();
  closePhoto();
  resetPreview();
  $('dashboard').hidden = true;
}
document.addEventListener('visibilitychange', () => document.hidden ? hide() : refresh());
window.addEventListener('pagehide', hide);
window.addEventListener('pageshow', refresh);
window.addEventListener('hashchange', openDashboard);
window.addEventListener('focus', refresh);
// An open bookmark may still show the form while another tab scans the QR.
setInterval(refresh, 2000);
openDashboard();
