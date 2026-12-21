#!/usr/bin/env node
/* 分流规则页签交互测试（jsdom）：
 * 用 tools/build_splitrules_harness.py 生成的真实面板页跑同一套 JS，
 * 覆盖：加载渲染、单条启停、↑↓ 排序、拖动排序、自定义新增/编辑/删除、
 *      添加预设、切换页签不丢未保存改动、保存后 POST 载荷。
 */
'use strict';
const fs = require('fs');
const path = require('path');
const { JSDOM, VirtualConsole } = require('jsdom');

const file = path.join(__dirname, '..', 'out', 'splitrules-harness.html');
const html = fs.readFileSync(file, 'utf8');

const errors = [];
const vc = new VirtualConsole();
vc.on('jsdomError', (e) => errors.push('jsdomError: ' + (e && e.stack || e)));
vc.on('error', (...args) => errors.push('console.error: ' + args.join(' ')));

const dom = new JSDOM(html, {
  runScripts: 'dangerously',
  resources: 'usable',
  pretendToBeVisual: true,
  url: 'http://localhost/',
  virtualConsole: vc,
});
const win = dom.window;
const doc = win.document;

let failed = 0;
function ok(cond, msg) {
  if (cond) {
    console.log('  PASS ' + msg);
  } else {
    failed++;
    console.log('  FAIL ' + msg);
  }
}
function wait(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}
const $ = (sel, root) => (root || doc).querySelector(sel);
const $$ = (sel, root) => Array.from((root || doc).querySelectorAll(sel));
const rows = () => $$('#ssr-split-list .ssr-split-row');
const rowNames = () => rows().map((r) => ($('.ssr-split-name-text', r) || {}).textContent);
const rowByName = (name) => rows().find((r) => ($('.ssr-split-name-text', r) || {}).textContent === name);
const fire = (el, type) => el.dispatchEvent(new win.Event(type, { bubbles: true }));
const fireMouse = (el, type, clientY) => el.dispatchEvent(new win.MouseEvent(type, { bubbles: true, cancelable: true, clientY: clientY || 0 }));

