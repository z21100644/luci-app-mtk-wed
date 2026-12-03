// SPDX-License-Identifier: Apache-2.0
'use strict';

import { access, chmod, mkdir, open, popen, readfile, realpath, rename, stat, stdin, unlink } from 'fs';
import { connect, error as ubusError } from 'ubus';
import { cursor } from 'uci';
import { discover, checkedInput, makeEdits } from '/usr/share/ucode/mtk_netmode.uc';

const configDir = '/etc/config';
const stateDir = '/var/run/mtk-wed';
const activeDir = '/etc/mtk-netmode';
const activeFile = activeDir + '/pending.json';
const resultFile = stateDir + '/netmode.json';
const checksumFile = stateDir + '/netmode.sha256';
const bridgeTable = 'bridge mtkw_netmode';
const timeout = 120;
const maxConfig = 128 * 1024;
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
	let parts = clocks ? match(clocks, /^([0-9]+)\.([0-9]{2}) /) : null;
	return parts ? int(parts[1]) + int(parts[2]) / 100.0 : null;
}

function token(value) {
	return type(value) == 'string' && match(value, /^[a-f0-9]{32}$/) &&
		value != '00000000000000000000000000000000';
}

function devName(value) {
	return type(value) == 'string' && match(value, /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}$/);
}

function capture(command) {
	let process = popen(command + ' 2>/dev/null 4>&-', 'r');
	let result = process?.read('all');
	return process?.close() == 0 ? result : null;
}

function run(command) {
	// Daemons started by an init script must not inherit the caller's flock.
	return system(command + ' >/dev/null 2>&1 4>&-') == 0;
}

function stateFile(path, value, mode) {
	let tmp = path + '.new';
	let file = open(tmp, 'w');
	let written = file?.write(value);
	let closed = file?.close();
	if (written == length(value) && closed && (mode == null || chmod(tmp, mode)) && rename(tmp, path))
		return true;
	unlink(tmp);
	return false;
}

function checksum() {
	let output = capture('sha256sum ' + checksumFile);
	unlink(checksumFile);
	return output ? match(output, /^([a-f0-9]{64}) /)?.[1] : null;
}

