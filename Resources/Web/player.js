'use strict';

function createPlayer({$, time, request, refresh, getStatus, notice, invalidate, isCurrent}) {
  const video = $('video');
  let view, suspended, starting = false;
  const talk = createTalk({$, request, invalidate, getView:() => view, soundButton});

  // Keep the inline player and its controls mounted through rotation.
  const landscape = window.matchMedia('(orientation: landscape) and (pointer: coarse)');
  const fullscreen = $('fullscreen');
  let expanded = false;
  function setFullscreen(enabled) {
    // A modal makes the player inert. Never hide its close button on rotation.
    if (enabled && ($('videoHelp').open || $('photo').open || $('durationPicker').open)) return;
    expanded = enabled;
    if (enabled) document.documentElement.setAttribute('data-fullscreen', '');
    else document.documentElement.removeAttribute('data-fullscreen');
    const label = enabled ? 'Exit full screen' : 'Enter full screen';
    fullscreen.setAttribute('aria-label', label);
    fullscreen.setAttribute('title', label);
  }
  fullscreen.onclick = () => setFullscreen(!expanded);
  landscape.addEventListener('change', () => {
    if (view || starting) setFullscreen(landscape.matches);
  });
  document.addEventListener('keydown', event => {
    if (expanded && event.key === 'Escape') setFullscreen(false);
  });

  async function keepAwake(active) {
    if (!navigator.wakeLock || document.hidden) return;
    try {
      const lock = await navigator.wakeLock.request('screen');
      // The user may have closed or replaced the preview while awaiting iOS.
      if (view !== active || document.hidden) await lock.release();
      else active.wakeLock = lock;
    } catch {
      // Power saving or browser policy can deny the request. Keep streaming.
    }
  }

  function playback() {
    const status = $('playback');
    const live = view?.playing && !view.buffering && !view.needsPlay;
    const still = !live && view?.stillTime;
    const waiting = !live && !view?.needsPlay && !(still && view.fallback);
    $('loading').hidden = !waiting;
    status.setAttribute('data-state', live ? 'live' : still ? 'still' : 'busy');
    const text = live ? 'Live' : still ? 'Still · ' + still :
      view?.needsPlay ? 'Playback paused' : view?.buffering ? 'Buffering…' : 'Loading preview…';
    if (status.textContent !== text) status.textContent = text;
  }

  function release(id) {
    return request('/end', {'X-View':id}, true).catch(() => {});
  }
  function end(send = true, replacing = false) {
    const old = view;
    invalidate();
    starting = false;
    view = null;
    if (!replacing) setFullscreen(false);
    talk.reset();
    $('talkPanel').hidden = true;
    if (old) {
      old.wakeLock?.release().catch(() => {});
      clearInterval(old.heartbeat);
      if (send) release(old.id);
      video.pause();
      video.removeAttribute('src');
      video.load();
      video.muted = true;
      $('still').removeAttribute('src');
    }
    $('loading').hidden = true;
    $('player').hidden = video.hidden = $('still').hidden = $('sound').hidden = true;
    $('watch').hidden = !getStatus()?.watch;
  }
  // Both visibilitychange and pagehide can fire for the same interruption.
  // Remember only the viewing intent. Release media, talk and the wake lock.
  function suspend() {
    if (view || starting) {
      suspended = {watch:getStatus()?.watch, id:view?.id, expanded, landscape:landscape.matches};
    }
    end();
  }

  function resume(data) {
    const previous = suspended;
    if (!previous) return;
    if (!previous.watch || previous.watch !== data.watch || (data.live && data.live !== previous.id)) {
      suspended = null;
      return;
    }
    // Give the camera up to ten seconds to recover after the first stale poll.
    const now = Date.now();
    if (!data.fresh) previous.deadline ??= now + 10000;
    if (previous.deadline && now >= previous.deadline) {
      suspended = null;
      return;
    }
    if (data.fresh) start({resuming:previous});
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
      active.stillTime = time(Number(response.headers.get('X-Captured')));
      playback();
    } catch {
      // Keep the last timestamp visible until a fresh frame arrives.
      if (active === view && !active.playing && !active.stillTime) playback();
    } finally { active.loading = false; }
  }
  $('watch').onclick = () => start();
  async function start({replacing, resuming} = {}) {
    if (starting || view || document.hidden) return;
    notice();
    const token = invalidate();
    starting = true;
    $('watch').hidden = true;
    $('player').hidden = false;
    suspended = null;
    if (!replacing) {
      setFullscreen(resuming?.landscape === landscape.matches ? resuming.expanded : landscape.matches);
    }
    playback();
    try {
      const headers = {};
      if (replacing) headers['X-Replace-View'] = replacing;
      if (resuming) headers['X-Resume-View'] = resuming.id ?? 'none';
      const {id} = await (await request('/live', headers)).json();
      if (!isCurrent(token) || document.hidden) { release(id); return; }
      const active = view = {id, base:'/media/' + id + '/', playing:false};
      talk.reset();
      $('talkPanel').hidden = false;
      keepAwake(active);
      active.heartbeat = setInterval(async () => {
        if (active !== view || document.hidden) return;
        try { await request('/renew', {'X-View':id}); }
        catch { if (active === view) { end(); notice('Live check disconnected.'); } }
      }, 5000);
      still(active);
      starting = false;
      refresh();
    } catch {
      if (isCurrent(token)) { end(); notice('Could not start live view.'); }
    }
  }
  function soundButton(active, needsPlay = false) {
    active.needsPlay = needsPlay;
    const button = $('sound');
    const label = needsPlay ? 'Tap to play' : video.muted ? 'Unmute' : 'Mute';
    button.hidden = !needsPlay && !active.audio;
    button.setAttribute('data-action', needsPlay ? 'play' : video.muted ? 'unmute' : 'mute');
    button.setAttribute('aria-label', needsPlay ? label : label + ' live audio');
    button.setAttribute('title', label);
    $('soundLabel').textContent = label;
    playback();
  }
  function updatePlayer(data) {
    const active = view;
    if (data.restartForAudio && !data.fallback) {
      end(false, true);
      start({replacing:active.id});
      return;
    }
    if (active.fallback && !data.fallback) active.loaded = false;
    active.fallback = data.fallback;
    if (data.fallback) {
      if (active.loaded) { video.muted = true; video.pause(); video.hidden = true; }
      active.playing = active.needsPlay = active.buffering = false;
      $('sound').hidden = true;
      playback();
      still(active);
      return;
    }
    if (!data.ready) return;
    const audio = !!data.audio && !active.videoOnly;
    if (active.loaded && active.audio === audio) return;
    load(active, audio);
  }
  function load(active, audio) {
    active.loaded = true;
    active.audio = audio;
    active.playing = active.buffering = false;
    video.hidden = false;
    video.muted = true;
    video.src = active.base + (active.videoOnly ? 'video/index.m3u8' : 'master.m3u8');
    soundButton(active);
    video.play().catch(() => {
      if (active !== view || active.audio !== audio || active.fallback) return;
      soundButton(active, true);
    });
  }
  video.onplaying = () => {
    if (!view || view.fallback) return;
    view.playing = true;
    $('still').hidden = true;
    view.buffering = false;
    view.stillTime = null;
    playback();
  };
  video.onwaiting = () => {
    if (!view || view.fallback) return;
    view.buffering = true;
    playback();
  };
  video.onerror = () => {
    if (!view || view.fallback) return;
    if (view.audio) {
      view.videoOnly = true;
      load(view, false);
      return;
    }
    end();
    notice('Video playback failed. Check your connection and try again in Safari.');
  };
  $('sound').onclick = async () => {
    const active = view;
    if (!active || active.fallback) return;
    const audio = active.audio;
    // Unmute synchronously in the iPhone tap handler.
    video.muted = !audio || !video.muted;
    try {
      await video.play();
      if (view === active && active.audio === audio && !active.fallback) soundButton(active);
    } catch {
      if (view !== active || active.audio !== audio || active.fallback) return;
      video.muted = true;
      soundButton(active, true);
      notice('Playback is unavailable. Try restarting the live check.');
    }
  };

  return {
    end,
    suspend,
    resume,
    cancelResume() { suspended = null; },
    get active() { return !!view; },
    get starting() { return starting; },
    render(data) {
      if (view && (data.live !== view.id || !data.fresh)) end(false);
      talk.render(data.talkVolume, data.videoState, data.videoTicket);
      $('watch').hidden = !data.watch || !!view || starting;
      $('watch').disabled = !data.fresh;
      if (view) updatePlayer(data);
    }
  };
}
