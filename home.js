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

  // The wipe uses two exports of the same nine seconds. The edited video owns the clock.
  const player = $('#comparePlayer'), edited = $('#result'), raw = $('#source');
  const stage = $('#comparison'), wipe = $('#wipe'), seek = $('#scrub');
  const pp = $('#pp'), mute = $('#mute'), full = $('#full');
  const chapters = $$('[data-time]'), time = $('#time');
  const movie = $('#movie'), expanded = $('#expanded');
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
  function jump(t) {
    position = Math.max(0, Math.min(duration(), t));
    for (const video of [edited, raw]) {
      if (video.readyState >= 1) video.currentTime = position;
    }
    updateClock();
  }
  function hold() {
    generation++;
    wantsPlayback = false;
    cancelAnimationFrame(frame);
    edited.pause();
    raw.pause();
    if (edited.readyState >= 2 && started && !edited.seeking) {
      position = Math.min(edited.currentTime,duration());
      if (raw.readyState >= 1 && Math.abs(raw.currentTime-position) > .001) raw.currentTime = position;
    }
    if (raw.playbackRate !== 1) raw.playbackRate = 1;
    updateClock();
  }
  function sync() {
    if (!wantsPlayback) return;
    if (!edited.seeking) {
      position = edited.currentTime;
      if (!raw.seeking && !raw.ended) {
        const delta = raw.currentTime - position;
        if (Math.abs(delta) > .08) raw.currentTime = position;
        // Nudge the silent clip to remove sub-frame drift without repeated keyframe seeks.
        const rate = Math.abs(delta) < .007 ? 1 : 1 - Math.max(-.13,Math.min(.13,delta * 6));
        if (Math.abs(raw.playbackRate - rate) > .008) raw.playbackRate = rate;
      }
      updateClock();
    }
    frame = requestAnimationFrame(sync);
  }
  function fallback() {
    const help = $('.drag-tip');
    help.textContent = '浏览器暂时无法同步播放。';
    const link = document.createElement('a');
    link.href = 'assets/dogsc.mp4';
    link.textContent = '单独打开样片 ↗';
    link.style.color = 'var(--blue)';
    help.append(link);
  }
  async function play() {
    initCompare();
    cancelSounds();
    if (wantsPlayback) return;
    if (firstPlay || position >= duration() - 0.015) jump(0);
    firstPlay = false;
    const gen = ++generation;
    wantsPlayback = true;
    raw.muted = true;
    updateClock();
    try {
      await Promise.all([edited.play(),raw.play()]);
      if (gen === generation) {
        if ($('.drag-tip a')) $('.drag-tip').textContent = '拖动白线对比同一时刻，双击恢复自动位置。';
        sync();
      }
    } catch (error) {
      if (gen === generation) { hold(); fallback(); }
    }
  }
  function initCompare() {
    setWipe();
    if (started) return;
    started = true;
    for (const v of [edited,raw]) {
      v.addEventListener('loadedmetadata', () => { v.currentTime = position; });
      if (!v.readyState) { v.preload = 'metadata'; v.load(); }
    }
    jump(position);
  }
  edited.addEventListener('ended', () => { hold(); jump(duration()); });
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
  const takes = (window.KEY_BANKS || []).map(bank => {
    const bytes = Uint8Array.from(atob(bank.pcm), ch => ch.charCodeAt(0));
    const data = new DataView(bytes.buffer);
    const variants = bytes.length / (2 * bank.frames * bank.channels);
    return Array.from({length:variants},(_,n) => Array.from({length:bank.channels},(_,ch) =>
      Float32Array.from({length:bank.frames},(_,f) =>
        data.getInt16(2 * ((n * bank.frames + f) * bank.channels + ch),true) / 32768
      )
    ));
  });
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
  paintSounds();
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
    paintSounds();
    try {
      feedback.hidden = true;
      if (!context) {
        context = new (window.AudioContext || window.webkitAudioContext)();
        audioBuffers = takes.map(bank => bank.map(channels => {
          const buf = context.createBuffer(channels.length, channels[0].length, 24000);
          channels.forEach((channel,n) => buf.copyToChannel(channel,n));
          return buf;
        }));
      }
      if (context.state !== 'running') await context.resume();
      if (token !== soundGen) return;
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
      feedback.hidden = false;
      feedback.textContent = '试听未能启动，请允许浏览器播放声音。';
    }
  }
  sounds.forEach((button,i) => button.onclick = () => playBank(i,true));
  tap.onclick = () => { cancelSounds(); playBank(activeBank,false); };

  setWipe();
  updateClock();
  const screen=$('.screen-shot img'), shots=$$('[data-shot]');
  let nextShot;
  async function showShot(button) {
    const key = nextShot = button.dataset.shot;
    const probe=new Image();
    probe.src='assets/'+key+'.webp';
    try { await probe.decode(); } catch { if(!probe.naturalWidth) return; }
    if(nextShot!==key) return;
    one(shots,button);
    screen.src=probe.src;
    screen.alt=button.dataset.alt;
    $('#shot-desc').textContent=button.dataset.desc;
    const clip = $('.studio-play');
    clip.dataset.film = button.dataset.scene;
    clip.href = 'assets/dogsc-tour.mp4#t=' + button.dataset.scene;
    clip.setAttribute('aria-label','播放样片片段，' + button.textContent.trim());
    const more = $('.studio-links .textlink');
    more.href = 'guide.html#' + button.dataset.guide;
    $('span',more).textContent = button.dataset.action;
  }
  shots.forEach(btn=>btn.addEventListener('click',()=>showShot(btn)));
  const film=$('#film'), cuts=$$('[data-start]'), errorBox=$('.movie-help');
  function illuminate(){
    const active=cuts.filter(b=>Number(b.dataset.start)<=movie.currentTime+.01).pop();
    one(cuts,active||cuts[0]);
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
    movie.currentTime=t;
    illuminate();
    try {await movie.play();} catch (err) {
      if (film.open && err.name!=='AbortError' && err.name!=='NotAllowedError') errorBox.hidden=false;
    }
  }
  $$('[data-film]').forEach(a=>a.addEventListener('click',e=>{
    if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey || !film.showModal) return;
    e.preventDefault();
    watch(Number(a.dataset.film));
  }));
  cuts.forEach(b=>b.addEventListener('click',()=>watch(Number(b.dataset.start))));
  film.addEventListener('close',()=>movie.pause());
  movie.addEventListener('timeupdate',illuminate);
  movie.addEventListener('error',()=>{errorBox.hidden=false;});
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
