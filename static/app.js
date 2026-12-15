'use strict';
const $ = id => document.getElementById(id);
const ALL = 'all';
const stateNames = {queued:'Na fila', downloading:'Baixando', preparing:'Preparando', ready:'Pronto', error:'Erro'};
const selected = new Map();
const ignored = new Set();
const synced = new Set();
let offset = 0, nextOffset = null, searchId = 0, metadataTimer, nameTimer;
let search = {pack:'', term:'', status:'', region:''};
let options, loadedGames = [], savePath = '', activeJobs = new Map(), packRoles = new Map(), packContents = new Map(), packNames = new Map(), packConfigured = new Map(), folderCache = new Set(), folderLists = new Map(), folderSelection = new Set();
let folderTarget = '', folderCallback = null;
const bytes = value => new Intl.NumberFormat('pt-BR', {maximumFractionDigits:2})
  .format(value / (value < 1024 ** 3 ? 1024 ** 2 : 1024 ** 3)) + (value < 1024 ** 3 ? ' MiB' : ' GiB');
const percent = value => new Intl.NumberFormat('pt-BR', {style:'percent', maximumFractionDigits:1}).format(value);
const keyOf = (pack, index) => pack + ':' + index;
const selectedHere = () => [...selected.values()].filter(x => x.pack === search.pack);
const actionFor = (game, platform) => {
  if (!platform) return 'Escolha o console';
  const zip = /\.zip$/i.test(game.name);
  if (platform === 'psvita' && zip) return 'Instalar no Vita3K';
  if (!zip) return 'Copiar direto';
  const playableZip = options.platforms.find(p => p.id === platform)?.zip;
  return playableZip && $('keep-zip').checked ? 'Copiar direto' : 'Extrair';
};
function metadata(name) {
  const flags = [...name.matchAll(/\(([^()]+)\)/g)].map(x => x[1]);
  return flags.filter(flag => /^(USA|Europe|Japan|World|Asia|Australia|Brazil|Canada|Korea|China|Taiwan|Hong Kong|France|Germany|Spain|Italy|UK|Rev\b|Disc\b|Demo\b|Beta\b|[A-Z][a-z](,[A-Z][a-z])+)/.test(flag));
}
function element(tag, text, css) {
  const el = document.createElement(tag);
  if (text) el.textContent = text;
  if (css) el.className = css;
  return el;
}
async function api(path, opts) {
  const response = await fetch(path, opts);
  let data;
  try { data = await response.json(); }
  catch { throw new Error('O servidor respondeu com HTTP ' + response.status + '.'); }
  if (!response.ok) throw new Error(data.message || 'Não consegui consultar o servidor.');
  return data;
}
function row(title, detail) {
  const view = element('div', '', 'row'), text = element('div');
  text.append(element('strong', title), element('div', detail, 'meta'));
  view.append(text);
  return view;
}
function updateSelection() {
  const items = selectedHere();
  $('count').textContent = items.length ? `${items.length} selecionado(s) · ${bytes(items.reduce((sum,x) => sum + x.size,0))}` : 'Selecione os jogos que quer preparar.';
  $('send').disabled = !items.length || items.some(x => !x.platform);
  const role = packRoles.get(search.pack);
  const dest = options?.destinations.find(d => d.id === $('destination').value);
  const updates = options?.destinations.find(d => d.id === 'updates');
  const consoles = [...new Set(items.map(x => x.platform).filter(Boolean))];
  $('paths').textContent = [
    savePath && 'Downloads no qBittorrent: ' + savePath,
    role === 'companions'
      ? 'Updates/DLC: ' + (updates?.display || 'destino de updates')
      : dest && 'Jogos prontos: ' + (consoles.length ? consoles.map(p => dest.display + '/' + p).join(' · ') : dest.display),
  ].filter(Boolean).join('\n');
}

function renderGames(items, active) {
  $('games').replaceChildren();
  for (const game of items) {
    const k = keyOf(active.pack,game.index);
    const old = selected.get(k);
    const card = element('div','','row');
    const label = element('label','','pick');
    const activeState = activeJobs.get(game.index);
    const box = element('input');
    box.type = 'checkbox'; box.checked = !!old || !!activeState; box.disabled = !!activeState;
    const text = element('span');
    const name = element('strong',game.name);
    const detail = element('span','','meta');
    detail.style.display='block';
    text.append(name,detail);
    label.append(box,text);
    let control, platformValue;
    if (game.platform) {
      const labelText = options.platforms.find(p => p.id === game.platform)?.name || game.platform;
      control = element('span',labelText,'console-fixed');
      control.title = 'Console definido pelo pack';
      platformValue = () => game.platform;
    } else {
      control = element('select','','console');
      control.setAttribute('aria-label','Console para '+game.name);
      control.add(new Option('Escolha o console',''));
      for (const p of options.platforms) control.add(new Option(p.name,p.id));
      control.value = old?.platform ?? '';
      platformValue = () => control.value;
    }
    const caption = () => {
      detail.textContent = [bytes(game.size), game.progress > 0 ? percent(game.progress) : '',
        ...metadata(game.name), game.kind === 'update' ? 'Update' : game.kind === 'dlc' ? 'DLC' : '', game.imported ? 'Importado' : '', game.priority > 0 ? 'Marcado no qBittorrent' : '', activeState ? 'Importação: ' + (stateNames[activeState] || activeState) : '', actionFor(game,platformValue())].filter(Boolean).join(' · ');
    };
    const change = () => {
      if (box.checked) {
        ignored.delete(k);
        selected.set(k,{pack:active.pack,index:game.index,name:game.name,size:game.size,platform:platformValue()});
      } else {
        ignored.add(k);
        selected.delete(k);
      }
      caption();
      updateSelection();
    };
    caption();
    box.addEventListener('change',change);
    if (!game.platform) control.addEventListener('change',change);
    card.prepend(element('span', String(game.index).padStart(4,'0'), 'tag'));
    card.append(label,control);
    if (game.imported) {
      const remove = element('button','Remover','danger');
      remove.title = 'Remover o jogo publicado no Batocera; o torrent e o download continuam no qBittorrent';
      remove.addEventListener('click',async () => {
        if (!confirm(`Remover "${game.name}" do Batocera? O torrent e o arquivo baixado continuam no qBittorrent.`)) return;
        remove.disabled = true;
        try {
          await api('/api/games/remove',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({hash:active.pack,idx:game.index})});
          $('status').textContent='Jogo removido do Batocera.';
          await list();
          await refreshJobs();
        } catch (error) { $('status').textContent=error.message; remove.disabled=false; }
      });
      const again = element('button','Reprocessar');
      again.title = 'Reprocessar a saída sem baixar de novo';
      again.addEventListener('click',async () => {
        if (!confirm(`Reprocessar "${game.name}"? A saída atual será reescrita; o download não é repetido.`)) return;
        again.disabled = true;
        try {
          await api('/api/games/reprocess',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({hash:active.pack,idx:game.index,extract:!$('keep-zip').checked})});
          $('status').textContent='Jogo reprocessado e reenfileirado.';
          await list();
          await refreshJobs();
        } catch (error) { $('status').textContent=error.message; again.disabled=false; }
      });
      card.append(again);
      card.append(remove);
    }
    $('games').append(card);
  }
  updateSelection();
}

