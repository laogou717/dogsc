'use strict';
(() => {
  const $ = s => document.querySelector(s), all = s => Array.from(document.querySelectorAll(s));
  const sidebar = $('.sidebar'), toggle = $('.toggle-toc'), outline = $('#outline');
  const search = $('#search'), clear = $('.clear'), keys = $('.doc-search kbd'), counter = $('#matches');
  const mobile = matchMedia('(max-width:850px)');
  const groups = all('.nav-group'), contents = all('.nav-group a');
  const fold = t => t.normalize('NFKC').toLowerCase().replace(/[\s\p{P}]+/gu,'');
  const chapters = contents.map(link => {
    const section = document.getElementById(link.hash.slice(1));
    const title = fold(link.textContent + section.querySelector('h2').textContent);
    return {link, section, title, label:fold(link.textContent), tags:fold(section.dataset.tags), body:fold(section.textContent)};
  });
  let current, waiting = false, results = chapters;

  function highlight(chapter) {
    if (!chapter) return;
    if (current !== chapter) {
      current?.link.removeAttribute('aria-current');
      current = chapter;
      chapter.link.setAttribute('aria-current','location');
    }
  }
  function reveal(link) {
    const item = link.getBoundingClientRect(), bounds = outline.getBoundingClientRect();
    if (item.bottom > bounds.bottom - 5) outline.scrollTop += item.bottom - bounds.bottom + 45;
    else if (item.top < bounds.top + 5) outline.scrollTop += item.top - bounds.top - 44;
  }
  function track() {
    waiting = false;
    const threshold = sidebar.getBoundingClientRect().top + (mobile.matches ? 123 : 82);
    const last = document.documentElement.scrollHeight - window.scrollY - window.innerHeight < 4;
    let choice = chapters[0];
    for (const entry of chapters) {
      if (!last && entry.section.getBoundingClientRect().top > threshold) break;
      choice = entry;
    }
    const changed = current !== choice;
    highlight(choice);
    if (changed && !mobile.matches && !search.value) reveal(choice.link);
  }
  function onScroll() {
    if (!waiting) { waiting = true; requestAnimationFrame(track); }
  }
  function panel(open) {
    open = open && mobile.matches;
    sidebar.classList.toggle('open',open);
    toggle.setAttribute('aria-expanded',String(open));
    toggle.querySelector('i').className = 'ic '+(open ? 'x':'menu-2');
    toggle.querySelector('span').textContent = open ? '关闭' : '目录';
    if(open && !search.value && current) reveal(current.link);
  }
  const list = $('.matches-list');
  function preview(entry,terms) {
    const text = entry.section.querySelector('h2').textContent;
    const passages = Array.from(entry.section.querySelectorAll('h2,h3,p,li,dd,dt,summary,.legend'));
    for (const part of passages) {
      const full = part.textContent.trim().replace(/\s+/g,' ');
      const hit = terms.find(t=>full.toLowerCase().includes(t));
      if (!hit || part.matches('.section-number')) continue;
      const start = full.toLowerCase().indexOf(hit), end=start+hit.length;
      const from=Math.max(0,start-9),to=Math.min(end+14,full.length);
      const el = document.createElement('small'), mark = document.createElement('mark');
      mark.textContent=full.slice(start,end);
      el.append((from?'…':'')+full.slice(from,start),mark,full.slice(end,to)+(to<full.length?'…':''));
      return el;
    }
    const el=document.createElement('small');
    el.textContent=text;
    return el;
  }
  function filter() {
    const terms = search.value.trim().split(/\s+/).map(fold).filter(Boolean);
    clear.hidden = !search.value;
    keys.hidden = !!search.value;
    counter.hidden = list.hidden = !terms.length;
    list.replaceChildren();
    groups.forEach(g=>g.hidden=!!terms.length);
    if (!terms.length) {
      results=chapters;
      counter.textContent='';
      $('#empty').hidden=true;
      if(current) reveal(current.link);
      return;
    }
    const hits=[];
    for (const entry of chapters) {
      const ranks=terms.map(t=>entry.label===t?18:entry.label.startsWith(t)?15:entry.label.includes(t)?12:entry.title.includes(t)?10:entry.tags.includes(t)?6:entry.body.includes(t)?1:0);
      if (ranks.every(Boolean)) hits.push({entry,score:ranks.reduce((a,b)=>a+b,0)});
    }
    results=hits.sort((a,b)=>b.score-a.score).map(({entry})=>{
      const link = document.createElement('a'), name = document.createElement('b');
      link.href=entry.link.hash;
      name.textContent=entry.link.textContent;
      link.setAttribute('aria-label',name.textContent);
      link.append(name,preview(entry,terms));
      link.addEventListener('click',e=>{
        if(e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
        e.preventDefault();
        entry.link.click();
      });
      list.append(link);
      return {link};
    });
    counter.textContent = '匹配到 '+results.length+' 节';
    $('#empty').hidden = !!results.length;
    outline.scrollTop = 0;
  }
  function reset() {search.value='';filter();}
  function closeSidebar() {panel(false);search.blur();reset();}
  toggle.addEventListener('click',()=> {
    if (sidebar.classList.contains('open')) closeSidebar();
    else panel(true);
  });
  search.addEventListener('focus',()=>panel(true));
  search.addEventListener('click',()=>panel(true));
  search.addEventListener('input',()=>{panel(true);filter();});
  clear.addEventListener('click',()=>{reset();search.focus();});
  search.addEventListener('keydown',e=>{
    if(e.isComposing || !results.length || !search.value.trim()) return;
    if(e.key==='Enter'){
      e.preventDefault();
      results[0].link.click();
    } else if(e.key==='ArrowDown'){
      e.preventDefault();
      results[0].link.focus();
    }
  });
  outline.addEventListener('keydown',e=>{
    const i = results.findIndex(r=>r.link===document.activeElement);
    if(i<0 || !['ArrowUp','ArrowDown'].includes(e.key)) return;
    e.preventDefault();
    (e.key==='ArrowUp' ? results[i-1]?.link || search : results[i+1]?.link || results[i].link).focus();
  });
  contents.forEach(a=>a.addEventListener('click',closeSidebar));
  document.addEventListener('pointerdown',e=>{
    if(sidebar.classList.contains('open') && !sidebar.contains(e.target)) closeSidebar();
  });
  document.addEventListener('focusin',e=>{
    if(sidebar.classList.contains('open') && !sidebar.contains(e.target)) closeSidebar();
  });
  document.addEventListener('keydown',e=>{
    if (e.isComposing || e.metaKey || e.ctrlKey || e.altKey || $('dialog[open]')) return;
    if(e.key==='/' && !e.target.closest('input,textarea,[contenteditable]')){
      e.preventDefault();search.focus();search.select();panel(true);
    } else if (e.key==='Escape' && sidebar.contains(document.activeElement)){
      e.preventDefault();
      if(search.value){reset();search.focus();}
      else {closeSidebar(); if(mobile.matches)toggle.focus();}
    }
  });

  const modes = all('.mode'), examples = all('.mode-panel');
  function showMode(selected) {
    modes.forEach(a => {
      if(a.hash===selected) a.setAttribute('aria-current','true');
      else a.removeAttribute('aria-current');
    });
    examples.forEach(p => p.hidden = '#'+p.id !== selected);
  }
  function applyUrl() {
    const h = location.hash;
    if(modes.some(a=>a.hash===h)) showMode(h);
    else if(h==='#range' || !examples.some(p=>p.hidden)) showMode(modes[0].hash);
    onScroll();
  }
  modes.forEach(a=>a.addEventListener('click',e=>{
    if(e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
    e.preventDefault();
    showMode(a.hash);
    try {history.replaceState(history.state,'',a.hash);} catch { /* Local files can block history updates. */ }
    onScroll();
  }));
  window.addEventListener('hashchange',()=>{
    applyUrl();
    if(location.hash.startsWith('#mode-')) examples.find(p=>!p.hidden)?.scrollIntoView({block:'start'});
  });
  window.addEventListener('scroll',onScroll,{passive:true});
  window.addEventListener('resize',onScroll);
  window.addEventListener('pageshow',onScroll);
  mobile.addEventListener('change',()=>{panel(false);onScroll();});
  const videos=all('video'), inspection=$('.agent-example video');
  const pause=()=>videos.forEach(v=>v.pause());
  videos.forEach(v=>v.addEventListener('play',()=>{
    for(const other of videos) if(other!==v) other.pause();
  }));
  all('[data-inspection]').forEach(link=>link.addEventListener('click',e=>{
    if (e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
    e.preventDefault();
    inspection.currentTime=Number(link.dataset.inspection);
    const rect=inspection.getBoundingClientRect();
    if (rect.top<70 || rect.bottom>innerHeight) inspection.scrollIntoView({block:'center'});
    inspection.play().catch(err=>{
      if (err.name!=='AbortError') inspection.focus({preventScroll:true});
    });
  }));
  document.addEventListener('visibilitychange',()=> {if(document.hidden) pause();});
  window.addEventListener('pagehide',pause);
  document.addEventListener('dogsc:pause',pause);
  applyUrl();
  filter();
})();
