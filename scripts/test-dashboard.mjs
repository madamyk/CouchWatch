// Run the bundled dashboard with a simulated Mac. Node 20+, no dependencies.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createContext, runInContext, runInNewContext } from 'node:vm';
import { setImmediate } from 'node:timers/promises';

const asset = file => readFileSync(new URL('../Resources/Web/' + file, import.meta.url), 'utf8');
const startRequests = [], voiceMessages = [], videoMessages = [];
const elements = new Map(), intervals = new Map(), events = {}, calls = [];
const element = () => ({
  style: {setProperty(key, value) { this[key] = value; }},
  addEventListener(name, callback) { this[name] = callback; },
  hidden: false, children: [], append(...items) { this.children.push(...items); },
  replaceChildren() { this.children = []; }, setAttribute(key, value) { this[key] = value; }, getAttribute(key) { return this[key]; },
  close() { this.open = false; }, showModal() { this.open = true; }, pause() {}, load() {},
  async play() { this.onplaying(); }, removeAttribute(name) { delete this[name]; }
});
for (const [, id] of asset('index.html').matchAll(/id="(\w+)"/g)) elements.set(id, element());
const $ = id => { assert.ok(elements.has(id), id); return elements.get(id); };
const landscape = {...element(), matches:false};
const document = {
  matchMedia: () => landscape,
  currentScript: {src:'https://mac.home.ts.net/app.js?v=active'},
  documentElement: element(), hidden: false, getElementById: $, createElement: element, createElementNS: element,
  addEventListener(name, callback) { events[name] = callback; }
};
let paired = false, offline = false, rejectSave = false;
let slowUpload, delayDetail, delayVolume, viewerBeforeLive, lastResumeHeader;
const state = {
  talkVolume:60, dashboardVersion:'active', canTrack: true, icon: '/apple-touch-icon.png?v=FD90BC', accent: '#FD90BC', title:'CouchWatch', sessions:[], watch: 'first', csrf: 'test-token', live: '', visits: [], fresh: true,
  now: 10000, until: 13600, last: 9999, observation: 'On couch', canExtend: true
};
async function fetch(path, options) {
  calls.push(path);
  if (offline) throw new Error("Tailscale offline");
  if (path === '/pair') {
    if (options.headers['X-Pair-Token']) {
      assert.equal(options.headers['X-Pair-Token'], 'a'.repeat(43));
      assert.equal(location.hash, '');
    } else assert.equal(options.headers['X-Pair-Code'], '12345678');
    paired = true;
  } else if (!paired) return new Response(null, {status:401});
  if (options.method === 'POST' && path !== '/pair') {
    assert.equal(options.headers['X-CSRF'], state.csrf);
    assert.equal(options.headers['X-Watch'], state.watch);
  }
  if (path === '/status') {
    assert.equal(options.headers['X-Dashboard-Version'], 'active');
    assert.equal(options.headers['X-History-Mode'], 'split');
    if (state.historyRevision) {
      const {sessions, visits, ...summary} = state;
      return Response.json(summary);
    }
    return Response.json(state);
  }
  if (path === '/history') {
    return Response.json({revision:state.historyRevision,
      sessions:state.sessions.map(({id,start,end,active}) => ({id,start,end,active}))});
  }
  if (path.startsWith('/session/')) {
    const id = path.slice('/session/'.length);
    const response = Response.json({revision:state.historyRevision,
      sessions:state.sessions.filter(s => s.id === id), visits:state.visits.filter(v => v.session === id)});
    if (delayDetail) await delayDetail;
    return response;
  }
  if (path.startsWith('/push/')) {
    assert.equal(options.headers['X-Push-Key'],state.pushKey);
    if (path === '/push/check') {
      if (failCheck) return new Response(null,{status:503});
      if (!state.pushEnabled || options.headers['X-Push-Endpoint'] !== 'https://web.push.apple.com/sample' ||
          options.headers['X-Push-Receiver'] !== 'receiver' || options.headers['X-Push-Auth'] !== 'auth') {
        return new Response(null,{status:409});
      }
    } else if (path === '/push/enable') {
      assert.equal(options.headers['X-Push-Replace'], state.pushID);
      state.pushID = 'subscription-' + subscriptions;
      assert.equal(options.headers['X-Push-Endpoint'],'https://web.push.apple.com/sample');
      assert.equal(options.headers['X-Push-Receiver'],'receiver');
      assert.equal(options.headers['X-Push-Auth'],'auth');
      state.pushEnabled = true;
    } else if (path === '/push/limit') {
      state.limitDogAlerts = options.headers['X-Push-Limit'] === 'on';
    } else if (path === '/push/mute') {
      const mode = options.headers['X-Push-Mute'];
      assert.ok(['15','60','session','off'].includes(mode));
      if (mode === 'session') assert.equal(options.headers['X-Push-Session'],state.pushSession);
      state.pushMuted = mode !== 'off';
      state.pushMutedUntil = Number(mode) ? state.now + Number(mode)*60 : undefined;
      delete state.pushResult;
    } else if (path === '/push/disable') {
      delete state.pushID;
      state.pushEnabled = false;
      state.pushKey = Buffer.alloc(65,2).toString('base64url');
      delete state.pushResult;
    } else {
      assert.equal(path,'/push/test');
      state.pushResult = 'Test scheduled. Lock your iPhone now.';
    }
    return new Response(null,{status:204});
  }
  if (rejectSave && ['/pause','/tracking'].includes(path)) {
    Object.assign(state,{watch:'',standby:null,paused:false});
    return new Response(null,{status:507});
  }
  if (path === '/pause') {
    Object.assign(state,{watch:'',remoteWatch:false,standby:'resume',standbyUntil:state.until,paused:true,soundListening:false,live:''});
    return new Response(null,{status:204});
  }
  if (['/return-to-standby','/standby/new','/standby/end','/disarm'].includes(path)) {
    if (state.paused) assert.equal(options.headers['X-Standby'], state.standby);
    if (rejectSave) {
      Object.assign(state,{watch:'',standby:null,paused:false});
      return new Response(null,{status:507});
    }
    const ready = path === '/return-to-standby' || path === '/standby/new';
    Object.assign(state,{watch:'',standby:ready ? 'fresh' : null,paused:false,defaultMinutes:ready ? 15 : null});
    return new Response(null,{status:204});
  }
  if (path.startsWith('/standby/')) {
    assert.equal(options.headers['X-Standby'], state.standby);
    if (path === '/standby/entry-alert') {
      const area = state.entryAlerts.find(item => item.id === options.headers['X-Area']);
      if (!area || rejectSave) return new Response(null,{status:409});
      area.enabled = options.headers['X-Enabled'] === 'on';
      return new Response(null,{status:204});
    }
    assert.equal(path, '/standby/start');
    startRequests.push(options.headers);
    if (state.paused) {
      assert.equal(options.headers['X-Minutes'], undefined);
      assert.equal(options.headers['X-Until'], undefined);
    } else assert.ok(!!options.headers['X-Minutes'] !== !!options.headers['X-Until']);
    assert.equal(options.headers['X-Outlines'], undefined);
    Object.assign(state, {startingWatch:true});
    return new Response(null, {status:204});
  }
  if (path === '/sound-detection') {
    const key = options.headers['X-Detector'];
    const enable = options.headers['X-Enabled'] === 'on';
    if (!state.canChangeSound || (enable && !state.microphoneAuthorized)) return new Response(null, {status:409});
    state[key] = enable;
    state.soundEnabled = state.soundListening = state.barks || state.whimpers;
    return new Response(null, {status:204});
  }
  if (path === '/tracking') {
    const value = options.headers['X-Tracking'];
    if (!['off','on'].includes(value)) return new Response(null, {status:400});
    state.tracking = value !== 'off';
  }
  if (path === '/talk-volume') {
    assert.equal(options.headers['X-View'], state.live);
    assert.equal(options.body, undefined);
    if (delayVolume) await delayVolume;
    if (rejectSave) return new Response(null,{status:503});
    state.talkVolume = Number(options.headers['X-Talk-Volume']);
    return new Response(null,{status:204});
  }
  if (path === '/talk-video-check') {
    assert.equal(options.headers['X-View'], state.live);
    return new Response(null, {status:state.videoTicket === options.headers['X-Video-Ticket'] ? 204 : 423});
  }
  if (path === '/talk-video') {
    assert.equal(options.headers['X-View'], state.live);
    assert.equal(options.headers['Content-Type'], 'video/mp4');
    assert.equal(options.headers['X-Video-Ticket'], state.videoTicket);
    assert.equal(options.body.type, 'video/mp4');
    if (slowUpload) return new Promise((resolve, reject) => {
      slowUpload.signal = options.signal;
      options.signal.addEventListener('abort', () => reject(new Error('Canceled')));
    });
    videoMessages.push(options.body);
    return new Response(null,{status:204, headers:{'X-Playback-Ms':'500'}});
  }
  if (path === '/talk') {
    assert.equal(options.headers['X-View'], state.live);
    assert.equal(options.headers['Content-Type'], 'application/octet-stream');
    voiceMessages.push(options.body);
    return new Response(null,{status:204});
  }
  if (path === '/live') {
    if (viewerBeforeLive) {
      state.live = viewerBeforeLive;
      viewerBeforeLive = null;
    }
    lastResumeHeader = options.headers['X-Resume-View'];
    if (lastResumeHeader && state.live && lastResumeHeader !== state.live) return new Response(null, {status:410});
    if (state.restartForAudio) {
      assert.equal(options.headers['X-Replace-View'], state.live);
      state.restartForAudio = false;
      state.audio = true;
    }
    state.live = 'new-view';
    return Response.json({id:state.live});
  }
  if (path === '/media/new-view/still.jpg') return new Response('still', {headers:{'X-Captured':'10000'}});
  if (path === '/end' || path === '/renew') assert.equal(options.headers['X-View'], state.live);
  if (path === '/end') state.live = '';
  return new Response(null, {status:204});
}
let reloads = 0;
const session = new Map();
const sessionStorage = {getItem: key => session.get(key), setItem: (key, value) => session.set(key, value)};
const location = {hash:'', reload() { reloads++; }}, history = {replaceState(_, __, path) {
  assert.equal(path, '/');
  location.hash = '';
}};
let subscriptions = 0, unsubscriptions = 0, activeSubscription = null, failCheck = false;
const browser = createContext({
  localStorage:sessionStorage, setTimeout, clearTimeout,
  location, history, sessionStorage,
  document, window:document, fetch, URL, AbortSignal, AbortController, atob,
  navigator:{standalone:true, serviceWorker:{
    register: async path => assert.equal(path, '/push.js'),
    ready: Promise.resolve({pushManager:{
      getSubscription:async () => activeSubscription,
      subscribe:async options => {
        assert.equal(options.userVisibleOnly,true);
        assert.equal(options.applicationServerKey.length,65);
        subscriptions++;
        document.Notification.permission = 'granted';
        return activeSubscription = {options, toJSON: () => ({endpoint:'https://web.push.apple.com/sample',keys:{auth:'auth',p256dh:'receiver'}}),
          unsubscribe: async () => { activeSubscription = null; unsubscriptions++; }};
      }
    }})
  }},
  setInterval(fn, ms) { intervals.set(ms, fn); return ms; },
  clearInterval(ms) { intervals.delete(ms); }, confirm: () => false
});
// Load classic deferred scripts in the same order as the Home Screen app.
const scripts = [...asset('index.html').matchAll(/<script defer src="\/([\w.-]+)"><\/script>/g)];
assert.equal(scripts.at(-1)?.[1], 'app.js');
for (const [, file] of scripts) {
  document.currentScript.src = 'https://mac.home.ts.net/' + file + '?v=active';
  runInContext(asset(file), browser, {filename:file});
}
await setImmediate();
assert.equal($('pair').hidden, false);
assert.equal($('connection').className, '');
$('pair').requestSubmit = () => $('pair').onsubmit({preventDefault() {}});
$('code').value = '1234567';
$('code').oninput();
assert.equal(paired, false);
$('code').value = '12345678';
$('code').oninput();
await setImmediate();
assert.equal($('dashboard').hidden, false);
assert.equal($('connection').className, 'connected');
assert.deepEqual(calls, ['/status','/pair','/status']);
assert.equal($('touchIcon').href, state.icon);
state.icon = '/apple-touch-icon.png?v=123456';
state.tracking = true;
assert.equal($('checkRate').hidden, true);
state.checkRate = {label:'2 checks per second', energy:'Higher energy', detail:'Target recognition rate'};
state.lastDetection = 9980;
state.observation = 'Francesco is on the couch';
state.visitIndicator = 'checking';
await events.pageshow();
assert.equal($('touchIcon').href, state.icon);
assert.equal($('tabIcon').href, state.icon);
assert.equal($('observation').textContent, state.observation);
assert.match($('last').textContent, /^Last check /);
assert.equal($('visitIndicator').className, 'checking');
assert.equal($('visitIndicator').hidden, false);
assert.equal($('checkRate').hidden, false);
assert.equal($('rateLabel').textContent, '2 checks per second');
assert.equal($('rateEnergy').textContent, 'Higher energy');
$('checkRate').onclick();
assert.equal($('iconHint').textContent, state.checkRate.detail);
state.checkRate.label = 'Checks every 20s';
state.checkRate.energy = 'Low energy';
state.visitIndicator = 'confirmed';
await events.pageshow();
assert.equal($('observation').textContent, 'Francesco is on the couch');
assert.equal($('visitIndicator').className, 'confirmed');
assert.equal($('rateLabel').textContent, 'Checks every 20s');
assert.equal($('rateEnergy').textContent, 'Low energy');
assert.equal($('iconHint').hidden, false);
$('checkRate').onclick();
assert.equal($('visitIndicator')['aria-label'], 'Visit confirmed');
for (const [name, description] of [['likelyPresent','Likely still here'],['notDetected','Dog not detected'],['outside','Dog outside marked areas'],['unavailable','Detection unavailable']]) {
  state.visitIndicator = name;
  await events.pageshow();
  assert.equal($('visitIndicator').hidden, false);
  assert.equal($('visitIndicator')['aria-label'], description);
  assert.equal($('visitIndicator').children.length, 1);
  assert.equal($('visitIndicator').children[0].class, 'statusIcon ' + name);
  if (name !== 'notDetected') assert.ok($('visitIndicator').children[0].children.at(-1).d.length > 10);
  $('visitIndicator').onclick();
  assert.equal($('iconHint').hidden, false);
  assert.ok($('iconHint').textContent.length > 10);
  $('visitIndicator').onclick();
  assert.equal($('iconHint').hidden, true);
}
assert.equal($('connection').className, 'connected');
state.visitIndicator = 'notDetected';
state.dogName = ' Zara ';
state.observation = 'Zara not detected';
await events.pageshow();
assert.equal($('observation').textContent, 'Zara not detected');
assert.equal($('visitIndicator')['aria-label'], 'Zara not detected');
$('visitIndicator').onclick();
assert.match($('iconHint').textContent, /find Zara\./);
state.dogName = '';
state.observation = 'Dog not detected';
await events.pageshow();
assert.equal($('iconHint').hidden, true);
assert.equal($('visitIndicator')['aria-label'], 'Dog not detected');
state.fresh = false;
await events.pageshow();
assert.equal($('checkRate').hidden, true);
assert.equal($('visitIndicator').hidden, true);
state.fresh = true;
state.lastDetection = 0;
state.tracking = false;
state.observation = 'Camera only';
await events.pageshow();
assert.equal($('checkRate').hidden, true);
delete state.checkRate;
assert.equal($('observation').textContent, state.observation);
assert.equal($('visitIndicator').hidden, true);
assert.equal($('visitIndicator')['aria-label'], undefined);
delete state.visitIndicator;
assert.match($('until').textContent, /^Camera on until /);
assert.match($('last').textContent, /^Last frame /);
assert.equal($('disarm').textContent, 'End session');
assert.equal($('pause').hidden, false);
assert.equal(document.documentElement.style['--accent'], '#FD90BC');
assert.equal($('trackingRow').hidden, false);
assert.equal($('trackingRow').open, false);
$('trackingRow').open = true;
assert.equal($('tracking').checked, false);
assert.equal($('trackingNote').hidden, true);
$('tracking').checked = true;
await $('tracking').onchange();
assert.equal(state.tracking, true);
assert.equal($('trackingNote').hidden, false);
assert.equal($('tracking').disabled, false);
assert.equal(state.live, '');
$('tracking').checked = false;
await $('tracking').onchange();
assert.equal(state.tracking, false);
assert.equal($('permissionHint').hidden, false);
assert.equal($('barks').disabled, true);
Object.assign(state, {microphoneAuthorized:true, canChangeSound:true});
await events.pageshow();
assert.equal($('permissionHint').hidden, true);
assert.equal($('barks').disabled, false);
for (const key of ['barks','whimpers']) {
  $(key).checked = true;
  await $(key).onchange();
  assert.equal(state[key], true);
}
assert.equal($('trackingRow').open, true);
state.saveSoundClips = true;
await events.pageshow();
$('soundStatus').onclick();
await events.pageshow();
assert.match($('iconHint').textContent, /barking, whimpering and howling/);
assert.match($('iconHint').textContent, /five seconds/);
delete state.saveSoundClips;
assert.equal($('iconHint').hidden, false);
state.microphoneAuthorized = false;
for (const key of ['barks','whimpers']) {
  $(key).checked = false;
  await $(key).onchange();
  assert.equal(state[key], false);
  assert.equal($(key).disabled, true);
}
assert.equal($('iconHint').hidden, true);
assert.equal($('soundStatus').hidden, true);
$('barks').checked = true;
await $('barks').onchange();
assert.equal($('barks').checked, false);
assert.equal($('notice').hidden, false);
state.watch = '';
await events.pageshow();
assert.equal($('trackingRow').hidden, true);
assert.equal($('trackingRow').open, false);
state.watch = 'first';
await events.pageshow();
assert.equal($('watch').disabled, false);
assert.equal(elements.has('finish'), false);
let locks = 0;
browser.navigator.wakeLock = {async request(type) {
  assert.equal(type, 'screen');
  locks++;
  return {async release() { locks--; }};
}};
const expanded = () => document.documentElement.getAttribute('data-fullscreen') !== undefined;
await $('watch').onclick();
await setImmediate();
assert.ok(calls.includes('/media/new-view/still.jpg'));
assert.equal($('still').hidden, false);
assert.match($('playback').textContent, /^Still · /);
assert.equal($('loading').hidden, false);
state.ready = state.audio = true;
await events.pageshow();
assert.equal($('video').src, '/media/new-view/master.m3u8');
assert.ok($('video').muted);
assert.equal($('loading').hidden, true);
assert.equal($('playback').getAttribute('data-state'), 'live');
assert.equal(locks, 1);
assert.equal(expanded(), false);
$('fullscreen').onclick();
assert.equal(expanded(), true);
events.keydown({key:'Escape'});
assert.equal(expanded(), false);
$('photo').showModal();
landscape.matches = true;
landscape.change();
assert.equal(expanded(), false, 'Rotation must keep the modal photo and its close button visible');
assert.equal($('photo').open, true);
$('photo').close();
landscape.matches = false;
landscape.change();
landscape.matches = true;
landscape.change();
assert.equal(expanded(), true);
assert.equal($('fullscreen')['aria-label'], 'Exit full screen');
$('fullscreen').onclick();
await events.pageshow();
assert.equal(expanded(), false, 'A status poll respects manual exit in landscape');
$('fullscreen').onclick();
landscape.matches = false;
landscape.change();
assert.equal(expanded(), false);
assert.equal(locks, 1);
$('video').onwaiting();
assert.equal($('loading').hidden, false);
assert.equal($('playback').getAttribute('data-state'), 'busy');
await events.pageshow();
assert.equal($('loading').hidden, false, 'A status poll cannot end buffering');
$('video').onplaying();
assert.equal($('loading').hidden, true);
assert.equal($('playback').textContent, 'Live');
assert.equal($('sound').hidden, false);
assert.equal($('soundLabel').textContent, 'Unmute');
assert.equal($('sound').getAttribute('data-action'), 'unmute');
assert.equal($('sound').getAttribute('aria-label'), 'Unmute live audio');
$('tracking').checked = true;
await $('tracking').onchange();
state.microphoneAuthorized = true;
await events.pageshow();
$('barks').checked = true;
await $('barks').onchange();
assert.equal(state.barks, true);
assert.equal(state.tracking, true);
assert.equal(state.live, 'new-view');
await $('sound').onclick();
assert.equal($('video').muted, false);
assert.equal($('soundLabel').textContent, 'Mute');
assert.equal($('sound').getAttribute('data-action'), 'mute');
assert.equal($('sound').getAttribute('aria-label'), 'Mute live audio');
await events.pageshow();
assert.equal($('video').muted, false, 'Regular status polls preserve playback');
await $('sound').onclick();
assert.equal($('video').muted, true);
assert.equal($('soundLabel').textContent, 'Unmute');
assert.equal($('sound').getAttribute('data-action'), 'unmute');
assert.equal($('sound').getAttribute('aria-label'), 'Unmute live audio');
assert.equal(state.barks, true);
await $('sound').onclick();
// Hold, cancel, release, hit the hard limit, and leave the page mid-recording.
assert.equal($('talkPanel').hidden, false);
let stops = 0, clockMs = 0, recorder;
const talk = $('talk'), volume = $('talkVolume');
assert.equal(elements.has('talkPreview'), false);
assert.equal(elements.has('talkOutput'), false);
const talkUI = () => [talk.disabled, talk.getAttribute('data-state'), $('talkLabel').textContent, $('talkHint').textContent];
const idleTalk = talkUI();
assert.equal(volume.value, '60');
volume.value = '72';
volume.oninput();
await events.pageshow();
assert.equal($('talkPercent').textContent, '72%', 'Polling does not move the slider while dragging');
assert.equal(state.talkVolume, 60);
let finishSave;
delayVolume = new Promise(resolve => { finishSave = resolve; });
const saving = volume.onchange();
assert.deepEqual(talkUI(), idleTalk, 'Saving does not replace the talk label or instructions');
assert.equal(volume.disabled, false);
for (const value of ['38','56']) {
  volume.value = value;
  volume.oninput();
  volume.onchange();
}
volume.value = '82';
volume.oninput();
volume.onpointercancel();
await events.pageshow();
assert.equal(volume.value, '56');
assert.deepEqual(talkUI(), idleTalk);
finishSave();
delayVolume = null;
await saving;
assert.equal(state.talkVolume, 56);
assert.deepEqual(talkUI(), idleTalk);
assert.equal(voiceMessages.length, 0);
state.talkVolume = 48;
await events.pageshow();
assert.equal(volume.value, '48', 'Mac settings sync to the iPhone');
volume.value = '85';
volume.oninput();
rejectSave = true;
await volume.onchange();
rejectSave = false;
assert.match($('talkPercent').textContent, /Not saved/);
assert.deepEqual(talkUI(), idleTalk);
assert.equal(volume.value, '48');
assert.equal(talk.disabled, false);
const finger = {pointerType:'touch', isPrimary:true, button:0, pointerId:3, clientX:40, clientY:20};
talk.setPointerCapture = () => {};
talk.getBoundingClientRect = () => ({top:0, bottom:54, left:0, right:300});
const stream = {
  getTracks: () => [{stop() { stops++; }}],
  getAudioTracks: () => [{}]
};
browser.navigator.mediaDevices = {getUserMedia: async () => stream};
// A touch-down in Safari can open the mic without allowing live playback.
browser.AudioContext = class { resume() { return new Promise(() => {}); } };
browser.Blob = Blob;
browser.performance = {now: () => clockMs};
document.MediaRecorder = browser.MediaRecorder = class {
  static isTypeSupported(type) { return type === 'audio/mp4' || type === 'video/mp4'; }
  constructor(source, options) {
    if (source === stream) assert.equal(options.mimeType, 'audio/mp4');
    else {
      assert.equal(source, selfieStream);
      assert.equal(options.mimeType, 'video/mp4');
    }
    recorder = this;
  }
  start() {
    this.state = 'recording';
    this.startMs = clockMs;
    queueMicrotask(() => this.onstart());
  }
  stop() {
    this.state = 'inactive';
    const samples = new Float32Array((clockMs - this.startMs) * 24).fill(this.silent ? 0 : 42 / 32767);
    queueMicrotask(() => {
      this.ondataavailable({data:new Blob([samples])});
      this.onstop();
    });
  }
};
document.OfflineAudioContext = browser.OfflineAudioContext = class {
  constructor(channels, length, rate) { assert.equal(rate, 24000); }
  async decodeAudioData(data) { return {getChannelData: () => new Float32Array(data)}; }
};
const hold = async () => {
  talk.onpointerdown(finger);
  await setImmediate();
  assert.equal($('video').muted, true);
  assert.equal($('sound').disabled, true);
};
const speak = ms => {
  clockMs += ms;
  intervals.get(250)();
};
const permission = browser.navigator.mediaDevices.getUserMedia;
browser.navigator.mediaDevices.getUserMedia = async () => { throw {name:'NotAllowedError'}; };
talk.onpointerdown(finger);
await setImmediate();
assert.match($('talkHint').textContent, /Allow microphone access/);
assert.equal($('video').muted, false);
assert.equal($('sound').disabled, false);
browser.navigator.mediaDevices.getUserMedia = permission;
await hold();
speak(400);
talk.onpointermove({...finger, clientY:-10});
talk.onpointerup(finger);
assert.equal(voiceMessages.length, 0);
assert.equal(stops, 1);
assert.equal($('video').muted, false);
talk.onpointerdown(finger);
talk.onpointerup(finger);
await setImmediate();
assert.equal(stops, 2, 'Late microphone permission must release the stream');
assert.equal(voiceMessages.length, 0);
const timers = new Map();
browser.setTimeout = (fn, delay) => { timers.set(delay, fn); return delay; };
browser.clearTimeout = id => timers.delete(id);
delayVolume = new Promise(resolve => { finishSave = resolve; });
const beforeSave = talkUI();
volume.value = '68';
volume.oninput();
volume.onchange();
assert.deepEqual(talkUI(), beforeSave);
await hold();
assert.equal(volume.disabled, true);
speak(500);
assert.equal($('talkLabel').textContent, 'Recording · 10s');
talk.onpointerup(finger);
await setImmediate();
assert.equal(voiceMessages.length, 0, 'Wait for the requested volume before sending');
finishSave();
delayVolume = null;
await setImmediate();
assert.equal(state.talkVolume, 68);
assert.equal(voiceMessages[0].length,24000);
assert.equal(voiceMessages[0][0],42);
assert.equal($('video').muted,false);
assert.equal(talk.disabled,true);
timers.get(650)();
await hold();
speak(10020);
assert.equal($('talkLabel').textContent, 'Recording · 1s');
timers.get(10000)();
talk.onpointerup(finger);
await setImmediate();
assert.equal(voiceMessages.length,2);
assert.equal(voiceMessages[1].length,480000);
timers.get(10150)();
await hold();
recorder.silent = true;
speak(500);
talk.onpointerup(finger);
await setImmediate();
assert.match($('talkHint').textContent,/No audio captured/);
assert.equal(voiceMessages.length,2);
assert.equal(talk.disabled,false);
// Locked controls explain the restriction without opening the camera.
const toggle = $('videoToggle');
state.videoState = 'locked';
await events.pageshow();
assert.equal(toggle.getAttribute('aria-disabled'), 'true');
await toggle.onclick();
assert.ok($('videoHelp').open);
assert.match($('videoReason').textContent, /locked/);
$('closeVideoHelp').onclick();
assert.equal($('videoHelp').open, false);
state.videoState = 'ready';
state.videoTicket = 'first-ticket';
await events.pageshow();
assert.equal(toggle.getAttribute('aria-disabled'), 'false');
state.videoTicket = 'changed-before-open';
await toggle.onclick();
assert.equal(toggle.getAttribute('aria-disabled'), 'true');
assert.match($('talkHint').textContent, /Video canceled/);
await events.pageshow();
let cameraStops = 0, cameraOpens = 0;
const cameraTrack = kind => ({kind, readyState:'live', enabled:true, muted:false, stop() { cameraStops++; }});
const micTrack = cameraTrack('audio'), videoTrack = cameraTrack('video');
const selfieStream = {getTracks:() => [micTrack, videoTrack], getAudioTracks:() => [micTrack]};
$('selfie').play = async () => {};
browser.navigator.mediaDevices.getUserMedia = async constraints => {
  assert.equal(constraints.video.facingMode, 'user');
  cameraOpens++;
  return selfieStream;
};
await toggle.onclick();
assert.equal(micTrack.enabled, false);
assert.equal($('selfie').srcObject, selfieStream);
assert.equal($('talkLabel').textContent, 'Hold to record video');
await hold();
assert.equal(micTrack.enabled, true);
speak(500);
state.videoState = 'locked';
state.videoTicket = null;
await events.pageshow();
talk.onpointerup(finger);
await setImmediate();
assert.equal(videoMessages.length, 0);
assert.equal(cameraStops, 2);
assert.equal($('selfie').srcObject, null);
assert.match($('talkHint').textContent, /Video canceled/);
state.videoState = 'ready';
state.videoTicket = 'second-ticket';
await events.pageshow();
await setImmediate();
assert.equal(cameraOpens, 2, 'Unlock restores the selected preview');
assert.equal(session.get('couchwatch.talk.video'), '1');
assert.equal(timers.has(30000), false, 'The startup timeout cannot expire a ready preview');
await hold();
speak(500);
talk.onpointerup(finger);
await setImmediate();
assert.equal(videoMessages.length, 1);
assert.equal(cameraStops, 2);
assert.equal(micTrack.enabled, false);
assert.equal(toggle.getAttribute('aria-pressed'), 'true');
assert.equal($('talkLabel').textContent, 'Playing on Mac');
timers.get(650)();
assert.equal($('talkLabel').textContent, 'Hold to record video');
assert.equal($('selfie').srcObject, selfieStream);
await hold();
assert.equal(micTrack.enabled, true);
speak(500);
talk.onpointerup(finger);
await setImmediate();
assert.equal(videoMessages.length, 2, 'A second hold records video without toggling again');
assert.equal(micTrack.enabled, false);
timers.get(650)();
await hold();
talk.onpointermove({...finger, clientY:-10});
talk.onpointerup(finger);
await setImmediate();
assert.equal(cameraStops, 2);
assert.equal(cameraOpens, 2, 'Repeated holds reuse the same preview stream');
assert.equal($('selfie').srcObject, selfieStream);
assert.equal(micTrack.enabled, false);
assert.equal(toggle.getAttribute('aria-pressed'), 'true');
await toggle.onclick();
assert.equal(session.get('couchwatch.talk.video'), '0');
assert.equal(cameraStops, 4);
assert.equal($('talkLabel').textContent, 'Hold to talk');
await events.pageshow();
assert.equal($('selfie').srcObject, null);
await toggle.onclick();
videoTrack.onmute();
await events.pageshow();
await setImmediate();
assert.equal(cameraOpens, 3, 'A camera interruption does not start a permission retry loop');
assert.equal($('selfie').srcObject, null);
await toggle.onclick();
videoTrack.muted = true; // State changed with the event still queued.
talk.onpointerdown(finger);
await setImmediate();
assert.equal($('selfie').srcObject, null);
videoTrack.muted = false;
await toggle.onclick();
talk.onpointerdown(finger);
micTrack.onmute(); // Before MediaRecorder.onstart.
await setImmediate();
assert.equal($('selfie').srcObject, null);
await toggle.onclick();
await hold();
speak(500);
micTrack.muted = true;
talk.onpointerup(finger);
await setImmediate();
micTrack.muted = false;
assert.equal(videoMessages.length, 2);
assert.equal($('selfie').srcObject, null);

