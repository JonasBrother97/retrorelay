'use strict';
const $ = id => document.getElementById(id);
const stateNames = {queued:'Na fila', downloading:'Baixando', preparing:'Preparando', ready:'Pronto', error:'Erro'};
let offset = 0, nextOffset = null, searchId = 0;
let search = {pack:'', term:''};
const bytes = value => new Intl.NumberFormat('pt-BR', {maximumFractionDigits:2})
  .format(value / (value < 1024 ** 3 ? 1024 ** 2 : 1024 ** 3)) + (value < 1024 ** 3 ? ' MiB' : ' GiB');
const percent = value => new Intl.NumberFormat('pt-BR', {style:'percent', maximumFractionDigits:1}).format(value);

function element(tag, text, css) {
  const el = document.createElement(tag);
  if (text) el.textContent = text;
  if (css) el.className = css;
  return el;
}
async function api(path, options) {
  const response = await fetch(path, options);
  const data = await response.json();
  if (!response.ok) throw new Error(data.message || 'Não consegui consultar o servidor.');
  return data;
}
function row(title, detail) {
  const view = element('div', '', 'row'), text = element('div');
  text.append(element('strong', title), element('div', detail, 'meta'));
  view.append(text);
  return view;
}
async function add(pack, file, button) {
  button.disabled = true;
  const params = new URLSearchParams({pack, file});
  try {
    await api('/api/jobs?' + params, {method:'POST', headers:{'X-RetroRelay':'1'}});
    button.textContent = 'Na fila';
    await refreshJobs();
  } catch (error) {
    $('status').textContent = error.message;
    button.disabled = false;
  }
}
async function list(page = 0) {
  const id = ++searchId;
  const active = {...search};
  if (!active.pack) return;
  $('prev').disabled = $('next').disabled = true;
  $('status').textContent = 'Buscando no pack…';
  try {
    const data = await api('/api/files?' + new URLSearchParams({pack:active.pack,q:active.term,offset:page}));
    if (id !== searchId) return;
    offset = page; nextOffset = data.next;
    $('games').replaceChildren();
    for (const game of data.items) {
      const card = row(game.name, bytes(game.size) + (game.progress > 0 ? ' · ' + percent(game.progress) : ''));
      const button = element('button', game.progress >= 1 ? 'Preparar' : 'Baixar', 'action');
      button.addEventListener('click', () => add(active.pack, game.index, button));
      card.append(button);
      $('games').append(card);
    }
    $('status').textContent = data.total ? `Mostrando ${offset + 1}–${offset + data.items.length} de ${data.total}` : 'Nenhum arquivo encontrado.';
    $('prev').disabled = offset === 0;
    $('next').disabled = nextOffset === null;
  } catch (error) {
    if (id === searchId) $('status').textContent = error.message;
  }
}
async function refreshJobs() {
  try {
    const jobs = await api('/api/jobs');
    $('jobs').replaceChildren();
    $('badge').textContent = jobs.filter(job => !['ready','error'].includes(job.state)).length;
    $('queue-status').textContent = jobs.length ? '' : 'Nada na fila.';
    for (const job of jobs) {
      const caption = stateNames[job.state] + (job.state === 'downloading' ? ' · ' + percent(job.progress) : '');
      const view = row(job.name.split('/').pop(), job.detail || '');
      const badge = element('strong', caption);
      badge.dataset.state = job.state;
      view.append(badge);
      if (job.state === 'error') {
        const retry = element('button', 'Tentar de novo');
        retry.addEventListener('click', () => add(job.hash, job.idx, retry));
        view.append(retry);
      }
      $('jobs').append(view);
    }
  } catch (error) {
    $('queue-status').textContent = error.message;
  }
}
$('search-form').addEventListener('submit', event => {
  event.preventDefault();
  search = {pack:$('pack').value, term:$('query').value.trim()};
  list();
});
$('prev').addEventListener('click', () => list(Math.max(0, offset - 35)));
$('next').addEventListener('click', () => {if (nextOffset !== null) list(nextOffset)});
(async () => {
  try {
    const packs = await api('/api/packs');
    for (const pack of packs) $('pack').add(new Option(pack.name, pack.hash));
    if (packs.length) {
      search.pack = $('pack').value;
      await list();
    } else {
      $('status').textContent = 'Nenhum pack configurado.';
      $('prev').disabled = $('next').disabled = true;
    }
  } catch (error) {
    $('status').textContent = error.message;
  }
})();
refreshJobs();
setInterval(refreshJobs, 5000);
