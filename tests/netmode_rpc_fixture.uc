// SPDX-License-Identifier: Apache-2.0
// Run with run_netmode_tests.mjs, which substitutes these fixtures for the
// platform adapters and leaves the production RPC logic intact.
'use strict';

import { sha256 as testSha256 } from 'digest';

let configs;
let backup;
let staged;
let files;
let now;
let callInput;
let accessAllowed;
let nativeError;
let owner;
let allowApply;
let partialApply;
let loseReply;
let ready;
let lostBackup;
let generations;
let opened;
let filterRules;
let filterAvailable;
let firewallReadyFixture;
let flowFlags;
let fixtureBoot;
let networkReloads;
let activeCode = 'abababababababababababababababab';
let insideSid = '01010101010101010101010101010101';
let callerSid = '40404040404040404040404040404040';
let ARGV = [ 'unused' ];
let stdin = { read: mode => sprintf('%J', callInput) };
let fixtureGuard = '/etc/mtk-netmode/pending.json';
let runMain;
let currentRevision;

function sectionFixture(name, kind, opts) {
	return { '.name': name, '.type': kind, ...opts };
}

function copy(value) {
	return json(sprintf('%J', value));
}

function assertRpc(test, label) {
	if (!test)
		die('FAIL ' + label);
	print('PASS ' + label + '\n');
}

function resetFixture() {
	configs = {
		network: {
			inside: sectionFixture('inside', 'interface', { proto: 'static', device: 'bridge-lab', ipaddr: '192.168.7.1', netmask: '255.255.255.0' }),
			outside: sectionFixture('outside', 'interface', { proto: 'dhcp', device: 'port0', username: 'saved-example', password: 'test-only' }),
			bdev: sectionFixture('bdev', 'device', { type: 'bridge', name: 'bridge-lab', ports: [ 'port1' ] })
		},
		dhcp: { home: sectionFixture('home', 'dhcp', { interface: 'inside', ra: 'server' }) },
		firewall: {
			defaults: sectionFixture('defaults', 'defaults', {}),
			finside: sectionFixture('finside', 'zone', { name: 'inside', input: 'ACCEPT', network: [ 'inside' ] }),
			foutside: sectionFixture('foutside', 'zone', { name: 'outside', masq: '1', network: [ 'outside' ] }),
			routing: sectionFixture('routing', 'forwarding', { src: 'inside', dest: 'outside' })
		}
	};
	backup = null;
	staged = [];
	files = {};
	now = 1000;
	nativeError = null;
	accessAllowed = true;
	owner = false;
	allowApply = true;
	partialApply = false;
	loseReply = false;
	ready = true;
	lostBackup = false;
	generations = { rpcd: 1, firewall: 1 };
	opened = [];
	filterRules = '';
	filterAvailable = true;
	flowFlags = null;
	fixtureBoot = 'fixture-boot';
	firewallReadyFixture = true;
	networkReloads = 0;
}

function requested(method, args) {
	ARGV[0] = method;
	callInput = { ...args, ubus_rpc_session: callerSid };
	return runMain();
}

function fakeArgs(mode, snapshotRevision) {
	return { revision: snapshotRevision, mode, ip: '192.168.7.1', mask: '255.255.255.0', code: activeCode };
}

// Filesystem and checksum adapters.
function access(path) {
	return path in files || (index(path, '/etc/config/') == 0 && !!configs[split(path, '/')[3]]) ||
		(path == '/sys/class/net/bridge-lab/brif/port0' && index(configs.network.bdev.ports, 'port0') >= 0) ||
		path == '/var/run/fw4.state';
}

function stat(path) {
	if (index(path, '/proc/self/fd/') == 0)
		return opened[int(split(path, '/')[4])]?.inode;
	if (index(path, '/etc/config/') == 0 && configs[split(path, '/')[3]])
		return { dev: { major: 1, minor: 2 }, inode: 1, type: 'file', uid: 0, gid: 0, mode: 384 };
	if (path == '/var/run/fw4.state')
		return { dev: { major: 1, minor: 3 }, inode: generations.firewall };
	return path in files ? { size: length(files[path]) } : null;
}

function chmod(path, mode) {
	return true;
}

