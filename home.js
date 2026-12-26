'use strict';
(() => {
  const $ = (sel, parent = document) => parent.querySelector(sel);
  const $$ = sel => Array.from(document.querySelectorAll(sel));
  const one = (list, current) => list.forEach(el => el.setAttribute('aria-pressed', String(el === current)));
  const label = (button, name, icon) => {
    if (button.title === name) return;
    button.title = name;
    button.setAttribute('aria-label', name);
    if (icon) $('i', button).className = 'ic ' + icon;
  };

  function whenNear(element, load, margin = 320) {
    if (!('IntersectionObserver' in window)) return load();
    const observer = new IntersectionObserver(entries => {
      if (!entries.some(entry => entry.isIntersecting)) return;
      observer.disconnect();
      load();
    }, {rootMargin: margin + 'px 0px'});
    observer.observe(element);
  }

  // The wipe uses two exports of the same nine seconds. The edited video owns the clock.
  const player = $('#comparePlayer'), edited = $('#result'), raw = $('#source');
  const stage = $('#comparison'), wipe = $('#wipe'), seek = $('#scrub');
  const pp = $('#pp'), mute = $('#mute'), full = $('#full');
  const chapters = $$('[data-time]'), time = $('#time');
  const movie = $('#movie'), expanded = $('#expanded');
  whenNear(stage, () => {
    for (const v of [edited,raw]) v.poster = v.dataset.poster;
  });
  let position = 6.93, firstPlay = true, started = false, frame = 0;
  let generation = 0, wantsPlayback = false, resumeOnSeek = false;
  let manualWipe = false, lastChapter = -1;
  const reducedMotion = matchMedia('(prefers-reduced-motion: reduce)');
  function followDemo(time) {
    // Keep the first click and the input field visible. Any gesture takes over until reset.
    if (manualWipe) return;
    const v = Math.min(1, Math.max(0,(time - 0.05)/0.9), Math.max(0,(5.85 - time)/0.92));
    const eased = reducedMotion.matches ? (v > 0.5 ? 1 : 0) : v * v * (3 - 2 * v);
    const next = Math.round(37 - eased * 33);
    if (next !== Number(wipe.value)) { wipe.value = next; setWipe(); }
  }
  function setWipe() {
    const at = Number(wipe.value);
    stage.style.setProperty('--at', at + '%');
    const x = stage.clientWidth * at / 100;
    const fromLeft = $('.before', stage), fromRight = $('.after', stage);
    fromLeft.style.opacity = x < fromLeft.offsetWidth + 25 ? 0 : 1;
    fromRight.style.opacity = (stage.clientWidth - x) < fromRight.offsetWidth + 25 ? 0 : 1;
    wipe.setAttribute('aria-valuetext', '左侧原画 ' + at + '%，右侧成片 ' + (100 - at) + '%');
  }
  wipe.addEventListener('pointerdown', () => { manualWipe = true; });
  wipe.addEventListener('input', () => { manualWipe = true; setWipe(); });
  wipe.addEventListener('dblclick', () => { manualWipe = false; followDemo(position); });
  wipe.title = '拖动比较画面，双击恢复默认位置';
  new ResizeObserver(setWipe).observe(stage);
  const duration = () => Math.min(9, Number.isFinite(edited.duration) ? edited.duration : 9);
  function updateClock() {
    position = Math.min(duration(), position);
    const clock = '0:0' + Math.floor(position + 0.0001);
    if (time.textContent !== clock) time.textContent = clock;
    followDemo(position);
    seek.value = position;
    seek.style.setProperty('--pos', (position / duration() * 100) + '%');
    seek.setAttribute('aria-valuetext', position.toFixed(2) + ' 秒，共 9 秒');
    const chapter = position < 1.9 ? 0 : position < 5.21 ? 1 : 2;
    if (chapter !== lastChapter) {
      lastChapter = chapter;
      one(chapters, chapters[chapter]);
    }
    const ended = position >= duration() - 0.015;
    if (wantsPlayback) label(pp, '暂停对比', 'pause');
    else if (ended) label(pp, '重新播放', 'rotate-clockwise');
    else label(pp, firstPlay ? '从头播放 9 秒对比' : '播放对比', 'play');
  }
  const pair = [edited, raw], loading = $('.buffering',stage);
  let stalled = false, waitStarted = 0;
  function jump(t) {
    position = Math.max(0, Math.min(duration(), t));
    for (const v of pair) {
      if (v.readyState && Math.abs(v.currentTime - position) > .001) v.currentTime = position;
    }
    updateClock();
  }
  function pausePair() {
    generation++;
    cancelAnimationFrame(frame);
    for (const v of pair) v.pause();
    raw.playbackRate = 1;
  }
  function hold() {
    wantsPlayback = stalled = false;
    loading.hidden = true;
    pausePair();
    if (started && edited.readyState >= 2 && !edited.seeking) {
      position = Math.min(edited.currentTime, duration());
      if (raw.readyState && Math.abs(raw.currentTime-position) > .016) raw.currentTime = position;
    }
    updateClock();
  }
  function bufferedAhead(v) {
    const ranges = v.buffered;
    for (let i = 0; i < ranges.length; i++) {
      if (ranges.start(i) <= position + .02 && ranges.end(i) >= position) return ranges.end(i) - position;
    }
    return 0;
  }
  // Freeze both sides at the edited frame. Reposition the silent side only
  // once per stall, never on successive animation frames while it downloads.
  function waitForPair() {
    if (stalled || !wantsPlayback || edited.ended || edited.seeking || raw.seeking) return;
    stalled = true;
    waitStarted = performance.now();
    pausePair();
    loading.hidden = false;
    position = Math.min(edited.currentTime,duration());
    if (raw.readyState && Math.abs(raw.currentTime-position) > .016) raw.currentTime = position;
    updateClock();
    checkBuffer();
  }
  function checkBuffer() {
    if (!stalled || !wantsPlayback) return;
    const elapsed = performance.now() - waitStarted;
    // If the first second takes a while, buffer past the next burst of motion.
    const enough = Math.min(elapsed > 500 ? 2 : 1, duration()-position-.02);
    const ready = pair.every(v => !v.seeking && (v.readyState >= 3 || v.ended));
    // Some mobile browsers limit the amount buffered while paused.
    if (ready && (pair.every(v => bufferedAhead(v) >= enough) || elapsed > 2500)) {
      stalled = false;
      startPair();
    } else {
      frame = requestAnimationFrame(checkBuffer);
    }
  }
  function sync() {
    if (!wantsPlayback || stalled) return;
    if (!edited.seeking) {
      position = Math.min(edited.currentTime, duration());
      if (!raw.seeking && !raw.ended && !edited.ended) {
        if (edited.readyState < 3 || raw.readyState < 3) {
          waitForPair();
          return;
        }
        const delta = raw.currentTime - position;
        // Use small rate changes for ordinary decoder drift.
        const rate = Math.abs(delta) < .007 ? 1 : 1 - Math.max(-.13,Math.min(.13,delta * 6));
        if (Math.abs(raw.playbackRate-rate) > .008) raw.playbackRate = rate;
      }
      updateClock();
    }
    frame = requestAnimationFrame(sync);
  }
  function fallback() {
    hold();
    const help = $('.drag-tip');
    help.textContent = '浏览器暂时无法同步播放。';
    const link = document.createElement('a');
    link.href = 'assets/dogsc.mp4';
    link.textContent = '单独打开样片 ↗';
    link.style.color = 'var(--blue)';
    help.append(link);
  }
  async function startPair() {
    const gen = ++generation;
    loading.hidden = false;
    try {
      await Promise.all(pair.map(v => v.play()));
      if (gen !== generation) return;
      loading.hidden = true;
      if ($('.drag-tip a')) $('.drag-tip').textContent = '拖动白线对比同一时刻，双击恢复自动位置。';
      sync();
    } catch (error) {
      if (gen === generation) fallback();
    }
  }
  function play() {
    if (wantsPlayback) return;
    cancelSounds();
    if (firstPlay || position >= duration() - .015) jump(0);
    initCompare();
    firstPlay = false;
    wantsPlayback = true;
    raw.muted = true;
    updateClock();
    startPair();
  }
  function initCompare() {
    if (started) return;
    started = true;
    for (const v of pair) {
      v.addEventListener('loadedmetadata', () => {
        if (Math.abs(position-v.currentTime) > .001) v.currentTime = position;
      });
      v.addEventListener('error', fallback);
      v.addEventListener('playing', () => {
        // One stream may start long before the other on a cold connection.
        if (pair.some(other => other !== v && other.readyState < 3)) waitForPair();
      });
      v.preload = 'auto';
    }
  }
  edited.addEventListener('ended', hold);
  pp.onclick = () => wantsPlayback ? hold() : play();
  mute.onclick = () => {
    edited.muted = !edited.muted;
    label(mute, edited.muted ? '打开成片音效' : '关闭成片音效', edited.muted ? 'volume-off' : 'volume');
  };
  seek.addEventListener('pointerdown', () => {
    resumeOnSeek = wantsPlayback;
    if (resumeOnSeek) hold();
  });
  seek.addEventListener('input', () => { initCompare(); firstPlay = false; jump(Number(seek.value)); });
  function doneSeeking() {
    if (resumeOnSeek) {
      resumeOnSeek = false;
      if (position < duration() - 0.015) play();
    }
  }
  window.addEventListener('pointerup',doneSeeking);
  window.addEventListener('pointercancel',doneSeeking);
  chapters.forEach(button => button.onclick = () => {
    initCompare();
    hold();
    firstPlay = false;
    jump(Number(button.dataset.time));
  });
  function movePlayer(inDialog) {
    const playing = wantsPlayback;
    hold();
    const parent = inDialog ? expanded : $('.visual');
    const next = inDialog ? null : $('.drag-tip');
    if (parent.moveBefore) parent.moveBefore(player,next);
    else parent.insertBefore(player,next);
    if (inDialog) expanded.showModal();
    label(full, inDialog ? '退出放大' : '放大对比', inDialog ? 'x' : 'arrows-maximize');
    full.hidden = inDialog;
    full.style.display = inDialog ? 'none' : '';
    jump(position);
    if (playing) play();
  }
  full.onclick = () => movePlayer(true);
  expanded.addEventListener('close', () => {
    movePlayer(false);
    full.focus({preventScroll:true});
  });

  // The keyboard plays short, pre-existing one-shots. It never accesses the microphone or typed text.
  const sounds = $$('[data-bank]'), soundBar = $('.audio-bar');
  const tap = $('#tap'), feedback = $('.feedback');
  let bankRequest, takes;
  function loadBanks() {
    if (bankRequest) return bankRequest;
    bankRequest = new Promise((resolve, reject) => {
      const script = document.createElement('script');
      script.src = 'keys.js';
      script.onload = resolve;
      script.onerror = reject;
      document.head.append(script);
    }).then(() => {
      takes = window.KEY_BANKS.map(bank => {
        const bytes = Uint8Array.from(atob(bank.pcm), ch => ch.charCodeAt(0));
        const data = new DataView(bytes.buffer);
        const variants = bytes.length / (2 * bank.frames * bank.channels);
        return Array.from({length:variants},(_,n) => Array.from({length:bank.channels},(_,ch) =>
          Float32Array.from({length:bank.frames},(_,f) =>
            data.getInt16(2 * ((n * bank.frames + f) * bank.channels + ch),true) / 32768
          )
        ));
      });
      paintSounds();
    }).catch(error => {
      bankRequest = null;
      throw error;
    });
    return bankRequest;
  }
  let activeBank = 1, context, audioBuffers, soundGen = 0;
  const counters = sounds.map(() => 0);
  const sources = new Set(), timers = new Set();
  function paintSounds() {
    sounds.forEach((button, i) => {
      const canvas = $('canvas',button), ctx = canvas.getContext('2d');
      const signal = takes[i]?.[0]?.[0];
      if (!signal || !ctx) return;
      const count = 20, chunk = Math.floor(signal.length / count);
      const rms = Array.from({length:count},(_,k) => {
        let sum = 0;
        for(let j = k*chunk; j < (k+1)*chunk; j++) sum += signal[j] * signal[j];
        return Math.sqrt(sum/chunk);
      });
      const peak = Math.max(.0001, ...rms);
      ctx.clearRect(0,0,canvas.width,canvas.height);
      ctx.strokeStyle = activeBank === i ? '#135dc8' : '#ffffff';
      ctx.lineCap = 'round';
      ctx.lineWidth = 2.8;
      rms.forEach((r,k) => {
        const half = 1.2 + 23 * Math.pow(r/peak,.6);
        ctx.beginPath();
        ctx.moveTo(2.5+k*5,27-half); ctx.lineTo(2.5+k*5,27+half);
        ctx.stroke();
      });
    });
  }
  // A failed prefetch can be retried from the first actual tap.
  whenNear(soundBar, () => loadBanks().catch(() => {}));
  function cancelSounds() {
    soundGen++;
    sources.forEach(s => s.stop());
    sources.clear();
    timers.forEach(clearTimeout);
    timers.clear();
    soundBar.classList.remove('playing');
  }
  function later(fn, ms) {
    const id = setTimeout(() => { timers.delete(id); fn(); },ms);
    timers.add(id);
  }
  async function playBank(index, series) {
    if (wantsPlayback) hold();
    if (series || index !== activeBank) cancelSounds();
    const token = soundGen;
    activeBank = index;
    one(sounds,sounds[index]);
    if (takes) paintSounds();
    try {
      feedback.hidden = true;
      if (!context) {
        context = new (window.AudioContext || window.webkitAudioContext)();
      }
      // Open the audio context inside the gesture, even on a slow first tap.
      await Promise.all([loadBanks(), context.state === 'running' ? null : context.resume()]);
      if (token !== soundGen) return;
      if (!audioBuffers) {
        audioBuffers = takes.map(bank => bank.map(channels => {
          const buf = context.createBuffer(channels.length, channels[0].length, 24000);
          channels.forEach((channel,n) => buf.copyToChannel(channel,n));
          return buf;
        }));
      }
      const start = context.currentTime + .008;
      const offsets = series ? [0,.12,.215,.394,.53,.64] : [0];
      const bank = audioBuffers[index];
      offsets.forEach((offset,n) => {
        const source = context.createBufferSource(), gain = context.createGain();
        source.buffer = bank[counters[index]++ % bank.length];
        gain.gain.value = window.KEY_BANKS[index].gain * (series ? [.65,.58,.62,.65,.63,.59][n] : .67);
        source.connect(gain);
        gain.connect(context.destination);
        sources.add(source);
        source.onended = () => { sources.delete(source); source.disconnect(); gain.disconnect(); };
        source.start(start+offset);
        later(() => {
          soundBar.classList.add('playing');
          later(() => soundBar.classList.remove('playing'),75);
        },offset*1000);
      });
    } catch (error) {
      if (token !== soundGen) return;
      feedback.hidden = false;
      feedback.textContent = takes ? '试听未能启动，请允许浏览器播放声音。' : '音效加载失败，请重新点按试听。';
    }
  }
  sounds.forEach((button,i) => button.onclick = () => playBank(i,true));
  tap.onclick = () => { cancelSounds(); playBank(activeBank,false); };

  setWipe();
  updateClock();
  const panel = $('.screen-shot'), picker = $('.use-cases'), shots = $$('[data-shot]');
  const desc = $('#shot-desc'), clip = $('.studio-play'), more = $('.studio-links .textlink');
  const film = $('#film'), cuts = $$('[data-start]'), errorBox = $('.movie-help');
  const economical = navigator.connection?.saveData || /(^|-)2g$/.test(navigator.connection?.effectiveType);
  // Overlay the captions in one grid cell so line wrapping never moves the controls.
  const captions = shots.map(button => {
    const line = document.createElement('span');
    line.textContent = button.dataset.desc;
    line.setAttribute('aria-hidden', button.getAttribute('aria-pressed') !== 'true');
    return line;
  });
  desc.replaceChildren(...captions);
  const previews = new Map();
  let current = $('img', panel), selected, shown, upgrade, selection = 0;

  function loadShot(src, priority) {
    const image = new Image(2496, 1632);
    image.fetchPriority = priority;
    image.decoding = 'async';
    image.src = src;
    return image.decode().then(() => image, () => image.naturalWidth ? image : null);
  }
  function preview(button, priority = 'low') {
    if (!previews.has(button)) {
      const task = loadShot('assets/preview/' + button.dataset.shot + '.webp', priority);
      previews.set(button, task);
      task.then(image => { if (!image) previews.delete(button); });
    }
    return previews.get(button);
  }
  function selectShot(button) {
    selected = button;
    const data = button.dataset, index = shots.indexOf(button);
    one(shots, button);
    picker.style.setProperty('--column', index % 4);
    picker.style.setProperty('--row', Math.floor(index / 4));
    captions.forEach((line, i) => line.setAttribute('aria-hidden', i !== index));
    clip.dataset.film = data.scene;
    clip.href = 'assets/dogsc-tour.mp4#t=' + data.scene;
    clip.setAttribute('aria-label', '播放样片片段，' + button.textContent.trim());
    more.href = 'guide.html#' + data.guide;
    $('span', more).textContent = data.action;
    panel.dataset.full = 'assets/' + data.shot + '.webp';
    panel.dataset.zoom = data.alt;
  }

  // Only fade the old picture, with a decoded, opaque successor underneath.
  function displayShot(button, image) {
    if (selected !== button || current === image) return;
    $('.leaving', panel)?.remove();
    image.classList.remove('leaving');
    image.removeAttribute('aria-hidden');
    image.alt = button.dataset.alt;
    if (shown && shown !== button && !reducedMotion.matches) {
      current.before(image);
      current.classList.add('leaving');
      current.setAttribute('aria-hidden', 'true');
    } else {
      current.replaceWith(image);
    }
    current = image;
    shown = button;
  }
  panel.addEventListener('animationend', event => {
    if (event.target.classList.contains('leaving')) event.target.remove();
  });

  async function showShot(button) {
    if (selected === button) return;
    const token = ++selection;
    clearTimeout(upgrade);
    selectShot(button);
    const small = shown === button ? current : await preview(button, 'high');
    if (token !== selection) return;
    if (small) displayShot(button, small);
    if (small && (economical || panel.clientWidth * devicePixelRatio <= small.naturalWidth)) return;
    // Skip large downloads if the visitor is still switching examples.
    upgrade = setTimeout(async () => {
      const full = await loadShot(panel.dataset.full, small ? 'low' : 'high');
      if (token !== selection) return;
      if (full) displayShot(button, full);
      else if (!small && shown) selectShot(shown);
      else if (!small) selected = null;
    }, small ? 220 : 0);
  }
  shots.forEach(button => {
    button.addEventListener('click', () => showShot(button));
    if (!economical) {
      button.addEventListener('pointerenter', () => preview(button));
      button.addEventListener('focus', () => preview(button));
    }
  });
  whenNear(panel, () => {
    if (!selected) showShot(shots[0]);
    if (!economical && !film.open) shots.forEach(button => preview(button));
  }, 120);

  const movieStatus = $('.buffering',film);
  function showMovieState() {
    movieStatus.hidden = !film.open || movie.paused || movie.ended || !!movie.error ||
      (!movie.seeking && movie.readyState >= 3);
  }
  for (const type of ['waiting','seeking','seeked','playing','canplay','pause','ended']) {
    movie.addEventListener(type, showMovieState);
  }
  function illuminate(){
    const active=cuts.filter(b=>Number(b.dataset.start)<=movie.currentTime+.01).pop();
    const chapter = active || cuts[0];
    if (chapter.getAttribute('aria-pressed') !== 'true') one(cuts, chapter);
  }
  const stopOthers=()=>{
    if(wantsPlayback) hold();
    cancelSounds();
  };
  document.addEventListener('dogsc:pause',stopOthers);
  async function watch(t) {
    stopOthers();
    if (!film.open) film.showModal();
    errorBox.hidden=true;
    if (movie.currentTime !== t) movie.currentTime=t;
    illuminate();
    try {
      const playback = movie.play();
      showMovieState();
      await playback;
    } catch (err) {
      showMovieState();
      if (film.open && err.name!=='AbortError' && err.name!=='NotAllowedError') errorBox.hidden=false;
    }
  }
  $$('[data-film]').forEach(a=>a.addEventListener('click',e=>{
    if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey || !film.showModal) return;
    e.preventDefault();
    watch(Number(a.dataset.film));
  }));
  cuts.forEach(b=>b.addEventListener('click',()=>watch(Number(b.dataset.start))));
  film.addEventListener('close',()=>{movie.pause();showMovieState();});
  movie.addEventListener('timeupdate',illuminate);
  movie.addEventListener('error',()=>{showMovieState();errorBox.hidden=false;});
  document.addEventListener('visibilitychange',()=>{ if(document.hidden){movie.pause();stopOthers();} });
  window.addEventListener('pagehide',()=>{movie.pause();stopOthers();});
  window.addEventListener('keydown',e=>{
    if (e.defaultPrevented || e.key!==' ' || e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
    if (e.target.matches('input,textarea,select,video,[contenteditable]')) return;
    if (e.target.matches('button,a') && !e.target.closest('.audio-bar')) return;
    if ($('dialog[open]')) return;
    const r=soundBar.getBoundingClientRect();
    if (r.top<0 || r.bottom>window.innerHeight) return;
    e.preventDefault();
    if (!e.repeat) tap.click();
  });
})();
