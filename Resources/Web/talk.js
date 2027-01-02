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

  const toggle = $('videoToggle'), selfie = $('selfie'), dialog = $('videoHelp');
  const cameraPreference = 'couchwatch.talk.video';
  let preview, ticket, displayState, attemptedTicket, preferVideo = false;
  try { preferVideo = localStorage.getItem(cameraPreference) === '1'; } catch {}

  function rememberCamera(enabled) {
    preferVideo = enabled;
    try { localStorage.setItem(cameraPreference, enabled ? '1' : '0'); } catch {}
  }

  const unavailable = 'Mac display changed. Video canceled.';
  function updateCamera(state, next) {
    displayState = state;
    ticket = state === 'ready' ? next : null;
    toggle.setAttribute('aria-disabled', String(!ticket));
    toggle.setAttribute('aria-label', ticket ? 'Video message' : 'Video unavailable. Learn why');
    const active = preview?.ticket || recording?.ticket || delivery?.ticket;
    if (active && active !== ticket) {
      reset();
      hint.textContent = unavailable;
    }
  }

  function usableVideo(stream, recording) {
    const tracks = stream.getTracks();
    return tracks.some(track => track.kind === 'video') && tracks.some(track => track.kind === 'audio') &&
      tracks.every(track => track.readyState === 'live' && !track.muted &&
        (track.enabled || (!recording && track.kind === 'audio')));
  }

  function closeCamera() {
    if (!preview) return;
    clearTimeout(preview.timer);
    preview.stream?.getTracks().forEach(track => {
      track.onmute = track.onended = null;
      track.stop();
    });
    preview = null;
    selfie.hidden = true;
    selfie.srcObject = null;
    toggle.setAttribute('aria-pressed', 'false');
    button.disabled = !!delivery;
  }

  $('closeVideoHelp').onclick = () => dialog.close();
  toggle.onclick = async () => {
    if (!getView() || recording || document.hidden) return;
    if (preview) {
      rememberCamera(false);
      closeCamera();
      if (delivery) toggle.disabled = true;
      else display('Hold to talk', help);
      return;
    }
    if (delivery) return;
    if (!ticket) {
      $('videoReason').textContent = ({
        locked: 'Your Mac is locked. Unlock it to play a video.',
        asleep: 'Your Mac display is asleep. Wake it and unlock the Mac to play a video.',
        screensaver: 'The Mac screen saver is running. Dismiss it and unlock the Mac to play a video.',
        inactive: 'Switch back to the Mac account running CouchWatch to play a video.'
      })[displayState] || 'CouchWatch can’t confirm that the Mac is unlocked and its display is awake.';
      dialog.showModal();
      return;
    }
    return openCamera();
  };

  async function openCamera() {
    // At most one automatic attempt per live view and display ticket.
    // A denied permission or interrupted camera needs a deliberate retry.
    attemptedTicket = ticket;
    const mimeType = ['video/mp4;codecs=avc1.42E01F,mp4a.40.2', 'video/mp4']
      .find(type => window.MediaRecorder?.isTypeSupported(type));
    if (!mimeType || !navigator.mediaDevices?.getUserMedia) {
      return stop('Video recording isn’t available in this browser. Try Safari.');
    }
    const camera = preview = {ticket, mimeType};
    toggle.setAttribute('aria-pressed', 'true');
    button.disabled = true;
    display('Checking Mac…', 'Checking the Mac display before opening your camera.');
    camera.timer = setTimeout(() => {
      if (preview === camera) stop('Camera closed. Tap the video button to try again.');
    }, 30000);
    try {
      await request('/talk-video-check', {'X-View':getView().id, 'X-Video-Ticket':camera.ticket});
    } catch (error) {
      if (preview !== camera) return;
      if (error === 423) return updateCamera('unknown', null);
      return stop('Couldn’t check the Mac display. Try again.');
    }
    if (preview !== camera) return;
    display('Opening camera…', 'Allow camera and microphone access if asked.');
    try {
      const stream = await navigator.mediaDevices.getUserMedia({
        audio:{channelCount:1, echoCancellation:true},
        video:{facingMode:'user', width:{ideal:640,max:1280}, height:{ideal:480,max:720}, frameRate:{ideal:24,max:30}}
      });
      if (preview !== camera) return stream.getTracks().forEach(track => track.stop());
      camera.stream = stream;
      stream.getAudioTracks()[0].enabled = false;
      for (const track of stream.getTracks()) {
        track.onmute = track.onended = () => {
          if (preview !== camera) return;
          if (delivery) {
            closeCamera();
            toggle.disabled = true;
          } else stop('Camera interrupted. Video canceled.');
        };
      }
      selfie.muted = true;
      selfie.srcObject = stream;
      selfie.hidden = false;
      await selfie.play();
      if (preview !== camera) return;
      if (!usableVideo(stream, false)) return stop('Camera interrupted. Video canceled.');
      clearTimeout(camera.timer);
      camera.ready = true;
      rememberCamera(true);
      button.disabled = false;
      display('Hold to record video', help);
    } catch (error) {
      if (preview === camera) stop(error.name === 'NotAllowedError' ?
        'Allow camera and microphone access in Safari, then try again.' : 'Couldn’t open the camera. Try again.');
    }
  }

  function render(percent, state, next) {
    updateCamera(state, next);
    if (preferVideo && ticket && attemptedTicket !== ticket && getView() &&
        !document.hidden && !dialog.open && !preview && !recording && !delivery) openCamera();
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
    toggle.disabled = !!recording || (!!delivery && !preview);
    button.setAttribute('data-state', state);
    $('talkLabel').textContent = label;
    hint.textContent = message;
  }

  function stop(message, keepPreview = false) {
    const item = recording;
    recording = null;
    if (item) {
      clearTimeout(item.limit);
      clearInterval(item.countdown);
      if (item.recorder?.state === 'recording') item.recorder.stop();
      if (item.ticket) item.stream?.getAudioTracks().forEach(track => { track.enabled = false; });
      else item.stream?.getTracks().forEach(track => track.stop());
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
    if (!keepPreview) closeCamera();
    display(preview?.ready ? 'Hold to record video' : 'Hold to talk', message || help);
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
    finishDelivery(message);
  }

  function send(item) {
    if (recording !== item) return;
    if (document.hidden || getView() !== item.view) return stop();
    if (item.ticket && (!item.stream || !usableVideo(item.stream, true))) return stop('Video interrupted. Message canceled.');
    if (item.started == null) return stop('Wait for “Recording” before speaking. Hold again to try.', true);
    if (performance.now() - item.started < 200) return stop('Too short to send. Hold a little longer.', true);
    const token = delivery = {ticket:item.ticket};
    // stop() dispatches the last dataavailable event before the stop event.
    item.recorder.onstop = () => item.failed ?
      failed(token, 'Recording interrupted. Message canceled.') : deliver(item, token);
    stop(null, true);
    button.disabled = true;
    display('Sending…', item.ticket ? 'Sending your video to the Mac.' : 'Sending your voice to the Mac.', 'busy');
    token.timer = setTimeout(() => failed(token, 'Couldn’t prepare your message. Hold again to retry.'), 5000);
  }

  async function deliver(item, token) {
    let bytes;
    try {
      if (item.ticket) {
        bytes = new Blob(item.chunks, {type:'video/mp4'});
        if (bytes.size < 12) return failed(token, 'No video captured. Try again.');
        if (bytes.size > 4 * 1024 * 1024) return failed(token, 'Video too large. Try a shorter message.');
      } else bytes = await pcm(item.chunks);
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
      if (item.ticket) {
        headers['Content-Type'] = 'video/mp4';
        headers['X-Video-Ticket'] = item.ticket;
        token.upload = new AbortController();
        token.timer = setTimeout(() => token.upload.abort(), 27000);
      }
      const response = await request(item.ticket ? '/talk-video' : '/talk', headers, false, bytes, token.upload?.signal);
      clearTimeout(token.timer);
      token.upload = null;
      if (delivery !== token) return;
      const duration = Number(response.headers.get('X-Playback-Ms')) || (item.ticket ? 10000 : 1000 * bytes.byteLength / (rate * 2));
      const volume = response.headers.get('X-Talk-Volume');
      if (volume) {
        savedVolume = Number(volume);
        showVolume(savedVolume);
      }
      display('Playing on Mac',
        volume ? 'Built-in speakers · ' + volume + '%' : 'Room audio and sound detection pause during playback.', 'busy');
      token.timer = setTimeout(() => {
        if (delivery === token) finishDelivery();
      }, duration + 150);
    } catch (error) {
      if (error === 423 && delivery === token) return updateCamera('unknown', null);
      failed(token, error === 422 ? 'Couldn’t play this video. Try a shorter recording.' :
        error === 409 ? 'Mac busy. Try again in a moment.' :
        error === 503 ? 'Couldn’t play through the Mac’s built-in speakers.' :
        'Couldn’t confirm playback. Check your connection.');
    }
  }

  function reset() {
    if (dialog.open) dialog.close();
    if (!getView()) {
      ticket = null;
      displayState = null;
      toggle.setAttribute('aria-disabled', 'true');
    }
    attemptedTicket = null;
    finishDelivery(null, false);
  }

  function finishDelivery(message, keepPreview = true) {
    clearTimeout(delivery?.timer);
    delivery?.upload?.abort();
    delivery = null;
    editing = false;
    if (savedVolume != null && !getView()?.volumeSave) showVolume(savedVolume);
    button.disabled = false;
    stop(message, keepPreview);
  }

  async function begin(id) {
    const view = getView();
    if (!view || document.hidden || recording || delivery) return;
    if (preview && !preview.ready) return;
    if (!navigator.mediaDevices?.getUserMedia || !window.MediaRecorder || (!preview && !window.OfflineAudioContext)) {
      return stop('Open the paired dashboard in Safari to use your microphone.');
    }
    const camera = preview;
    const item = recording = {view, id, ticket:camera?.ticket, volumeSave: view.volumeSave, restore: !video.muted, chunks:[]};
    video.muted = true;
    $('sound').disabled = true;
    if (view.audio && !view.fallback && !view.needsPlay) soundButton(view);
    if (camera) display('Starting video…', 'Wait for “Recording”.');
    else display('Starting mic…', 'Allow microphone access if asked. Wait for “Recording”.');
    item.limit = setTimeout(() => {
      if (recording === item) stop(camera ? 'Video didn’t start. Tap the camera to try again.' : item.stream ?
        'The microphone opened but recording didn’t start. Close other audio apps and try again.' :
        'Microphone not ready. Allow access and hold again.');
    }, 10000);
    try {
      // A touch down isn't a playback gesture in iOS Safari. Capture directly
      // from the stream so a suspended AudioContext can't block recording.
      const stream = camera?.stream || await navigator.mediaDevices.getUserMedia({audio:{channelCount:1, echoCancellation:true}});
      if (recording !== item) return stream.getTracks().forEach(track => track.stop());
      item.stream = stream;
      if (!camera) display('Starting mic…', 'Microphone connected. Waiting for the recorder.');
      if (camera) stream.getAudioTracks()[0].enabled = true;
      const interrupted = () => {
        if (recording === item) stop(camera ? 'Video interrupted. Message canceled.' : 'Microphone interrupted. Message canceled.');
      };
      // Video tracks keep their interruption handlers across successive holds.
      if (!camera) for (const track of stream.getAudioTracks()) track.onmute = track.onended = interrupted;
      if (camera && !usableVideo(stream, true)) return interrupted();
      const options = camera ? {mimeType:camera.mimeType, videoBitsPerSecond:1500000, audioBitsPerSecond:96000} :
        MediaRecorder.isTypeSupported('audio/mp4') ? {mimeType:'audio/mp4'} : {};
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
        if (camera && !usableVideo(stream, true)) return interrupted();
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
      if (recording === item) stop(camera ? 'Couldn’t record video. Check camera and microphone access.' : error.name === 'NotAllowedError' ?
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
    if (recording?.id === event.pointerId && outside(event)) stop('Message canceled.', true);
  };
  button.onpointerup = event => {
    if (recording?.id !== event.pointerId) return;
    if (outside(event)) stop('Message canceled.', true);
    else send(recording);
  };
  button.onpointercancel = button.onlostpointercapture = event => {
    if (recording?.id === event.pointerId) stop('Message canceled.', true);
  };
  button.onkeydown = event => {
    if (event.key === 'Escape' && recording) stop('Message canceled.', true);
    if (event.key !== ' ' && event.key !== 'Enter') return;
    event.preventDefault();
    if (!event.repeat) begin(event.key);
  };
  button.onkeyup = event => {
    if (recording?.id === event.key) send(recording);
  };
  window.addEventListener('blur', () => { if (recording) stop('Message canceled.', true); });
  button.onblur = () => { if (typeof recording?.id === 'string') stop('Message canceled.', true); };
  return {reset, render};
}