function mkdir(path, mode) {
	files[path] = '';
	return true;
}

function readfile(path) {
	if (path == '/proc/uptime')
		return sprintf('%d.00 0.00\n', now);
	if (path == '/proc/sys/kernel/random/boot_id')
		return fixtureBoot;
	if (path == '/sys/class/net/port0/type' || path == '/sys/class/net/port0/carrier')
		return '1\n';
	if (index(path, '/etc/config/') == 0 && configs[split(path, '/')[3]])
		return sprintf('%J', configs[split(path, '/')[3]]);
	if (path == '/var/run/fw4.state')
		return sprintf('%J', { zones: [
			{ name: 'inside', match_devices: [ 'bridge-lab' ] },
			{ name: 'outside', match_devices: configs.network.outside.proto == 'none' ? [] : [ 'port0' ] }
		] });
	return files[path];
}

function open(path, mode) {
	let fd = length(opened);
	push(opened, { inode: stat(path) });
	return { write: text => { files[path] = text; return length(text); }, close: () => true,
		lock: op => true, fileno: () => fd, read: how => readfile(path) };
}

function popen(command, mode) {
	let name = split(command, ' ')[1];
	if (index(command, 'ubus -v list uci') == 0)
		return { read: how => sprintf("'uci' @%08x\n", generations.rpcd), close: () => 0 };
	if (index(command, 'nft list table bridge') == 0)
		return { read: how => filterRules, close: () => filterRules ? 0 : 1 };
	if (index(command, 'nft -f -') == 0)
		return { write: text => { if (filterAvailable) filterRules = text; return length(text); }, close: () => filterAvailable ? 0 : 1 };
	if (index(command, 'nft -j list table inet') == 0) {
		let entries = [{ rule: { chain: 'srcnat_outside', expr: [{ masquerade: null }] } }];
		if (flowFlags != null)
			push(entries, { flowtable: { name: 'ft', flags: flowFlags } });
		return { read: how => sprintf('%J', { nftables: entries }), close: () => 0 };
	}
	return { read: how => testSha256(files[name]) + '  ' + name + '\n', close: () => 0 };
}

function realpath(path) {
	return path == '/sys/class/net/port0' ? '/sys/devices/virtual-test/net/port0' : null;
}

function rename(oldPath, newPath) {
	if (index(newPath, '/etc/config/') == 0)
		configs[split(newPath, '/')[3]] = json(files[oldPath]);
	else
		files[newPath] = files[oldPath];
	delete files[oldPath];
	return true;
}

function unlink(path) {
	return delete files[path];
}

function system(command) {
	if (index(command, 'sync ') == 0)
		return 0;
	if (index(command, 'nft delete table bridge') == 0) {
		filterRules = '';
		return 0;
	}
	if (index(command, '/sbin/fw4 ') == 0) {
		if (!firewallReadyFixture)
			return 1;
		generations.firewall++;
		return 0;
	}
	if (index(command, '/etc/init.d/network reload') == 0) {
		networkReloads++;
		return 0;
	}
	let parts = split(command, ' > ');
	files[split(parts[1], ' ')[0]] = join('\n', map(slice(split(parts[0], ' '), 1),
		path => testSha256(sprintf('%J', configs[split(path, '/')[3]])) + '  ' + path));
	return 0;
}

function cursor(path, deltas, overrides) {
	return { get_all: (name, section) => section ? configs[name]?.[section == '@defaults[0]' ? 'defaults' : section] : configs[name] };
}

function ubusError(numeric) {
	return nativeError;
}

function applyMockEdits(target, onlyNetwork) {
	for (let job in staged) {
		let edit = job.args;
		if (onlyNetwork && edit.config != 'network')
			continue;
		if (job.method == 'add')
			target[edit.config][edit.name] = sectionFixture(edit.name, edit.type, edit.values);
		else if (job.method == 'delete' && !edit.options)
			delete target[edit.config][edit.section];
		else if (job.method == 'delete') {
			for (let opt in edit.options)
				delete target[edit.config][edit.section][opt];
		} else {
			for (let opt in edit.values)
				target[edit.config][edit.section][opt] = edit.values[opt];
		}
	}
}

