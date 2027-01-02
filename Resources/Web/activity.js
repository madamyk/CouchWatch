'use strict';

const areaPaths = {
  dot: 'M4.5 12a7.5 7.5 0 1 0 15 0a7.5 7.5 0 1 0-15 0Z',
  couch: 'M3 9V7Q3 4 6 4H11V12H7Q7 9 3 9M13 4H18Q21 4 21 7V9Q17 9 17 12H13ZM0 12Q0 9 3 10Q5 10 5 14H19Q19 10 21 10Q24 9 24 12V16Q24 19 21 19V21H19V19H5V21H3V19Q0 19 0 16Z',
  bed: 'M2 10V7Q2 4 5 4H19Q22 4 22 7V10H20V9Q20 7 18 7H15Q13 7 13 9V10H11V9Q11 7 9 7H6Q4 7 4 9V10ZM0 15Q0 12 3 12H21Q24 12 24 15V21H22V19H2V21H0Z',
  armchair: 'M5 9V5Q5 2 8 2H16Q19 2 19 5V9Q15 9 15 14H9Q9 9 5 9M1 13Q1 10 4 10Q7 10 7 13V16H17V13Q17 10 20 10Q23 10 23 13V17Q23 20 20 20V22H18V20H6V22H4V20Q1 20 1 17Z',
  dogBed: "M0 11 C0 5 5 3 12 3 S24 5 24 11 V15 C24 20 18 21 12 21 S0 20 0 15 Z M3 11 C3 6 21 6 21 11 C21 12 19 11 18 14 C17 18 7 18 6 14 C5 11 3 12 3 11 Z M6.5 11.5 C9 9.5 15 9.5 17.5 11.5 Q16 13 16 14 Q12 16 8 14 Q8 13 6.5 11.5 Z",
  paw: 'M0 10a2.5 3.5 0 1 0 5 0a2.5 3.5 0 1 0-5 0M6 5a2.5 3.5 0 1 0 5 0a2.5 3.5 0 1 0-5 0M13 5a2.5 3.5 0 1 0 5 0a2.5 3.5 0 1 0-5 0M19 10a2.5 3.5 0 1 0 5 0a2.5 3.5 0 1 0-5 0M4 19C4 16 9 10 12 10S20 16 20 19Q20 24 12 21Q4 24 4 19'
};

function areaIcon(area) {
  const ns = 'http://www.w3.org/2000/svg';
  const svg = document.createElementNS(ns, 'svg'), path = document.createElementNS(ns, 'path');
  svg.setAttribute('class', 'areaIcon');
  svg.setAttribute('viewBox', '0 0 24 24');
  svg.setAttribute('aria-hidden', 'true');
  svg.style.color = area.color;
  path.setAttribute('fill-rule', 'evenodd');
  path.setAttribute('d', areaPaths[area.icon] || areaPaths.dot);
  svg.append(path);
  return svg;
}

