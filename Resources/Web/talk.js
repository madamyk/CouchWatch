'use strict';

function createTalk({$, request, invalidate, getView, soundButton}) {
  const button = $('talk'), video = $('video'), hint = $('talkHint');
  const help = 'Release to send · Auto-sends at 10 seconds';
  const rate = 24000;
  const slider = $('talkVolume');
  let recording, delivery, editing = false, savedVolume;

  function showVolume(percent) {
    if (Number(slider.value) !== Number(percent)) slider.value = String(percent);
    $('talkPercent').textContent = percent + '%';
    slider.setAttribute('aria-valuetext', percent + '%');
  }

  function render(percent) {
    if (editing || getView()?.volumeSave || delivery || recording || !Number.isInteger(percent) || percent === savedVolume) return;
    savedVolume = percent;
    showVolume(percent);
  }

  slider.oninput = () => {
    editing = true;
    showVolume(slider.value);
  };
  slider.onpointercancel = () => {
    editing = false;
    const view = getView();
    showVolume(view?.volumeSave ? view.targetVolume : savedVolume);
  };
  // Keep the slider responsive while a save is in flight. Send only the
  // latest committed value next, so slow responses can't undo a newer drag.
  slider.onchange = () => {
    editing = false;
    const view = getView();
    if (!view || delivery || recording) return;
    view.targetVolume = Number(slider.value);
    if (!view.volumeSave && view.targetVolume !== savedVolume) {
      view.volumeSave = saveVolume(view);
    }
    return view.volumeSave;
  };

  async function saveVolume(view) {
    try {
      while (view.targetVolume !== savedVolume) {
        const percent = view.targetVolume;
        await request('/talk-volume', {'X-View':view.id, 'X-Talk-Volume':String(percent)});
        if (view !== getView()) return false;
        invalidate(); // Ignore an older status poll still in flight.
        savedVolume = percent;
      }
      return true;
    } catch {
      if (view === getView() && !editing) {
        showVolume(savedVolume);
        $('talkPercent').textContent = 'Not saved · ' + savedVolume + '%';
      }
      return false;
    } finally {
      view.volumeSave = null;
    }
  }

  function display(label, message, state = 'idle') {
    slider.disabled = !!(recording || delivery);
    button.setAttribute('data-state', state);
    $('talkLabel').textContent = label;
    hint.textContent = message;
  }

  function stop(message) {
    const item = recording;
    recording = null;
    if (item) {
      clearTimeout(item.limit);
      clearInterval(item.countdown);
      if (item.recorder?.state === 'recording') item.recorder.stop();
      item.stream?.getTracks().forEach(track => track.stop());
      $('sound').disabled = false;
      if (item.restore && item.view === getView() && item.view.audio && !item.view.fallback) {
        video.muted = false;
        soundButton(item.view);
        video.play().catch(() => {
          if (item.view === getView() && !video.muted) {
            video.muted = true;
            soundButton(item.view, true);
          }
        });
      }
    }
    display('Hold to talk', message || help);
  }

  // Decode only after release. Offline decoding doesn't need a running
  // audio output or any additional user gesture. Keep the existing Mac format.
  async function pcm(chunks) {
    const encoded = await new Blob(chunks).arrayBuffer();
    if (!encoded.byteLength) return null;
    const decoder = new OfflineAudioContext(1, 1, rate);
    const audio = await decoder.decodeAudioData(encoded);
    const samples = audio.getChannelData(0).subarray(0, rate * 10);
    if (samples.length < rate / 5) return null;
    const result = new Int16Array(samples.length);
    for (let i = 0; i < samples.length; i++) {
      result[i] = Math.round(Math.max(-1, Math.min(1, samples[i])) * 32767);
    }
    return result.some(value => value !== 0) ? new Uint8Array(result.buffer) : null;
  }

  function failed(token, message) {
    if (delivery !== token) return;
    reset();
    hint.textContent = message;
  }

  function send(item) {
    if (recording !== item) return;
    if (document.hidden || getView() !== item.view) return stop();
    if (item.started == null) return stop('Wait for “Recording” before speaking. Hold again to try.');
    if (performance.now() - item.started < 200) return stop('Too short to send. Hold a little longer.');
    const token = delivery = {};
    // stop() dispatches the last dataavailable event before the stop event.
    item.recorder.onstop = () => item.failed ?
      failed(token, 'Recording interrupted. Message canceled.') : deliver(item, token);
    stop();
    button.disabled = true;
    display('Sending…', 'Sending your voice to the Mac.', 'busy');
    token.timer = setTimeout(() => failed(token, 'Couldn’t prepare your message. Hold again to retry.'), 5000);
  }

  async function deliver(item, token) {
    let bytes;
    try {
      bytes = await pcm(item.chunks);
    } catch {
      return failed(token, 'Couldn’t read this recording. Hold again to retry.');
    }
    if (delivery !== token || document.hidden || getView() !== item.view) return;
    if (!bytes) return failed(token, 'No audio captured. Check the iPhone microphone and hold again.');
    clearTimeout(token.timer);
    if (item.volumeSave && !(await item.volumeSave)) {
      return failed(token, 'Volume wasn’t saved. Message canceled.');
    }
    if (delivery !== token || document.hidden || getView() !== item.view) return;
    try {
      const headers = {'X-View':item.view.id, 'Content-Type':'application/octet-stream'};
      const response = await request('/talk', headers, false, bytes);
      if (delivery !== token) return;
      const duration = Number(response.headers.get('X-Playback-Ms')) || 1000 * bytes.byteLength / (rate * 2);
      const volume = response.headers.get('X-Talk-Volume');
      if (volume) {
        savedVolume = Number(volume);
        showVolume(savedVolume);
      }
      display('Playing on Mac',
        volume ? 'Built-in speakers · ' + volume + '%' : 'Room audio and sound detection pause during playback.', 'busy');
      token.timer = setTimeout(() => {
        if (delivery === token) reset();
      }, duration + 150);
    } catch (error) {
      failed(token, error === 409 ? 'Mac busy. Try again in a moment.' :
        error === 503 ? 'Couldn’t play through the Mac’s built-in speakers.' :
        'Couldn’t confirm playback. Check your connection.');
    }
  }

  function reset() {
    clearTimeout(delivery?.timer);
    delivery = null;
    editing = false;
    if (savedVolume != null && !getView()?.volumeSave) showVolume(savedVolume);
    button.disabled = false;
    stop();
  }

  async function begin(id) {
    const view = getView();
    if (!view || document.hidden || recording || delivery) return;
    if (!navigator.mediaDevices?.getUserMedia || !window.MediaRecorder || !window.OfflineAudioContext) {
      return stop('Open the paired dashboard in Safari to use your microphone.');
    }
    const item = recording = {view, id, volumeSave: view.volumeSave, restore: !video.muted, chunks:[]};
    video.muted = true;
    $('sound').disabled = true;
    if (view.audio && !view.fallback && !view.needsPlay) soundButton(view);
    display('Starting mic…', 'Allow microphone access if asked. Wait for “Recording”.');
    item.limit = setTimeout(() => {
      if (recording === item) stop(item.stream ?
        'The microphone opened but recording didn’t start. Close other audio apps and try again.' :
        'Microphone not ready. Allow access and hold again.');
    }, 10000);
    try {
      // A touch down isn't a playback gesture in iOS Safari. Capture directly
      // from the stream so a suspended AudioContext can't block recording.
      const stream = await navigator.mediaDevices.getUserMedia({audio:{channelCount:1, echoCancellation:true}});
      if (recording !== item) return stream.getTracks().forEach(track => track.stop());
      item.stream = stream;
      display('Starting mic…', 'Microphone connected. Waiting for the recorder.');
      const track = stream.getAudioTracks()[0];
      const interrupted = () => {
        if (recording === item) stop('Microphone interrupted. Message canceled.');
      };
      track.onended = interrupted;
      const options = MediaRecorder.isTypeSupported('audio/mp4') ? {mimeType:'audio/mp4'} : {};
      const recorder = item.recorder = new MediaRecorder(stream, options);
      recorder.ondataavailable = event => {
        if (event.data.size) item.chunks.push(event.data);
      };
      recorder.onerror = () => {
        item.failed = true;
        interrupted();
      };
      recorder.onstop = interrupted;
      recorder.onstart = () => {
        if (recording !== item) return;
        track.onmute = interrupted;
        item.started = performance.now();
        const tick = () => {
          const left = Math.max(1, Math.ceil(10 - (performance.now() - item.started) / 1000));
          if (left !== item.left) {
            item.left = left;
            display('Recording · ' + left + 's', 'Release to send · Slide off to cancel', 'recording');
          }
        };
        tick();
        item.countdown = setInterval(tick, 250);
        clearTimeout(item.limit);
        item.limit = setTimeout(() => send(item), 10000);
      };
      recorder.start();
    } catch (error) {
      if (recording === item) stop(error.name === 'NotAllowedError' ?
        'Allow microphone access for this site in Safari, then hold again.' :
        'Couldn’t start the microphone. Check Safari permissions and try again.');
    }
  }

  button.oncontextmenu = event => event.preventDefault();
  button.onpointerdown = event => {
    if (!event.isPrimary || event.button !== 0 || recording || delivery) return;
    button.setPointerCapture(event.pointerId);
    begin(event.pointerId);
  };
  function outside(event) {
    const box = button.getBoundingClientRect();
    return event.clientX < box.left || event.clientX > box.right ||
           event.clientY < box.top || event.clientY > box.bottom;
  }
  button.onpointermove = event => {
    if (recording?.id === event.pointerId && outside(event)) stop('Message canceled.');
  };
  button.onpointerup = event => {
    if (recording?.id !== event.pointerId) return;
    if (outside(event)) stop('Message canceled.');
    else send(recording);
  };
  button.onpointercancel = button.onlostpointercapture = event => {
    if (recording?.id === event.pointerId) stop('Message canceled.');
  };
  button.onkeydown = event => {
    if (event.key === 'Escape' && recording) stop('Message canceled.');
    if (event.key !== ' ' && event.key !== 'Enter') return;
    event.preventDefault();
    if (!event.repeat) begin(event.key);
  };
  button.onkeyup = event => {
    if (recording?.id === event.key) send(recording);
  };
  window.addEventListener('blur', () => { if (recording) stop('Message canceled.'); });
  button.onblur = () => { if (typeof recording?.id === 'string') stop('Message canceled.'); };
  return {reset, render};
}
