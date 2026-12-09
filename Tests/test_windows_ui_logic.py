"""Exercise Windows row filtering and sorting using synthetic in-memory data."""

import json
from pathlib import Path
import shutil
import subprocess
import unittest

ROOT = Path(__file__).resolve().parent.parent
NODE = shutil.which("node")
DRIVER = """
const model = require(process.argv[1]);
let input = '';
process.stdin.on('data', chunk => input += chunk);
process.stdin.on('end', () => {
  const x = JSON.parse(input);
  process.stdout.write(JSON.stringify(model.visibleRows(x.rows, x.profiles, x.options).map(r => r.name)));
});
"""
BRIDGE_DRIVER = r"""
const fs = require('fs'), vm = require('vm'), path = require('path');
let activeElement = null;
class Element {
  constructor(id = '', tag = 'div') {
    this.id = id; this.tagName = tag.toUpperCase(); this.value = ''; this.checked = false;
    this.disabled = false; this.textContent = ''; this.isConnected = true;
    this.hidden = ['confirm-dialog', 'tun-notice', 'row-menu', 'patrol-popover'].includes(id);
    this.classList = { set: new Set(), toggle(c, f) { f === undefined ? (this.set.has(c) ? this.set.delete(c) : this.set.add(c)) : (f ? this.set.add(c) : this.set.delete(c)); }, add(c) { this.set.add(c); }, contains(c) { return this.set.has(c); } };
    this.dataset = {}; this.attributes = {}; this.parentElement = null; this.style = {}; this.children = []; this.listeners = {};
  }
  replaceChildren(...nodes) {
    for (const c of this.children) c.parentElement = null;
    this.children = [];
    if (this.id === 'group') this.value = '';
    this.append(...nodes);
  }
  append(...nodes) {
    for (const n of nodes) {
      if (n && typeof n === 'object') {
        if (n.parentElement && Array.isArray(n.parentElement.children)) {
          const idx = n.parentElement.children.indexOf(n);
          if (idx >= 0) n.parentElement.children.splice(idx, 1);
        }
        n.parentElement = this;
        this.children.push(n);
      }
    }
  }
  insertBefore(node, ref) {
    if (node.parentElement && Array.isArray(node.parentElement.children)) {
      const oldIdx = node.parentElement.children.indexOf(node);
      if (oldIdx >= 0) node.parentElement.children.splice(oldIdx, 1);
    }
    node.parentElement = this;
    if (!ref) { this.children.push(node); return node; }
    const idx = this.children.indexOf(ref);
    if (idx < 0) this.children.push(node); else this.children.splice(idx, 0, node);
    return node;
  }
  remove() {
    if (this.parentElement && Array.isArray(this.parentElement.children)) {
      const idx = this.parentElement.children.indexOf(this);
      if (idx >= 0) this.parentElement.children.splice(idx, 1);
    }
    this.parentElement = null;
  }
  add(opt) { this.children.push(opt); }
  setAttribute(k, v) { this.attributes[k] = String(v); if (k === 'hidden') this.hidden = true; }
  removeAttribute(k) { delete this.attributes[k]; if (k === 'hidden') this.hidden = false; }
  focus() { if (!this.disabled && this.isConnected !== false) activeElement = this; }
  click() { if (!this.disabled && typeof this.onclick === 'function') return this.onclick(); }
  contains(target) {
    let cur = target;
    while (cur) { if (cur === this) return true; cur = cur.parentElement; }
    return false;
  }
  querySelectorAll(sel) {
    if (sel === 'button:not(:disabled)') return this.children.filter(c => !c.disabled);
    return [];
  }
  addEventListener(type, handler) { this.listeners[type] = handler; }
  closest(tag) {
    let cur = this;
    while (cur) {
      if (cur.tagName && cur.tagName.toLowerCase() === tag.toLowerCase()) return cur;
      cur = cur.parentElement;
    }
    return this;
  }
  getBoundingClientRect() {return {left:0,top:0,bottom:30,width:180,height:100};}
}
const elements = new Map();
const get = id => {if (!elements.has(id)) elements.set(id, new Element(id)); return elements.get(id);};
get('row-menu').append(
  get('menu-switch'), get('menu-retest'), get('menu-locate'),
  get('menu-only-node'), get('menu-filter-profile'),
  get('menu-copy'), get('menu-copy-summary')
);
const statusBtns = ['all', 'valid', 'testing', 'failed'].map(st => {
  const b = new Element('fp-' + st, 'button');
  b.dataset.status = st;
  if (st === 'all') b.classList.add('active');
  return b;
});
const hwinBtns = ['24h', '7d', '30d', 'peak'].map(w => {
  const b = new Element('hwin-' + w, 'button');
  b.dataset.hwin = w;
  if (w === '7d') b.classList.add('active');
  return b;
});
const docListeners = {};
const doc = {
  getElementById: get,
  createElement: tag => new Element('', tag),
  querySelectorAll: sel => sel === 'button[data-hwin]' ? hwinBtns : (sel === 'button[data-status]' ? statusBtns : []),
  querySelector: () => null,
  addEventListener(type, handler) { (docListeners[type] ||= []).push(handler); },
  dispatch(type, event) { for (const h of (docListeners[type] || [])) h(event); },
  get activeElement() { return activeElement; }
};
const calls = [], dialogs = []; let prevented = false;
const _argOff = process.argv[1] === '-' ? 1 : 0;
const scenario = process.argv[2 + _argOff] || 'funnel';
const initial = {profiles:[{uid:'p',name:'Fixture',selected:true,current:true}],
  rows:[{uid:'p',profile:'Fixture',name:'node',selected:true,state:'完成',eligible:true,
    score:90,speed:1000,latency:10,jitter:1,successes:6},
    {uid:'p',profile:'Fixture',name:'other',selected:true,state:'完成',eligible:true,
    score:50,speed:500,latency:20,jitter:1,successes:6}],
  groups:[{name:'Test',now:'A'}],running:false,status:'ready',tun_enabled:null,outcome_unknown:false};
let gateResolve = null;
const api = {
  get_state: async () => JSON.parse(JSON.stringify(initial)),
  start: async value => { calls.push({fn:'start', value}); if (gateResolve) await new Promise(r => gateResolve = r); return {ok:true}; },
  start_funnel: async value => { calls.push({fn:'start_funnel', value}); if (scenario === 'double-accept') await new Promise(r => { gateResolve = r; }); return {ok:true}; },
  retest_node: async value => {
    calls.push({fn:'retest_node', value});
    if (scenario === 'retest') {
      const saved = initial.groups;
      initial.groups = [];
      await vm.runInContext('refreshState()', context);
      initial.groups = saved;
    }
    return {ok:true};
  },
  switch_manual: async value => { calls.push({fn:'switch_manual', value}); return {ok:true}; },
  undo_switch: async () => { calls.push({fn:'undo_switch'}); return {ok:true}; },
  continue_pending: async value => { calls.push({fn:'continue_pending', value}); return {ok:true}; },
  set_schedule: async value => { calls.push({fn:'set_schedule', value}); return {ok:true}; },
  set_selection: async value => { calls.push({fn:'set_selection', value}); return {ok:true}; },
  copy_node_name: async value => { calls.push({fn:'copy_node_name', value}); return {ok:true}; },
  copy_node_summary: async value => { calls.push({fn:'copy_node_summary', value}); return {ok:true, text:'[Fixture] node'}; },
  probe_active_node: async value => { calls.push({fn:'probe_active_node', value}); return {ok:true}; },
  save_preferences: async value => { calls.push({fn:'save_preferences', value}); return {ok:true}; },
  export_tsv: async value => { calls.push(value === undefined ? {fn:'export_tsv'} : {fn:'export_tsv', value}); return {ok:true, cancelled:false}; },
  configure_runtime_bridge: async value => { calls.push({fn:'configure_runtime_bridge', value}); return {ok:true}; },
  stop: async () => { calls.push({fn:'stop'}); return {ok:true}; },
  set_patrol: async value => {
    calls.push({fn:'set_patrol', value});
    initial.patrol = {armed: Boolean(value.enabled), quota_bytes: value.quota_bytes, remaining: value.enabled ? 1800 : null, used_bytes_today: 0};
    return {ok:true};
  },
  get_history: async value => {
    calls.push({fn:'get_history', value});
    return {
      ok: true,
      summaries: [
        {uid:'p', profile:'Fixture', name:'node', node_type:'vless', long_term_score:88.5, base_score:90.0,
         health_penalty:1.5, active_failure_streak:0, weighted_median_score:89.0, weighted_p20_score:84.0,
         weighted_median_speed_bps:12582912, weighted_median_latency_ms:42, weighted_median_jitter_ms:3,
         availability_rate:0.95, total_count:10, success_count:9, failure_count:1, is_qualified:true,
         last_tested_at:1700000000, available:true}
      ]
    };
  },
  clear_history: async () => { calls.push({fn:'clear_history'}); return {ok:true}; },
  hide_to_tray: async () => { calls.push({fn:'hide_to_tray'}); return {ok:true}; },
  set_minimize_to_tray: async value => {
    calls.push({fn:'set_minimize_to_tray', value});
    initial.minimize_to_tray = Boolean(value.enabled);
    return {ok:true, minimize_to_tray: initial.minimize_to_tray};
  }
};
const context = vm.createContext({
  document: doc,
  window: {
    pywebview: {api},
    confirm: () => { throw new Error('window.confirm must not be used'); },
    listeners: {},
    addEventListener(type, fn) { (this.listeners[type] ||= []).push(fn); },
    innerWidth: 1200,
    innerHeight: 800
  },
  Option:class {constructor(text,value){this.text=text;this.value=value;}},setInterval(){},setTimeout(){return 1;},clearTimeout(){},initial,console});
get('parallel').value='4'; get('size').value='3145728'; get('mode').value='fast';
get('topn').value='2'; get('status-filter').value='all'; get('interval').value='0';
get('patrol-quota').value='83886080';
if (['retest', 'cancel-retest', 'escape-retest'].includes(scenario)) {get('group').value='Test'; get('auto').checked=true;}
if (scenario === 'countdown') {initial.schedule_minutes=15; initial.schedule_remaining=125; initial.schedule_active=false;}
const root=process.argv[1 + _argOff];
vm.runInContext(fs.readFileSync(path.join(root,'row_model.js'),'utf8'),context);
vm.runInContext(fs.readFileSync(path.join(root,'app.js'),'utf8'),context);
vm.runInContext('state = JSON.parse(JSON.stringify(initial)); render();',context);
if (['retest', 'cancel-retest', 'escape-retest'].includes(scenario)) {get('group').value='Test'; get('auto').checked=true;}
function snapDialog() {
  dialogs.push({
    hidden: get('confirm-dialog').hidden,
    title: get('confirm-title').textContent,
    message: get('confirm-message').textContent
  });
}
async function acceptDialog() { snapDialog(); await get('confirm-accept').onclick(); }
function cancelDialog() { snapDialog(); get('confirm-cancel').onclick(); }
(async()=>{
  if (scenario === 'countdown') {
    vm.runInContext('render()',context);
  } else if (scenario === 'funnel') {
    get('funnel').focus();
    get('funnel').onclick();
    await acceptDialog();
  } else if (scenario === 'stress') {
    initial.schedule_minutes = 15;
    vm.runInContext('state.schedule_minutes = 15;', context);
    get('group').value = 'Test'; get('auto').checked = true;
    get('stress').focus();
    get('stress').onclick();
    cancelDialog();
    const preserved = [get('parallel').value, get('size').value, get('mode').value, calls.length];
    get('stress').onclick();
    await acceptDialog();
    process.stdout.write(JSON.stringify({calls, dialogs, preserved, activeId: doc.activeElement?.id}));
    return;
  } else if (scenario === 'retest') {
    get('retest-best').focus();
    get('retest-best').onclick();
    await acceptDialog();
  } else if (scenario === 'cancel-retest') {
    get('retest-best').focus();
    get('retest-best').onclick();
    cancelDialog();
  } else if (scenario === 'escape-retest') {
    get('retest-best').focus();
    get('retest-best').onclick();
    snapDialog();
    const initialFocus = doc.activeElement?.id;
    doc.dispatch('keydown', {key:'Tab', shiftKey:true, preventDefault(){}});
    const afterShiftTab = doc.activeElement?.id;
    doc.dispatch('keydown', {key:'Tab', shiftKey:false, preventDefault(){}});
    const afterTab = doc.activeElement?.id;
    doc.dispatch('keydown', {key:'Escape', preventDefault(){ prevented = true; }});
    process.stdout.write(JSON.stringify({
      calls, dialogs, dialogHidden: get('confirm-dialog').hidden,
      initialFocus, afterShiftTab, afterTab,
      activeId: doc.activeElement?.id || null, prevented
    }));
    return;
  } else if (scenario === 'menu-retest' || scenario === 'menu-copy') {
    const tr = get('rows').children[0];
    const event = {target:tr,clientX:100,clientY:80,key:'ContextMenu',preventDefault(){prevented=true;}};
    get('rows').listeners[scenario === 'menu-retest' ? 'contextmenu' : 'keydown'](event);
    const p = get(scenario).onclick();
    if (scenario === 'menu-retest') await acceptDialog();
    else await p;
  } else if (scenario === 'manual-matrix') {
    get('group').value = 'Test';
    get('switch-best').onclick();
    await acceptDialog();
    const tr1 = get('rows').children[1];
    tr1.ondblclick();
    await acceptDialog();
    tr1.onclick();
    get('manual').onclick();
    await acceptDialog();
    get('rows').listeners.contextmenu({target:tr1, clientX:50, clientY:50, preventDefault(){}});
    get('menu-switch').onclick();
    await acceptDialog();
  } else if (scenario === 'undo-continue-arm') {
    initial.undo = {group:'Test', name:'A'};
    initial.pending = {uid:'p', name:'node', ready:true};
    vm.runInContext('state = JSON.parse(JSON.stringify(initial)); render();', context);
    get('group').value = 'Test';
    get('undo').onclick();
    await acceptDialog();
    get('continue').onclick();
    await acceptDialog();
    get('interval').value = '15';
    get('arm').onclick();
    await acceptDialog();
    const dialogsBeforeDisarm = dialogs.length;
    get('interval').value = '0';
    await get('arm').onclick();
    process.stdout.write(JSON.stringify({calls, dialogs, dialogsBeforeDisarm, dialogHiddenAfterDisarm: get('confirm-dialog').hidden}));
    return;
  } else if (scenario === 'double-accept') {
    get('funnel').onclick();
    snapDialog();
    const p1 = get('confirm-accept').onclick();
    const p2 = get('confirm-accept').onclick();
    gateResolve();
    await Promise.all([p1, p2]);
  } else if (scenario === 'invalidate-matrix') {
    const results = [];
    get('funnel').onclick();
    get('topn').value = '5';
    get('topn').oninput();
    const funnelStayedOpenOnTopn = get('confirm-dialog').hidden === false;
    get('parallel').value = '3';
    await get('parallel').onchange();
    results.push(get('confirm-dialog').hidden);
    await get('confirm-accept').onclick();

    get('stress').onclick();
    get('size').value = '1048576';
    await get('size').onchange();
    results.push(get('confirm-dialog').hidden);
    await get('confirm-accept').onclick();

    get('retest-best').onclick();
    initial.running = true;
    await vm.runInContext('refreshState()', context);
    results.push(get('confirm-dialog').hidden);
    await get('confirm-accept').onclick();

    initial.running = false;
    await vm.runInContext('refreshState()', context);
    get('group').value = 'Test';
    get('switch-best').onclick();
    initial.outcome_unknown = true;
    await vm.runInContext('refreshState()', context);
    results.push(get('confirm-dialog').hidden);
    await get('confirm-accept').onclick();
    process.stdout.write(JSON.stringify({results, calls, funnelStayedOpenOnTopn}));
    return;
  } else if (scenario === 'live-progress') {
    initial.running = true;
    initial.rows = [
      {uid:'p', profile:'Fixture', name:'head-node', selected:true, state:'测速中', eligible:true,
       score:null, speed:null, latency:null, jitter:null, successes:null,
       live:{phase:'head', received_bytes:0, expected_bytes:1048576, bps:0, samples:[]}},
      {uid:'p', profile:'Fixture', name:'dl-node', selected:true, state:'测速中', eligible:true,
       score:null, speed:null, latency:null, jitter:null, successes:null,
       live:{phase:'download', received_bytes:524288, expected_bytes:1048576, bps:10485760, samples:[1000000, 4000000, 10485760]}}
    ];
    await vm.runInContext('refreshState()', context);
    const rowsDom = get('rows').children.map(tr => tr.children.map(td => td.textContent || td.children?.[0]?.children?.[0]?.textContent || ''));
    process.stdout.write(JSON.stringify({
      rowsDom,
      progressActive: get('overall-progress').classList.set.has('active'),
      progressTransform: get('overall-progress-fill').style.transform,
      sparklineHidden: get('best-sparkline').hidden,
      sparklineHasHiddenAttr: 'hidden' in get('best-sparkline').attributes,
      sparklinePath: get('best-sparkline-path').attributes.d || '',
      bestScore: get('best-score').textContent,
      bestSpeed: get('best-speed').textContent
    }));
    return;
  } else if (scenario === 'history-and-patrol') {
    get('view-history').onclick();
    await new Promise(r => setImmediate(r));
    const histToolsHidden = get('history-tools').hidden;
    const liveToolsHidden = get('live-tools').hidden;
    const firstRowTexts = get('rows').children[0]?.children.map(td => td.textContent || td.children?.[0]?.textContent || td.children?.[0]?.children?.[0]?.textContent || '') || [];
    await hwinBtns[3].onclick();
    await new Promise(r => setImmediate(r));
    await get('clear-history').onclick();
    const armedLabel = get('clear-history').textContent;
    await get('clear-history').onclick();
    const resetLabel = get('clear-history').textContent;
    get('patrol-quota').value = '157286400';
    await get('patrol-toggle').onclick();
    process.stdout.write(JSON.stringify({
      calls, histToolsHidden, liveToolsHidden, firstRowTexts, armedLabel, resetLabel,
      patrolNote: get('patrol-note').textContent,
      patrolToggle: get('patrol-toggle').textContent
    }));
    return;
  } else if (scenario === 'tray-controls') {
    initial.minimize_to_tray = false;
    await vm.runInContext('refreshState()', context);
    const syncedFalse = get('minimize-to-tray').checked;
    const idleNote = get('schedule-note').textContent;
    get('minimize-to-tray').checked = true;
    await get('minimize-to-tray').onchange();
    get('hide-tray').onclick();
    process.stdout.write(JSON.stringify({syncedFalse, idleNote, calls, checkedAfter: get('minimize-to-tray').checked}));
    return;
  } else if (scenario === 'tun-notice') {
    const states = [];
    for (const val of [null, false, undefined, true, false]) {
      initial.tun_enabled = val;
      await vm.runInContext('refreshState()', context);
      states.push({hidden: get('tun-notice').hidden, startDisabled: get('start').disabled});
    }
    process.stdout.write(JSON.stringify({states}));
    return;
  } else if (scenario === 'outcome-unknown') {
    get('group').value = 'Test';
    get('auto').checked = true;
    initial.outcome_unknown = true;
    initial.undo = {group:'Test', name:'A'};
    initial.pending = {uid:'p', name:'node', ready:true};
    await vm.runInContext('refreshState()', context);
    const disabled = {};
    for (const id of ['manual', 'switch-best', 'undo', 'continue', 'auto', 'group', 'refresh-groups', 'start', 'stress', 'funnel', 'retest-best']) {
      disabled[id] = get(id).disabled;
    }
    const autoReset = get('auto').checked;
    get('group').value = 'Test';
    await get('start').onclick();
    get('stress').onclick(); await acceptDialog();
    get('funnel').onclick(); await acceptDialog();
    get('retest-best').onclick(); await acceptDialog();
    const tr0 = get('rows').children[0];
    get('rows').listeners.contextmenu({target:tr0, clientX:20, clientY:20, preventDefault(){}});
    const menuSwitchDisabled = get('menu-switch').disabled;
    get('menu-retest').onclick(); await acceptDialog();
    process.stdout.write(JSON.stringify({disabled, menuSwitchDisabled, autoReset, calls, dialogs}));
    return;
  } else if (scenario === 'stale-poll') {
    let resolveSlow;
    let count = 0;
    api.get_state = () => {
      count += 1;
      if (count === 1) {
        return new Promise(r => { resolveSlow = () => r({...JSON.parse(JSON.stringify(initial)), status: 'STALE_POLL'}); });
      }
      return Promise.resolve({...JSON.parse(JSON.stringify(initial)), status: 'FRESH_AFTER_ACTION'});
    };
    const bg = vm.runInContext('refreshState(true)', context);
    await get('start').onclick();
    resolveSlow();
    await bg;
    process.stdout.write(JSON.stringify({status: get('status').textContent, calls}));
    return;
  } else if (scenario === 'incompatible-profile') {
    initial.profiles = [
      {uid:'p', name:'Fixture', selected:true, current:true, compatible:true},
      {uid:'p2', name:'Provider', selected:false, current:false, compatible:false}
    ];
    vm.runInContext('state = JSON.parse(JSON.stringify(initial)); render();', context);
    const chips = get('profiles').children.map(c => ({text: c.textContent, disabled: c.disabled}));
    process.stdout.write(JSON.stringify({chips}));
    return;
  } else if (scenario === 'startup-auto-sync') {
    const emptyInitial = {profiles:[], rows:[], groups:[], suggested_group:null, running:false, status:'ready', tun_enabled:null, outcome_unknown:false};
    let step = 0;
    api.get_state = async () => {
      if (step === 0) return JSON.parse(JSON.stringify(emptyInitial));
      if (step === 1) return {...JSON.parse(JSON.stringify(initial)), groups:[], suggested_group:null};
      return {...JSON.parse(JSON.stringify(initial)), groups:[{name:'GLOBAL',now:'node'},{name:'Main',now:'node'}], suggested_group:'Main'};
    };
    api.refresh = async () => { calls.push({fn:'refresh'}); step = 1; return {ok:true}; };
    api.refresh_groups = async () => { calls.push({fn:'refresh_groups'}); step = 2; return {ok:true}; };
    for (const fn of (context.window.listeners['pywebviewready'] || [])) await fn();
    process.stdout.write(JSON.stringify({calls, group: get('group').value}));
    return;
  } else if (scenario === 'active-node-and-group') {
    initial.groups = [{name:'Test', now:'node'}, {name:'Alt', now:'other'}];
    initial.rows[0].samples = [10.0, 14.5, 18.2];
    await vm.runInContext('refreshState()', context);
    get('group').value = 'Test';
    get('rows').children[1].onclick(); // select 'other'
    const activeBefore = vm.runInContext('active', context);
    const firstIsCurrent = get('rows').children[0].classList.contains('is-current-node');
    const heroReadyUsing = get('best-ready').textContent;
    const heroSubUsing = get('best-profile').textContent;
    const sparkReal = !get('best-sparkline').classList.contains('indicative');
    const sparkTip = get('best-sparkline-title').textContent;
    // Switching group preserves selected row ('other') and moves current badge to 'other'
    get('group').value = 'Alt';
    await get('group').onchange();
    const activeAfter = vm.runInContext('active', context);
    const secondIsCurrentAfter = get('rows').children[1].classList.contains('is-current-node');
    process.stdout.write(JSON.stringify({
      activeBefore, activeAfter, firstIsCurrent, secondIsCurrentAfter,
      heroReadyUsing, heroSubUsing, sparkReal, sparkTip
    }));
    return;
  } else if (scenario === 'prefs-and-lossless-retest') {
    initial.preferences = {parallel: 5, download_bytes: 5242880, mode: 'accurate', interval: 30, patrol_quota: 157286400, top_n: 12};
    await vm.runInContext('refreshState()', context);
    const hydrated = {
      parallel: get('parallel').value, size: get('size').value, mode: get('mode').value,
      interval: get('interval').value, quota: get('patrol-quota').value, topn: get('topn').value
    };
    get('parallel').value = '3'; await get('parallel').onchange();
    get('auto').checked = false; await get('auto').onchange(); // must NOT call save_preferences
    // Retest must NOT overwrite parallel/size/mode dropdowns
    get('group').value = 'Test';
    get('retest-best').onclick();
    await acceptDialog();
    const afterRetest = {parallel: get('parallel').value, size: get('size').value, mode: get('mode').value};
    process.stdout.write(JSON.stringify({hydrated, afterRetest, calls}));
    return;
  } else if (scenario === 'menu-shortcuts-health-export') {
    initial.groups = [{name:'Test', now:'node'}];
    initial.rows.push({uid:'p', profile:'Fixture', name:'queued', selected:true, state:'等待', eligible:true, score:null, speed:null, latency:null, jitter:null, successes:null});
    await vm.runInContext('refreshState()', context);
    get('group').value = 'Test';
    vm.runInContext('render()', context);
    const waitingRowCells = get('rows').children[2].children.map(td => td.textContent);
    const counts = {all: get('fc-all').textContent, valid: get('fc-valid').textContent, testing: get('fc-testing').textContent, failed: get('fc-failed').textContent};
    // Click health pill -> immediate probing text + probe_active_node call
    await get('health-pill').onclick();
    const healthText = get('health-pill').textContent;
    // Export -> ✓ 已复制 feedback
    await get('export').onclick();
    const exportText = get('export').textContent;
    // Live context menu -> copy summary & filter profile
    const firstTr = get('rows').children[0];
    get('rows').listeners.contextmenu({target:{closest:()=>firstTr}, clientX:10, clientY:10, preventDefault(){}});
    const liveLocateHidden = get('menu-locate').hidden;
    await get('menu-copy-summary').onclick();
    // Keyboard shortcut Ctrl+2 -> history view, then menu-locate returns to live view
    doc.dispatch('keydown', {ctrlKey:true, key:'2', target:get('rows'), preventDefault(){}});
    const modeAfterCtrl2 = vm.runInContext('viewMode', context);
    await vm.runInContext('fetchHistory()', context);
    const histTr = get('rows').children[0];
    get('rows').listeners.contextmenu({target:{closest:()=>histTr}, clientX:10, clientY:10, preventDefault(){}});
    const histLocateHidden = get('menu-locate').hidden;
    get('menu-locate').onclick();
    const modeAfterLocate = vm.runInContext('viewMode', context);
    // Space toggles checkbox on active row; Ctrl+Shift+C exports
    doc.dispatch('keydown', {key:' ', target:get('rows'), preventDefault(){}});
    doc.dispatch('keydown', {ctrlKey:true, shiftKey:true, key:'C', target:get('rows'), preventDefault(){}});
    // Empty state when 0 profiles selected -> 0 / 0 & 预计流量 — & quick action button
    initial.profiles[0].selected = false;
    await vm.runInContext('refreshState()', context);
    const zeroCount = get('count').textContent;
    const zeroTraffic = get('traffic').textContent;
    const emptyActions = get('empty-actions').children.map(b => b.textContent);
    process.stdout.write(JSON.stringify({
      waitingRowCells, counts, healthText, exportText, liveLocateHidden,
      modeAfterCtrl2, histLocateHidden, modeAfterLocate, zeroCount, zeroTraffic, emptyActions, calls
    }));
    return;
  }
  if (scenario === 'patrol-info-popover') {
    initial.patrol = {armed: false, minutes: null, remaining: null, quota_bytes: 80 * 1048576, used_bytes: 12 * 1048576, summary: '', interval_minutes: 60, max_per_tick: 5};
    vm.runInContext('state = JSON.parse(JSON.stringify(initial)); render();', context);
    const tip80 = get('patrol-info').title;
    const hiddenBefore = get('patrol-popover').hidden;
    get('patrol-info').onclick();
    const hiddenOpen = get('patrol-popover').hidden;
    const expandedOpen = get('patrol-info').attributes['aria-expanded'];
    const sub80 = get('patrol-pop-sub').textContent;
    const bulletCount = get('patrol-pop-list').children.length;
    initial.patrol.quota_bytes = 150 * 1048576;
    initial.patrol.interval_minutes = 30;
    initial.patrol.max_per_tick = 6;
    vm.runInContext('state = JSON.parse(JSON.stringify(initial)); render();', context);
    const sub150 = get('patrol-pop-sub').textContent;
    const tip150 = get('patrol-toggle').title;
    doc.dispatch('keydown', {key: 'Escape', preventDefault(){ prevented = true; }});
    const hiddenAfterEsc = get('patrol-popover').hidden;
    const expandedAfterEsc = get('patrol-info').attributes['aria-expanded'];
    process.stdout.write(JSON.stringify({tip80, hiddenBefore, hiddenOpen, expandedOpen, sub80, bulletCount, sub150, tip150, hiddenAfterEsc, expandedAfterEsc, activeId: doc.activeElement?.id || null, prevented}));
    return;
  }
  if (scenario === 'history-multi-select') {
    api.get_history = value => {
      calls.push({fn: 'get_history', value});
      return Promise.resolve({ok: true, summaries: [
        {uid: 'p', profile: 'Fixture', name: 'node', node_type: 'vless', long_term_score: 88.2, base_score: 88.2, health_penalty: 0, weighted_median_score: 89.0, weighted_p20_score: 85.0, weighted_median_speed_bps: 10485760, weighted_median_latency_ms: 42, availability_rate: 1.0, total_count: 5, success_count: 5, is_qualified: true, available: true},
        {uid: 'p', profile: 'Fixture', name: 'other', node_type: 'ss', long_term_score: 79.4, base_score: 79.4, health_penalty: 0, weighted_median_score: 80.0, weighted_p20_score: 76.0, weighted_median_speed_bps: 6291456, weighted_median_latency_ms: 68, availability_rate: 0.9, total_count: 4, success_count: 4, is_qualified: true, available: true}
      ]});
    };
    get('view-history').onclick();
    await new Promise(r => setImmediate(r));
    get('history-select-all').onclick();
    const countAfterAll = get('count').textContent;
    const tr0 = get('rows').children[0];
    get('rows').listeners.contextmenu({target: tr0, clientX: 40, clientY: 50, preventDefault(){}});
    const menuLabels = {
      retest: get('menu-retest').textContent,
      locate: get('menu-locate').textContent,
      copy: get('menu-copy').textContent,
      summary: get('menu-copy-summary').textContent
    };
    await get('menu-copy').onclick();
    get('rows').listeners.contextmenu({target: tr0, clientX: 40, clientY: 50, preventDefault(){}});
    await get('menu-copy-summary').onclick();
    doc.dispatch('keydown', {key: 'c', ctrlKey: true, shiftKey: false, altKey: false, target: tr0, preventDefault(){}});
    await new Promise(r => setImmediate(r));
    await get('export').onclick();
    get('stress').onclick();
    const stressDialogMsg = get('confirm-message').textContent;
    await acceptDialog();
    const modeAfterStress = get('live-tools').hidden ? 'history' : 'live';
    get('view-history').onclick();
    await new Promise(r => setImmediate(r));
    get('history-clear-sel').onclick();
    const countAfterClear = get('count').textContent;
    get('rows').children[0].onclick();
    doc.dispatch('keydown', {key: ' ', ctrlKey: false, metaKey: false, altKey: false, target: get('rows').children[0], preventDefault(){}});
    const countAfterSpace = get('count').textContent;
    process.stdout.write(JSON.stringify({countAfterAll, menuLabels, stressDialogMsg, modeAfterStress, countAfterClear, countAfterSpace, calls}));
    return;
  }
  if (scenario === 'bridge-hot-switch-and-history-export') {
    initial.profiles = [
      {uid:'p', name:'SubOne', current:true, compatible:true, selected:true},
      {uid:'p2', name:'SubTwo', current:false, compatible:true, selected:true}
    ];
    initial.rows = [
      {uid:'p', profile:'SubOne', name:'node', selected:true, state:'完成', eligible:true, score:75, speed:5e6, latency:50, jitter:2, successes:6},
      {uid:'p2', profile:'SubTwo', name:'cross-best', selected:true, state:'完成', eligible:true, score:96, speed:18e6, latency:28, jitter:1, successes:6}
    ];
    initial.runtime_bridge = {state:'not_configured', ready:false, attached:false, cdp_ready:false, policy_configured:false, label:'跨订阅热切 未启用'};
    await vm.runInContext('refreshState()', context);
    const pillNotConfigured = get('bridge-pill').textContent;
    get('bridge-pill').onclick();
    const enableDialogMsg = get('confirm-message').textContent;
    await get('confirm-accept').onclick();
    initial.runtime_bridge = {state:'attached', ready:true, attached:true, cdp_ready:true, policy_configured:true, label:'跨订阅热切 已连接'};
    await vm.runInContext('refreshState()', context);
    get('group').value = 'Test';
    const pillReady = get('bridge-pill').textContent;
    vm.runInContext("openRowMenu(state.rows[1], 10, 10);", context);
    const menuSwitchDisabledWhenReady = get('menu-switch').disabled;
    get('menu-switch').onclick();
    const crossConfirmMsg = get('confirm-message').textContent;
    await get('confirm-accept').onclick();
    vm.runInContext("setViewMode('history');", context);
    await get('export').onclick();
    process.stdout.write(JSON.stringify({
      pillNotConfigured, enableDialogMsg, pillReady, menuSwitchDisabledWhenReady, crossConfirmMsg, calls
    }));
    return;
  }
  if (scenario === 'sticky-error-and-group-guard') {
    initial.status = '策略组已刷新，请选择目标组';
    initial.groups = [{name: 'TikTok专用', now: 'node'}, {name: '沙特总出口', now: 'other'}];
    initial.suggested_group = null;
    vm.runInContext('state = JSON.parse(JSON.stringify(initial)); render();', context);
    get('group').value = '';
    get('auto').checked = true;
    // 1. Clicking start/stress/funnel without a group blocks with visible error & highlights group, preserving params
    await get('start').onclick();
    const statusAfterStart = get('status').textContent;
    const errorAfterStart = get('status').classList.contains('error');
    const groupFocused = doc.activeElement?.id === 'group';
    const groupAttention = get('group').classList.contains('needs-attention');
    get('stress').onclick();
    const stressDialogHidden = get('confirm-dialog').hidden;
    const paramsPreserved = [get('parallel').value, get('size').value, get('mode').value];
    // 2. Background poll does NOT wipe sticky error while backend status is unchanged
    await vm.runInContext('refreshState(true)', context);
    const statusAfterPoll = get('status').textContent;
    const errorAfterPoll = get('status').classList.contains('error');
    // 3. Selecting a group clears attention & error; backend failure inside runBusy survives refreshState()
    get('group').value = '沙特总出口';
    await get('group').onchange();
    const attentionAfterPick = get('group').classList.contains('needs-attention');
    const origStart = api.start;
    api.start = async value => { calls.push({fn:'start', value}); return {ok:false, error:'后端拒绝示例'}; };
    await get('start').onclick();
    const statusAfterBackendErr = get('status').textContent;
    const errorAfterBackendErr = get('status').classList.contains('error');
    await vm.runInContext('refreshState(true)', context);
    const statusAfterBackendErrPoll = get('status').textContent;
    // 4. New backend status supersedes sticky error
    initial.status = '测速已开始';
    await vm.runInContext('refreshState(true)', context);
    const statusAfterNewBackend = get('status').textContent;
    const errorAfterNewBackend = get('status').classList.contains('error');
    api.start = origStart;
    process.stdout.write(JSON.stringify({
      calls, statusAfterStart, errorAfterStart, groupFocused, groupAttention,
      stressDialogHidden, paramsPreserved, statusAfterPoll, errorAfterPoll,
      attentionAfterPick, statusAfterBackendErr, errorAfterBackendErr,
      statusAfterBackendErrPoll, statusAfterNewBackend, errorAfterNewBackend
    }));
    return;
  }
  if (scenario === 'multi-profile-node-toggle-and-history-default') {
    initial.profiles = [
      {uid: 'p1', name: 'Unselected', selected: false, current: false, compatible: true},
      {uid: 'p', name: 'Fixture', selected: true, current: true, compatible: true}
    ];
    initial.rows = [
      {uid: 'p1', profile: 'Unselected', name: 'ghost-selected', selected: true, state: '待测速', eligible: true, score: null, speed: null, latency: null, jitter: null, successes: null},
      {uid: 'p', profile: 'Fixture', name: 'node', selected: true, state: '完成', eligible: true, score: 90, speed: 1000, latency: 10, jitter: 1, successes: 6},
      {uid: 'p', profile: 'Fixture', name: 'other', selected: true, state: '完成', eligible: true, score: 50, speed: 500, latency: 20, jitter: 1, successes: 6}
    ];
    vm.runInContext('state = JSON.parse(JSON.stringify(initial)); render();', context);
    // Toggle first visible checkbox (uncheck "node") -> must ONLY send nodes from selected profile "p"
    const box0 = get('rows').children[0].children[0].children[0];
    box0.checked = false;
    await box0.onchange();
    // Clear nodes button -> must send empty nodes for profile "p", never leaking p1
    await get('clear-nodes').onclick();
    // History default shows ALL subscriptions (historySelectedOnly === false)
    const defaultSelectedOnly = vm.runInContext('historySelectedOnly', context);
    // Pure retest with auto_switch=false sends group="" even when a group is picked
    get('group').value = 'Test'; get('auto').checked = false;
    get('retest-best').onclick();
    await acceptDialog();
    process.stdout.write(JSON.stringify({calls, defaultSelectedOnly}));
    return;
  }
  process.stdout.write(JSON.stringify({
    calls,
    dialogs,
    dialogHidden: get('confirm-dialog').hidden,
    activeId: doc.activeElement?.id || null,
    note: get('schedule-note').textContent,
    group: get('group').value,
    prevented
  }));
})()
  .catch(error=>{console.error(error);process.exitCode=1;});
"""