function createActivity({$, time, rangeTime, duration, indicatorIcon, notice, getStatus, request}) {
  const reasons = {paused:'Paused', open:'In progress', exit:'Left area', interrupted:'Interrupted', stopped:'Watch ended', trackingOff:'Tracking turned off'};
  let picture, historyKey;
  function expandPhoto(expanded) {
    $('photo').className = expanded ? 'expanded' : '';
    $('expandPhoto').setAttribute('aria-pressed', String(expanded));
  }
  $('expandPhoto').onclick = () => expandPhoto($('photo').className !== 'expanded');
  function closePhoto() {
    expandPhoto(false);
    $('entryNav').hidden = true;
    $('photo').close();
    $('evidence').removeAttribute('src');
    picture = null;
  }
  $('close').onclick = closePhoto;
  $('photo').oncancel = event => {
    event.preventDefault();
    if ($('photo').className === 'expanded') expandPhoto(false);
    else closePhoto();
  };
  $('evidence').onerror = () => { closePhoto(); notice('This photo is no longer available.'); };
  const visitDate = new Intl.DateTimeFormat('en-GB', {timeZone:'Europe/Warsaw', day:'numeric', month:'short'});
  const dated = (seconds, span) => visitDate.format(seconds * 1000) + ' · ' + rangeTime(seconds, span);
  const describe = v => v.area + ' · ' + time(v.start) + ' – ' + (v.end ? time(v.end) : 'now') + ' · ' + duration(v.duration);
  const entryTitle = v => v.entryTitle || 'Entered ' + v.area;
  const outcome = v => v.outcome || (v.reason === 'lost' ? v.area + ' · Last sighting' : reasons[v.reason]) || 'Visit ended';
  let reviewSession, reviewVisits = [], previewID, menuKey, selectedSound, scrubbing = false;
  // Visits arrive newest first. Moving forward in time decreases the list index.
  function updateEntryNav() {
    const index = reviewVisits.findIndex(v => v.id === picture);
    $('entryNav').hidden = index < 0 || reviewVisits.length < 2;
    if (index < 0) return;
    const v = reviewVisits[index];
    $('caption').textContent = entryTitle(v) + ' · ' + time(v.start) + ' · ' + duration(v.duration);
    $('entryPosition').textContent = (reviewVisits.length - index) + ' of ' + reviewVisits.length;
    $('previousEntry').disabled = index === reviewVisits.length - 1;
    $('nextEntry').disabled = index === 0;
  }
  function openPhoto(v) {
    picture = v.id;
    updateEntryNav();
    $('evidence').alt = entryTitle(v);
    $('evidence').src = '/photo/' + v.id;
    if (!$('photo').open) $('photo').showModal();
  }
  function stepEntry(delta) {
    const index = reviewVisits.findIndex(v => v.id === picture);
    if (index >= 0 && reviewVisits[index + delta]) openPhoto(reviewVisits[index + delta]);
  }
  $('previousEntry').onclick = () => stepEntry(1);
  $('nextEntry').onclick = () => stepEntry(-1);
  $('photo').onkeydown = event => {
    if ($('entryNav').hidden || !['ArrowLeft','ArrowRight'].includes(event.key)) return;
    event.preventDefault();
    stepEntry(event.key === 'ArrowLeft' ? 1 : -1);
  };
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
  const slider = $('slider'), tracks = $('tracks'), playhead = $('playhead');
  let pointer, dragged = false;
  function resetPreview() {
    pointer = null;
    slider.value = '0';
    if (reviewSession) slider.setAttribute('aria-valuetext', time(reviewSession.start));
    else slider.removeAttribute('aria-valuetext');
    playhead.style.left = '0%';
    scrubbing = false;
    selectClip();
    selectedSound = null;
    hideSnapshot();
    $('change').textContent = 'Drag across the timeline to review.';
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
    const seconds = Number(slider.value);
    playhead.style.left = (100 * seconds / Math.max(.001, slider.max)) + '%';
    const at = wallTime(reviewSession, seconds);
    const sound = reviewSession.sounds?.find(s => s.time === selectedSound);
    selectClip(sound);
    if (sound) {
      const caption = sound.label + ' · ' + time(sound.time) + (sound.photo ? ' · Photo ' + time(sound.captured) : '');
      $('change').textContent = caption;
      slider.setAttribute('aria-valuetext', caption);
      if (!sound.photo) return hideSnapshot();
      if (previewID !== sound.photo) {
        previewID = sound.photo;
        const path = '/bark-photo/' + sound.photo;
        $('snapshot').alt = 'Dog during a barking episode';
        $('snapshot').src = path;
        $('snapshot').hidden = false;
        $('snapshot').onclick = () => {
          picture = sound.photo;
          $('entryNav').hidden = true;
          $('evidence').alt = sound.label;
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
    slider.setAttribute('aria-valuetext', $('change').textContent);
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
  function scrubTime() {
    selectedSound = null;
    scrub();
  }
  slider.oninput = scrubTime;

  // Let taps activate photos and sound markers, and vertical swipes scroll the page.
  function seek(clientX) {
    const {left, width} = tracks.getBoundingClientRect();
    const fraction = Math.max(0, Math.min(1, (clientX - left) / width));
    slider.value = String(fraction * slider.max);
    scrubTime();
  }
  tracks.onpointerdown = event => {
    if (!event.isPrimary || event.button !== 0 || slider.disabled) return;
    dragged = false;
    pointer = {id:event.pointerId, start:event.clientX, button:event.target.closest('button,[role="button"]')};
    (pointer.button || tracks).setPointerCapture(pointer.id);
  };
  tracks.onpointermove = event => {
    if (pointer?.id !== event.pointerId) return;
    if (!dragged && Math.abs(event.clientX - pointer.start) < 5) return;
    dragged = true;
    seek(event.clientX);
  };
  tracks.onpointerup = event => {
    if (pointer?.id !== event.pointerId) return;
    if (dragged || !pointer.button) seek(event.clientX);
    pointer = null;
  };
  tracks.onpointercancel = tracks.onlostpointercapture = event => {
    if (pointer?.id === event.pointerId) pointer = null;
  };
  tracks.addEventListener('click', event => {
    if (dragged && event.detail) event.stopPropagation();
  }, true);
  $('snapshot').onerror = hideSnapshot;
  const soundKind = sound => sound.video ? 'video' : sound.talk ? 'mic' : ({Barking:'bark', Whimpering:'whimper', Howling:'howl'}[sound.label] || 'bark');
  function chooseSound(sound) {
    selectedSound = sound.time;
    slider.value = String(activeSeconds(reviewSession, sound.time));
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
      const message = episodes.find(s => s.talk);
      const kind = message ? soundKind(message) : episodes.every(s => s.label === first.label) ? soundKind(first) : 'bark';
      button.className = kind;
      const iconKey = kind + ':' + episodes.length;
      if (button.iconKey !== iconKey) {
        button.iconKey = iconKey;
        button.replaceChildren();
        button.append(indicatorIcon(kind));
        if (episodes.length > 1) {
          const badge = document.createElement('span');
          badge.textContent = String(episodes.length);
          button.append(badge);
        }
      }
      let label = first.label + ' · ' + time(first.time);
      if (episodes.length > 1) {
        label = episodes.length + ' sounds starting at ' + time(first.time) + '. Tap repeatedly to cycle.';
      }
      button.setAttribute('aria-label', label);
      button.setAttribute('aria-pressed', String(episodes.some(s => s.time === selectedSound)));
      button.onclick = () => {
        const index = episodes.findIndex(s => s.time === selectedSound);
        chooseSound(episodes[(index + 1) % episodes.length]);
        $('sounds').open = true;
        $('soundTimes').querySelector('[aria-pressed="true"]')?.scrollIntoView({block:'nearest'});
      };
    });
  }
  window.addEventListener('resize', () => {
    if (reviewSession) drawSoundTrack(reviewSession, reviewSession.sounds);
  });

  // Duration, percentages and bar geometry change on every live poll. Keep
  // controls in the DOM while the events they represent stay the same.
  function layoutChanged(container, parts) {
    const key = JSON.stringify(parts);
    if (container.layoutKey === key) return false;
    container.layoutKey = key;
    container.replaceChildren();
    return true;
  }

  function graph(visits, chart) {
    $('timeline').hidden = !chart;
    if (!chart) {
      layoutChanged($('bars'), null);
      layoutChanged($('pauseTrack'), null);
      layoutChanged($('totals'), null);
      return drawSoundTrack(null, []);
    }
    const span = chart.end - chart.start;
    const endLabel = chart.paused ? 'Paused' : chart.active ? 'Now' : rangeTime(chart.end, span);
    $('sessionTime').textContent = dated(chart.start, span) + ' – ' + endLabel + ' · Warsaw';
    const totals = $('totals'), areas = chart.areas.filter(item => item.seconds >= 1);
    const newTotals = layoutChanged(totals, [chart.id, !!chart.outside, areas.map(a => [a.id,a.name,a.color,a.icon])]);
    for (const [index, item] of areas.entries()) {
      if (newTotals) {
        const row = document.createElement('div'), label = document.createElement('strong');
        if (item.icon) {
          label.className = 'withIcon';
          label.append(areaIcon(item), item.name);
        } else if (item.id === 'unknown' && chart.outside) {
          label.className = 'withIcon';
          label.append(indicatorIcon('notDetected'), item.name);
        } else {
          label.textContent = item.name;
        }
        if (item.color) row.style.setProperty('--area', item.color);
        row.append(label, document.createElement('span'));
        totals.append(row);
      }
      const detail = totals.children[index].children[1];
      const percent = item.fraction > 0 && item.fraction < .01 ? '<1' : Math.round(item.fraction * 100);
      detail.textContent = duration(item.seconds) + (item.fraction < 0 ? '' : ' · ' + percent + '%');
    }
    $('totals').hidden = !$('totals').children.length;
    const sounds = chart.sounds;
    drawSoundTrack(chart, sounds);
    $('sounds').hidden = !sounds.length;
    const times = $('soundTimes');
    const key = chart.id + JSON.stringify(sounds);
    if (times.datasetKey !== key) {
      $('soundCount').textContent = 'Sounds · ' + sounds.length + (sounds.length === 1 ? ' episode' : ' episodes');
      $('soundCount').append(indicatorIcon('bark'));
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
        button.setAttribute('aria-label', (sound.clip ? 'Play ' : '') + sound.label + ' · ' + stamp.textContent + (sound.photo ? ' · Photo' : ''));
        button.onclick = () => {
          chooseSound(sound);
          if (!sound.clip) return;
          // Keep play() inside the tap for Safari, even when the marker already selected this clip.
          clip.play().catch(error => {
            if (clipID !== sound.clip || error.name === 'AbortError' || clip.error) return;
            notice('Couldn’t start the clip. Tap play in the audio player to retry.');
          });
        };
        times.append(button);
      }
    }
    const active = activeSeconds(chart, chart.end);
    $('from').textContent = rangeTime(chart.start, active);
    $('through').textContent = rangeTime(wallTime(chart, active), active);
    const middle = rangeTime(wallTime(chart, active / 2), active);
    $('midpoint').textContent = middle === $('from').textContent || middle === $('through').textContent ? '' : middle;
    const scale = 360 / Math.max(0.001, active);
    const bars = $('bars');
    layoutChanged(bars, [chart.id, chart.outside?.length, visits.map(v => v.id)]);
    let position = 0;
    function bar(shape) {
      const existing = bars.children[position++];
      if (existing) return existing;
      const node = document.createElementNS('http://www.w3.org/2000/svg', shape);
      bars.append(node);
      return node;
    }
    function placeBar(x, width, attrs) {
      const path = bar('path');
      const end = x + width;
      const radius = Math.min(5, width / 2);
      const left = x <= 0 ? 0 : radius;
      const right = end >= 359.999 ? 0 : radius;
      const d = `M${x + left} 7 H${end - right} Q${end} 7 ${end} ${7 + right}
                 V${37 - right} Q${end} 37 ${end - right} 37 H${x + left}
                 Q${x} 37 ${x} ${37 - left} V${7 + left} Q${x} 7 ${x + left} 7 Z`;
      path.setAttribute('d', d);
      for (const [name,value] of Object.entries(attrs)) path.setAttribute(name, value);
      return path;
    }
    for (const [start, end] of chart.outside || []) {
      const left = activeSeconds(chart, start);
      placeBar(left * scale, (activeSeconds(chart, end) - left) * scale, {
        fill:chart.outsideColor, 'aria-label':'Other place · ' + time(start) + ' – ' + time(end)
      });
    }
    for (const v of visits) {
      const width = Math.max(4, v.width * 360);
      const path = placeBar(Math.min(360 - width, v.offset * 360), width, {
        fill:v.color, tabindex:0, role:'button', 'aria-label':describe(v)
      });
      path.onclick = () => openPhoto(v);
      path.onkeydown = event => {
        if (event.key === 'Enter' || event.key === ' ') { event.preventDefault(); openPhoto(v); }
      };
    }
    const pauses = chart.pauses || [];
    const trackPauses = $('pauseTrack');
    if (layoutChanged(trackPauses, pauses.length)) {
      for (const _ of pauses) {
        const mark = document.createElement('span');
        mark.setAttribute('role', 'img');
        trackPauses.append(mark);
      }
    }
    pauses.forEach(([start, end], index) => {
      const mark = trackPauses.children[index];
      const percent = activeSeconds(chart, start) * scale / 360 * 100;
      mark.style.left = `clamp(15px, ${percent}%, 100% - 15px)`;
      mark.setAttribute('aria-label','Paused · ' + time(start) + (end > start ? ' – ' + time(end) : ''));
    });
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
    if (picture) updateEntryNav();
    const span = session ? activeSeconds(session, session.end) : 0;
    $('scrub').hidden = span === 0;
    slider.disabled = !span;
    slider.max = String(span);
    if (switched || !span) {
      resetPreview();
    } else if (scrubbing) {
      scrub();
    }
    const rebuild = layoutChanged($('visits'), [session?.id, data.dogName,
      visits.map(v => [v.id, v.area, v.color, v.icon, v.reason, v.move, v.gapDuration, v.entryTitle, v.outcome])]);
    if (!session) {
      if (!rebuild) return;
      const empty = document.createElement('p');
      empty.textContent = 'No sessions yet.';
      $('visits').append(empty);
    }
    let rowIndex = 0;
    for (const [index, v] of visits.entries()) {
      const previous = visits[index + 1];
      const title = v.area + ' · ' + duration(v.duration);
      const range = rangeTime(v.start, v.duration) + ' – ' + (v.end ? rangeTime(v.end, v.duration) : 'Now');
      if (!rebuild) {
        const row = $('visits').children[rowIndex++];
        if (previous && (previous.move || v.gapDuration)) rowIndex++;
        const [label, detail] = row.children[0].children;
        if (label.textContent !== title) label.textContent = title;
        if (detail.textContent !== range) detail.textContent = range;
        continue;
      }
      const row = document.createElement('article'), description = document.createElement('div');
      const label = document.createElement('strong'), detail = document.createElement('p');
      label.textContent = title;
      const result = document.createElement('p');
      detail.textContent = range;
      result.textContent = outcome(v);
      result.className = 'outcome';

      description.append(label, detail);
      if (!v.move && v.reason !== 'lost') description.append(result);
      row.append(description);
      const button = document.createElement('button');
      button.className = 'entryPreview';
      const thumbnail = document.createElement('img');
      thumbnail.alt = '';
      thumbnail.loading = 'lazy';
      thumbnail.decoding = 'async';
      thumbnail.onerror = () => { button.textContent = 'Entry'; };
      thumbnail.src = '/thumbnail/' + v.id;
      button.append(thumbnail);
      button.setAttribute('aria-label', entryTitle(v) + ' photo');
      button.onclick = () => openPhoto(reviewVisits[index]);
      row.append(button, areaIcon(v));
      $('visits').append(row);
      if (previous?.move) {
        const move = document.createElement('button');
        move.className = 'between transfer';
        move.setAttribute('aria-label', entryTitle(v) + ' photo');
        move.onclick = () => openPhoto(reviewVisits[index]);
        for (const zone of [previous, v]) {
          if (zone === v) {
            const direction = document.createElement('span');
            direction.textContent = 'to';
            move.append(direction);
          }
          const name = document.createElement('span');
          name.append(areaIcon(zone), zone.area);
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
  // Keep the control poll independent of history I/O. Only the selected
  // session needs a timeline, and a completed one is stable until invalidated.
  let catalog, detail, loading, sequence = 0;
  function clearHistory() {
    ++sequence;
    loading = catalog = detail = undefined;
    historyKey = menuKey = undefined;
    $('visits').hidden = false;
    timeline({sessions:[], visits:[]});
  }
  function render(data) {
    if (!data.historyRevision) return timeline(data); // Older Mac or local preview.
    return load(data);
  }
  async function load(data) {
    const revision = data.historyRevision;
    const selected = $('sessions').value;
    if (loading?.revision === revision && loading.selected === selected) return;
    const token = ++sequence;
    loading = {revision, selected};
    try {
      if (catalog?.revision !== revision) {
        // A revision can mean that the displayed visit was just archived.
        closePhoto();
        resetPreview();
        $('timeline').hidden = true;
        $('visits').hidden = true;
        historyKey = undefined;
        detail = undefined;
        const index = await (await request('/history')).json();
        if (token !== sequence) return;
        if (index.revision !== revision) return clearHistory();
        catalog = index;
      }
      const list = catalog.sessions;
      const watch = list.find(s => s.id === selected) || list[0];
      if (!watch) {
        $('visits').hidden = false;
        return timeline({...data, sessions:[], visits:[]});
      }
      if (watch.active || detail?.sessions[0]?.id !== watch.id) {
        const result = await (await request('/session/' + watch.id)).json();
        if (token !== sequence) return;
        if (result.revision !== revision || result.sessions[0]?.id !== watch.id) return clearHistory();
        detail = result;
      }
      const sessions = list.map(s => s.id === watch.id ? detail.sessions[0] : s);
      $('visits').hidden = false;
      timeline({...data, sessions, visits:detail.visits});
    } catch {
      if (token === sequence) clearHistory();
    } finally {
      if (token === sequence) loading = undefined;
    }
  }
  $('sessions').onchange = () => { const data = getStatus(); if (data) return render(data); };

  return {
    render,
    hide() {
      if (catalog || loading) clearHistory();
      closePhoto();
      resetPreview();
    },
    invalidate() { historyKey = menuKey = undefined; }
  };
}