function syncCompleted(pack, games) {
  const seen = new Set(games.map(game => keyOf(pack,game.index)));
  for (const [key,item] of selected) {
    if (item.pack === pack && item.automatic && !seen.has(key)) selected.delete(key);
  }
  for (const game of games) {
    const key = keyOf(pack,game.index);
    if (!selected.has(key) && !ignored.has(key) && !activeJobs.has(game.index)) {
      selected.set(key,{pack,index:game.index,name:game.name,size:game.size,platform:game.platform,automatic:true});
    }
  }
  synced.add(pack);
}

async function list(page = 0, forceSync = false) {
  clearTimeout(metadataTimer);
  const id = ++searchId;
  const active = {...search};
  if (!active.pack || active.pack === ALL) return;
  updateRoleButton();
  $('prev').disabled = $('next').disabled = true;
  $('status').textContent = 'Consultando o qBittorrent…';
  $('all-games').setAttribute('aria-pressed',String(active.status === ''));
  $('downloaded-games').setAttribute('aria-pressed',String(active.status === 'downloaded'));
  $('downloading-games').setAttribute('aria-pressed',String(active.status === 'active'));
  try {
    const data = await api('/api/files?' + new URLSearchParams({pack:active.pack,q:active.term,region:active.region,offset:page,status:active.status,sync:forceSync || !synced.has(active.pack) || active.status === 'downloaded' ? '1' : '0'}));
    if (id !== searchId) return;
    if (data.pending) {
      $('games').replaceChildren(); savePath = '';
      const progress = data.progress || {};
      const total = Number(progress.total) || 0;
      const cleared = Number(progress.cleared) || 0;
      $('pack-progress').hidden = total === 0;
      $('pack-progress').max = total || 1;
      $('pack-progress').value = cleared;
      const packOption = [...$('pack').options].find(option => option.value === active.pack);
      if (packOption && data.pack_name) packOption.text = data.pack_name;
      const label = total
        ? `Preparando no qBittorrent: ${cleared.toLocaleString('pt-BR')} de ${total.toLocaleString('pt-BR')} arquivos desmarcados.`
        : (progress.state === 'metaDL' ? 'Baixando metadados do torrent…' : 'Aguardando o qBittorrent processar o torrent…');
      $('status').textContent = `${label} Nenhum jogo foi solicitado.`;
      updateSelection();
      metadataTimer = setTimeout(async () => {
        try { await loadPacks(active.pack); } catch {}
        if (id === searchId) list(page);
      }, 3000);
      return;
    }
    $('pack-progress').hidden = true;
    activeJobs = new Map((data.active || []).map(job => [job.index,job.state]));
    if (data.downloaded) syncCompleted(active.pack,data.downloaded);
    $('downloaded-games').textContent = `Baixados (${data.downloaded_count})`;
    $('downloading-games').textContent = `Baixando (${data.active_count || 0})`;
    const packOption = [...$('pack').options].find(option => option.value === active.pack);
    if (packOption && data.pack_name) packOption.text = data.pack_name;
    const regions = data.regions || [];
    const selectedRegion = $('region').value;
    $('region').replaceChildren(new Option('Todas',''));
    for (const region of regions) $('region').add(new Option(region,region));
    $('region').value = regions.includes(selectedRegion) ? selectedRegion : '';
    if (!regions.includes(search.region)) search.region = '';
    offset = page; nextOffset = data.next; loadedGames = data.items; savePath = data.save_path;
    renderGames(loadedGames,active);
    $('status').textContent = data.total ? `Mostrando ${offset + 1}–${offset + loadedGames.length} de ${data.total}` : 'Nenhum arquivo encontrado.';
    $('prev').disabled = offset === 0;
    $('next').disabled = nextOffset === null;
  } catch (error) {
    if (id === searchId) $('status').textContent = error.message;
  }
}
async function enqueue(item,destination) {
  await api('/api/jobs?' + new URLSearchParams({pack:item.pack,file:item.index,platform:item.platform || '',destination}),
    {method:'POST',headers:{'X-RetroRelay':'1'}});
}
let queueOffset = 0;
let queueFilter = 'all';
const QUEUE_PAGE = 20;
const queueLabels = {all:'todos', active:'ativos', queued:'na fila', downloading:'baixando', preparing:'preparando', ready:'prontos', error:'erros'};
async function refreshJobs() {
  try {
    const [summary, jobs] = await Promise.all([
      api('/api/jobs/summary'),
      api('/api/jobs?' + new URLSearchParams({state: queueFilter, offset: queueOffset, limit: QUEUE_PAGE})),
    ]);
    const activeCount = search.pack === ALL ? summary.active : ((summary.packs || []).find(p => p.hash === search.pack)?.active || 0);
    $('downloading-games').textContent = `Baixando (${activeCount})`;
    $('jobs').replaceChildren();
    $('badge').textContent = summary.active;
    const counts = {
      all: summary.total || 0, active: summary.active || 0, queued: summary.queued || 0,
      downloading: summary.downloading || 0, preparing: summary.preparing || 0,
      ready: summary.ready || 0, error: summary.errors || 0,
    };
    for (const [key, value] of Object.entries(counts)) {
      const el = document.getElementById('queue-count-' + key);
      if (el) el.textContent = value;
    }
    for (const chip of document.querySelectorAll('.queue-filter')) chip.setAttribute('aria-pressed', String(chip.dataset.filter === queueFilter));
    $('queue-status').textContent = jobs.length ? '' : (queueOffset > 0 ? 'Voltando para a primeira página…' : `Nada em ${queueLabels[queueFilter] || 'fila'}.`);
    if (!jobs.length && queueOffset > 0) { queueOffset = Math.max(0, queueOffset - QUEUE_PAGE); return refreshJobs(); }
    const total = counts[queueFilter] ?? counts.all;
    const pages = Math.max(1, Math.ceil(total / QUEUE_PAGE));
    const page = Math.floor(queueOffset / QUEUE_PAGE) + 1;
    $('queue-page').textContent = `Página ${page} de ${pages} · ${total} job(s)`;
    $('queue-prev').disabled = queueOffset === 0;
    $('queue-next').disabled = queueOffset + QUEUE_PAGE >= total;
    for (const job of jobs) {
      const showPct = (job.state === 'downloading' || job.state === 'preparing') && job.progress > 0;
      const caption = stateNames[job.state] + (showPct ? ' · ' + percent(job.progress) : '');
      const view = row(job.name.split('/').pop(), [options?.destinations.find(x => x.id === job.destination)?.label,job.detail].filter(Boolean).join(' · '));
      view.prepend(element('span', String(job.idx).padStart(4,'0'), 'tag'));
      if (showPct) {
        const bar = element('progress','','row-progress');
        bar.max = 1; bar.value = job.progress;
        view.firstChild.append(bar);
      }
      const badge = element('strong',caption);
      badge.dataset.state = job.state; view.append(badge);
      if (job.state === 'error') {
        const retry = element('button','Tentar de novo');
        retry.addEventListener('click',async () => {
          retry.disabled = true;
          try {
            await api('/api/jobs/retry',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({hash:job.hash,idx:job.idx,destination:job.destination})});
            await refreshJobs();
          }
          catch (error) { $('queue-status').textContent=error.message;retry.disabled=false; }
        });
        view.append(retry);
      }
      const remove = element('button','Remover');
      remove.addEventListener('click',async () => {
        if (!confirm(`Remover "${job.name.split('/').pop()}" da fila? Se já estiver publicado, a saída final também será apagada.`)) return;
        remove.disabled = true;
        try {
          await api('/api/games/remove',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({hash:job.hash,idx:job.idx,force:true})});
          await refreshJobs();
        } catch (error) { $('queue-status').textContent=error.message;remove.disabled=false; }
      });
      view.append(remove);
      $('jobs').append(view);
    }
  } catch (error) {
    $('queue-status').textContent = error.message;
  }
}
function showQueueReport(result) {
  const details = result.details || [];
  const list = $('queue-report-list');
  list.replaceChildren();
  const limit = 100;
  for (const detail of details.slice(0, limit)) {
    const row = element('div','','report-row');
    const title = element('strong', detail.name.split('/').pop());
    const info = element('div','','meta');
    info.textContent = detail.companions?.length
      ? detail.companions.map(c => `${c.name.split('/').pop()} (${c.kind === 'update' ? 'update' : 'DLC'})`).join(' · ')
      : 'Sem updates/DLC encontrados.';
    row.append(title, info);
    list.append(row);
  }
  if (details.length > limit) list.append(element('p', `+${details.length - limit} jogo(s) não listados.`, 'meta'));
  const total = details.reduce((sum, detail) => sum + (detail.companions?.length || 0), 0);
  $('queue-report-summary').textContent = `${result.count} jogo(s) enviado(s) · ${total} update/DLC adicionado(s)${total ? '' : ' (nenhum encontrado)'}.`;
  $('queue-report-dialog').showModal();
}
function contentRoleOf(hash, content) {
  return content.role || packRoles.get(hash) || 'games';
}
function normalizedContents(hash, contents) {
  return contents.map(content => ({path: content.path || '', platform: content.platform || '', role: contentRoleOf(hash, content)}));
}
function renderContentRows(container, hash, contents, handlers) {
  const configured = !!handlers.configured;
  for (const [index, content] of contents.entries()) {
    const item = element('div','','content-item');
    const path = element('button', content.path || 'Raiz do torrent', 'content-path');
    path.type = 'button';
    path.title = 'Alterar as pastas usadas por este pack';
    path.disabled = configured;
    path.addEventListener('click', handlers.paths);
    const consoleSelect = element('select','','content-console');
    consoleSelect.setAttribute('aria-label','Console de ' + (content.path || 'raiz do torrent'));
    consoleSelect.add(new Option('Automático',''));
    for (const platform of options.platforms) consoleSelect.add(new Option(platform.name,platform.id));
    consoleSelect.value = content.platform || '';
    consoleSelect.disabled = configured;
    consoleSelect.addEventListener('change', () => handlers.update(index, {platform: consoleSelect.value}));
    const roleSelect = element('select','','content-role');
    roleSelect.setAttribute('aria-label','Papel de ' + (content.path || 'raiz do torrent'));
    roleSelect.add(new Option('Jogos','games'));
    roleSelect.add(new Option('Updates/DLC','companions'));
    roleSelect.value = contentRoleOf(hash, content);
    roleSelect.disabled = configured;
    roleSelect.addEventListener('change', () => handlers.update(index, {role: roleSelect.value}));
    const remove = element('button','Remover','danger');
    remove.disabled = configured;
    remove.title = 'Parar de usar esta pasta neste pack';
    remove.addEventListener('click', () => handlers.remove(index));
    item.append(path, consoleSelect, roleSelect, remove);
    container.append(item);
  }
}
function updateRoleButton() {
  const hash = $('pack').value;
  const all = hash === ALL;
  const role = packRoles.get(hash);
  const configured = !!packConfigured.get(hash);
  $('toggle-role').textContent = role === 'companions' ? 'Marcar como jogos' : 'Marcar como updates/DLC';
  $('toggle-role').disabled = all || configured;
  $('rename-pack').disabled = all;
  $('remove-pack').disabled = all;
  $('download-updates').disabled = !all && role === 'companions';
  $('import-downloaded').disabled = !all && role === 'companions';
  $('pack-path').disabled = all || configured;
  $('apply-path').disabled = all || configured;
  $('choose-folder').disabled = all || configured;
  if (all) $('pack-path').value = '';
  $('destination').disabled = !all && role === 'companions';
  renderContents(hash);
  if (!all) loadFolders(hash).catch(() => {});
  updateSelection();
}
function renderContents(hash) {
  const list = $('content-list');
  list.replaceChildren();
  if (!hash || hash === ALL) {
    list.append(element('p','Escolha um pack específico para editar as pastas.','meta'));
    return;
  }
  const contents = packContents.get(hash) || [];
  const configured = !!packConfigured.get(hash);
  renderContentRows(list, hash, contents, {
    configured,
    paths: () => openPackFolders(hash),
    update: (index, patch) => {
      const next = contents.map((entry, i) => i === index ? {...entry, ...patch} : entry);
      updateContents(hash, next);
    },
    remove: index => updateContents(hash, contents.filter((_, i) => i !== index)),
  });
  if (!contents.length) list.append(element('p','Nenhuma pasta; o pack usa a raiz do torrent como jogos.','meta'));
}
async function updateContents(hash, contents) {
  const normalized = normalizedContents(hash, contents);
  try {
    const result = await api('/api/packs/contents',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({hash,contents:normalized})});
    packContents.set(hash, result.contents || normalized);
    if (result.role) packRoles.set(hash, result.role);
    folderCache.delete(hash);
    renderContents(hash);
    if (search.pack === hash) await list();
    $('status').textContent = 'Pastas do pack atualizadas.';
    return true;
  } catch (error) {
    $('status').textContent = error.message;
    renderContents(hash);
    return false;
  }
}
function openPackFolders(hash) {
  if (!hash || hash === ALL || packConfigured.get(hash)) return;
  const current = packContents.get(hash) || [];
  openFolderDialog(hash, current.map(content => content.path), paths => {
    const existing = new Map(current.map(content => [content.path, content]));
    return updateContents(hash, paths.map(path => existing.get(path) || {path, platform:'', role:contentRoleOf(hash, {})}));
  });
}
async function loadFolders(hash) {
  if (!hash || hash === ALL || folderCache.has(hash)) return;
  const data = await api('/api/packs/folders?pack=' + encodeURIComponent(hash));
  const folders = data.folders || [];
  folderLists.set(hash, folders);
  const list = $('pack-paths');
  list.replaceChildren();
  for (const folder of folders) list.append(new Option(folder, folder));
  folderCache.add(hash);
}