slowUpload = {};
await toggle.onclick();
await hold();
speak(500);
talk.onpointerup(finger);
await setImmediate();
assert.equal(slowUpload.signal.aborted, false);
state.videoState = 'locked';
state.videoTicket = null;
await events.pageshow();
assert.equal(slowUpload.signal.aborted, true);
assert.match($('talkHint').textContent, /canceled/);
slowUpload = null;
assert.match(asset('style.css'), /#selfie\s*\{[^}]*object-fit:contain/);
assert.equal(videoMessages.length, 2);
browser.navigator.mediaDevices.getUserMedia = permission;
console.log('Video preview, lock explanation, interrupted recording, send and cancel passed.');
browser.setTimeout = setTimeout;
browser.clearTimeout = clearTimeout;
await hold();
speak(400);
await intervals.get(5000)();
assert.equal(calls.at(-1), '/renew');
$('fullscreen').onclick();
document.hidden = true;
events.visibilitychange();
events.pagehide();
assert.equal(expanded(), false);
assert.equal(locks, 0);
talk.onpointerup(finger);
assert.equal(stops, 6);
assert.equal(voiceMessages.length, 2);
assert.equal($('talkPanel').hidden, true);
assert.equal($('connection').className, '');
assert.equal(calls.at(-1), '/end');
assert.equal($('video').src, undefined);
assert.equal(intervals.has(5000), false);
assert.equal($('dashboard').hidden, true);
document.hidden = false;
offline = true;
await events.pageshow();
assert.equal($('connection').textContent, 'Offline');
assert.equal($('connection').className, '');
assert.equal($('pair').hidden, true);
assert.equal($('linkState').hidden, false);
assert.match($('linkTitle').textContent, /Reconnecting/);
assert.equal($('retryLink').hidden, true);
await intervals.get(2000)();
await intervals.get(2000)();
assert.equal($('linkState').className, 'disconnected');
assert.equal($('retryLink').hidden, false);
assert.match($('lastContact').textContent, /Last connected/);
await $('retryLink').onclick();
assert.equal($('retryLink').hidden, true);
offline = false;
intervals.get(2000)();
await setImmediate();
assert.equal($('dashboard').hidden, false);
assert.equal($('connection').className, 'connected');
assert.equal($('linkState').hidden, true);
assert.equal(calls.filter(p => p === '/pair').length, 1);
assert.equal(calls.filter(p => p === '/live').length, 2, 'Resume once after connectivity returns');
assert.equal(expanded(), true);
assert.equal(locks, 1);
assert.equal($('video').muted, true);
await events.focus();
assert.equal(calls.filter(p => p === '/live').length, 2);
state.videoState = 'ready';
state.videoTicket = 'resumed-ticket';
slowUpload = {};
browser.navigator.mediaDevices.getUserMedia = async () => selfieStream;
await events.pageshow();
await setImmediate();
assert.equal($('selfie').srcObject, selfieStream, 'Video preference survives a new live view');
await hold();
speak(500);
talk.onpointerup(finger);
await setImmediate();
assert.equal(slowUpload.signal.aborted, false);
$('end').onclick();
assert.equal(slowUpload.signal.aborted, true, 'Closing a live check aborts pending uploads');
assert.equal($('selfie').srcObject, null);
assert.equal(session.get('couchwatch.talk.video'), '1');
slowUpload = null;
browser.navigator.mediaDevices.getUserMedia = permission;
assert.equal(locks, 0);
document.hidden = true;
events.visibilitychange();
document.hidden = false;
await events.visibilitychange();
assert.equal(state.live, '', 'Explicitly closed previews stay closed');
browser.navigator.wakeLock.request = async () => { throw new Error('Power saving'); };
landscape.matches = true;
browser.navigator.mediaDevices.getUserMedia = async () => selfieStream;
await $('watch').onclick();
assert.equal(expanded(), true);
await setImmediate();
assert.equal($('selfie').srcObject, selfieStream);
await toggle.onclick();
browser.navigator.mediaDevices.getUserMedia = permission;
assert.equal($('video').muted, true, 'A new live check always starts muted');
assert.equal($('sound').getAttribute('data-action'), 'unmute');
const play = $('video').play;
$('video').play = async () => { throw new Error('Playback blocked'); };
await $('sound').onclick();
assert.equal($('soundLabel').textContent, 'Tap to play');
assert.equal($('loading').hidden, true, 'Play and loading overlays never overlap');
assert.equal($('sound').getAttribute('data-action'), 'play');
$('video').play = play;
await $('sound').onclick();
assert.equal($('sound').getAttribute('data-action'), 'mute');
state.audio = false;
state.liveSoundOff = true;
await events.pageshow();
assert.equal($('video').muted, true);
assert.equal($('sound').hidden, true);
assert.equal(elements.has('mic'), false);
state.liveSoundOff = false;
state.restartForAudio = true;
await events.pageshow();
await setImmediate();
await events.pageshow();
assert.equal($('sound').hidden, false);
assert.equal($('video').muted, true);
await $('sound').onclick();
assert.equal($('video').muted, false);
$('video').onerror();
assert.equal($('video').src, '/media/new-view/video/index.m3u8');
assert.equal($('video').muted, true);
assert.equal($('sound').hidden, true);
state.fallback = true;
await events.pageshow();
assert.equal($('sound').hidden, true);
assert.equal($('video').hidden, true);
await setImmediate();
assert.equal($('playback').getAttribute('data-state'), 'still');
assert.equal($('loading').hidden, true);
const sessionBeforeClose = state.watch;
$('end').onclick();
assert.equal(calls.at(-1), '/end');
assert.equal(state.watch, sessionBeforeClose);
assert.equal($('player').hidden, true);
assert.equal($('watch').hidden, false);
state.fallback = false;
assert.equal(expanded(), false);
let grant;
browser.navigator.wakeLock.request = () => new Promise(resolve => { grant = resolve; });
await $('watch').onclick();
await setImmediate();
$('end').onclick();
let released = false;
grant({async release() { released = true; }});
await setImmediate();
assert.equal(released, true, 'A late wake lock cannot outlive the preview');
landscape.matches = false;
delete browser.navigator.wakeLock;
await $('watch').onclick();
await setImmediate();
document.hidden = true;
events.visibilitychange();
document.hidden = false;
await events.visibilitychange();
await setImmediate();
assert.equal(state.live, 'new-view', 'Returning directly resumes the stream');
async function returnWithStaleCamera() {
  document.hidden = true;
  events.visibilitychange();
  state.fresh = false;
  document.hidden = false;
  await events.visibilitychange();
  assert.equal(state.live, '', 'Wait until frames are fresh');
}
await returnWithStaleCamera();
state.fresh = true;
await intervals.get(2000)();
await setImmediate();
assert.equal(state.live, 'new-view', 'A temporary stale frame must not cancel resume');
let now = Date.now();
browser.Date = class extends Date { static now() { return now; } };
await returnWithStaleCamera();
now += 11000;
state.fresh = true;
await intervals.get(2000)();
await setImmediate();
assert.equal(state.live, '', 'Do not reopen a preview after the recovery window');
browser.Date = Date;
await $('watch').onclick();
await setImmediate();
document.hidden = true;
events.visibilitychange();
viewerBeforeLive = 'newer-viewer';
document.hidden = false;
await events.visibilitychange();
await setImmediate();
assert.equal(lastResumeHeader, 'new-view', 'Resume must identify the original viewer');
assert.equal(state.live, 'newer-viewer', 'A viewer started between status and resume must keep streaming');
assert.equal($('player').hidden, true);
state.live = '';
await $('watch').onclick();
await setImmediate();
assert.equal($('video').muted, true);
document.hidden = true;
events.visibilitychange();
state.live = 'other-viewer';
document.hidden = false;
await events.visibilitychange();
assert.equal(state.live, 'other-viewer', 'Resuming must not take over another live preview');
assert.equal($('player').hidden, true);
state.live = '';
await $('watch').onclick();
await setImmediate();
document.hidden = true;
events.visibilitychange();
document.hidden = false;
const previousWatch = state.watch;
state.watch = 'another-session';
await events.visibilitychange();
assert.equal(state.live, '', 'Never resume into a different monitoring session');
state.watch = previousWatch;
await events.pageshow();
console.log('Dashboard pairing, live controls, audio changes, cleanup and reconnect passed.');

assert.equal($('battery').hidden, true);
state.battery = {percent: 9, low: true};
await events.pageshow();
assert.equal($('battery').hidden, false);
assert.equal($('batteryLevel').textContent, 'Mac 9%');
assert.equal($('batteryWarning').hidden, false);
assert.equal($('battery').getAttribute('aria-label'), 'Mac battery 9%');
delete state.battery;
await intervals.get(2000)();
assert.equal($('battery').hidden, true);
assert.equal($('batteryWarning').hidden, true);
state.battery = {percent: 10, low: false};
await events.pageshow();
assert.equal($('battery').hidden, false);
assert.equal($('batteryWarning').hidden, true);
assert.equal($('batteryLevel').textContent, 'Mac 10%');
delete state.battery;
state.sessions = null;
await events.pageshow();
assert.equal($('connection').textContent, 'Dashboard error');
assert.doesNotMatch($('notice').textContent, /unreachable/);
state.sessions = [];
await events.pageshow();
assert.equal($('connection').textContent, 'Connected');
assert.equal($('notice').hidden,true);

assert.equal($('timeline').hidden, true);
state.visits = [{ id:'example', session:'test', area:'Bed', icon:'dogBed', exitPhoto:true, color:'#FFEAC1', start:9910, end:9940, duration:30, reason:'exit', offset:0.25, width:0.5 }];
state.sessions = [{id:'test', start:9895, end:9955, areas:[{name:'Bed', icon:'dogBed', color:'#FFEAC1', seconds:30, fraction:.5}]}];
await events.pageshow();
assert.equal($('timeline').hidden, false);
const bar = $('bars').children[0];
const entryButton = $('visits').children[0].children[1], total = $('totals').children[0];
const visitIcon = $('visits').children[0].children[2];
assert.equal(visitIcon.style.color, '#FFEAC1');
assert.ok(visitIcon.children[0].d);
assert.equal(total.children[0].children[0].children[0].d, visitIcon.children[0].d);
state.sessions[0].end += 2;
state.visits[0].duration += 2;
state.visits[0].width = 0.6;
await intervals.get(2000)();
assert.equal($('bars').children[0],bar);
// Rounded SVG paths mark the right and left edges with quadratic curves.
function checkBarEdges(path, left, right) {
  assert.ok(path.d.includes('Q' + left + ' 37 '), 'Expected left edge at ' + left);
  assert.ok(path.d.includes('Q' + right + ' 7 '), 'Expected right edge at ' + right);
}
checkBarEdges(bar, 90, 306);
assert.equal($('visits').children[0].children[1],entryButton);
assert.equal($('totals').children[0],total);
assert.match($('visits').children[0].children[0].children[0].textContent,/32s/);
state.sessions[0].end -= 2;
state.visits[0].duration -= 2;
state.visits[0].width = 0.5;
await intervals.get(2000)();
checkBarEdges(bar, 90, 270);
bar.onclick();
assert.equal($('photo').open, true);
assert.equal($('evidence').src, '/photo/example');
assert.ok($('caption').textContent.includes('30s'));
$('slider').value = '45';
$('slider').oninput();
assert.equal($('snapshot').hidden, true);
assert.equal($('snapshot').src, undefined);
assert.equal($('visits').children[0].children.length, 3);
assert.equal($('entryNav').hidden, true);
const thumbnail = entryButton.children[0];
assert.equal(thumbnail.src, '/thumbnail/example');
assert.equal(thumbnail.loading, 'lazy');
thumbnail.onerror();
assert.equal(entryButton.textContent, 'Entry');
assert.equal($('totals').children[0].children[1].textContent, '30s · 50%');
state.sessions[0].outside = [];
state.sessions[0].areas.push({id:'outside', name:'Other place', color:'#88A8E8', seconds:0, fraction:0},
  {id:'unknown', name:'Not detected', seconds:30, fraction:.5});
await events.pageshow();
assert.equal($('totals').children.length, 2);
assert.equal($('totals').children[1].children[0].children[0].class, 'statusIcon notDetected');
assert.match($('from').textContent, /^\d\d:\d\d:\d\d$/);
state.sessions[0].areas[1].seconds = 5;
await events.pageshow();
assert.equal($('totals').children[1].children[0].textContent, 'Other place');
assert.equal($('totals').children[1].style['--area'], '#88A8E8');
assert.equal($('totals').children[2].children[0].children[0].class, 'statusIcon notDetected');
// Restore the legacy session without separate outside readings.
delete state.sessions[0].outside;
state.sessions[0].areas.length = 1;
const rowOutcome = () => $('visits').children[0].children[0].children[2].textContent;
assert.equal(rowOutcome(), 'Left area');
state.visits[0].reason = 'lost';
state.visits[0].exitPhoto = false;
await events.pageshow();
assert.equal($('visits').children[0].children[0].children.length, 2);
$('slider').value = '45';
$('slider').oninput();
assert.equal($('snapshot').hidden, true);
assert.equal($('snapshot').src, undefined);
assert.ok($('change').textContent.includes('Bed · Last sighting'));
state.visits[0].entryTitle = 'Moved from Couch to Bed';
state.visits.push({id:'couch', session:'test', area:'Couch', start:9896, end:9910, duration:14,
  offset:1/60, width:14/60, reason:'exit', move:true, outcome:'Moved to Bed', exitPhoto:true, color:'#82EBC4'});
await events.pageshow();
assert.equal($('slider').max, '60');
const connector = $('visits').children[1];
assert.equal(connector.className, 'between transfer');
assert.deepEqual(connector.children.map(span => span.textContent ?? span.children[1]), ['Couch', 'to', 'Bed']);
assert.equal($('visits').children[2].children.length, 3);
assert.equal($('visits').children[2].children[0].children.length, 2);
connector.onclick();
assert.equal($('evidence').src, '/photo/example');
assert.ok($('caption').textContent.includes('Moved from Couch to Bed'));
assert.equal($('entryNav').hidden, false);
assert.equal($('entryPosition').textContent, '2 of 2');
assert.equal($('nextEntry').disabled, true);
$('expandPhoto').onclick();
assert.equal($('photo').className, 'expanded');
$('previousEntry').onclick();
assert.equal($('evidence').src, '/photo/couch');
assert.equal($('previousEntry').disabled, true);
assert.equal($('nextEntry').disabled, false);
assert.equal($('entryPosition').textContent, '1 of 2');
$('nextEntry').onclick();
assert.equal($('evidence').src, '/photo/example');
assert.equal($('photo').className, 'expanded');
$('photo').oncancel({preventDefault() {}});
assert.equal($('photo').open, true);
assert.equal($('expandPhoto')['aria-pressed'], 'false');
$('slider').value = '15';
$('slider').oninput();
assert.ok($('change').textContent.includes('Moved from Couch to Bed'));
assert.equal($('snapshot').src, '/photo/example');
state.dogName = ' Francis ';
Object.assign(state.visits[0], {entryTitle:'Entered Bed', gapDuration:'12s'});
Object.assign(state.visits[1], {move:false, end:9898, duration:2, outcome:'Left Couch'});
await events.pageshow();
assert.equal($('slider').max, '60');
$('slider').value = '11.5';
$('slider').oninput();
assert.equal($('snapshot').hidden, true);
assert.ok($('change').textContent.includes('No recorded visit'));
state.sessions[0].outside = [[9904,9908]];
state.sessions[0].outsideColor = '#88A8E8';
await events.pageshow();
checkBarEdges($('bars').children[0], 54, 78);
assert.equal($('bars').children[0].fill, '#88A8E8');
$('slider').value = '11.5';
$('slider').oninput();
assert.ok($('change').textContent.includes('Other place'));
assert.equal($('snapshot').hidden, true);
$('slider').value = '6';
$('slider').oninput();
assert.ok($('change').textContent.includes('Not detected'));
assert.equal($('snapshot').hidden, true);
delete state.sessions[0].outside;
delete state.sessions[0].outsideColor;
$('slider').value = '33.7';
$('slider').oninput();
assert.equal($('snapshot').src, '/photo/example');
assert.equal($('slider').value, '33.7');
assert.equal($('visits').children[1].className, 'between gap');
const gapText = () => $('visits').children[1].children.map(node => node.textContent ?? node).join('');
assert.equal(gapText(), 'Francis away for 12s');
state.dogName = '  ';
await events.pageshow();
assert.equal(gapText(), 'Away for 12s');
assert.equal($('visits').children[2].children[0].children[2].textContent, 'Left Couch');
state.visits.pop();
state.sessions.unshift({id:'empty', start:9960, end:9990, areas:[]});
await events.pageshow();
assert.equal($('bars').children.length, 0);
assert.equal($('playhead').style.left, '0%');
$('sessions').value = 'test';
$('sessions').onchange();
assert.equal($('bars').children.length, 1);
state.visits = [];
state.sessions = [];
await events.pageshow();
assert.equal($('photo').open, false);
assert.equal($('timeline').hidden, true);
assert.equal($('evidence').src, undefined);
const priorSessions = state.sessions;
state.sessions = [{id:'long', start:1000, end:9800, areas:[
  {name:'Bed',seconds:0,fraction:0}, {name:'Couch',seconds:3720,fraction:.42},
  {name:'Other place',seconds:0,fraction:0}, {name:'Not detected',seconds:5080,fraction:.58}
]}];
await events.pageshow();
assert.equal($('totals').children.length, 2);
assert.equal($('totals').children[0].children[1].textContent, '1h 2m · 42%');
assert.equal($('totals').children[1].children[1].textContent, '1h 25m · 58%');
assert.match($('from').textContent, /^\d\d:\d\d$/);
assert.match($('through').textContent, /^\d\d:\d\d$/);
state.sessions = priorSessions;
await events.pageshow();
console.log('Visit graph, tap preview and expiry passed.');

state.historyRevision = 'first';
state.sessions = [{id:'today',start:9000,end:9999,areas:[],active:true},
                  {id:'earlier',start:8000,end:8555,areas:[],active:false}];
async function pollAndRender() {
  await intervals.get(2000)();
  await setImmediate();
}
const firstSplit = calls.length;
await pollAndRender();
await pollAndRender();
assert.deepEqual(calls.slice(firstSplit), ['/status','/history','/session/today','/status','/session/today']);
$('sessions').value = 'earlier';
await $('sessions').onchange();
assert.equal(calls.at(-1), '/session/earlier');
const completed = calls.length;
for (let i = 0; i < 50; i++) await pollAndRender();
assert.deepEqual(calls.slice(completed), Array(50).fill('/status'));
let resumeRead;
delayDetail = new Promise(resolve => { resumeRead = resolve; });
$('sessions').value = '';
const stale = $('sessions').onchange();
await setImmediate();
assert.equal(calls.at(-1), '/session/today');
state.sessions = [];
state.historyRevision = 'archived';
await pollAndRender();
assert.equal($('sessions').hidden, true);
assert.equal($('timeline').hidden, true);
resumeRead();
await stale;
assert.equal($('timeline').hidden, true);
assert.equal($('sessions').hidden, true);
delayDetail = undefined;
delete state.historyRevision;
console.log('Incremental history, selection, repeated polls and late archive responses passed.');

paired = false;
await events.pageshow();
assert.equal($('pair').hidden, false);
assert.equal($('connection').className, '');
paired = true;
await intervals.get(2000)();
assert.equal($('dashboard').hidden, false);
assert.equal($('connection').className, 'connected');
paired = false;
location.hash = '#pair=' + 'a'.repeat(43);
await events.hashchange();
assert.equal(paired, true);
assert.equal($('dashboard').hidden, false);
assert.equal($('connection').className, 'connected');
assert.equal(location.hash, '');
console.log('QR pairing and old bookmark refresh passed.');

Object.assign(state, {watch:'from-mac', remoteWatch:false, tracking:true, canExtend:true});
await events.pageshow();
assert.equal($('controls').hidden, false);
assert.equal($('extend').hidden, false);
assert.equal($('pause').hidden, false);
assert.equal($('pause').disabled, false);
const macCalls = calls.length;
await $('pause').onclick();
assert.equal($('pause').hidden, true);
assert.equal($('extend').hidden, true);
assert.match($('until').textContent, /^Session ends at /);
assert.equal($('arm').hidden, false);
assert.equal($('arm').textContent, 'Resume monitoring');
await $('arm').onclick();
assert.deepEqual(calls.slice(macCalls), ['/pause','/status','/standby/start','/status']);
Object.assign(state, {watch:'mac-resumed', standby:null, paused:false, startingWatch:false});
await events.pageshow();
assert.equal($('pause').hidden, false);
assert.equal($('extend').hidden, false);
assert.equal($('arm').hidden, true);
console.log('Phone pause and resume for a Mac-started watch passed.');

Object.assign(state, {watch:'', standby:null, paused:true, tracking:true, soundEnabled:true});
await events.pageshow();
assert.equal($('arm').hidden, true);
assert.equal($('controls').hidden, true);
assert.equal($('observation').textContent, 'Paused on Mac');
Object.assign(state, {watch:'', standby:'grant', paused:false, defaultMinutes:180, tracking:true, soundEnabled:true});
await events.pageshow();
assert.equal($('arm').hidden, false);
assert.equal($('observation').textContent, 'Standby');
assert.equal($('trackingRow').open, true);
assert.equal($('toggleActivity').hidden, false);
assert.equal($('activityPanel').hidden, true);
assert.equal($('entryAlerts').hidden, true);
state.entryAlerts = [
  {id:'sofa',name:'Sofa',icon:'couch',color:'#82EBC4',enabled:false},
  {id:'bed',name:'Bed',color:'#FFAF73',enabled:true}
];
await pollAndRender();
assert.equal($('entryAlerts').hidden, false);
const [sofaIcon, areaName, sofaAlert] = $('entryRows').children[0].children;
assert.equal(sofaAlert.getAttribute('switch'), '');
assert.equal(asset('index.html').match(/type="checkbox" switch/g).length, 4);
assert.notEqual(sofaIcon.children[0].d, visitIcon.children[0].d);
const defaultMarker = $('entryRows').children[1].children[0];
assert.equal(defaultMarker.children[0].d, runInContext('areaPaths.dot', browser));
assert.equal(sofaIcon.style.color, '#82EBC4');
assert.equal(areaName.textContent, 'Sofa');
assert.equal(sofaAlert.checked, false);
sofaAlert.checked = true;
await sofaAlert.onchange();
assert.equal(state.entryAlerts[0].enabled, true);
assert.equal(state.entryAlerts[1].enabled, true);
rejectSave = true;
sofaAlert.checked = false;
await sofaAlert.onchange();
assert.equal(sofaAlert.checked, true);
assert.match($('notice').textContent, /entry alert/);
rejectSave = false;
state.entryAlerts[0].enabled = false;
await pollAndRender();
assert.equal(sofaAlert.checked, false);
state.historyRevision = 'standby';
state.sessions = [{id:'past', start:8000, end:8555, areas:[], active:false}];
const standbyCalls = calls.length;
await pollAndRender();
assert.deepEqual(calls.slice(standbyCalls), ['/status']);
await $('toggleActivity').onclick();
assert.equal($('activityPanel').hidden, false);
assert.equal(calls.at(-1), '/session/past');
await pollAndRender();
assert.equal($('toggleActivity')['aria-expanded'], 'true');
assert.equal($('activityLabel').textContent, 'Hide activity');
$('toggleActivity').onclick();
assert.equal($('activityLabel').textContent, 'Show activity');
assert.equal($('activityPanel').hidden, true);
delete state.historyRevision;
state.sessions = [];
Object.assign(state,{tracking:false,barks:true,whimpers:true});
await events.pageshow();
assert.equal($('barks').checked, true);
assert.equal($('whimpers').checked, true);
assert.equal(sofaAlert.disabled, true);
assert.equal($('entryRows').children[1].children[2].checked, true);
assert.equal($('arm').textContent, 'Start monitoring');
Object.assign(state,{soundEnabled:false,barks:false,whimpers:false});
await events.pageshow();
assert.equal($('last').textContent,'Camera and microphone off');
assert.equal($('arm').textContent,'Start monitoring');
Object.assign(state,{tracking:true,soundEnabled:true,barks:true});
assert.equal($('until').hidden, true);
await events.pageshow();
assert.equal($('dashboard').hidden, false);
assert.equal(elements.has('zones'), false);
assert.equal(reloads, 0);
assert.equal($('arm').textContent, 'Start monitoring');
const beforePicker = calls.length;
await $('arm').onclick();
assert.equal($('durationPicker').open, true);
assert.equal($('fixedDuration')['aria-pressed'], 'true');
assert.equal($('untilMode')['aria-pressed'], 'false');
$('untilMode').onclick();
assert.equal($('fixedDuration')['aria-pressed'], 'false');
assert.equal($('untilMode')['aria-pressed'], 'true');
$('fixedDuration').onclick();
assert.equal($('fixedDuration')['aria-pressed'], 'true');
assert.equal($('untilMode')['aria-pressed'], 'false');
assert.equal($('presets').children.length, 9);
assert.equal($('presets').children[5]['aria-pressed'], 'true');
$('presets').children[1].onclick();
$('cancelStart').onclick();
assert.equal($('durationPicker').open, false);
assert.equal(calls.length, beforePicker);
await $('arm').onclick();
assert.equal($('presets').children[5]['aria-pressed'], 'true');
state.standby = 'new-token';
await events.pageshow();
assert.equal($('durationPicker').open, false);
await $('confirmStart').onclick();
assert.equal(calls.filter(p => p === '/standby/start').length, 1);
await $('arm').onclick();
$('untilMode').onclick();
$('stopTime').value = '12:00';
$('stopTime').oninput();
assert.equal($('confirmStart').disabled, true);
await $('confirmStart').onclick();
assert.equal($('durationPicker').open, true);
$('stopTime').value = '04:00';
$('stopTime').oninput();
assert.equal($('confirmStart').disabled, false);
await events.pageshow();
assert.equal($('stopTime').value, '04:00');
await $('confirmStart').onclick();
assert.equal(startRequests.at(-1)['X-Until'], '10800');
state.startingWatch = false;
state.standby = 'another-grant';
await events.pageshow();
const startCalls = calls.length;
const bedAlert = $('entryRows').children[1].children[2];
assert.equal(bedAlert.disabled, false);
$('tracking').checked = false;
await $('tracking').onchange();
assert.equal(bedAlert.disabled, true);
assert.equal(bedAlert.checked, true);
$('barks').checked = false;
await $('barks').onchange();
assert.equal(calls.length, startCalls);
await pollAndRender();
assert.equal($('tracking').checked, false);
assert.equal($('barks').checked, false);
await $('arm').onclick();
$('presets').children[2].onclick();
await Promise.all([$('confirmStart').onclick(), $('confirmStart').onclick()]);
assert.equal(startRequests.at(-1)['X-Minutes'], '30');
assert.equal(startRequests.at(-1)['X-Tracking'], 'off');
assert.equal(startRequests.at(-1)['X-Barks'], 'off');
assert.equal($('arm').disabled, true);
assert.equal($('arm').textContent, 'Starting…');
assert.deepEqual(calls.slice(startCalls).filter(p => p.startsWith('/standby/')), ['/standby/start']);
delete state.defaultMinutes;
Object.assign(state, {standby:null, startingWatch:false, watch:'from-phone', remoteWatch:true, soundListening:true});
await events.pageshow();
assert.equal($('extend').hidden, true);
assert.equal($('activityPanel').hidden, false);
assert.equal($('toggleActivity').hidden, true);
assert.equal($('trackingRow').open, false);
assert.equal($('arm').hidden, true);
assert.equal($('watch').hidden, false);
assert.equal($('soundStatus').hidden, false);
assert.equal($('soundStatus')['aria-label'], 'Listening');
assert.equal($('pause').hidden, false);
await $('pause').onclick();
assert.equal($('pause').hidden, true);
assert.equal($('arm').textContent, 'Resume monitoring');
assert.equal($('observation').textContent, 'Paused');
assert.equal($('soundStatus').hidden, true);
assert.match($('last').textContent, /microphone off/);
await $('arm').onclick();
Object.assign(state, {standby:null, startingWatch:false, watch:'resumed', remoteWatch:true, soundListening:true, paused:false});
state.sessions = [{id:'from-phone', active:true, pauses:[[9912,9918]], start:9900, end:10000, areas:[], sounds:[{time:9940,label:'Barking',photo:'bark-id',captured:9941,clip:'bark-clip'},{time:9960,label:'Whimpering'},{time:9990,label:'Howling',clip:'howl-clip'}]}];
await events.pageshow();
assert.equal($('sounds').hidden, false);
assert.equal($('soundCount').textContent, 'Sounds · 3 episodes');
assert.equal($('sessions').children[0].textContent,'Current session');
assert.match($('pauseTrack').children.at(-1)['aria-label'],/^Paused/);
$('slider').value = '15';
$('slider').oninput();
assert.equal($('slider').max, '94');
assert.match($('change').textContent, /03:45:21 · No recorded visit/);
const tracks = $('tracks');
tracks.getBoundingClientRect = () => ({left:10, width:320});
const pointer = {pointerId:1, button:0, isPrimary:true, clientX:10,
  target:{closest() { return this; }, setPointerCapture(id) { assert.equal(id, 1); }}};
tracks.onpointerdown(pointer);
tracks.onpointerup(pointer);
assert.equal($('slider').value, '15'); // A marker tap is handled by its click.
tracks.onpointerdown(pointer);
tracks.onpointermove({...pointer,clientX:170});
assert.equal($('playhead').style.left, '50%');
assert.equal($('slider').value, '47');
assert.match($('change').textContent, /03:45:53/);
assert.equal($('midpoint').textContent, '03:45:53');
tracks.onpointerup({...pointer,clientX:390});
assert.equal($('playhead').style.left, '100%');
let suppressed = false;
tracks.click({detail:1, stopPropagation() { suppressed = true; }});
assert.equal(suppressed, true);
tracks.onpointerdown(pointer);
tracks.onpointercancel(pointer);
tracks.onpointermove({...pointer, clientX:170});
assert.equal($('slider').value, '94');
const track = $('soundTrack');
const soundTimes = $('soundTimes'), played = [], revealed = [];
$('clip').play = async function () { played.push(this.src); };
soundTimes.querySelector = function (selector) {
  assert.equal(selector, '[aria-pressed="true"]');
  const row = this.children.find(button => button['aria-pressed'] === 'true');
  row.scrollIntoView = ({block}) => {
    assert.equal($('sounds').open, true);
    assert.equal(block, 'nearest');
    revealed.push(row.episode);
  };
  return row;
};
assert.equal(track.hidden, false);
assert.deepEqual(track.children.map(b => b.className), ['bark','whimper','howl']);
assert.equal(track.children[0].style.left, (320 * 34 / 94) + 'px');
$('sounds').open = false;
track.children[1].onclick();
assert.deepEqual(revealed, [9960]);
assert.equal($('slider').value, '54');
assert.equal($('playhead').style.left, (5400 / 94) + '%');
assert.match($('change').textContent, /Whimpering/);
assert.equal(track.children[1]['aria-pressed'], 'true');
assert.equal($('visits').children.length, 0);
assert.equal($('soundTimes').children[0].children[0].class, 'statusIcon howl');
assert.equal($('soundTimes').children.length, 3);
assert.match($('soundTimes').children[0]['aria-label'], /^Play Howling/);
assert.match($('soundTimes').children[1]['aria-label'], /^Whimpering/);
assert.match($('soundTimes').children[2]['aria-label'], /^Play Barking.*Photo$/);
soundTimes.children[1].onclick();
track.children[0].onclick();
assert.deepEqual(played, [], 'Markers and rows without clips stay silent');
assert.deepEqual(revealed, [9960, 9940]);
soundTimes.children[2].onclick();
assert.deepEqual(played, ['/sound-clip/bark-clip'], 'One tap plays the already selected clip');
assert.equal($('slider').value, '34');
assert.equal($('clip').src, '/sound-clip/bark-clip');
assert.equal($('clip').hidden, false);
assert.equal($('snapshot').src, '/bark-photo/bark-id');
assert.equal($('snapshot').hidden, false);
$('snapshot').onclick();
assert.equal($('evidence').src, '/bark-photo/bark-id');
assert.equal($('entryNav').hidden, true);
await events.pageshow();
assert.equal($('photo').open, true);
$('close').onclick();
$('slider').oninput();
assert.equal($('snapshot').hidden, true);
$('soundTimes').children[0].onclick();
assert.deepEqual(played, ['/sound-clip/bark-clip', '/sound-clip/howl-clip']);
assert.equal($('slider').value, '84');
assert.equal($('clip').src, '/sound-clip/howl-clip');
$('slider').oninput();
assert.equal($('clip').src, undefined);
assert.equal($('clip').hidden, true);
$('soundTimes').children[0].onclick();
const current = state.sessions[0];
current.paused = true;
current.pauses.push([10000,10000]);
current.sounds.push({time:9995,label:'Barking'});
$('sounds').open = false;
await events.pageshow();
assert.equal($('sounds').open, false, 'A poll must not reopen the sound list');
assert.equal(played.length, 3, 'A poll must not restart playback');
assert.match($('sessionTime').textContent, /Paused/);
assert.equal(track.children.length, 3);
assert.equal(track.children[2].children[1].textContent, '2');
track.children[2].onclick();
assert.equal($('slider').value, '89');
track.children[2].onclick();
assert.equal($('slider').value, '84');
assert.deepEqual(revealed, [9960, 9940, 9995, 9990], 'Grouped taps reveal successive rows');
assert.equal(played.length, 3);
assert.equal($('clip').src, '/sound-clip/howl-clip');
const positions = () => track.children.map(b => b.style.left);
const pausedPositions = positions();
state.now += 120;
await events.pageshow();
assert.deepEqual(positions(), pausedPositions);
assert.equal($('slider').max, '94');
current.paused = false;
current.end += 120;
current.pauses[1][1] += 120;
await events.pageshow();
assert.deepEqual(positions(), pausedPositions);
assert.equal($('slider').max, '94');
track.clientWidth = 1100;
events.resize();
assert.equal(track.children.length, 4);
current.sounds.unshift({time:9905,label:'You spoke',talk:true});
await events.pageshow();
assert.equal(track.children[0].className, 'mic');
track.children[0].onclick();
assert.equal($('slider').value, '5');
assert.match($('change').textContent, /You spoke/);
assert.equal($('clip').hidden,true);
assert.equal($('snapshot').hidden,true);
state.sessions[0].active = false;
await events.pageshow();
assert.equal($('sessions').children[0].textContent,'Latest session');
state.sessions = [];
await events.pageshow();
assert.equal($('clip').src, undefined);
assert.equal($('clip').hidden, true);
assert.equal(track.hidden, true);
console.log('Timed starts, cancellation, duplicate suppression and dog sound timestamps passed.');
for (const paused of [false,true]) {
  Object.assign(state,{watch:paused ? '' : 'ending',standby:paused ? 'resume' : null,paused});
  await events.pageshow();
  const ending = $('disarm').onclick();
  assert.equal($('disarm').disabled,true);
  assert.equal($('disarm').onclick(),undefined);
  await ending;
  assert.equal($('arm').hidden,false);
  assert.equal($('activityPanel').hidden, true);
  assert.equal($('toggleActivity')['aria-expanded'], 'false');
  assert.equal(calls.at(-2),paused ? '/standby/new' : '/return-to-standby');
}
rejectSave = true;
for (const action of ['disarm', 'pause', 'tracking']) {
  Object.assign(state,{watch:'failed-save',paused:false,standby:null,tracking:true,canTrack:true});
  await events.pageshow();
  if (action === 'tracking') {
    $('tracking').checked = false;
    await $('tracking').onchange();
  } else await $(action).onclick();
  assert.match($('notice').textContent,/Retry save/);
  assert.equal($('controls').hidden,true);
}
rejectSave = false;
Object.assign(state,{watch:'replacement'});
await events.pageshow();
document.PushManager = {};
document.Notification = {permission:'default'};
state.pushKey = Buffer.alloc(65,1).toString('base64url');
state.pushEnabled = false;
await events.pageshow();
await setImmediate();
assert.equal($('bell').hidden, false);
assert.equal($('alerts').open, true);
assert.equal($('enableAlerts').disabled, false);
assert.equal(subscriptions,0);
$('alerts').oncancel();
assert.equal(session.get('couchwatch.alerts.dismissed'),'1');
await events.pageshow();
assert.equal($('alerts').open,false);
assert.equal(subscriptions,0);
$('bell').onclick();
assert.equal($('alerts').open,true);
await setImmediate();
await $('enableAlerts').onclick();
await setImmediate();
assert.equal(subscriptions,1);
assert.equal($('enableAlerts').hidden,true);
assert.equal($('sendPushTest').hidden,false);
assert.ok(!calls.includes('/push/test'));
await $('sendPushTest').onclick();
assert.equal(calls.at(-2),'/push/test');
assert.match($('alertResult').textContent,/Lock your iPhone/);
const worker = {}, alerts = [];
const registration = {
  async showNotification(title, options) {
    alerts.push({title, ...options, close() { this.closed = true; }});
  },
  async getNotifications() { return alerts.filter(item => !item.closed); }
};
runInNewContext(asset('push.js'), {crypto, self:{
  addEventListener(name,fn) { worker[name]=fn; }, registration
}});
function deliver(body) {
  let task;
  worker.push({data:{text: () => body}, waitUntil(promise) { task = promise; }});
  assert.ok(task);
  return task;
}
await deliver('Barking detected');
assert.equal(alerts[0].title,'CouchWatch');
assert.equal(alerts[0].body,'Barking detected');
await deliver('Mac battery low (7%).');
await deliver('Test notification received.');
await Promise.all([deliver('Your dog entered Couch.'), deliver('Howling detected')]);
assert.equal(alerts[0].tag, 'couchwatch-dog');
assert.equal(alerts.at(-1).tag, alerts[0].tag);
assert.equal(alerts.at(-1).renotify, false);
assert.deepEqual(alerts.map(item => !!item.closed), [true,false,false,true,false]);
registration.getNotifications = async () => { throw Error('Unsupported'); };
await deliver('Barking detected');
assert.equal(alerts.at(-1).body,'Barking detected');
assert.equal($('limitRow').hidden,false);
for (const enabled of [true,false]) {
  $('limitDogAlerts').checked = enabled;
  await $('limitDogAlerts').onchange();
  assert.equal(state.limitDogAlerts, enabled);
  assert.equal($('limitDogAlerts').checked, enabled);
}
assert.equal($('muteSession').hidden,true);
await $('muteShort').onclick();
assert.equal(state.pushMutedUntil,state.now + 900);
assert.equal($('bell').className,'muted');
assert.equal($('unmute').hidden,false);
assert.equal($('sendPushTest').hidden,true);
assert.match($('alertTitle').textContent,/Muted until/);
$('dismissAlerts').onclick();
assert.equal($('alerts').open,false);
await events.pageshow();
await setImmediate();
assert.equal($('bell').className,'muted');
$('bell').onclick();
await setImmediate();
await $('unmute').onclick();
assert.equal($('bell').className,'on');
await $('muteHour').onclick();
assert.equal(state.pushMutedUntil,state.now + 3600);
Object.assign(state, {pushSession:'ongoing',pushMuted:false,pushMutedUntil:undefined});
await events.pageshow();
await setImmediate();
assert.equal($('muteSession').hidden,false);
await $('muteSession').onclick();
assert.equal($('alertTitle').textContent,'Muted for this session');
assert.equal(unsubscriptions,0);
Object.assign(state,{pushMuted:false,pushSession:'new-session'});
await events.pageshow();
await setImmediate();
assert.equal($('bell').className,'on');
assert.equal($('unmute').hidden,true);

// The Mac still has a registration after the browser loses its subscription.
activeSubscription = null;
await events.pageshow();
await setImmediate();
assert.equal($('alertTitle').textContent,'Notifications disconnected');
assert.equal($('sendPushTest').hidden,true);
assert.equal($('enableAlerts').hidden,false);
assert.equal($('enableAlerts').textContent,'Reconnect notifications');
assert.equal(subscriptions,1);
await $('enableAlerts').onclick();
await setImmediate();
assert.equal($('alertTitle').textContent,'Notifications on');
assert.equal(subscriptions,2);

// A subscription for the same signing key with different credentials also needs repair.
activeSubscription.toJSON = () => ({endpoint:'https://web.push.apple.com/changed',keys:{auth:'auth',p256dh:'receiver'}});
await events.focus();
await setImmediate();
assert.equal($('alertTitle').textContent,'Notifications disconnected');
assert.equal(subscriptions,2);
activeSubscription.options.applicationServerKey = new Uint8Array(65);
await events.pageshow();
await setImmediate();
assert.equal(unsubscriptions,1);
assert.equal($('enableAlerts').textContent,'Reconnect notifications');
await $('enableAlerts').onclick();
await setImmediate();
assert.equal($('alertTitle').textContent,'Notifications on');
failCheck = true;
await events.pageshow();
await setImmediate();
assert.equal($('enableAlerts').textContent,'Check again');
assert.equal($('sendPushTest').hidden,true);
failCheck = false;
await $('enableAlerts').onclick();
assert.equal($('alertTitle').textContent,'Notifications on');
assert.equal(subscriptions,3);
console.log('Missing, changed and stale-key subscriptions, explicit repair and temporary check failure passed.');
await $('disableAlerts').onclick();
assert.equal($('alerts').open,false);
assert.equal(state.pushEnabled,false);
assert.equal(unsubscriptions,2);
document.Notification.permission = 'denied';
await events.pageshow();
$('bell').onclick();
assert.equal($('enableAlerts').hidden,true);
assert.match($('alertHelp').textContent,/iPhone Settings/);
assert.equal(subscriptions,3);
console.log('Notification dismissal, opt-in, simulated delivery, timed and session mute, opt-out and denied permission passed.');
Object.assign(state, {watch:'', standby:'grant2', dashboardVersion:'new-version'});
await events.pageshow();
assert.equal(reloads, 1);
await events.pageshow();
assert.equal(reloads, 1);
assert.match($('notice').textContent, /Reload this page/);
assert.equal($('arm').hidden, false);
console.log('An outdated dashboard refreshes once and keeps pairing.');

console.log('Native voice recording, offline decoding, silence rejection and hold limits passed.');

// A fresh page reads the saved preference but only opens a camera in an eligible live view.
{
  const prefs = new Map([['couchwatch.talk.video', '1']]);
  let view, opens = 0;
  async function loadTalk() {
    const page = Object.fromEntries([...elements.keys()].map(id => [id, element()]));
    page.selfie.play = async () => {};
    const create = runInNewContext(asset('talk.js') + '\ncreateTalk', {
      localStorage:{getItem:key => prefs.get(key), setItem:(key, value) => prefs.set(key, value)},
      document:{hidden:false}, window:{...element(), MediaRecorder:browser.MediaRecorder},
      navigator:{mediaDevices:{getUserMedia:async () => { opens++; return selfieStream; }}},
      setTimeout, clearTimeout
    });
    const panel = create({$:id => page[id], request:async () => {}, getView:() => view});
    panel.render(60, 'ready', 'available');
    await setImmediate();
    return {panel, page};
  }
  const first = await loadTalk();
  assert.equal(opens, 0);
  view = {id:'active'};
  first.panel.render(60, 'locked', null);
  assert.equal(opens, 0);
  first.panel.render(60, 'ready', 'available');
  await setImmediate();
  assert.equal(opens, 1);
  assert.equal(first.page.selfie.srcObject, selfieStream);
  await first.page.videoToggle.onclick();
  const second = await loadTalk();
  assert.equal(opens, 1);
  assert.equal(second.page.selfie.srcObject, undefined);
  console.log('Saved video and voice choices across fresh dashboard loads passed.');
}
