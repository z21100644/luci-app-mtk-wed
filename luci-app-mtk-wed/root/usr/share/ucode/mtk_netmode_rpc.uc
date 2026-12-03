// SPDX-License-Identifier: Apache-2.0
'use strict';

import { access, open, popen, readfile, realpath, rename, stat, stdin, unlink } from 'fs';
import { connect, error as ubusError } from 'ubus';
import { cursor } from 'uci';
import { discover, checkedInput, makeEdits } from '/usr/share/ucode/mtk_netmode.uc';

const configDir = '/etc/config';
const stateDir = '/var/run/mtk-wed';
const journal = stateDir + '/netmode.json';
const guard = stateDir + '/netmode.until';
const checksumFile = stateDir + '/netmode.sha256';
const timeout = 120;
const objectName = 'luci.mtk_netmode';
const packages = [ 'network', 'dhcp', 'firewall', 'wireless', 'mwan3', 'pbr' ];
const required = [ 'network', 'dhcp', 'firewall' ];
let ubus;

function request(object, method, args) {
	let data = ubus.call(object, method, args ?? {});
	return { data, error: ubusError(true) };
}

function rpc(object, method, args) {
	return request(object, method, args).data;
}

function uci(sid, method, opts) {
	return request('uci', method, { ...(opts ?? {}), ubus_rpc_session: sid });
}

function uptime() {
	let clocks = readfile('/proc/uptime');
	return clocks ? int(split(clocks, ' ')[0]) : null;
}

function token(value) {
	return type(value) == 'string' && match(value, /^[a-f0-9]{32}$/) &&
		value != '00000000000000000000000000000000';
}

function checksum() {
	let process = popen('sha256sum ' + checksumFile + ' 2>/dev/null', 'r');
	let line = process?.read('line');
	let status = process?.close();
	unlink(checksumFile);
	return status == 0 && line ? match(line, /^([a-f0-9]{64}) /)?.[1] : null;
}

function revision() {
	let paths = [];
	for (let name in packages) {
		let path = configDir + '/' + name;
		if (access(path))
			push(paths, path);
		else if (index(required, name) >= 0)
			return null;
	}
	// All paths are constructed from the fixed package list. The file contains
	// checksums, and only exists while settings.lock is held.
	if (system('sha256sum ' + join(' ', paths) + ' > ' + checksumFile + ' 2>/dev/null') != 0) {
		unlink(checksumFile);
		return null;
	}
	return checksum();
}

function committed() {
	return cursor(configDir, '/dev/null', '');
}

function configOverride() {
	for (let name in packages) {
		if (access('/var/run/uci/' + name) || (stat('/tmp/.uci/' + name)?.size ?? 0) > 0)
			return true;
	}
	return false;
}

function readNetwork() {
	let cfg = committed();
	let network = cfg?.get_all('network');
	let dhcp = cfg?.get_all('dhcp');
	let firewall = cfg?.get_all('firewall');
	let dump = rpc('network.interface', 'dump');
	if (!network || !dhcp || !firewall || type(dump?.interface) != 'array')
		return null;

	let runtime = {};
	for (let iface in dump.interface)
		runtime[iface.interface] = iface;
	let top = discover({ network, dhcp, firewall,
		policy: access(configDir + '/mwan3') || access(configDir + '/pbr') }, {
		physical: name => {
			let path = '/sys/class/net/' + name;
			let resolved = realpath(path);
			return resolved && index(resolved, '/sys/devices/virtual/') < 0 &&
				trim(readfile(path + '/type') ?? '') == '1';
		}
	});
	return { runtime, top };
}

function stateFile(path, value) {
	let tmp = path + '.new';
	let file = open(tmp, 'w');
	let written = file?.write(value);
	let closed = file?.close();
	if (written == length(value) && closed && rename(tmp, path))
		return true;
	unlink(tmp);
	return false;
}

function proofOf(code) {
	return stateFile(checksumFile, code) ? checksum() : null;
}

function save(pending) {
	return stateFile(journal, sprintf('%J', pending));
}

function writeGuard(deadline) {
	return stateFile(guard, sprintf('%d\n', deadline));
}

function readJournal() {
	let raw = readfile(journal, 8192);
	return raw ? json(raw) : null;
}

function cleanup(sid) {
	if (token(sid))
		request('session', 'destroy', { ubus_rpc_session: sid });
}