function renderFolderList() {
  const hash = folderTarget || $('pack').value;
  const all = folderLists.get(hash) || [];
  const filter = $('folder-filter').value.trim().toLowerCase();
  const matches = filter ? all.filter(folder => folder.toLowerCase().includes(filter)) : all;
  const list = $('folder-list');
  list.replaceChildren();
  const addItem = (path, label) => {
    const chosen = folderSelection.has(path);
    const item = element('button', label, 'folder-item');
    item.type = 'button';
    item.dataset.path = path;
    item.title = path || 'Raiz do torrent';
    item.setAttribute('aria-selected', String(chosen));
    item.setAttribute('aria-pressed', String(chosen));
    list.append(item);
  };
  if (!filter || 'raiz do torrent'.includes(filter)) addItem('', 'Raiz do torrent');
  const limit = 300;
  for (const folder of matches.slice(0, limit)) addItem(folder, folder);
  const shown = Math.min(matches.length, limit);
  $('folder-status').textContent = `${all.length} pasta(s) · ${folderSelection.size} marcada(s) · mostrando ${shown}${filter ? ' para o filtro' : ''}`;
}

async function openFolderDialog(hash, selected, callback) {
  if (!hash || hash === ALL) { $('status').textContent = 'Escolha um pack antes de definir o conteúdo.'; return; }
  folderTarget = hash;
  folderCallback = callback;
  folderSelection = new Set(selected || []);
  $('folder-filter').value = '';
  $('folder-status').textContent = 'Carregando pastas…';
  $('folder-list').replaceChildren();
  $('folder-dialog').showModal();
  try {
    await loadFolders(hash);
    renderFolderList();
    $('folder-filter').focus();
  } catch (error) { $('folder-status').textContent = error.message; }
}

