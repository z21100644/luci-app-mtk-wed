// SPDX-License-Identifier: Apache-2.0

import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';

const pkg = new URL('../luci-app-mtk-wed/', import.meta.url);
const view = new URL('htdocs/luci-static/resources/view/mtk_wed/', pkg);
const styles = readFileSync(new URL('mtk-wed.css', view), 'utf8') +
	readFileSync(new URL('netmode.css', view), 'utf8') + '\n' + [
		'html { background: #eef1f6; color: #20263a; color-scheme: light; }',
		'html[data-mtkw-dark="1"] { background: #101217; color: #ecedf4; color-scheme: dark; }',
		'body { margin: 0; font: 14px/1.5 system-ui, sans-serif; }',
		'.preview-frame { margin: auto; max-width: 1200px; padding: 18px 14px; }',
		'.preview-toolbar { display: flex; justify-content: space-between; align-items: center; flex-wrap: wrap; gap: 10px; margin-bottom: 14px; }',
		'.preview-toolbar button, .preview-soc button { font: inherit; color: inherit; cursor: pointer; background: transparent; padding: 5px 10px; border: 1px solid currentColor; border-radius: 8px; }',
		'.preview-soc { width: min(440px, calc(100% - 36px)); box-sizing: border-box; color: inherit; border: 1px solid currentColor; border-radius: 14px; padding: 22px; }',
		'.preview-soc::backdrop { background: rgba(0,0,0,.65); }',
		'.preview-soc ul { padding-left: 20px; }'
	].join('\n');

const translations = {};
const po = readFileSync(new URL('po/zh_Hant/mtk_wed.po', pkg), 'utf8');
for (const entry of po.matchAll(/^msgid (".+")\nmsgstr (".+")$/gm))
	translations[JSON.parse(entry[1])] = JSON.parse(entry[2]);

const viewSource = readFileSync(new URL('netmode.js', view), 'utf8')
	.replace(/^'require [^']+';\s*$/gm, '');

function setup() {
	const state = {
		revision: '1', mode: 'pppoe', model: 'LTC VELO 7 MAX · MT7988', hostname: 'OpenWrt',
		ip: '192.168.1.1', wanIp: '203.0.113.12', wanIp6: '2001:db8::12', up: true,
		configIp: '192.168.1.1', configMask: '255.255.255.0', hasCredentials: true,
		configurable: true, canAp: true, canWrite: true
	};
	let transaction;

	function translated(value) {
		return translations[value] || value;
	}

	function element(tag, props, children) {
		const node = document.createElement(tag);
		for (const [key, value] of Object.entries(props || {})) {
			if (typeof value === 'function')
				node.addEventListener(key, value);
			else
				node.setAttribute(key, String(value));
		}
		for (const value of [children].flat(Infinity)) {
			if (value != null)
				node.append(value instanceof Node ? value : document.createTextNode(String(value)));
		}
		return node;
	}

	function getState() {
		if (transaction && Date.now() >= transaction.deadline) {
			Object.assign(state, transaction.before, { phase: 'rolled_back' });
			transaction = null;
		}
		return {
			...state,
			seconds: transaction ? Math.max(0, Math.floor((transaction.deadline - Date.now()) / 1000)) : 0,
			targetIp: transaction ? transaction.targetIp : null
		};
	}

	function apply(revision, mode, ip, mask, username, password, code) {
		if (transaction)
			return { error: 'busy' };
		if (revision !== state.revision)
			return { error: 'stale' };
		if (mode === state.mode && ip === state.configIp && mask === state.configMask && !username && !password)
			return { result: 'unchanged' };
		transaction = { before: { ...state }, code, targetIp: ip, deadline: Date.now() + 120000 };
		const ap = mode === 'ap';
		const returnIp = ap ? state.configIp : '';
		const returnMask = ap ? state.configMask : '';
		Object.assign(state, {
			mode, phase: 'pending', returnIp, returnMask,
			ip: ip || '192.168.0.20', configIp: ip, configMask: ip ? mask : '',
			wanIp: ap ? '' : mode === 'pppoe' ? '203.0.113.12' : '192.0.2.20',
			wanIp6: ap ? '' : '2001:db8::12', revision: String(Number(state.revision) + 1)
		});
		return { result: 'pending', seconds: 120 };
	}

	function resolveTransaction(code, keep) {
		getState();
		if (!transaction)
			return { error: 'expired' };
		if (code !== transaction.code)
			return { error: 'code' };
		if (keep)
			state.phase = 'confirmed';
		else
			Object.assign(state, transaction.before, { phase: 'rolled_back' });
		transaction = null;
		return { result: state.phase };
	}

	const implementations = {
		getState, apply,
		confirm: code => resolveTransaction(code, true),
		rollback: code => resolveTransaction(code, false)
	};
	const view = { extend: x => x };
	const rpc = { declare: ({ method }) => async (...args) => implementations[method](...args) };
	const L = { resource: () => '', url: () => '#mediatek-soc' };
	const aui = { ensureCss() {} };
	const chooseTheme = dark => {
		document.documentElement.setAttribute('data-mtkw-dark', dark ? '1' : '0');
		document.querySelector('#preview-light').setAttribute('aria-pressed', String(!dark));
		document.querySelector('#preview-dark').setAttribute('aria-pressed', String(dark));
	};
	document.querySelector('#preview-light').addEventListener('click', () => chooseTheme(false));
	document.querySelector('#preview-dark').addEventListener('click', () => chooseTheme(true));
	const soc = document.querySelector('#preview-soc');
	document.querySelector('#close-soc').addEventListener('click', () => soc.close());
	document.addEventListener('click', event => {
		if (event.target.closest('a[href="#mediatek-soc"]')) {
			event.preventDefault();
			soc.showModal();
		}
	});
	chooseTheme(true);
	return { view, rpc, L, E: element, aui, _: translated };
}

