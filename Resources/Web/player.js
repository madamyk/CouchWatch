'use strict';

function createPlayer({$, time, request, refresh, getStatus, notice, invalidate, isCurrent}) {
  const video = $('video');
  let view, starting = false;
  const talk = createTalk({$, request, invalidate, getView:() => view, soundButton});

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
  function end(send = true) {
    const old = view;
    invalidate();
    starting = false;
    view = null;
    talk.reset();
    $('talkPanel').hidden = true;
    if (old) {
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
  async function start(replacing) {
    if (starting || view || document.hidden) return;
    notice();
    const token = invalidate();
    starting = true;
    $('watch').hidden = true;
    $('player').hidden = false;
    playback();
    try {
      const {id} = await (await request('/live', replacing ? {'X-Replace-View':replacing} : {})).json();
      if (!isCurrent(token) || document.hidden) { release(id); return; }
      const active = view = {id, base:'/media/' + id + '/', playing:false};
      talk.reset();
      $('talkPanel').hidden = false;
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
      end(false);
      start(active.id);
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
    get active() { return !!view; },
    get starting() { return starting; },
    render(data) {
      talk.render(data.talkVolume);
      if (view && (data.live !== view.id || !data.fresh)) end(false);
      $('watch').hidden = !data.watch || !!view || starting;
      $('watch').disabled = !data.fresh;
      if (view) updatePlayer(data);
    }
  };
}