async function applyFolderSelection() {
  const callback = folderCallback;
  if (!callback) { $('folder-dialog').close(); return; }
  $('folder-apply').disabled = true;
  try {
    const paths = [...folderSelection];
    const result = await callback(paths);
    if (result === false) {
      $('folder-status').textContent = $('status').textContent;
      return;
    }
    folderCallback = null;
    $('folder-dialog').close();
  } catch (error) { $('folder-status').textContent = error.message; }
  finally { $('folder-apply').disabled = false; }
}
let setupHash = '', setupName = '', setupContents = [], setupQueue = [];
function renderSetupContents() {
  const list = $('setup-contents');
  list.replaceChildren();
  renderContentRows(list, setupHash, setupContents, {
    configured: false,
    paths: () => openFolderDialog(setupHash, setupContents.map(content => content.path), paths => {
      const existing = new Map(setupContents.map(content => [content.path, content]));
      setupContents = paths.map(path => existing.get(path) || {path, platform:'', role:contentRoleOf(setupHash, {})});
      renderSetupContents();
    }),
    update: (index, patch) => { setupContents[index] = {...setupContents[index], ...patch}; },
    remove: index => { setupContents.splice(index, 1); renderSetupContents(); },
  });
  if (!setupContents.length) list.append(element('p','Sem pasta escolhida: o pack usa a raiz do torrent como jogos.','meta'));
}
async function openSetup(hash) {
  if (!hash) return;
  setupHash = hash;
  setupName = packNames.get(hash) || '';
  setupContents = (packContents.get(hash) || []).map(content => ({path: content.path || '', platform: content.platform || '', role: contentRoleOf(hash, content)}));
  $('setup-name').value = setupName;
  $('setup-status').textContent = '';
  renderSetupContents();
  $('setup-dialog').showModal();
  try { await loadFolders(hash); } catch (error) { $('setup-status').textContent = error.message; }
}
function closeSetup() {
  $('setup-dialog').close();
  setupHash = '';
  setupContents = [];
  setTimeout(openNextSetup, 0);
}
function openNextSetup() {
  if (setupHash || !setupQueue.length) return;
  const hash = setupQueue.shift();
  openSetup(hash).catch(error => { $('status').textContent = error.message; openNextSetup(); });
}
function queueSetups(hashes) {
  setupQueue.push(...hashes);
  openNextSetup();
}
async function loadPacks(prefer) {
  const packs = await api('/api/packs');
  packRoles = new Map(packs.map(p => [p.hash, p.role || 'games']));
  packContents = new Map(packs.map(p => [p.hash, (p.contents || []).map(content => ({path: content.path || '', platform: content.platform || '', role: content.role || ''}))]));
  packNames = new Map(packs.map(p => [p.hash, p.name || '']));
  packConfigured = new Map(packs.map(p => [p.hash, !!p.configured]));
  const show = $('show-companions').checked;
  let saved = '';
  try { saved = localStorage.getItem('retrorelay.pack') || ''; } catch {}
  const active = prefer || $('pack').value || saved;
  $('pack').replaceChildren(new Option('Todos os packs', ALL));
  let waiting = false;
  for (const pack of packs) {
    if (pack.role === 'companions' && !show && pack.hash !== active) continue;
    if (!pack.name) waiting = true;
    const contents = packContents.get(pack.hash) || [];
    const suffix = pack.role === 'companions' ? ' · updates/DLC' : (contents.length > 1 ? ` · ${contents.length} pastas` : '');
    $('pack').add(new Option((pack.name || 'Preparando nome…') + suffix,pack.hash));
  }
  if (active === ALL || [...$('pack').options].some(option => option.value === active)) $('pack').value = active;
  else if ($('pack').options.length > 1) $('pack').selectedIndex = 1;
  if (packs.length === 0) $('add-panel').open = true;
  try { localStorage.setItem('retrorelay.pack', $('pack').value || ''); } catch {}
  updateRoleButton();
  clearTimeout(nameTimer);
  if (waiting) nameTimer = setTimeout(() => loadPacks($('pack').value).catch(() => {}), 5000);
}
let importing = false;
async function addTorrents(items) {
  if (importing || !items.length) return;
  importing = true;
  const addButton = $('add-form').querySelector('button');
  addButton.disabled = true;
  $('torrent-file').disabled = true;
  $('add-progress').hidden = false;
  $('add-progress').max = items.length;
  $('add-progress').value = 0;
  const added = [], failed = [];
  for (const [i, item] of items.entries()) {
    const label = item.label.length > 80 ? item.label.slice(0,77) + '…' : item.label;
    $('add-status').textContent = `Importando ${i+1}/${items.length}…`;
    try {
      const pack = await api('/api/packs',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':item.type},body:item.body});
      added.push(pack);
    } catch (error) { failed.push(`${label}: ${error.message}`); }
    $('add-progress').value = i+1;
  }
  $('query').value=''; $('torrent-link').value=''; $('torrent-file').value=''; $('region').value='';
  if (added.length) {
    const wanted = new Set(added.map(p => p.hash));
    $('add-progress').max = added.length;
    $('add-progress').value = 0;
    for (let round = 0; round < 60; round++) {
      const packs = await api('/api/packs').catch(() => []);
      const pending = added.filter(p => wanted.has(p.hash) && packs.find(x => x.hash === p.hash)?.pending).length;
      const done = added.length - pending;
      $('add-progress').value = done;
      $('add-status').textContent = pending
        ? `Finalizando no qBittorrent: ${done}/${added.length} pack(s) prontos…`
        : `${added.length} pack(s) adicionado(s).`;
      if (!pending) break;
      await new Promise(done => setTimeout(done, 2000));
    }
    const last = added[added.length-1];
    if (added.some(pack => pack.role === 'companions') && !$('show-companions').checked) {
      $('show-companions').checked = true;
      try { localStorage.setItem('retrorelay.showCompanions', '1'); } catch {}
    }
    for (const pack of added) {
      folderCache.delete(pack.hash);
      folderLists.delete(pack.hash);
    }
    await loadPacks(last.hash);
    search = {pack:last.hash,term:'',status:'',region:''};
    await list();
    queueSetups([...new Set(added.filter(pack => !pack.configured).map(pack => pack.hash))]);
  }
  $('add-progress').hidden = true;
  addButton.disabled = false;
  $('torrent-file').disabled = false;
  importing = false;
  const finalPacks = added.length ? await api('/api/packs').catch(() => []) : [];
  const names = added
    .map(pack => finalPacks.find(item => item.hash === pack.hash)?.name)
    .filter(name => name && name !== 'Novo torrent')
    .map(name => name.length > 48 ? name.slice(0,45) + '…' : name);
  const ok = added.length
    ? `${added.length} pack(s) adicionado(s)${names.length ? ': ' + names.join(' · ') : ''}.`
    : 'Nenhum pack adicionado.';
  $('add-status').textContent = failed.length ? `${ok} Falhas: ${failed.join(' · ')}` : ok;
}
$('add-form').addEventListener('submit',event => {
  event.preventDefault();
  const links=$('torrent-link').value.split(/\s+/).filter(Boolean);
  addTorrents(links.map(link => ({type:'text/plain; charset=utf-8',body:link,label:link})));
});
$('torrent-file').addEventListener('change',() => {
  const files=[...$('torrent-file').files];
  addTorrents(files.map(file => ({type:file.type || 'application/x-bittorrent',body:file,label:file.name})));
});
$('search-form').addEventListener('submit',event => {
  event.preventDefault();
  search={...search,pack:$('pack').value,term:$('query').value.trim(),region:$('region').value};
  list();
});
$('pack').addEventListener('change',() => {
  try { localStorage.setItem('retrorelay.pack', $('pack').value); } catch {}
  $('region').replaceChildren(new Option('Todas',''));
  search={...search,pack:$('pack').value,term:$('query').value.trim(),region:''};
  updateRoleButton();
  if ($('pack').value === ALL) {
    loadedGames=[]; activeJobs=new Map(); savePath='';
    $('games').replaceChildren();
    $('pack-progress').hidden=true;
    $('prev').disabled=$('next').disabled=true;
    $('downloaded-games').textContent='Baixados (0)';
    $('downloading-games').textContent='Baixando (0)';
    $('status').textContent='Todos os packs selecionados. Use "Baixar updates/DLC faltantes" ou "Reprocessar publicados".';
    updateSelection();
    return;
  }
  list();
});
$('reprocess-pack').addEventListener('click',async () => {
  const hash=$('pack').value;
  if (!hash) return;
  const all = hash === ALL;
  if (!confirm(all
    ? 'Reprocessar todos os jogos/updates publicados de TODOS os packs? Os arquivos baixados não serão baixados de novo.'
    : 'Reprocessar todos os jogos/updates publicados deste pack? Os arquivos baixados não serão baixados de novo.')) return;
  $('reprocess-pack').disabled=true;
  $('status').textContent = all ? 'Reprocessando publicados de todos os packs…' : 'Reprocessando publicados…';
  try {
    const result=await api('/api/packs/reprocess',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({hash: all ? '' : hash, extract: !$('keep-zip').checked})});
    $('status').textContent = result.count
      ? result.count + (all ? ' item(ns) reenfileirado(s) em todos os packs.' : ' item(ns) reenfileirado(s).')
      : 'Nada publicado para reprocessar.';
    await refreshJobs();
  } catch (error) { $('status').textContent=error.message; }
  finally { $('reprocess-pack').disabled=false; }
});
$('import-downloaded').addEventListener('click',async () => {
  const hash=$('pack').value;
  if (!hash) return;
  const all = hash === ALL;
  if (!confirm(all
    ? 'Importar todos os jogos baixados ainda não importados de TODOS os packs? A extração pode demorar e ocupar bastante espaço.'
    : 'Importar todos os jogos baixados ainda não importados deste pack? A extração pode demorar e ocupar bastante espaço.')) return;
  $('import-downloaded').disabled=true;
  $('status').textContent = all ? 'Importando baixados de todos os packs…' : 'Importando baixados…';
  try {
    const result=await api('/api/packs/import',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({hash: all ? '' : hash})});
    $('status').textContent = result.count ? result.count + ' jogo(s) enviado(s) à fila. Updates/DLC não entram por aqui; use "Baixar updates/DLC faltantes".' : 'Nenhum jogo baixado faltando importar.';
    await refreshJobs();
  } catch (error) { $('status').textContent=error.message; }
  finally { $('import-downloaded').disabled=false; updateRoleButton(); }
});
$('download-updates').addEventListener('click',async () => {
  const hash=$('pack').value;
  if (!hash) return;
  const all = hash === ALL;
  $('download-updates').disabled=true;
  $('status').textContent = all ? 'Validando updates/DLC faltantes em todos os packs…' : 'Validando updates/DLC faltantes…';
  try {
    const result=await api('/api/packs/updates',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({hash: all ? '' : hash})});
    $('status').textContent = result.added
      ? result.added + ' update/DLC adicionado(s) à fila (' + result.checked + ' jogo(s) verificado(s)).'
      : 'Nada faltando (' + result.checked + ' jogo(s) verificado(s)).';
    await refreshJobs();
  } catch (error) { $('status').textContent=error.message; }
  finally { $('download-updates').disabled = !all && packRoles.get(hash) === 'companions'; }
});
$('clear-selection').addEventListener('click',() => {
  for (const [key,item] of [...selected]) if (item.pack === search.pack) { selected.delete(key); ignored.add(key); }
  renderGames(loadedGames,search);
  updateSelection();
});
$('choose-folder').addEventListener('click',() => openPackFolders($('pack').value));
$('folder-filter').addEventListener('input',renderFolderList);
$('folder-list').addEventListener('click',event => {
  const item = event.target.closest('.folder-item');
  if (!item) return;
  const path = item.dataset.path || '';
  if (folderSelection.has(path)) folderSelection.delete(path);
  else folderSelection.add(path);
  renderFolderList();
});
$('folder-root').addEventListener('click',() => {
  if (folderSelection.has('')) folderSelection.delete('');
  else folderSelection.add('');
  renderFolderList();
});
$('folder-cancel').addEventListener('click',() => $('folder-dialog').close());
$('folder-dialog').addEventListener('close',() => { folderTarget = ''; folderCallback = null; });
$('folder-apply').addEventListener('click',applyFolderSelection);
$('apply-path').addEventListener('click',async () => {
  const hash=$('pack').value;
  if (!hash) return;
  const path=$('pack-path').value.trim();
  const contents=(packContents.get(hash)||[]).map(content => ({path:content.path,platform:content.platform||'',role:contentRoleOf(hash,content)}));
  if (contents.some(content => content.path === path)) {
    $('status').textContent='Essa pasta já está no pack.';
    return;
  }
  contents.push({path,platform:'',role:contentRoleOf(hash,{})});
  await updateContents(hash,contents);
  $('pack-path').value='';
});
$('show-companions').addEventListener('change',async () => {
  try { localStorage.setItem('retrorelay.showCompanions', $('show-companions').checked ? '1' : '0'); } catch {}
  try { await loadPacks($('pack').value); if ($('pack').value) await list(); } catch (error) { $('status').textContent=error.message; }
});
$('keep-zip').addEventListener('change',() => {
  try { localStorage.setItem('retrorelay.keepZip', $('keep-zip').checked ? '1' : '0'); } catch {}
  if (loadedGames.length && search.pack && search.pack !== ALL) renderGames(loadedGames, search);
  updateSelection();
});
$('toggle-role').addEventListener('click',async () => {
  const hash=$('pack').value;
  if (!hash) return;
  const role = packRoles.get(hash) === 'companions' ? 'games' : 'companions';
  try {
    await api('/api/packs/role',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({hash,role})});
    await loadPacks(hash);
    if ($('pack').value) await list();
    $('status').textContent = role === 'companions' ? 'Pack marcado como updates/DLC.' : 'Pack marcado como jogos.';
  } catch (error) { $('status').textContent=error.message; }
});
$('rename-pack').addEventListener('click',() => {
  const hash=$('pack').value;
  if (!hash) return;
  $('rename-name').value=$('pack').options[$('pack').selectedIndex]?.text || '';
  $('rename-status').textContent='';
  $('rename-dialog').showModal();
  $('rename-name').select();
});
$('remove-pack').addEventListener('click',() => {
  const hash=$('pack').value;
  if (!hash) return;
  $('remove-name').textContent=$('pack').options[$('pack').selectedIndex]?.text || 'pack';
  document.querySelector('input[name=remove-mode][value=list]').checked=true;
  $('remove-published').checked=false;
  $('remove-status').textContent='';
  $('remove-dialog').showModal();
});
$('remove-cancel').addEventListener('click',() => $('remove-dialog').close());$('remove-form').addEventListener('submit',async event => {
  event.preventDefault();
  const hash=$('pack').value;
  if (!hash) return;
  const mode=document.querySelector('input[name=remove-mode]:checked').value;
  const deletePublished=$('remove-published').checked;
  if (mode==='files' && !confirm('Apagar também os arquivos baixados do qBittorrent? Esta ação não pode ser desfeita.')) return;
  if (deletePublished && !confirm('Apagar também os jogos já publicados em roms? Os arquivos em Batocera serão removidos.')) return;
  $('remove-submit').disabled=true;
  try {
    await api('/api/packs/remove',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({hash,mode,delete_published:deletePublished})});
    $('remove-dialog').close();
    await loadPacks('');
    const first=$('pack').value;
    search={pack:first,term:'',status:'',region:''};
    if (first) await list(); else { $('games').replaceChildren(); $('status').textContent='Nenhum pack na lista.'; }
    $('status').textContent = (mode==='files' ? 'Pack, torrent e arquivos removidos.'
      : mode==='torrent' ? 'Pack e torrent removidos; arquivos baixados mantidos.'
      : 'Pack removido da lista. O torrent continua no qBittorrent.')
      + (deletePublished ? ' Jogos publicados no Batocera apagados.' : '');
  } catch (error) { $('remove-status').textContent=error.message; }
  finally { $('remove-submit').disabled=false; }
});
$('rename-cancel').addEventListener('click',() => $('rename-dialog').close());
$('rename-form').addEventListener('submit',async event => {
  event.preventDefault();
  const hash=$('pack').value, name=$('rename-name').value.trim();
  if (!hash) return;
  try {
    await api('/api/packs/rename',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({hash,name})});
    $('rename-dialog').close();
    await loadPacks(hash);
  } catch (error) { $('rename-status').textContent=error.message; }
});
async function qbitStatus(){
  $('qbit-state').textContent='Consultando…';
  $('qbit-state').dataset.state='';
  $('qbit-error').textContent='';
  try {
    const data=await api('/api/qbit');
    $('qbit-url').textContent=data.url;
    $('qbit-root').textContent=data.downloads_root;
    if (data.ok) {
      $('qbit-state').textContent='Conectado';
      $('qbit-state').dataset.state='ready';
      $('qbit-version').textContent=[data.version,data.api_version&&('Web API '+data.api_version)].filter(Boolean).join(' · ')||'—';
    } else {
      $('qbit-state').textContent='Falha';
      $('qbit-state').dataset.state='error';
      $('qbit-version').textContent='—';
      $('qbit-error').textContent=data.error||'Falha desconhecida.';
    }
  } catch (error) {
    $('qbit-state').textContent='Falha';
    $('qbit-state').dataset.state='error';
    $('qbit-error').textContent=error.message;
  }
}
$('qbit-status').addEventListener('click',() => { $('qbit-dialog').showModal(); qbitStatus(); });
$('qbit-close').addEventListener('click',() => $('qbit-dialog').close());
$('qbit-test').addEventListener('click',qbitStatus);
$('destination').addEventListener('change',updateSelection);
$('rename-destination').addEventListener('click',() => {
  const id=$('destination').value;
  if (!id) { $('status').textContent='Escolha um destino antes de renomear.'; return; }
  const dest=options?.destinations.find(d => d.id===id);
  $('destination-name').value=dest?.label||'';
  $('destination-status').textContent='';
  $('destination-dialog').showModal();
  $('destination-name').select();
});
$('destination-cancel').addEventListener('click',() => $('destination-dialog').close());
$('destination-form').addEventListener('submit',async event => {
  event.preventDefault();
  const id=$('destination').value;
  if (!id) return;
  const label=$('destination-name').value.trim();
  try {
    const result=await api('/api/destinations/rename',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({id,label})});
    const dest=options?.destinations.find(d => d.id===id);
    if (dest) dest.label=result.label;
    const option=[...$('destination').options].find(item => item.value===id);
    if (option) option.text=result.label;
    $('destination-dialog').close();
    updateSelection();
    await refreshJobs();
    $('status').textContent='Destino renomeado.';
  } catch (error) { $('destination-status').textContent=error.message; }
});
$('all-games').addEventListener('click',() => {search.status='';list()});
$('downloaded-games').addEventListener('click',() => {search.status='downloaded';list()});
$('downloading-games').addEventListener('click',() => {search.status='active';list()});
$('reload-pack').addEventListener('click',() => list(0,true));
$('prev').addEventListener('click',() => list(Math.max(0,offset-35)));
$('next').addEventListener('click',() => {if(nextOffset!==null) list(nextOffset)});
$('send').addEventListener('click',async () => {
  $('send').disabled = true;
  const destination=$('destination').value;
  const items=selectedHere();
  const pack=search.pack;
  $('status').textContent='Enviando seleção e procurando updates/DLC…';
  try {
    const result=await api('/api/jobs',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},
      body:JSON.stringify({pack,destination,extract:!$('keep-zip').checked,items:items.map(item => ({file:item.index,platform:item.platform}))})});
    for (const item of items) {
      const key=keyOf(item.pack,item.index);
      selected.delete(key);
      ignored.add(key);
    }
    $('status').textContent=result.companions ? `${items.length} jogo(s) enviado(s) à fila · ${result.companions} update/DLC.` : `${items.length} jogo(s) enviado(s) à fila.`;
    showQueueReport(result);
  } catch(error) {
    $('status').textContent=error.message;
  }
  renderGames(loadedGames,search);
  await refreshJobs();
});
$('setup-form').addEventListener('submit',async event => {
  event.preventDefault();
  const hash = setupHash;
  if (!hash) return;
  const submit = $('setup-form').querySelector('button[type=submit]');
  submit.disabled = true;
  $('setup-status').textContent = 'Salvando…';
  try {
    const name = $('setup-name').value.trim();
    if (name !== setupName) await api('/api/packs/rename',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({hash,name})});
    const contents = normalizedContents(hash, setupContents);
    const result = await api('/api/packs/contents',{method:'POST',headers:{'X-RetroRelay':'1','Content-Type':'application/json'},body:JSON.stringify({hash,contents})});
    packContents.set(hash, result.contents || contents);
    if (result.role) packRoles.set(hash, result.role);
    folderCache.delete(hash);
    folderLists.delete(hash);
    setupName = name;
    closeSetup();
    await loadPacks(hash);
    if ($('pack').value) await list();
    $('status').textContent = 'Pack configurado.';
  } catch (error) { $('setup-status').textContent = error.message; }
  finally { submit.disabled = false; }
});
$('setup-skip').addEventListener('click',closeSetup);
$('setup-dialog').addEventListener('close',() => {
  if (setupHash) {
    setupHash = '';
    setupContents = [];
    setTimeout(openNextSetup, 0);
  }
});
$('setup-add-folder').addEventListener('click',() => {
  if (!setupHash) return;
  openFolderDialog(setupHash, setupContents.map(content => content.path), paths => {
    const existing = new Map(setupContents.map(content => [content.path, content]));
    setupContents = paths.map(path => existing.get(path) || {path, platform:'', role:contentRoleOf(setupHash, {})});
    renderSetupContents();
  });
});