(async () => {
  await wait(120);

  console.log('[1] 初始加载');
  ok(errors.length === 0, '无脚本报错' + (errors.length ? ': ' + errors[0] : ''));
  ok(rows().length === 5, '渲染 5 条规则');
  ok(JSON.stringify(rowNames()) === JSON.stringify(['YouTube', 'Telegram', 'AI 服务（非中国大陆）', 'PikPak', 'Cloudflare']), '顺序与后端一致: ' + rowNames().join(','));
  ok(rows()[2].classList.contains('is-disabled'), '已停用规则带 is-disabled');
  ok(rows()[2].querySelector('.ssr-split-enable').checked === false, '已停用规则复选框未勾选');
  ok(rows()[3].querySelector('.ssr-split-desc').textContent === 'DOMAIN-SUFFIX,mypikpak.com (+2)', '自定义多值预览: ' + rows()[3].querySelector('.ssr-split-desc').textContent);
  ok($('#ssr-clash-split-rules-save').style.display === '', '标题栏显示保存按钮');
  ok($('#ssr-clash-domain-rules-save').style.display === 'none', '自定义规则页签的保存按钮隐藏');
  ok($('#ssr-split-add-service').options.length === 4 && $('#ssr-split-add-service').value === 'tiktok', '添加预设下拉只剩未添加的 4 个预设');
  ok($('#ssr-clash-modal-status').textContent.indexOf('就绪') >= 0, '状态栏就绪: ' + $('#ssr-clash-modal-status').textContent);
  ok($('#ssr-clash-pane-splitrules').textContent.indexOf('undefined') < 0, '分流规则页签无 undefined 文本');

  console.log('[2] 单条启停 / ↓ 排序 / 拖动排序');
  const tg = rowByName('Telegram');
  const tgBox = tg.querySelector('.ssr-split-enable');
  tgBox.checked = false;
  fire(tgBox, 'change');
  ok(rowByName('Telegram').classList.contains('is-disabled'), '取消勾选后 Telegram 变灰');
  ok($('#ssr-split-hint').textContent.indexOf('未保存') >= 0, '出现未保存提示');

  rowByName('YouTube').querySelectorAll('.ssr-split-icon-btn')[1].click();
  ok(rowNames()[0] === 'Telegram' && rowNames()[1] === 'YouTube', '↓ 按钮把 YouTube 下移一位: ' + rowNames().join(','));

  // 拖动 Cloudflare（最后一行）到第一行：先给行一个可测的矩形
  rows().forEach((r) => { r.getBoundingClientRect = () => ({ top: 0, height: 40, left: 0, right: 100, width: 100, bottom: 40 }); });
  const srcRow = rows()[rows().length - 1];
  const handle = srcRow.querySelector('.ssr-split-drag');
  const dt = { effectAllowed: '', dropEffect: '', setData: function () {} };
  const startEv = new win.Event('dragstart', { bubbles: true });
  Object.defineProperty(startEv, 'dataTransfer', { value: dt });
  handle.dispatchEvent(startEv);
  const dstRow = rows()[0];
  fireMouse(dstRow, 'dragover', 5);
  ok(dstRow.classList.contains('is-drop-before'), 'dragover 标出插入位置');
  const dropEv = new win.MouseEvent('drop', { bubbles: true, cancelable: true, clientY: 5 });
  Object.defineProperty(dropEv, 'dataTransfer', { value: dt });
  dstRow.dispatchEvent(dropEv);
  ok(rowNames()[0] === 'Cloudflare', '拖动 Cloudflare 到第一行: ' + rowNames().join(','));
  ok(rowNames()[1] === 'Telegram' && rowNames()[2] === 'YouTube', '其余顺序保持不变');

  console.log('[3] 添加 / 编辑 / 删除自定义规则');
  $('#ssr-split-add-custom').click();
  ok($('#ssr-split-editor').style.display === '', '编辑器展开');
  ok($('#ssr-split-editor-title').textContent.indexOf('添加') >= 0, '编辑器标题为添加');
  $('#ssr-split-edit-apply').click();
  ok($('#ssr-split-edit-hint').textContent.indexOf('至少填写') >= 0, '空匹配内容被拦截');
  $('#ssr-split-edit-name').value = 'MyService';
  $('#ssr-split-edit-type').value = 'DOMAIN-KEYWORD';
  fire($('#ssr-split-edit-type'), 'change');
  ok($('#ssr-split-edit-values').getAttribute('placeholder') === 'pikpak', '切换类型更新 placeholder');
  $('#ssr-split-edit-values').value = 'foo\nbar\n';
  $('#ssr-split-edit-policy').value = 'HK';
  $('#ssr-split-edit-apply').click();
  ok(rows().length === 6 && rowNames()[5] === 'MyService', '新增自定义规则到最后');
  ok(rows()[5].querySelector('.ssr-split-desc').textContent === 'DOMAIN-KEYWORD,foo (+1)', '新增自定义规则预览正确');
  ok(rows()[5].getAttribute('data-source') === 'custom', '带自定义标记');
  ok($('#ssr-split-editor').style.display === 'none', '应用后编辑器收起');

  // 编辑最后一条
  rows()[5].querySelectorAll('.ssr-split-icon-btn')[2].click();
  ok($('#ssr-split-editor').style.display === '' && $('#ssr-split-edit-name').value === 'MyService', '编辑回填名称');
  ok($('#ssr-split-edit-type').value === 'DOMAIN-KEYWORD' && $('#ssr-split-edit-values').value === 'foo\nbar', '编辑回填类型和内容');
  $('#ssr-split-edit-name').value = 'MyService2';
  $('#ssr-split-edit-type').value = 'IP-CIDR';
  $('#ssr-split-edit-values').value = '1.2.3.0/24\n2001:db8::/32';
  $('#ssr-split-edit-policy').value = 'HK';
  $('#ssr-split-edit-apply').click();
  ok(rowNames()[5] === 'MyService2', '编辑后名称更新');
  const desc = rows()[5].querySelector('.ssr-split-desc');
  ok(desc.textContent === 'IP-CIDR,1.2.3.0/24,no-resolve (+1)', 'IP 规则预览带 no-resolve: ' + desc.textContent);
  ok(desc.getAttribute('title').indexOf('IP-CIDR6,2001:db8::/32,HK,no-resolve') >= 0, 'IPv6 自动标为 IP-CIDR6');

  console.log('[4] 出口策略 / 添加预设 / 删除规则');
  const cfSel = rowByName('Cloudflare').querySelector('.ssr-split-policy');
  cfSel.value = 'HK';
  fire(cfSel, 'change');
  ok(rowByName('Cloudflare').querySelector('.ssr-split-desc').getAttribute('title').indexOf('GEOSITE,cloudflare,HK') >= 0, '改策略后规则预览同步');

  const addSel = $('#ssr-split-add-service');
  addSel.value = 'github';
  $('#ssr-split-add-preset').click();
  ok(rows().length === 7 && rowNames()[6] === 'GitHub', '添加 GitHub 预设');
  ok(rows()[6].querySelector('.ssr-split-desc').textContent === 'GEOSITE,github', '预设规则生成 GEOSITE 标签');
  ok(Array.from(addSel.options).every((o) => o.value !== 'github'), '已添加的预设从下拉移除');

  const ai = rowByName('AI 服务（非中国大陆）');
  ok(ai.querySelectorAll('.ssr-split-icon-btn').length === 3, '预设行只有 ↑ ↓ 删除，没有编辑按钮');
  ai.querySelectorAll('.ssr-split-icon-btn')[2].click();
  ok(rows().length === 6 && rowNames().indexOf('AI 服务（非中国大陆）') < 0, '删除 AI 服务规则');

  console.log('[5] 保存并校验 POST 载荷');
  $('#ssr-clash-split-rules-save').click();
  await wait(30);
  ok(win.__saveCount === 1, '保存请求发出一次');
  const payload = win.__lastSavePayload || [];
  ok(JSON.stringify(payload.map((r) => r.name)) === JSON.stringify(['Cloudflare', 'Telegram', 'YouTube', 'PikPak', 'MyService2', 'GitHub']), '载荷顺序正确: ' + payload.map((r) => r.name).join(','));
  ok(payload[0].source === 'preset' && payload[0].service === 'cloudflare' && payload[0].policy === 'HK' && payload[0].enabled === true, 'Cloudflare 预设载荷正确');
  ok(payload[1].source === 'preset' && payload[1].enabled === false, 'Telegram 停用状态写入载荷');
  ok(payload[4].source === 'custom' && payload[4].match === 'IP-CIDR' && payload[4].values.join('|') === '1.2.3.0/24|2001:db8::/32' && payload[4].policy === 'HK', '自定义规则载荷正确');
  ok($('#ssr-clash-modal-status').textContent.indexOf('分流规则已保存') >= 0, '保存后状态栏提示: ' + $('#ssr-clash-modal-status').textContent);
  ok($('#ssr-clash-modal-status').textContent.indexOf('生效=8') >= 0, '回报 生效=8（1+0+1+3+2+1）');
  ok($('#ssr-split-hint').textContent === '', '保存后清空未保存提示');
  ok(rows().length === 6 && rowNames()[1] === 'Telegram' && rows()[1].classList.contains('is-disabled'), '保存后用后端返回重建列表');

  console.log('[6] 切换页签保留未保存改动');
  const yt = rowByName('YouTube');
  yt.querySelector('.ssr-split-enable').checked = false;
  fire(yt.querySelector('.ssr-split-enable'), 'change');
  $('.scui-nav-item[data-mode="domainrules"]').click();
  await wait(30);
  $('.scui-nav-item[data-mode="splitrules"]').click();
  await wait(30);
  ok(rowByName('YouTube') && rowByName('YouTube').classList.contains('is-disabled'), '切走再切回仍保留未保存的停用改动');
  ok($('#ssr-split-hint').textContent.indexOf('未保存') >= 0, '未保存提示仍在');
  ok($('#ssr-clash-domain-rules-input').value.indexOf('manual.example') >= 0, '手写规则文本框仍正常填充');

  ok(errors.length === 0, '全程无脚本报错' + (errors.length ? ': ' + errors.join(' | ') : ''));

  console.log(failed ? ('\n' + failed + ' 项失败') : '\n全部通过');
  dom.window.close();
  process.exit(failed ? 1 : 0);
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