function digest(value) {
	return stateFile(checksumFile, value) ? checksum() : null;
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
	// All paths are constructed from the fixed package list.
	if (system('sha256sum ' + join(' ', paths) + ' > ' + checksumFile + ' 2>/dev/null 4>&-') != 0) {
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

function daemonGeneration() {
	return match(capture('ubus -v list uci') ?? '', /^'uci' @([a-f0-9]+)\n/)?.[1];
}

function bootId() {
	return trim(readfile('/proc/sys/kernel/random/boot_id') ?? '');
}

function save(journal) {
	if (!access(activeDir) && !mkdir(activeDir, 0700))
		return false;
	return stateFile(activeFile, sprintf('%J', journal)) && run('sync');
}

function readJournal(path) {
	let raw = readfile(path, 12 * maxConfig + 32768);
	return raw ? json(raw) : null;
}

function cleanup(sid) {
	if (token(sid))
		request('session', 'destroy', { ubus_rpc_session: sid });
}

function allowed(args, method) {
	return token(args.ubus_rpc_session) &&
		rpc('session', 'access', { ubus_rpc_session: args.ubus_rpc_session,
			scope: 'ubus', object: objectName, function: method })?.access == true;
}

function stamp(st) {
	return st ? sprintf('%d:%d:%d', st.dev.major, st.dev.minor, st.inode) : null;
}

// Keep the UCI section order and all user-set values. The two native readers
// can attach different positional metadata to the same unnamed section.
function semantic(values) {
	if (type(values) != 'object')
		return null;
	let data = [];
	for (let name in values) {
		let section = values[name];
		let props = [];
		for (let key in sort(keys(section))) {
			if (substr(key, 0, 1) != '.' || key == '.type' || key == '.anonymous')
				push(props, [ key, section[key] ]);
		}
		push(data, [ name, props ]);
	}
	return digest(sprintf('%J', data));
}

function snapshot(sid, names) {
	let copies = {};
	for (let name in names) {
		let path = configDir + '/' + name;
		let info = stat(path);
		let original = readfile(path, maxConfig + 1);
		let candidate = semantic(rpc('uci', 'get', { ubus_rpc_session: sid, config: name })?.values);
		if (info?.type != 'file' || info.uid != 0 || info.gid != 0 || !original ||
		    length(original) > maxConfig || !candidate)
			return null;
		copies[name] = { original, candidate, mode: info.mode };
	}
	return copies;
}

// Return the exact bytes inspected for CAS. All packages must be either the
// saved original or the staged candidate before restoring any of them.
function inspect(copies) {
	let current = {};
	let cfg = committed();
	for (let name in copies) {
		let item = copies[name];
		let path = configDir + '/' + name;
		let before = stamp(stat(path));
		let raw = readfile(path, maxConfig + 1);
		if (!raw || length(raw) > maxConfig || !before)
			return null;
		if (raw != item.original &&
		    (item.applied != null ? digest(raw) != item.applied : semantic(cfg?.get_all(name)) != item.candidate))
			return null;
		if (raw != readfile(path, maxConfig + 1) || before != stamp(stat(path)))
			return null;
		current[name] = { raw, stamp: before };
	}
	return current;
}

function original(copies) {
	for (let name in copies)
		if (copies[name].original != readfile(configDir + '/' + name, maxConfig + 1))
			return false;
	return true;
}

// Take the same inode locks as libuci and recheck both files before the first
// rename. If interrupted between package renames, the next pass accepts a mix
// of the original and the staged value and completes the remaining renames.
function restoreFiles(copies, current) {
	let locks = [];
	let ready = true;
	for (let name in sort(keys(copies))) {
		let path = configDir + '/' + name;
		let file = open(path, 'r');
		if (file)
			push(locks, file);
		if (!file?.lock('xn') || stamp(stat('/proc/self/fd/' + file.fileno())) != current[name].stamp ||
		    current[name].stamp != stamp(stat(path)) || file.read('all') != current[name].raw) {
			ready = false;
			break;
		}
	}
	let changed = false;
	if (ready) {
		for (let name in copies) {
			if (current[name].raw == copies[name].original)
				continue;
			if (!stateFile(configDir + '/' + name, copies[name].original, copies[name].mode)) {
				ready = false;
				break;
			}
			changed = true;
		}
	}
	for (let file in locks)
		file.close();
	if (changed)
		run('sync');
	return ready;
}

function installFilter(uplink) {
	if (!devName(uplink))
		return false;
	let rules = '';
	if (capture('nft list table ' + bridgeTable) != null)
		rules = 'delete table ' + bridgeTable + '\n';
	rules += 'table ' + bridgeTable + ' { chain local_output {\n' +
		' type filter hook output priority -300; policy accept;\n' +
		' oifname "' + uplink + '" ether type ip udp sport 67 counter drop\n' +
		' oifname "' + uplink + '" ether type ip6 udp sport 547 counter drop\n' +
		' oifname "' + uplink + '" ether type ip6 icmpv6 type nd-router-advert counter drop\n' +
		'}\n}\n';
	let process = popen('nft -f - 2>/dev/null 4>&-', 'w');
	let wrote = process?.write(rules);
	let status = process?.close();
	return wrote == length(rules) && status == 0;
}

function filterActive(port) {
	let rules = capture('nft list table ' + bridgeTable);
	return !!rules && index(rules, 'oifname "' + port + '"') >= 0 &&
		index(rules, 'sport 67') >= 0 && index(rules, 'sport 547') >= 0 &&
		index(rules, 'nd-router-advert') >= 0;
}

function discardFilter() {
	return capture('nft list table ' + bridgeTable) == null || run('nft delete table ' + bridgeTable);
}

function ensureFilter(pending) {
	return !pending.bridgeGuard || filterActive(pending.uplink) || installFilter(pending.uplink);
}

function bridgeMember(pending) {
	return access('/sys/class/net/' + pending.device + '/brif/' + pending.uplink);
}

function runtimeReady(pending, target, confirming) {
	let runtime = readNetwork()?.runtime;
	let lan = runtime?.[pending.lan];
	let wan = runtime?.[pending.wan];
	let lanAddresses = lan?.['ipv4-address'] ?? [];
	if (!lan?.up || lan.pending || lan.device != pending.device ||
	    (target.ip && !length(filter(lanAddresses, addr => addr.address == target.ip))))
		return null;
	if (target.mode == 'ap') {
		if (!bridgeMember(pending) || (wan && wan.proto != 'none') ||
		    (confirming && (!length(lanAddresses) ||
		     trim(readfile('/sys/class/net/' + pending.uplink + '/carrier') ?? '') != '1')))
			return null;
	} else if ((pending.bridgeGuard && bridgeMember(pending)) || wan?.proto != target.mode ||
	           (confirming && (!wan.up || wan.pending || !length(wan['ipv4-address'] ?? [])))) {
		return null;
	}
	return { lan, wan };
}

function firewallReady(pending, target, live) {
	let file = '/var/run/fw4.state';
	let old = open(file, 'r');
	let previous = old ? stamp(stat('/proc/self/fd/' + old.fileno())) : null;
	let reloaded = run(old ? '/sbin/fw4 -q reload' : '/sbin/fw4 -q start');
	let state = readfile(file);
	let changed = stamp(stat(file)) != previous;
	old?.close();
	if (!reloaded || !state || !changed)
		return false;
	let zones = json(state)?.zones ?? [];
	let lanZone = filter(zones, z => z.name == pending.lanZone)[0];
	let wanZone = filter(zones, z => z.name == pending.wanZone)[0];
	if (index(lanZone?.match_devices ?? [], live.lan.l3_device ?? live.lan.device) < 0)
		return false;
	if (target.mode == 'ap')
		return index(wanZone?.match_devices ?? [], pending.uplink) < 0 && filterActive(pending.uplink);
	if (live.wan?.up && index(wanZone?.match_devices ?? [], live.wan.l3_device ?? live.wan.device) < 0)
		return false;
	let rules = capture('nft -j list table inet fw4');
	if (!rules)
		return false;
	let settings = committed()?.get_all('firewall', '@defaults[0]');
	let enabled = value => index([ '1', 'true', 'yes', 'on' ], value) >= 0;
	let entries = json(rules)?.nftables ?? [];
	let nat = length(filter(entries, item => item.rule?.chain == 'srcnat_' + pending.wanZone &&
		length(filter(item.rule.expr ?? [], expr => 'masquerade' in expr))));
	let flows = filter(entries, item => item.flowtable?.name == 'ft');
	let hardware = length(filter(flows, f => index(f.flowtable.flags ?? [], 'offload') >= 0));
	return !!nat && enabled(settings?.flow_offloading) == !!length(flows) &&
		(enabled(settings?.flow_offloading) && enabled(settings?.flow_offloading_hw)) == !!hardware;
}

function reloadDhcp() {
	for (let name in [ 'dnsmasq', 'odhcpd' ]) {
		let service = '/etc/init.d/' + name;
		if (access(service) && !run(service + ' reload'))
			return false;
	}
	return true;
}

function finish(pending, result, mode) {
	if (mode != 'ap' && pending.bridgeGuard && !discardFilter())
		return { error: 'reconnecting' };
	if (!stateFile(resultFile, sprintf('%J', { phase: result })) || !unlink(activeFile) || !run('sync'))
		return { error: 'unavailable' };
	cleanup(pending.sid);
	return { result };
}

function reconcile(pending) {
	if (!ensureFilter(pending) || !original(pending.copies))
		return { error: 'reconnecting' };
	let live = runtimeReady(pending, pending.previous, false);
	if (!live || !reloadDhcp() || !firewallReady(pending, pending.previous, live))
		return { error: 'reconnecting' };
	return finish(pending, 'rolled_back', pending.previous.mode);
}

function restore(pending) {
	if (!ensureFilter(pending))
		return { error: 'reconnecting' };
	let current = inspect(pending.copies);
	if (!current || configOverride()) {
		// When possible disarm our native timer so it cannot overwrite a
		// different writer's committed values. Keep our private backup.
		uci(pending.sid, 'confirm');
		if (pending.phase != 'rollback_unverified') {
			pending.phase = 'rollback_unverified';
			save(pending);
		}
		return { error: 'rollback_unverified' };
	}

	if (pending.phase != 'restoring') {
		pending.phase = 'restoring';
		if (!save(pending))
			return { error: 'unavailable' };
	}
	let native = uci(pending.sid, 'rollback');
	// rpcd uses a global checked-apply lease. Leave somebody else's lease
	// alone and retry after it clears, and retry ambiguous replies later.
	if (native.error && index([ 4, 5 ], native.error) < 0)
		return { error: 'reconnecting' };
	if (!original(pending.copies)) {
		current = inspect(pending.copies);
		if (!pending.reloadNetwork) {
			pending.reloadNetwork = true;
			if (!save(pending))
				return { error: 'unavailable' };
		}
		if (!current || !restoreFiles(pending.copies, current))
			return { error: 'reconnecting' };
	}
	// Native rollback emits config.change. A lost native lease needs an
	// explicit reload, including retries after an interrupted replacement.
	if (pending.reloadNetwork) {
		if (!run('/etc/init.d/network reload'))
			return { error: 'reconnecting' };
		delete pending.reloadNetwork;
		if (!save(pending))
			return { error: 'unavailable' };
	}
	return reconcile(pending);
}

function recover(pending, now) {
	if (!pending) {
		let port = committed()?.get('network', 'mtkw_netmode_ap', 'uplink');
		if (devName(port) && !filterActive(port))
			installFilter(port);
		return { result: 'idle' };
	}
	ensureFilter(pending);
	let liveGeneration = daemonGeneration();
	if (pending.phase == 'restoring' || pending.phase == 'rollback_unverified' ||
	    pending.boot != bootId() || now >= pending.deadline ||
	    (liveGeneration && pending.generation != liveGeneration))
		return restore(pending);
	return { result: 'pending' };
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
	if (pending)
		return { error: pending.phase == 'rollback_unverified' ? 'rollback_unverified' : 'busy' };
	if (!token(args.code) || type(args.revision) != 'string')
		return { error: 'invalid' };
	if (configOverride())
		return { error: 'busy' };
	let watcher = rpc('service', 'list', { name: 'mtk-netmode' })?.['mtk-netmode']?.instances;
	if (!length(filter(values(watcher ?? {}), process => process.running)))
		return { error: 'unavailable' };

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

	let generation = daemonGeneration();
	let boot = bootId();
	let proof = digest(args.code);
	let sid = generation && boot && proof && rpc('session', 'create', { timeout: timeout + 180 })?.ubus_rpc_session;
	if (!token(sid))
		return { error: 'unavailable' };
	let names = uniq(map(plan.edits, edit => edit.config));
	let permissions = [];
	for (let name in names) {
		push(permissions, [ name, 'read' ]);
		push(permissions, [ name, 'write' ]);
	}
	if (request('session', 'grant', { ubus_rpc_session: sid, scope: 'uci', objects: permissions }).error ||
	    !stage(sid, plan.edits)) {
		cleanup(sid);
		return { error: 'unavailable' };
	}
	let copies = snapshot(sid, names);
	if (!copies || before != revision() || configOverride()) {
		cleanup(sid);
		return { error: copies ? 'stale' : 'unavailable' };
	}
	delete plan.edits;
	pending = { ...plan, copies, sid, proof, generation, boot, deadline: now + timeout,
		bridgeGuard: plan.mode == 'ap' || plan.previous.mode == 'ap', phase: 'applying' };

	if (!ensureFilter(pending) || !save(pending)) {
		if (pending.bridgeGuard && pending.previous.mode != 'ap')
			discardFilter();
		cleanup(sid);
		return { error: 'unavailable' };
	}
	// Allow the native timer to start after rpcd finishes committing. The
	// worker uses the persisted cutoff only if that daemon disappears.
	pending.deadline = uptime() + timeout + 4;
	if (!save(pending))
		return { error: 'unavailable' };
	if (!original(copies) || configOverride() || generation != daemonGeneration()) {
		finish(pending, 'busy', pending.previous.mode);
		return { error: 'stale' };
	}
	let result = uci(sid, 'apply', { rollback: true, timeout });
	if (result.error == 6) {
		finish(pending, 'busy', pending.previous.mode);
		return { error: 'busy' };
	}
	let actual = result.error ? null : inspect(copies);
	if (!actual) {
		let restored = restore(pending);
		return { error: restored.result == 'rolled_back' ? 'apply_failed' :
			(restored.error ?? 'reconnecting') };
	}
	let cfg = committed();
	for (let name in copies) {
		if (semantic(cfg?.get_all(name)) != copies[name].candidate) {
			let restored = restore(pending);
			return { error: restored.result == 'rolled_back' ? 'apply_failed' :
				(restored.error ?? 'reconnecting') };
		}
		copies[name].applied = digest(actual[name].raw);
		if (!copies[name].applied)
			return restore(pending);
	}
	pending.deadline = uptime() + timeout;
	pending.phase = 'pending';
	if (!save(pending))
		return restore(pending);
	return { result: 'pending', seconds: timeout };
}

function resolve(args, pending, method, now) {
	if (!pending)
		return { error: 'expired' };
	if (!token(args.code) || digest(args.code) != pending.proof)
		return { error: 'code' };
	if (method == 'rollback')
		return restore(pending);
	if (pending.phase != 'pending' || now >= pending.deadline || daemonGeneration() != pending.generation)
		return { error: 'reconnecting' };
	let target = { mode: pending.mode, ip: pending.ip };
	let live = runtimeReady(pending, target, true);
	if (!live || !ensureFilter(pending) || !reloadDhcp() || !firewallReady(pending, target, live))
		return { error: 'reconnecting' };
	let current = inspect(pending.copies);
	if (!current || configOverride() ||
	    length(filter(keys(current), name => digest(current[name].raw) != pending.copies[name].applied)))
		return { error: 'stale' };
	let result = uci(pending.sid, 'confirm');
	if (result.error)
		return { error: 'reconnecting' };
	return finish(pending, 'confirmed', pending.mode);
}

function status(args, pending, now) {
	let net = readNetwork();
	let board = rpc('system', 'board') ?? {};
	let top = net?.top ?? {};
	let lan = net?.runtime[top.lan?.['.name'] ?? ''];
	let wan = net?.runtime[top.wan?.['.name'] ?? ''];
	let wan6 = net?.runtime[top.wan6?.['.name'] ?? ((top.wan?.['.name'] ?? '') + '_6')];
	let phase = pending?.phase ?? readJournal(resultFile)?.phase;
	let remaining = pending ? max(0, int(pending.deadline - now)) : 0;
	let recovering = phase == 'restoring' || phase == 'rollback_unverified';
	let configurable = !pending && !top.error && !configOverride() && !!net;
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
		reason: recovering ? (phase == 'restoring' ? 'reconnecting' : phase) :
			(pending ? '' : (top.error ?? (net ? (configurable ? '' : 'busy') : 'unavailable'))),
		phase, seconds: remaining, targetIp: pending?.ip ?? null };
}

function main() {
	let method = ARGV[0];
	let now = uptime();
	ubus = connect(null, 2);
	if (!ubus || now == null)
		return { error: 'unavailable' };
	let pending = readJournal(activeFile);
	if (method == 'recover')
		return recover(pending, now);
	let input = stdin.read('all') ?? '{}';
	let args = length(input) <= 8192 ? json(input) : null;
	if (type(args) != 'object')
		return { error: 'invalid' };
	if (method == 'getState')
		return status(args, pending, now);
	if (index([ 'apply', 'confirm', 'rollback' ], method) < 0 || !allowed(args, method))
		return { error: 'denied' };
	return method == 'apply' ? prepare(args, now, pending) : resolve(args, pending, method, now);
}

try {
	printf('%J\n', main());
} catch (e) {
	// No ubus payload, UCI values, or exception context in the RPC response.
	printf('%J\n', { error: 'unavailable' });
}