const script = [
	'const translations = ' + JSON.stringify(translations).replaceAll('<', '\\u003c') + ';',
	'const {view, rpc, L, E, aui, _} = (' + setup.toString() + ')();',
	'const screen = (function() {\n' + viewSource + '\n})();',
	'screen.load().then(data => document.querySelector("#network-mode").append(screen.render(data)));'
].join('\n');

const sha = value => "'sha256-" + createHash('sha256').update(value).digest('base64') + "'";
const csp = "default-src 'none'; base-uri 'none'; form-action 'none'; script-src " + sha(script) +
	'; style-src ' + sha(styles) + "; style-src-attr 'none'";
const html = [
	'<!doctype html>',
	'<html lang="zh-Hant" data-mtkw-dark="1">',
	'<head><meta charset="utf-8">',
	'<meta name="viewport" content="width=device-width,initial-scale=1">',
	'<meta http-equiv="Content-Security-Policy" content="' + csp + '">',
	'<title>MTK WED × Netmode 互動預覽</title>',
	'<style id="mtkw-netmode-css">' + styles + '</style></head>',
	'<body><main class="preview-frame"><div class="preview-toolbar">',
	'<span>離線預覽 · 模擬設定，請使用測試帳密</span>',
	'<div><button id="preview-light" type="button">淺色</button> <button id="preview-dark" type="button">深色</button></div>',
	'</div><div id="network-mode"></div></main>',
	'<dialog id="preview-soc" class="preview-soc" aria-labelledby="soc-title"><h2 id="soc-title">MediaTek SoC 概覽</h2>',
	'<p>LTC VELO 7 MAX · MT7988</p><ul><li>PPE 封包處理</li><li>WED 無線卸載</li><li>MLO 無線多鏈路</li></ul>',
	'<p>LuCI 套件中的入口會開啟既有硬體概覽。</p><button id="close-soc" type="button">返回網路模式</button></dialog>',
	'<script>' + script + '</script></body></html>\n'
].join('\n');

if (!process.argv[2])
	throw new Error('Pass an output HTML path.');
writeFileSync(resolve(process.argv[2]), html);
