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
  $('watch').onclick = async () => {
    if (starting || view || document.hidden) return;
    notice();
    const token = invalidate();
    starting = true;
    $('watch').hidden = true;
    $('player').hidden = false;
    $('playback').textContent = 'Requesting live view…';
    $('mic').textContent = '';
    try {
      const {id} = await (await request('/live', {})).json();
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
