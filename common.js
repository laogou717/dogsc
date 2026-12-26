'use strict';
(() => {
  const $ = sel => document.querySelector(sel);
  const dl = $('#download');
  if (!dl || !dl.showModal) return;

  // The .dmg filename currently includes the release tag. Never guess a version
  // or silently send someone to an older package after a network failure.
  const repository = 'laogou717/dogsc';
  const base = 'https://github.com/' + repository + '/releases';
  const latest = base + '/latest';
  const endpoint = 'https://api.github.com/repos/' + repository + '/releases/latest';
  const target = $('#download-target'), state = $('#release-state');
  let pending;
  function packageFor(release) {
    if (!release || release.draft !== false || release.prerelease !== false ||
        typeof release.tag_name !== 'string' || !Array.isArray(release.assets)) return;
    const tag = release.tag_name;
    if (!/^[a-zA-Z0-9][a-zA-Z0-9.+_-]{0,70}$/.test(tag) || tag.includes('..')) return;
    const choices = release.assets.filter(asset => {
      const name = asset?.name;
      if (typeof name !== 'string' || !/^DogSC(?:[-_. ][a-z0-9+_. -]*)?\.dmg$/i.test(name) ||
          /(?:^|[-_. ])(?:dev|nightly|debug|intel|x64|x86_64)(?:$|[-_. ])/i.test(name) ||
          name.includes('..') || asset.state !== 'uploaded' || !(asset.size > 0)) return false;
      try {
        const url = new URL(asset.browser_download_url);
        return url.origin === 'https://github.com' && !url.username && !url.password && !url.search && !url.hash &&
          decodeURIComponent(url.pathname) === '/' + repository + '/releases/download/' + tag + '/' + name;
      } catch { return false; }
    });
    const exact = choices.find(a => a.name === 'DogSC-' + tag + '-macOS.dmg');
    const match = exact || (choices.length === 1 && choices[0]);
    if (match) return { tag, url:match.browser_download_url, mb:Math.max(1,Math.round(match.size / 1000000)) };
  }
  function update(message,label,href,icon) {
    state.textContent = message;
    // The release page is already the main button during fallback.
    $('#release-page').hidden = href === latest;
    target.querySelector('span').textContent = label;
    target.querySelector('i').className = 'ic ' + icon;
    if (href) {
      target.setAttribute('href',href);
      target.removeAttribute('aria-disabled');
    } else {
      target.removeAttribute('href');
      target.setAttribute('aria-disabled','true');
    }
  }
  async function check() {
    pending?.abort();
    const request = new AbortController();
    pending = request;
    const timeout = setTimeout(() => request.abort(),4500);
    update('正在查询 GitHub 最新发布…','获取安装包',null,'loader-2');
    try {
      const response = await fetch(endpoint, {signal:request.signal, referrerPolicy:'no-referrer', credentials:'omit', cache:'no-store'});
      if (!response.ok) throw new Error(String(response.status));
      const release = packageFor(await response.json());
      if (request !== pending) return;
      if (release) {
        update('GitHub 最新发布　' + release.tag, '下载 DMG · ' + release.mb + ' MB',release.url,'download');
      } else {
        update('未找到唯一匹配的安装包，请在最新发布页的 Assets 中选择 Mac 版。','前往最新发布页',latest,'arrow-up-right');
      }
    } catch (err) {
      if (request !== pending) return;
      const note = err.message === '403' || err.message === '429' ? 'GitHub 暂时限制了版本查询。' : '暂时无法取得最新版本。';
      update(note + '请到最新发布页的 Assets 中下载 .dmg。','前往最新发布页',latest,'arrow-up-right');
    } finally {
      clearTimeout(timeout);
      if (request === pending) pending = null;
    }
  }
  document.querySelectorAll('[data-download]').forEach(a => a.addEventListener('click', e => {
    if (e.metaKey || e.ctrlKey || e.altKey || e.shiftKey) return;
    e.preventDefault();
    document.dispatchEvent(new Event('dogsc:pause'));
    dl.showModal();
    check();
  }));
  dl.addEventListener('close', () => {pending?.abort(); pending = null;});
  dl.querySelectorAll('[data-local]').forEach(a => a.addEventListener('click', () => dl.close()));
  document.querySelectorAll('dialog').forEach(d => {
    d.querySelector('.close')?.addEventListener('click',() => d.close());
    d.addEventListener('click',e => {
      if(e.target !== d) return;
      const r=d.getBoundingClientRect();
      if(e.clientX<r.left || e.clientX>r.right || e.clientY<r.top || e.clientY>r.bottom) d.close();
    });
  });

  const photo=$('#photo'), photoTitle=$('#photo-title'), zoomButton=$('.zoom-photo');
  const pane=$('.large-photo'), picture=pane.querySelector('img');
  function zoom(value,point) {
    const before=picture.getBoundingClientRect();
    const x=point && point.clientX>=before.left && point.clientX<=before.right ? (point.clientX-before.x)/before.width : .5;
    const y=point && point.clientY>=before.top && point.clientY<=before.bottom ? (point.clientY-before.y)/before.height : .5;
    photo.classList.toggle('zoomed',value);
    zoomButton.setAttribute('aria-label',value ? '恢复大小' : '放大图片');
    zoomButton.querySelector('i').className='ic '+(value ? 'zoom-out' : 'zoom-in');
    pane.scrollLeft=value ? x*picture.offsetWidth - pane.clientWidth/2 : 0;
    pane.scrollTop=value ? y*picture.offsetHeight - pane.clientHeight/2 : 0;
  }
  zoomButton.addEventListener('click',() => zoom(!photo.classList.contains('zoomed')));
  pane.addEventListener('click',e => zoom(!photo.classList.contains('zoomed'),e));
  pane.addEventListener('keydown',e => {
    if(e.key==='Enter' || e.key===' '){e.preventDefault();zoom(!photo.classList.contains('zoomed'));}
  });
  // A guide section is a sequence. The home page uses a single, changing editor screenshot.
  const sequence = $('.photo-sequence'), caption = $('.photo-explainer');
  let shots = [], index = 0;
  function present(next) {
    index = (next + shots.length) % shots.length;
    const item = shots[index], img = item.querySelector('img');
    // Open the full screenshot for both lightweight previews and cropped guide illustrations.
    const whole = item.dataset.full || item.querySelector('source');
    const width = (!whole && img.naturalWidth) || Number(img.getAttribute('width')) || img.width;
    const height = (!whole && img.naturalHeight) || Number(img.getAttribute('height')) || img.height;
    photo.style.setProperty('--aspect',width/height);
    photo.style.setProperty('--photo-max',Math.min(width,1850)+'px');
    if (sequence) {
      sequence.hidden = shots.length < 2;
      $('#photo-count').textContent = (index+1)+' / '+shots.length;
      caption.textContent = img.alt;
      const region = item.querySelector('.locate');
      pane.querySelector('.locate')?.remove();
      if (region) picture.after(region.cloneNode());
    }
    picture.width=width;picture.height=height;
    picture.src=item.dataset.full || (whole ? img.src : img.currentSrc || img.src);
    picture.alt=item.dataset.full ? item.dataset.zoom : img.alt;
    photoTitle.textContent=item.dataset.zoom || img.alt;
    zoom(false);
    if (!photo.open) photo.showModal();
  }
  if (sequence) {
    sequence.querySelectorAll('button').forEach(button =>
      button.addEventListener('click',()=>present(index + Number(button.dataset.step))));
    photo.addEventListener('keydown',e=>{
      if (e.altKey || e.metaKey || e.ctrlKey || e.shiftKey || shots.length < 2 || photo.classList.contains('zoomed')) return;
      if (e.key==='ArrowLeft' || e.key==='ArrowRight') {
        e.preventDefault();
        present(index + (e.key==='ArrowRight' ? 1 : -1));
      }
    });
    let origin;
    pane.addEventListener('touchstart',e=>{
      origin = e.touches.length===1 && shots.length>1 && !photo.classList.contains('zoomed') ? e.touches[0] : null;
    },{passive:true});
    pane.addEventListener('touchend',e=>{
      if (!origin || e.touches.length) return;
      const dx = e.changedTouches[0].clientX - origin.clientX;
      const dy = e.changedTouches[0].clientY - origin.clientY;
      if (Math.abs(dx)>48 && Math.abs(dx)>1.5*Math.abs(dy)) present(index + (dx<0 ? 1 : -1));
      origin=null;
    },{passive:true});
    pane.addEventListener('touchcancel',()=>{origin=null;});
  }
  document.querySelectorAll('[data-zoom]').forEach(item => item.addEventListener('click',() => {
    document.dispatchEvent(new Event('dogsc:pause'));
    const section=sequence && item.closest('.topic');
    shots = section ? Array.from(section.querySelectorAll('[data-zoom]')) : [item];
    present(shots.indexOf(item));
  }));
})();
