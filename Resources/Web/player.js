'use strict';

function createPlayer({$, time, request, refresh, getStatus, notice, invalidate, isCurrent}) {
  const video = $('video');
  let view, starting = false;

  function release(id) {
    return request('/end', {'X-View':id}, true).catch(() => {});
  }
  function end(send = true) {
    const old = view;
    invalidate();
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
      $('playback').textContent = 'Still at ' + time(Number(response.headers.get('X-Captured'))) +
        (active.fallback ? ' · Video unavailable' : ' · Starting video…');
    } catch {
      if (active === view && !active.playing) $('playback').textContent = 'Waiting for a fresh frame…';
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
    $('playback').textContent = 'Requesting live view…';
    $('mic').textContent = '';
    try {
      const {id} = await (await request('/live', replacing ? {'X-Replace-View':replacing} : {})).json();
      if (!isCurrent(token) || document.hidden) { release(id); return; }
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
      if (isCurrent(token)) { end(); notice('Could not start live view.'); }
    }
  }
  function soundButton(active, needsPlay = false) {
    const button = $('sound');
    const label = needsPlay ? 'Tap to play' : video.muted ? 'Unmute' : 'Mute';
    button.hidden = !needsPlay && !active.audio;
    button.setAttribute('data-action', needsPlay ? 'play' : video.muted ? 'unmute' : 'mute');
    button.setAttribute('aria-label', needsPlay ? label : label + ' live audio');
    $('soundLabel').textContent = label;
  }
  function updatePlayer(data) {
    const active = view;
    if (data.restartForAudio && !data.fallback) {
      end(false);
      start(active.id);
      return;
    }
    active.fallback = data.fallback;
    $('mic').textContent = data.fallback ? 'Stills only · Live audio unavailable' :
      data.audio && !active.videoOnly ? 'Room audio included · Muting only silences this iPhone.' :
      data.liveSoundOff ? 'Live audio disabled on Mac · iPhone → Options → Sound for live checks' :
      data.soundListening || active.videoOnly ? 'Live audio unavailable · Video only' :
      'Video only · Turn on dog sound detection to hear the room.';
    if (data.fallback) {
      if (active.loaded) { video.muted = true; video.pause(); video.hidden = true; }
      active.playing = false;
      $('sound').hidden = true;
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
    active.playing = false;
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
    $('playback').textContent = 'Live · A few seconds behind';
  };
  video.onwaiting = () => {
    if (view && !view.fallback) $('playback').textContent = 'Buffering…';
  };
  video.onerror = () => {
    if (!view || view.fallback) return;
    if (view.audio) {
      view.videoOnly = true;
      $('mic').textContent = 'Live audio unavailable · Video only';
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
      if (view && (data.live !== view.id || !data.fresh)) end(false);
      $('watch').hidden = !data.watch || !!view || starting;
      $('watch').disabled = !data.fresh;
      if (view) updatePlayer(data);
    }
  };
}