function mockCall(object, method, args) {
	nativeError = null;
	if (object == 'network.interface') {
		let lanIp = configs.network.inside.ipaddr ?? '192.168.10.20';
		return { interface: [
			{ interface: 'inside', device: 'bridge-lab', up: ready, 'ipv4-address': [{ address: lanIp, mask: 24 }] },
			{ interface: 'outside', device: 'port0', l3_device: 'port0', up: ready, proto: configs.network.outside.proto,
				'ipv4-address': [{ address: '203.0.113.1', mask: 24 }] }
		] };
	}
	if (object == 'system')
		return { hostname: 'Lab', model: 'Synthetic fixture' };
	if (object == 'service')
		return { 'mtk-netmode': { instances: { watch: { running: true } } } };
	if (object == 'session') {
		if (method == 'access')
			return { access: accessAllowed && args.ubus_rpc_session == callerSid && args.scope == 'ubus' &&
				args.object == 'luci.mtk_netmode' && args.function != null };
		if (method == 'create')
			return { ubus_rpc_session: insideSid };
		if (method == 'grant' || method == 'destroy')
			return null;
	}
	if (object != 'uci' || args.ubus_rpc_session != insideSid) {
		nativeError = 6;
		return null;
	}
	if (index([ 'add', 'set', 'delete' ], method) >= 0) {
		push(staged, { method, args: copy(args) });
	} else if (method == 'get') {
		let candidate = copy(configs);
		applyMockEdits(candidate, false);
		return { values: candidate[args.config] };
	} else if (method == 'apply') {
		if (!allowApply || owner) {
			nativeError = 6;
			return null;
		}
		assertRpc(args.rollback && args.timeout == 120, 'timed rpcd transaction requested');
		backup = copy(configs);
		owner = true;
		applyMockEdits(configs, partialApply);
		if (loseReply)
			nativeError = 7;
	} else if (method == 'rollback' || method == 'confirm') {
		if (!owner || lostBackup) {
			nativeError = 5;
			return null;
		}
		if (method == 'rollback')
			configs = backup;
		owner = false;
	}
	return null;
}

function connect(path, timeoutSeconds) {
	return { call: mockCall };
}