function finish(pending, result) {
	let sid = pending.sid;
	delete pending.sid;
	delete pending.proof;
	pending.phase = result;
	pending.finished = uptime();
	if (!save(pending) && !unlink(journal))
		return { error: 'unavailable' };
	cleanup(sid);
	if (result == 'rolled_back')
		writeGuard(pending.finished + 8);
	else
		unlink(guard);
	return { result };
}

function restore(pending) {
	uci(pending.sid, 'rollback');
	let before = revision();
	return finish(pending, before && before == pending.before ? 'rolled_back' : 'rollback_unverified');
}

function readPending(now) {
	let pending = readJournal();
	if (pending?.sid && now >= pending.deadline) {
		restore(pending);
		return readJournal();
	}
	return pending;
}

function allowed(args, method) {
	return token(args.ubus_rpc_session) &&
		rpc('session', 'access', { ubus_rpc_session: args.ubus_rpc_session,
			scope: 'ubus', object: objectName, function: method })?.access == true;
}

function liveConfigMatches(edits) {
	let cfg = committed();
	for (let edit in edits) {
		let section = cfg.get_all(edit.config, edit.section ?? edit.name);
		if (edit.method == 'add' && section?.['.type'] != edit.type)
			return false;
		if (edit.method == 'delete') {
			if (!edit.options && section)
				return false;
			for (let option in edit.options ?? [])
				if (section?.[option] != null)
					return false;
		}
		for (let option in edit.values ?? {})
			if (sprintf('%J', section?.[option]) != sprintf('%J', edit.values[option]))
				return false;
	}
	return true;
}

function stage(sid, edits) {
	for (let edit in edits) {
		let method = edit.method;
		delete edit.method;
		let result = uci(sid, method, edit);
		edit.method = method;
		if (result.error)
			return false;
	}
	return true;
}

function prepare(args, now, pending) {
	if (pending?.sid)
		return { error: 'busy' };
	if (pending?.phase == 'rollback_unverified')
		return { error: 'rollback_unverified' };
	if (!token(args.code) || type(args.revision) != 'string')
		return { error: 'invalid' };
	if (configOverride() || now < int(trim(readfile(guard) ?? '0')))
		return { error: 'busy' };

	let before = revision();
	if (!before || before != args.revision)
		return { error: 'stale' };
	let net = readNetwork();
	if (!net || net.top.error)
		return { error: net?.top.error ?? 'unavailable' };
	let draft = checkedInput(args, net.top, net.runtime);
	if (draft.error)
		return draft;
	let plan = makeEdits(net.top, draft);
	if (!length(plan.edits))
		return { result: 'unchanged' };

	let sid = rpc('session', 'create', { timeout: timeout + 180 })?.ubus_rpc_session;
	if (!token(sid))
		return { error: 'unavailable' };
	let permissions = [];
	for (let name in uniq(map(plan.edits, e => e.config))) {
		push(permissions, [ name, 'read' ]);
		push(permissions, [ name, 'write' ]);
	}
	if (request('session', 'grant', { ubus_rpc_session: sid, scope: 'uci', objects: permissions }).error ||
	    !stage(sid, plan.edits)) {
		cleanup(sid);
		return { error: 'unavailable' };
	}

	if (before != revision() || configOverride()) {
		cleanup(sid);
		return { error: 'stale' };
	}
	let proof = proofOf(args.code);
	if (!proof) {
		cleanup(sid);
		return { error: 'unavailable' };
	}
	pending = { sid, before, proof, deadline: now + timeout + 8,
		phase: 'applying', mode: plan.mode, ip: plan.ip, lan: plan.lan, wan: plan.wan,
		device: plan.device, uplink: plan.uplink };
	if (!writeGuard(pending.deadline + 15) || !save(pending)) {
		unlink(guard);
		cleanup(sid);
		return { error: 'unavailable' };
	}

	let started = uptime();
	let result = uci(sid, 'apply', { rollback: true, timeout });
	if (result.error == 6) {
		finish(pending, 'busy');
		return { error: 'busy' };
	}
	if (result.error || !liveConfigMatches(plan.edits)) {
		let restored = restore(pending);
		return restored.result == 'rolled_back'
			? { error: 'apply_failed' }
			: { error: 'rollback_unverified' };
	}
	pending.after = revision();
	pending.deadline = started + timeout;
	pending.phase = 'pending';
	if (!pending.after || !save(pending))
		return { error: restore(pending).result == 'rolled_back' ? 'apply_failed' : 'rollback_unverified' };
	return { result: 'pending', seconds: timeout };
}