(async () => {
  try {
    try { $('show-companions').checked = localStorage.getItem('retrorelay.showCompanions') === '1'; } catch {}
    try { $('keep-zip').checked = localStorage.getItem('retrorelay.keepZip') !== '0'; } catch {}
    options=await api('/api/options');
    for(const dest of options.destinations) if (!dest.hidden) $('destination').add(new Option(dest.label,dest.id));
    await loadPacks('');
    search.pack=$('pack').value;
    if (search.pack) await list();
    else {
      $('status').textContent='Cole um link ou adicione um arquivo torrent para começar.';
      $('prev').disabled=$('next').disabled=true;
    }
    updateSelection();
    await refreshJobs();
  } catch(error) { $('status').textContent=error.message; }
})();
const tabLinks = [...document.querySelectorAll('.tabs a')];
const tabSections = tabLinks.map(link => document.querySelector(link.getAttribute('href'))).filter(Boolean);
const setTab = id => { for (const link of tabLinks) link.classList.toggle('active', link.dataset.tab === id); };
for (const link of tabLinks) link.addEventListener('click', () => setTab(link.dataset.tab));
if ('IntersectionObserver' in window) {
  const observer = new IntersectionObserver(entries => {
    for (const entry of entries) if (entry.isIntersecting) setTab(entry.target.id);
  }, { rootMargin: '-45% 0px -50% 0px', threshold: 0 });
  for (const section of tabSections) observer.observe(section);
}
for (const chip of document.querySelectorAll('.queue-filter')) {
  chip.addEventListener('click', () => {
    queueFilter = chip.dataset.filter || 'all';
    queueOffset = 0;
    for (const other of document.querySelectorAll('.queue-filter')) other.setAttribute('aria-pressed', String(other === chip));
    refreshJobs();
  });
}
$('queue-report-close').addEventListener('click',() => $('queue-report-dialog').close());
$('queue-prev').addEventListener('click',() => { queueOffset = Math.max(0, queueOffset - QUEUE_PAGE); refreshJobs(); });
$('queue-next').addEventListener('click',() => { queueOffset += QUEUE_PAGE; refreshJobs(); });
setInterval(refreshJobs,3000);