function runRpcTests() {
	resetFixture();
	let baseline = requested('getState', {});
	assertRpc(baseline.mode == 'dhcp' && baseline.canAp && baseline.canWrite && baseline.hasCredentials &&
		!match(sprintf('%J', baseline), /saved-example|test-only|01010101/), 'status carries no saved credentials or private SID');
	accessAllowed = false;
	assertRpc(requested('getState', {}).canWrite == false &&
		requested('apply', fakeArgs('ap', baseline.revision)).error == 'denied' &&
		!length(staged), 'read-only account cannot reach configuration staging');
	accessAllowed = true;
	assertRpc(requested('apply', fakeArgs('pppoe', 'outdated')).error == 'stale' &&
		!length(staged), 'stale revision rejects the configuration before staging');

	let state = requested('apply', fakeArgs('pppoe', baseline.revision));
	assertRpc(state.result == 'pending' && files[fixtureGuard] != null && !state.sid && state.seconds == 120,
		'PPPoE staged under private session with the shared WED guard');
	assertRpc(requested('apply', fakeArgs('ap', baseline.revision)).error == 'busy',
		'parallel Netmode transaction is blocked');
	assertRpc(requested('confirm', { code: 'eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee' }).error == 'code', 'wrong code cannot confirm');
	ready = false;
	assertRpc(requested('confirm', { code: activeCode }).error == 'reconnecting', 'netifd/firewall state must settle before commit');
	ready = true;
	firewallReadyFixture = false;
	assertRpc(requested('confirm', { code: activeCode }).error == 'reconnecting' &&
		files[fixtureGuard] && owner, 'a failed fw4 reload retains the transaction and its interlock');
	firewallReadyFixture = true;
	configs.firewall.defaults.flow_offloading = '1';
	configs.firewall.defaults.flow_offloading_hw = '1';
	flowFlags = [];
	assertRpc(requested('confirm', { code: activeCode }).error == 'reconnecting' &&
		files[fixtureGuard] && owner, 'fw4 software-only flowtable cannot confirm hardware offload');
	flowFlags = [ 'offload' ];
	assertRpc(requested('confirm', { code: activeCode }).result == 'confirmed' &&
		!files[fixtureGuard] && configs.network.outside.proto == 'pppoe' && !owner, 'confirm preserves committed settings and releases guard');

	resetFixture();
	baseline = requested('getState', {});
	filterAvailable = false;
	assertRpc(requested('apply', fakeArgs('ap', baseline.revision)).error == 'unavailable' &&
		currentRevision() == baseline.revision && !owner && !files[fixtureGuard], 'failed bridge protection prevents AP publication');
	resetFixture();
	assertRpc(requested('apply', fakeArgs('ap', baseline.revision)).result == 'pending', 'AP applies in a protected transaction');
	assertRpc(filterRules, 'AP stages its uplink control filter before publication');
	ready = false;
	assertRpc(requested('rollback', { code: activeCode }).error == 'reconnecting' &&
		currentRevision() == baseline.revision && files[fixtureGuard] && filterRules,
		'manual rollback leaves the interlock and filter active until runtime catch-up');
	ready = true;
	now += 10;
	assertRpc(requested('recover', {}).result == 'rolled_back' && !files[fixtureGuard] && !filterRules,
		'worker clears the interlock after runtime reconciliation');
	assertRpc(requested('getState', {}).phase == 'rolled_back', 'readback exposes the verified rollback');

	resetFixture();
	baseline = requested('getState', {});
	assertRpc(requested('apply', fakeArgs('ap', baseline.revision)).result == 'pending', 'AP may await confirmation across reconnect');
	now += 121;
	assertRpc(requested('getState', {}).phase == 'pending' && currentRevision() != baseline.revision,
		'read status cannot initiate rollback');
	assertRpc(requested('recover', {}).result == 'rolled_back' && currentRevision() == baseline.revision,
		'worker restores an expired transaction and the exact prior revision');

	resetFixture();
	baseline = requested('getState', {});
	allowApply = false;
	assertRpc(requested('apply', fakeArgs('ap', baseline.revision)).error == 'busy' &&
		currentRevision() == baseline.revision && !files[fixtureGuard], 'independent LuCI transaction is left intact');

	resetFixture();
	baseline = requested('getState', {});
	partialApply = true;
	assertRpc(requested('apply', fakeArgs('ap', baseline.revision)).error == 'apply_failed' &&
		currentRevision() == baseline.revision, 'partial native commit is detected and rolled back');

	resetFixture();
	baseline = requested('getState', {});
	loseReply = true;
	assertRpc(requested('apply', fakeArgs('ap', baseline.revision)).error == 'apply_failed' &&
		currentRevision() == baseline.revision, 'lost native apply reply still triggers verified rollback');

	resetFixture();
	baseline = requested('getState', {});
	assertRpc(requested('apply', fakeArgs('pppoe', baseline.revision)).result == 'pending',
		'native apply succeeds before simulated rollback failure');
	lostBackup = true;
	generations.rpcd++;
	assertRpc(requested('recover', {}).result == 'rolled_back' &&
		currentRevision() == baseline.revision && networkReloads == 1,
		'watchdog restores owned files after rpcd restart destroys the native lease');

	resetFixture();
	baseline = requested('getState', {});
	assertRpc(requested('apply', fakeArgs('ap', baseline.revision)).result == 'pending', 'AP may be interrupted by reboot');
	lostBackup = true;
	fixtureBoot = 'fixture-rebooted';
	now = 17;
	assertRpc(requested('recover', {}).result == 'rolled_back' && currentRevision() == baseline.revision,
		'boot ID triggers autonomous rollback when uptime has reset');

	resetFixture();
	baseline = requested('getState', {});
	assertRpc(requested('apply', fakeArgs('pppoe', baseline.revision)).result == 'pending',
		'native apply succeeds before an unrelated edit of the same package');
	configs.network.inside.description = 'leave this intact';
	lostBackup = true;
	generations.rpcd++;
	assertRpc(requested('recover', {}).error == 'rollback_unverified' &&
		configs.network.inside.description == 'leave this intact' && files[fixtureGuard],
		'fallback keeps external changes intact and retains the interlock when it cannot restore');
}