function runtimeReady(pending) {
	let runtime = readNetwork()?.runtime;
	let lan = runtime?.[pending.lan];
	let wan = runtime?.[pending.wan];
	let lanAddress = lan?.['ipv4-address'] ?? [];
	if (!lan?.up || lan.pending || lan.device != pending.device || !length(lanAddress) ||
	    (pending.ip && !length(filter(lanAddress, a => a.address == pending.ip))))
		return false;
	if (pending.mode == 'ap')
		return access('/sys/class/net/' + pending.device + '/brif/' + pending.uplink) &&
			trim(readfile('/sys/class/net/' + pending.uplink + '/carrier') ?? '') == '1' &&
			(!wan || wan.proto == 'none');
	return wan?.up && !wan.pending && wan.proto == pending.mode && length(wan['ipv4-address'] ?? []) &&
		access('/var/run/fw4.state') && system('nft list table inet fw4 >/dev/null 2>&1') == 0;
}

function resolve(args, pending, method) {
	if (!pending?.sid)
		return { error: pending?.phase == 'rollback_unverified' ? 'rollback_unverified' : 'expired' };
	if (!token(args.code) || proofOf(args.code) != pending.proof)
		return { error: 'code' };
	if (method == 'rollback')
		return restore(pending);
	if (pending.phase != 'pending' || revision() != pending.after)
		return { error: 'stale' };
	if (!runtimeReady(pending))
		return { error: 'reconnecting' };
	let result = uci(pending.sid, 'confirm');
	if (result.error)
		return { error: 'reconnecting' };
	return finish(pending, 'confirmed');
}

function status(args, pending, now) {
	let net = readNetwork();
	let board = rpc('system', 'board') ?? {};
	let top = net?.top ?? {};
	let lan = net?.runtime[top.lan?.['.name'] ?? ''];
	let wan = net?.runtime[top.wan?.['.name'] ?? ''];
	let wan6 = net?.runtime[top.wan6?.['.name'] ?? ((top.wan?.['.name'] ?? '') + '_6')];
	let phase = pending?.phase;
	let remaining = pending?.sid ? max(0, pending.deadline - now) : 0;
	let configurable = !top.error && !configOverride() && phase != 'rollback_unverified' && !!net;
	let bridgeLive = top.mode == 'ap' &&
		access('/sys/class/net/' + top.lan.device + '/brif/' + top.uplink);
	let mode = bridgeLive ? 'ap' : (index([ 'dhcp', 'pppoe' ], wan?.proto) >= 0 ? wan.proto : 'unknown');
	return { mode, configuredMode: top.mode ?? 'unknown', hostname: board.hostname ?? '', model: board.model ?? '',
		revision: revision(), ip: lan?.['ipv4-address']?.[0]?.address ?? '',
		wanIp: mode == 'ap' ? '' : (wan?.['ipv4-address']?.[0]?.address ?? ''),
		wanIp6: mode == 'ap' ? '' : (wan6?.['ipv6-address']?.[0]?.address ?? wan?.['ipv6-address']?.[0]?.address ?? ''),
		up: mode == 'ap' ? !!lan?.up && trim(readfile('/sys/class/net/' + top.uplink + '/carrier') ?? '') == '1' : !!wan?.up,
		configIp: top.lanAddress?.ip ?? '', configMask: top.lanAddress?.mask ?? '',
		hasCredentials: !!top.wan?.username && !!top.wan?.password,
		returnIp: top.record?.previous_ip ?? '', returnMask: top.record?.previous_mask ?? '',
		canAp: configurable && !!top.canAp, configurable, canWrite: allowed(args, 'apply'),
		reason: phase == 'rollback_unverified' ? phase : (top.error ?? (net ? (configurable ? '' : 'busy') : 'unavailable')),
		phase: pending?.sid ? 'pending' : phase, seconds: remaining, targetIp: pending?.sid ? pending.ip : null };
}

function main() {
	let input = stdin.read('all') ?? '{}';
	let args = length(input) <= 8192 ? json(input) : null;
	if (type(args) != 'object')
		return { error: 'invalid' };
	let method = ARGV[0];
	let now = uptime();
	ubus = connect(null, 2);
	if (!ubus || now == null)
		return { error: 'unavailable' };
	if (method == 'getState')
		return status(args, readPending(now), now);
	if (index([ 'apply', 'confirm', 'rollback' ], method) < 0 || !allowed(args, method))
		return { error: 'denied' };
	let pending = readPending(now);
	return method == 'apply' ? prepare(args, now, pending) : resolve(args, pending, method);
}

try {
	printf('%J\n', main());
} catch (e) {
	// No ubus payload, UCI values, or exception context in the RPC response.
	printf('%J\n', { error: 'unavailable' });
}