def _run_bridge_driver(scenario=None):
    args = [NODE, "-", str(ROOT / "Windows/ui")]
    if scenario is not None:
        args.append(scenario)
    return subprocess.run(args, input=BRIDGE_DRIVER.encode("utf-8"), capture_output=True, timeout=5, check=True)

@unittest.skipUnless(NODE, "Node.js is required for the Windows UI logic test")
class WindowsRowModelTests(unittest.TestCase):
    def setUp(self):
        self.rows = [
            {"uid": "p1", "profile": "One", "name": "alpha", "state": "完成", "eligible": True,
             "score": 70, "speed": 10, "latency": 90, "jitter": 2, "successes": 6, "selected": True},
            {"uid": "p2", "profile": "Two", "name": "beta", "state": "等待", "eligible": True,
             "score": None, "speed": None, "latency": None, "jitter": None, "successes": None, "selected": True},
            {"uid": "p1", "profile": "One", "name": "gamma", "state": "完成", "eligible": True,
             "score": 90, "speed": 5, "latency": 30, "jitter": 1, "successes": 5, "selected": False},
            {"uid": "p1", "profile": "One", "name": "expiry", "state": "完成", "eligible": False,
             "score": 100, "speed": 15, "latency": 20, "jitter": 0, "successes": 6, "selected": False},
            {"uid": "p1", "profile": "One", "name": "failed", "state": "失败", "eligible": True,
             "score": None, "speed": None, "latency": None, "jitter": None, "successes": None, "selected": False},
        ]
        self.profiles = [{"uid": "p1", "selected": True}, {"uid": "p2", "selected": True}]

    def visible(self, **options):
        data = {"rows": self.rows, "profiles": self.profiles, "options": options}
        result = subprocess.run([NODE, "-e", DRIVER, str(ROOT / "Windows/ui/row_model.js")],
                                input=json.dumps(data).encode(), capture_output=True, timeout=5, check=True)
        return json.loads(result.stdout)

    def test_score_default_and_metadata_exclusion(self):
        self.assertEqual(self.visible(), ["gamma", "alpha", "beta", "expiry", "failed"])

    def test_status_filters_and_search_do_not_mutate_selection(self):
        self.assertEqual(self.visible(status="valid"), ["gamma", "alpha"])
        self.assertEqual(self.visible(status="testing"), ["beta"])
        self.assertEqual(self.visible(status="failed"), ["expiry", "failed"])
        self.assertEqual(self.visible(query="  TWO  "), ["beta"])
        self.assertEqual([r["name"] for r in self.rows if r["selected"]], ["alpha", "beta"])

    def test_sorting_keeps_missing_values_last_in_both_directions(self):
        self.assertEqual(self.visible(sort="latency", ascending=True),
                         ["expiry", "gamma", "alpha", "beta", "failed"])
        self.assertEqual(self.visible(sort="latency", ascending=False),
                         ["alpha", "gamma", "expiry", "beta", "failed"])
        self.profiles[1]["selected"] = False
        self.assertNotIn("beta", self.visible())

    def test_funnel_button_requires_confirmation_and_calls_desktop_bridge(self):
        result = _run_bridge_driver()
        value = json.loads(result.stdout)
        self.assertEqual(len(value["dialogs"]), 1)
        self.assertFalse(value["dialogs"][0]["hidden"])
        self.assertIn("20 MiB", value["dialogs"][0]["message"])
        self.assertIn("不是流量上限", value["dialogs"][0]["message"])
        self.assertTrue(value["dialogHidden"])
        self.assertEqual(len(value["calls"]), 1)
        self.assertEqual(value["calls"][0]["fn"], "start_funnel")
        self.assertEqual(value["calls"][0]["value"]["top_count"], 6)
        self.assertFalse(value["calls"][0]["value"]["auto_switch"])

    def test_retest_best_preserves_original_group_and_auto_switch(self):
        result = _run_bridge_driver("retest")
        value = json.loads(result.stdout)
        self.assertEqual(len(value["dialogs"]), 1)
        self.assertEqual(value["calls"], [{"fn": "retest_node", "value": {"uid": "p", "name": "node",
                                           "auto_switch": True, "group": "Test"}}])
        self.assertEqual(value["group"], "Test")

    def test_schedule_countdown_is_visible(self):
        result = _run_bridge_driver("countdown")
        self.assertIn("2:05", json.loads(result.stdout)["note"])

    def test_cancelled_retest_does_not_call_backend(self):
        result = _run_bridge_driver("cancel-retest")
        value = json.loads(result.stdout)
        self.assertEqual(len(value["dialogs"]), 1)
        self.assertTrue(value["dialogHidden"])
        self.assertEqual(value["activeId"], "retest-best")
        self.assertEqual(value["calls"], [])

    def test_escape_closes_confirm_restores_focus_and_skips_bridge(self):
        result = _run_bridge_driver("escape-retest")
        value = json.loads(result.stdout)
        self.assertTrue(value["prevented"])
        self.assertEqual(len(value["dialogs"]), 1)
        self.assertTrue(value["dialogHidden"])
        self.assertEqual((value["initialFocus"], value["afterShiftTab"], value["afterTab"]),
                         ("confirm-cancel", "confirm-accept", "confirm-cancel"))
        self.assertEqual(value["activeId"], "retest-best")
        self.assertEqual(value["calls"], [])

    def test_context_menu_retests_target_and_requires_confirmation(self):
        result = _run_bridge_driver("menu-retest")
        value = json.loads(result.stdout)
        self.assertTrue(value["prevented"])
        self.assertEqual(len(value["dialogs"]), 1)
        self.assertEqual(value["calls"], [{"fn": "retest_node", "value": {"uid": "p", "name": "node",
                                           "auto_switch": False, "group": ""}}])

    def test_context_menu_copies_only_its_target(self):
        result = _run_bridge_driver("menu-copy")
        value = json.loads(result.stdout)
        self.assertTrue(value["prevented"])
        self.assertEqual(value["calls"], [{"fn": "copy_node_name", "value": {"uid": "p", "name": "node"}}])

    def test_stress_requires_confirmation_preserves_params_on_cancel_and_runs_20m_on_accept(self):
        result = _run_bridge_driver("stress")
        value = json.loads(result.stdout)
        self.assertEqual(value["preserved"], ["4", "3145728", "fast", 0])
        self.assertEqual(len(value["dialogs"]), 2)
        self.assertIn("20 MiB", value["dialogs"][0]["message"])
        self.assertIn("Test", value["dialogs"][0]["message"])
        self.assertEqual(value["calls"], [
            {"fn": "set_schedule", "value": {"minutes": 0}},
            {"fn": "start", "value": {"parallel": 2, "download_bytes": 20971520, "mode": "accurate", "auto_switch": True, "group": "Test"}},
        ])

    def test_all_manual_switch_entrypoints_require_confirmation(self):
        result = _run_bridge_driver("manual-matrix")
        value = json.loads(result.stdout)
        self.assertEqual(len(value["dialogs"]), 4)
        self.assertEqual([c["value"]["name"] for c in value["calls"]], ["node", "other", "other", "other"])
        self.assertTrue(all(c["fn"] == "switch_manual" and c["value"]["group"] == "Test" for c in value["calls"]))

    def test_undo_continue_and_schedule_arm_confirmation_rules(self):
        result = _run_bridge_driver("undo-continue-arm")
        value = json.loads(result.stdout)
        self.assertEqual(value["dialogsBeforeDisarm"], 3)
        self.assertEqual(len(value["dialogs"]), 3)
        self.assertTrue(value["dialogHiddenAfterDisarm"])
        self.assertEqual([c["fn"] for c in value["calls"]], ["undo_switch", "continue_pending", "set_schedule", "set_schedule"])
        self.assertEqual(value["calls"][2]["value"]["minutes"], 15)
        self.assertEqual(value["calls"][3]["value"]["minutes"], 0)

    def test_double_clicking_confirm_accept_submits_only_once(self):
        result = _run_bridge_driver("double-accept")
        value = json.loads(result.stdout)
        self.assertEqual(len(value["dialogs"]), 1)
        self.assertEqual(len(value["calls"]), 1)

    def test_parameter_or_state_changes_invalidate_open_confirmation(self):
        result = _run_bridge_driver("invalidate-matrix")
        value = json.loads(result.stdout)
        self.assertTrue(value["funnelStayedOpenOnTopn"])
        self.assertEqual(value["results"], [True, True, True, True])
        self.assertEqual([c for c in value["calls"] if c["fn"] != "save_preferences"], [])

    def test_tun_notice_renders_strictly_for_boolean_true_without_blocking(self):
        result = _run_bridge_driver("tun-notice")
        value = json.loads(result.stdout)
        self.assertEqual([s["hidden"] for s in value["states"]], [True, True, True, False, True])
        self.assertTrue(all(not s["startDisabled"] for s in value["states"]))

    def test_outcome_unknown_disables_writes_and_forces_pure_speedtest_params(self):
        result = _run_bridge_driver("outcome-unknown")
        value = json.loads(result.stdout)
        for locked_id in ("manual", "switch-best", "undo", "continue", "auto", "group", "refresh-groups"):
            self.assertTrue(value["disabled"][locked_id], locked_id)
        for open_id in ("start", "stress", "funnel", "retest-best"):
            self.assertFalse(value["disabled"][open_id], open_id)
        self.assertTrue(value["menuSwitchDisabled"])
        self.assertFalse(value["autoReset"])
        self.assertEqual(len(value["calls"]), 5)
        for call_entry in value["calls"]:
            self.assertFalse(call_entry["value"]["auto_switch"], call_entry)
            self.assertEqual(call_entry["value"]["group"], "", call_entry)

    def test_stale_background_poll_does_not_overwrite_newer_action_state(self):
        result = _run_bridge_driver("stale-poll")
        value = json.loads(result.stdout)
        self.assertEqual(value["status"], "FRESH_AFTER_ACTION")
        self.assertEqual(len(value["calls"]), 1)

    def test_incompatible_profile_chip_is_disabled_with_label(self):
        result = _run_bridge_driver("incompatible-profile")
        value = json.loads(result.stdout)
        self.assertEqual(value["chips"], [
            {"text": "Fixture", "disabled": False},
            {"text": "Provider（不支持）", "disabled": True},
        ])

    def test_startup_auto_loads_subscriptions_and_suggests_group_and_defaults_auto_checked(self):
        html = (ROOT / "Windows/ui/index.html").read_text(encoding="utf-8")
        self.assertIn('id="auto" checked', html)
        result = _run_bridge_driver("startup-auto-sync")
        value = json.loads(result.stdout)
        self.assertEqual([c["fn"] for c in value["calls"]], ["refresh", "refresh_groups"])
        self.assertEqual(value["group"], "Main")

    def test_freeze_order_and_stage1_score_fallback_ranking(self):
        rows = [
            {"uid": "p1", "profile": "One", "name": "first", "state": "测速中", "eligible": True,
             "score": None, "stage1_score": 60.0, "speed": None, "latency": None, "jitter": None, "successes": None},
            {"uid": "p1", "profile": "One", "name": "second", "state": "完成", "eligible": True,
             "score": 95.0, "stage1_score": None, "speed": 100, "latency": 20, "jitter": 1, "successes": 6},
            {"uid": "p1", "profile": "One", "name": "s1_high", "state": "初筛 88.2", "eligible": True,
             "score": None, "stage1_score": 88.2, "speed": None, "latency": None, "jitter": None, "successes": None},
        ]
        profiles = [{"uid": "p1", "selected": True}]
        frozen_data = {"rows": rows, "profiles": profiles, "options": {"freezeOrder": True}}
        frozen = json.loads(subprocess.run(
            [NODE, "-e", DRIVER, str(ROOT / "Windows/ui/row_model.js")],
            input=json.dumps(frozen_data).encode(), capture_output=True, timeout=5, check=True,
        ).stdout)
        self.assertEqual(frozen, ["first", "second", "s1_high"])

        ranked_data = {"rows": rows, "profiles": profiles, "options": {"freezeOrder": False}}
        ranked = json.loads(subprocess.run(
            [NODE, "-e", DRIVER, str(ROOT / "Windows/ui/row_model.js")],
            input=json.dumps(ranked_data).encode(), capture_output=True, timeout=5, check=True,
        ).stdout)
        self.assertEqual(ranked, ["second", "s1_high", "first"])

        # Pinning selected rows to the top while running keeps bottom-of-list selections immediately visible
        pin_rows = [
            {"uid": "p1", "profile": "One", "name": "unsel_1", "selected": False, "state": "未勾选", "eligible": True, "score": None},
            {"uid": "p1", "profile": "One", "name": "unsel_2", "selected": False, "state": "未勾选", "eligible": True, "score": None},
            {"uid": "p1", "profile": "One", "name": "sel_a", "selected": True, "state": "等待", "eligible": True, "score": None},
            {"uid": "p1", "profile": "One", "name": "sel_b", "selected": True, "state": "等待", "eligible": True, "score": None},
        ]
        pinned_running = json.loads(subprocess.run(
            [NODE, "-e", DRIVER, str(ROOT / "Windows/ui/row_model.js")],
            input=json.dumps({"rows": pin_rows, "profiles": profiles, "options": {"freezeOrder": True, "pinSelectedTop": True}}).encode(),
            capture_output=True, timeout=5, check=True,
        ).stdout)
        self.assertEqual(pinned_running, ["sel_a", "sel_b", "unsel_1", "unsel_2"])
        after_failed = json.loads(subprocess.run(
            [NODE, "-e", DRIVER, str(ROOT / "Windows/ui/row_model.js")],
            input=json.dumps({"rows": pin_rows, "profiles": profiles, "options": {"freezeOrder": False}}).encode(),
            capture_output=True, timeout=5, check=True,
        ).stdout)
        self.assertEqual(after_failed, ["sel_a", "sel_b", "unsel_1", "unsel_2"])

    def test_history_row_model_filtering_and_sorting(self):
        script = """
const model = require(process.argv[1]);
let input = '';
process.stdin.on('data', chunk => input += chunk);
process.stdin.on('end', () => {
  const x = JSON.parse(input);
  process.stdout.write(JSON.stringify(model.historyRows(x.summaries, x.profiles, x.options).map(r => r.name)));
});
"""
        summaries = [
            {"uid": "p1", "profile": "SubA", "name": "alpha", "node_type": "vless", "long_term_score": 82.0,
             "weighted_median_speed_bps": 900, "weighted_median_latency_ms": 55, "availability_rate": 0.9,
             "total_count": 5, "success_count": 5},
            {"uid": "p2", "profile": "SubB", "name": "beta", "node_type": "ss", "long_term_score": 91.0,
             "weighted_median_speed_bps": 1500, "weighted_median_latency_ms": 20, "availability_rate": 1.0,
             "total_count": 4, "success_count": 4},
            {"uid": "p1", "profile": "SubA", "name": "dead", "node_type": "trojan", "long_term_score": 0.0,
             "weighted_median_speed_bps": 0, "weighted_median_latency_ms": 0, "availability_rate": 0.0,
             "total_count": 3, "success_count": 0},
        ]
        profiles = [{"uid": "p1", "selected": True}, {"uid": "p2", "selected": False}]
        sel_only = json.loads(subprocess.run(
            [NODE, "-e", script, str(ROOT / "Windows/ui/row_model.js")],
            input=json.dumps({"summaries": summaries, "profiles": profiles, "options": {"selectedOnly": True}}).encode(),
            capture_output=True, timeout=5, check=True,
        ).stdout)
        self.assertEqual(sel_only, ["alpha", "dead"])

        all_by_lat = json.loads(subprocess.run(
            [NODE, "-e", script, str(ROOT / "Windows/ui/row_model.js")],
            input=json.dumps({"summaries": summaries, "profiles": profiles,
                              "options": {"selectedOnly": False, "sort": "weighted_median_latency_ms", "ascending": True}}).encode(),
            capture_output=True, timeout=5, check=True,
        ).stdout)
        self.assertEqual(all_by_lat, ["beta", "alpha", "dead"])

    def test_live_progress_and_sparkline_rendering(self):
        result = _run_bridge_driver("live-progress")
        value = json.loads(result.stdout)
        self.assertEqual((value["rowsDom"][0][5], value["rowsDom"][0][9]), ("探测延迟…", "探测中"))
        self.assertEqual((value["rowsDom"][1][5], value["rowsDom"][1][9]), ("10.00 MiB/s", "下载 50%"))
        self.assertTrue(value["progressActive"])
        self.assertIn("scaleX(", value["progressTransform"])
        self.assertFalse(value["sparklineHidden"])
        self.assertFalse(value["sparklineHasHiddenAttr"])
        self.assertTrue(value["sparklinePath"].startswith("M0.0 "))
        self.assertEqual(value["bestScore"], "50%")
        self.assertEqual(value["bestSpeed"], "10.00 MiB/s")

    def test_history_view_clear_confirm_and_patrol_toggle(self):
        result = _run_bridge_driver("history-and-patrol")
        value = json.loads(result.stdout)
        self.assertFalse(value["histToolsHidden"])
        self.assertTrue(value["liveToolsHidden"])
        self.assertEqual(value["firstRowTexts"][0:3], ["#1", "扣分", "node"])
        self.assertEqual(value["armedLabel"], "确认清空?")
        self.assertEqual(value["resetLabel"], "清空记录")
        self.assertEqual(value["patrolToggle"], "停止巡检")
        self.assertIn("150 MiB", value["patrolNote"])
        self.assertEqual(value["calls"], [
            {"fn": "get_history", "value": {"window": "7d"}},
            {"fn": "get_history", "value": {"window": "peak"}},
            {"fn": "clear_history"},
            {"fn": "set_patrol", "value": {"enabled": True, "quota_bytes": 157286400}},
        ])

    def test_tray_controls_sync_and_schedule_copy(self):
        html = (ROOT / "Windows/ui/index.html").read_text(encoding="utf-8")
        self.assertIn('id="minimize-to-tray" checked', html)
        self.assertIn('id="hide-tray"', html)
        self.assertIn("支持托盘后台运行，退出应用后停止", html)
        result = _run_bridge_driver("tray-controls")
        value = json.loads(result.stdout)
        self.assertFalse(value["syncedFalse"])
        self.assertEqual(value["idleNote"], "支持托盘后台运行，退出应用后停止")
        self.assertTrue(value["checkedAfter"])
        self.assertEqual(value["calls"], [
            {"fn": "set_minimize_to_tray", "value": {"enabled": True}},
            {"fn": "hide_to_tray"},
        ])

    def test_active_node_highlighting_real_sparkline_and_group_switch_preserves_selection(self):
        result = _run_bridge_driver("active-node-and-group")
        value = json.loads(result.stdout)
        self.assertTrue(value["firstIsCurrent"])
        self.assertEqual(value["heroReadyUsing"], "● 当前使用中")
        self.assertIn("· 使用中", value["heroSubUsing"])
        self.assertTrue(value["sparkReal"])
        self.assertIn("真实下载吞吐采样", value["sparkTip"])
        self.assertEqual(value["activeBefore"], value["activeAfter"])
        self.assertTrue(value["secondIsCurrentAfter"])

    def test_preferences_hydration_safe_persistence_and_lossless_retest_ui(self):
        result = _run_bridge_driver("prefs-and-lossless-retest")
        value = json.loads(result.stdout)
        self.assertEqual(value["hydrated"], {
            "parallel": "5", "size": "5242880", "mode": "accurate",
            "interval": "30", "quota": "157286400", "topn": "12",
        })
        self.assertEqual(value["afterRetest"], {"parallel": "3", "size": "5242880", "mode": "accurate"})
        pref_calls = [c for c in value["calls"] if c["fn"] == "save_preferences"]
        self.assertEqual(pref_calls, [{"fn": "save_preferences", "value": {"parallel": 3}}])
        self.assertFalse(any("auto_switch" in c.get("value", {}) for c in pref_calls))

    def test_dynamic_menu_shortcuts_waiting_copy_bucket_counts_health_click_and_empty_state(self):
        result = _run_bridge_driver("menu-shortcuts-health-export")
        value = json.loads(result.stdout)
        self.assertEqual((value["waitingRowCells"][5], value["waitingRowCells"][9]), ("排队等待", "队列中"))
        self.assertEqual(value["counts"], {"all": "3", "valid": "2", "testing": "1", "failed": "0"})
        self.assertEqual(value["healthText"], "● 探测中…")
        self.assertEqual(value["exportText"], "✓ 已复制")
        self.assertTrue(value["liveLocateHidden"])
        self.assertEqual(value["modeAfterCtrl2"], "history")
        self.assertFalse(value["histLocateHidden"])
        self.assertEqual(value["modeAfterLocate"], "live")
        self.assertEqual(value["zeroCount"], "0 / 0")
        self.assertEqual(value["zeroTraffic"], "预计流量 —")
        self.assertIn("勾选当前订阅", value["emptyActions"])
        self.assertIn("全选全部订阅", value["emptyActions"])
        fns = [c["fn"] for c in value["calls"]]
        self.assertIn("probe_active_node", fns)
        self.assertIn("copy_node_summary", fns)
        self.assertEqual(fns.count("export_tsv"), 2)
        self.assertIn("set_selection", fns)

    def test_runtime_bridge_pill_cross_profile_switch_and_history_tsv_export(self):
        result = _run_bridge_driver("bridge-hot-switch-and-history-export")
        value = json.loads(result.stdout)
        self.assertEqual(value["pillNotConfigured"], "○ 跨订阅热切")
        self.assertIn("--remote-debugging-port=0", value["enableDialogMsg"])
        self.assertEqual(value["pillReady"], "● 热切已连接")
        self.assertFalse(value["menuSwitchDisabledWhenReady"])
        self.assertIn("SubTwo", value["crossConfirmMsg"])
        self.assertIn("cross-best", value["crossConfirmMsg"])
        cfg_calls = [c for c in value["calls"] if c["fn"] == "configure_runtime_bridge"]
        self.assertEqual(cfg_calls, [{"fn": "configure_runtime_bridge", "value": {"action": "enable"}}])
        sw_calls = [c for c in value["calls"] if c["fn"] == "switch_manual"]
        self.assertEqual(sw_calls, [{"fn": "switch_manual", "value": {"uid": "p2", "name": "cross-best", "group": "Test"}}])
        exp_calls = [c for c in value["calls"] if c["fn"] == "export_tsv"]
        self.assertEqual(len(exp_calls), 1)
        self.assertEqual(exp_calls[0]["value"]["view"], "history")


    def test_patrol_info_popover_and_dynamic_tooltip(self):
        html = (ROOT / "Windows/ui/index.html").read_text(encoding="utf-8")
        self.assertIn('id="patrol-info"', html)
        self.assertIn('id="patrol-auto"', html)
        self.assertIn('id="patrol-popover"', html)
        result = _run_bridge_driver("patrol-info-popover")
        value = json.loads(result.stdout)
        self.assertTrue(value["hiddenBefore"])
        self.assertFalse(value["hiddenOpen"])
        self.assertEqual(value["expandedOpen"], "true")
        self.assertEqual(value["bulletCount"], 4)
        self.assertIn("每 60 分钟最多 5 节点", value["sub80"])
        self.assertIn("晚高峰预留 20 MiB", value["sub80"])
        self.assertIn("2~24 小时", value["tip80"])
        self.assertIn("每 30 分钟最多 6 节点", value["sub150"])
        self.assertIn("晚高峰预留 37 MiB", value["sub150"])
        self.assertIn("30 分钟", value["tip150"])
        self.assertTrue(value["hiddenAfterEsc"])
        self.assertEqual(value["expandedAfterEsc"], "false")
        self.assertEqual(value["activeId"], "patrol-info")
        self.assertTrue(value["prevented"])

    def test_history_multi_select_batch_menu_shortcuts_export_and_stress(self):
        html = (ROOT / "Windows/ui/index.html").read_text(encoding="utf-8")
        self.assertIn('id="history-select-all"', html)
        self.assertIn('id="history-clear-sel"', html)
        result = _run_bridge_driver("history-multi-select")
        value = json.loads(result.stdout)
        self.assertEqual(value["countAfterAll"], "2 候选 · 已选 2")
        self.assertEqual(value["menuLabels"], {
            "retest": "批量 20MiB 加压复测已选 (2 个)",
            "locate": "将已选 2 个同步到实时队列",
            "copy": "复制已选节点名称 (2 个)",
            "summary": "复制已选测速摘要 (2 个)",
        })
        self.assertIn("2 个长效优选节点", value["stressDialogMsg"])
        self.assertIn("40.0 MiB", value["stressDialogMsg"])
        self.assertEqual(value["modeAfterStress"], "live")
        self.assertEqual(value["countAfterClear"], "2 候选")
        self.assertEqual(value["countAfterSpace"], "2 候选 · 已选 1")
        expected_nodes = [{"uid": "p", "name": "node"}, {"uid": "p", "name": "other"}]
        copy_name_calls = [c for c in value["calls"] if c["fn"] == "copy_node_name"]
        self.assertEqual(len(copy_name_calls), 2)
        self.assertEqual(copy_name_calls[0]["value"], {"nodes": expected_nodes})
        self.assertEqual(copy_name_calls[1]["value"], {"nodes": expected_nodes})
        copy_sum_calls = [c for c in value["calls"] if c["fn"] == "copy_node_summary"]
        self.assertEqual(copy_sum_calls, [{"fn": "copy_node_summary", "value": {"nodes": expected_nodes, "view": "history", "window": "7d"}}])
        exp_calls = [c for c in value["calls"] if c["fn"] == "export_tsv"]
        self.assertEqual(exp_calls[0]["value"]["identities"], expected_nodes)
        sel_calls = [c for c in value["calls"] if c["fn"] == "set_selection"]
        self.assertEqual(sel_calls[0]["value"]["nodes"], expected_nodes)
        start_calls = [c for c in value["calls"] if c["fn"] == "start"]
        self.assertEqual(start_calls[0]["value"]["download_bytes"], 20971520)
        self.assertEqual(start_calls[0]["value"]["mode"], "accurate")

    def test_missing_group_guard_and_sticky_error_survive_refresh_and_poll(self):
        result = _run_bridge_driver("sticky-error-and-group-guard")
        value = json.loads(result.stdout)
        self.assertIn("请先在上方选择策略组", value["statusAfterStart"])
        self.assertTrue(value["errorAfterStart"])
        self.assertTrue(value["groupFocused"])
        self.assertTrue(value["groupAttention"])
        self.assertTrue(value["stressDialogHidden"])
        self.assertEqual(value["paramsPreserved"], ["4", "3145728", "fast"])
        self.assertEqual(value["statusAfterPoll"], value["statusAfterStart"])
        self.assertTrue(value["errorAfterPoll"])
        self.assertFalse(value["attentionAfterPick"])
        self.assertEqual(value["statusAfterBackendErr"], "后端拒绝示例")
        self.assertTrue(value["errorAfterBackendErr"])
        self.assertEqual(value["statusAfterBackendErrPoll"], "后端拒绝示例")
        self.assertEqual(value["statusAfterNewBackend"], "测速已开始")
        self.assertFalse(value["errorAfterNewBackend"])
        self.assertEqual(len(value["calls"]), 1)

    def test_graphite_theme_ten_column_layout_and_protocol_loss_sort(self):
        html = (ROOT / "Windows/ui/index.html").read_text(encoding="utf-8")
        css = (ROOT / "Windows/ui/styles.css").read_text(encoding="utf-8")
        self.assertIn("Mihomo · Graphite", html)
        self.assertNotIn("Clear Prism Glass", html)
        self.assertNotIn("id=\"dock-start\"", html)
        self.assertNotIn("id=\"dock-stop\"", html)
        self.assertIn("prefers-color-scheme:dark", css)
        for col_label in ("测速", "#", "订阅", "节点名称", "协议", "验证吞吐", "延迟", "丢包率", "抖动", "综合评分"):
            self.assertIn(col_label, html)
        rows = [
            {"uid": "p1", "profile": "SubA", "name": "n-vless", "node_type": "vless", "state": "完成",
             "eligible": True, "score": 80, "speed": 10, "latency": 40, "jitter": 2, "successes": 5, "selected": True},
            {"uid": "p1", "profile": "SubA", "name": "n-hy2", "node_type": "hysteria2", "state": "完成",
             "eligible": True, "score": 90, "speed": 15, "latency": 30, "jitter": 1, "successes": 6, "selected": True},
            {"uid": "p1", "profile": "SubA", "name": "n-ss", "node_type": "ss", "state": "待测速",
             "eligible": True, "score": None, "speed": None, "latency": None, "jitter": None, "successes": None, "selected": True},
        ]
        profiles = [{"uid": "p1", "selected": True}]
        by_proto = json.loads(subprocess.run(
            [NODE, "-e", DRIVER, str(ROOT / "Windows/ui/row_model.js")],
            input=json.dumps({"rows": rows, "profiles": profiles, "options": {"sort": "node_type", "ascending": True}}).encode(),
            capture_output=True, timeout=5, check=True,
        ).stdout)
        self.assertEqual(by_proto, ["n-hy2", "n-ss", "n-vless"])
        by_loss = json.loads(subprocess.run(
            [NODE, "-e", DRIVER, str(ROOT / "Windows/ui/row_model.js")],
            input=json.dumps({"rows": rows, "profiles": profiles, "options": {"sort": "loss", "ascending": True}}).encode(),
            capture_output=True, timeout=5, check=True,
        ).stdout)
        self.assertEqual(by_loss, ["n-hy2", "n-vless", "n-ss"])
        search_proto = json.loads(subprocess.run(
            [NODE, "-e", DRIVER, str(ROOT / "Windows/ui/row_model.js")],
            input=json.dumps({"rows": rows, "profiles": profiles, "options": {"query": "hysteria2"}}).encode(),
            capture_output=True, timeout=5, check=True,
        ).stdout)
        self.assertEqual(search_proto, ["n-hy2"])

    def test_multi_profile_single_node_toggle_pure_retest_and_history_default(self):
        result = _run_bridge_driver("multi-profile-node-toggle-and-history-default")
        value = json.loads(result.stdout)
        self.assertFalse(value["defaultSelectedOnly"])
        sel_calls = [c["value"] for c in value["calls"] if c["fn"] == "set_selection"]
        self.assertEqual(sel_calls[0], {"profiles": ["p"], "nodes": [{"uid": "p", "name": "other"}]})
        self.assertEqual(sel_calls[1], {"profiles": ["p"], "nodes": []})
        rt_calls = [c["value"] for c in value["calls"] if c["fn"] == "retest_node"]
        self.assertEqual(rt_calls, [{"uid": "p", "name": "node", "auto_switch": False, "group": ""}])

    def test_region_filter_probe_ranking_and_autopilot_log_markup(self):
        html = (ROOT / "Windows/ui/index.html").read_text(encoding="utf-8")
        css = (ROOT / "Windows/ui/styles.css").read_text(encoding="utf-8")
        self.assertIn('id="region-strip"', html)
        self.assertIn('id="region-hint"', html)
        self.assertIn('id="select-filtered-btn"', html)
        self.assertIn('id="best-speed-label"', html)
        self.assertIn('class="tool-sep"', html)
        self.assertIn('id="uncheck-dead-btn"', html)
        self.assertIn('id="probe-btn"', html)
        self.assertIn('id="funnel-stepper"', html)
        self.assertIn('id="patrol-pop-log"', html)
        self.assertIn(".region-chip.active", css)
        self.assertIn(".score-alive", css)
        self.assertIn("--ease-out", css)
        self.assertIn("scale(0.97)", css)
        self.assertIn(".is-probe-good", css)
        # Verify balanced CSS braces and no stray closing brace or orphaned declarations
        import re
        stripped_css = re.sub(r"/\*.*?\*/", "", css, flags=re.S)
        depth = 0
        for ch in stripped_css:
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                self.assertGreaterEqual(depth, 0, "unexpected stray '}' in Windows/ui/styles.css")
        self.assertEqual(depth, 0, "unclosed '{' in Windows/ui/styles.css")
        self.assertIn('id="menu-filter-region"', html)
        self.assertIn('id="shortcuts-popover"', html)
        app_js = (ROOT / "Windows/ui/app.js").read_text(encoding="utf-8")
        self.assertIn("function compactProfileLabel(", app_js)
        self.assertIn("function displayNodeName(", app_js)
        self.assertIn("function liveHeroActionTarget(", app_js)
        self.assertIn("function soloOrRestoreProfile(", app_js)
        self.assertIn("function jumpToActiveNode(", app_js)
        self.assertIn("key({uid: curProf.uid, name: g.now})", app_js)
        self.assertIn("historySortColumn = null", app_js)
        self.assertIn("selectedProfileUids.has(r.uid)", app_js)
        self.assertIn('"0流量探活延迟"', app_js)
        rows = [
            {"uid": "p1", "profile": "SubA", "name": "SG-Dead", "region": "SG", "state": "不可用",
             "eligible": True, "score": None, "speed": None, "latency": None, "jitter": None, "successes": None,
             "probe_alive": False, "probe_latency": 0, "selected": True},
            {"uid": "p1", "profile": "SubA", "name": "US-Slow", "region": "US", "state": "存活",
             "eligible": True, "score": None, "speed": None, "latency": None, "jitter": None, "successes": None,
             "probe_alive": True, "probe_latency": 180.0, "selected": True},
            {"uid": "p1", "profile": "SubA", "name": "HK-Fast", "region": "HK", "state": "存活",
             "eligible": True, "score": None, "speed": None, "latency": None, "jitter": None, "successes": None,
             "probe_alive": True, "probe_latency": 28.0, "selected": True},
        ]
        profiles = [{"uid": "p1", "selected": True}]
        ranked = json.loads(subprocess.run(
            [NODE, "-e", DRIVER, str(ROOT / "Windows/ui/row_model.js")],
            input=json.dumps({"rows": rows, "profiles": profiles, "options": {}}).encode(),
            capture_output=True, timeout=5, check=True,
        ).stdout)
        self.assertEqual(ranked, ["HK-Fast", "US-Slow", "SG-Dead"])
        only_hk = json.loads(subprocess.run(
            [NODE, "-e", DRIVER, str(ROOT / "Windows/ui/row_model.js")],
            input=json.dumps({"rows": rows, "profiles": profiles, "options": {"region": "HK"}}).encode(),
            capture_output=True, timeout=5, check=True,
        ).stdout)
        self.assertEqual(only_hk, ["HK-Fast"])
        only_valid = json.loads(subprocess.run(
            [NODE, "-e", DRIVER, str(ROOT / "Windows/ui/row_model.js")],
            input=json.dumps({"rows": rows, "profiles": profiles, "options": {"status": "valid"}}).encode(),
            capture_output=True, timeout=5, check=True,
        ).stdout)
        self.assertEqual(only_valid, ["HK-Fast", "US-Slow"])


if __name__ == "__main__":
    unittest.main()
