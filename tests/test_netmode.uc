// SPDX-License-Identifier: Apache-2.0
'use strict';

import { discover, checkedInput, makeEdits } from '../luci-app-mtk-wed/root/usr/share/ucode/mtk_netmode.uc';

function assert(test, label) {
	if (!test)
		die('FAIL ' + label);
	print('PASS ' + label + '\n');
}

function section(name, kind, opts) {
	return { '.name': name, '.type': kind, ...opts };
}

function fixtures() {
	return {
		network: {
			home_public: section('home_public', 'interface', { proto: 'static', device: 'switch-home', ipaddr: [ '192.168.18.1/24' ] }),
			internet: section('internet', 'interface', { proto: 'dhcp', device: 'port0' }),
			internet6: section('internet6', 'interface', { proto: 'dhcpv6', device: 'port0' }),
			bridge_main: section('bridge_main', 'device', { type: 'bridge', name: 'switch-home', ports: [ 'port1', 'port2' ] }),
			visitors: section('visitors', 'interface', { proto: 'static', device: 'guest-separate', ipaddr: '172.26.0.1', netmask: '255.255.255.0' })
		},
		firewall: {
			za: section('za', 'zone', { name: 'office', input: 'ACCEPT', network: [ 'home_public' ] }),
			zb: section('zb', 'zone', { name: 'internet_zone', network: [ 'internet', 'internet6' ], masq: '1' }),
			zg: section('zg', 'zone', { name: 'guests', input: 'REJECT', network: [ 'visitors' ] }),
			fa: section('fa', 'forwarding', { src: 'office', dest: 'internet_zone' }),
			fg: section('fg', 'forwarding', { src: 'guests', dest: 'internet_zone' })
		},
		dhcp: {
			config_home: section('config_home', 'dhcp', { interface: 'home_public', ra: 'server', dhcpv6: 'server' }),
			config_guest: section('config_guest', 'dhcp', { interface: 'visitors', ignore: '0' })
		}
	};
}

function updateFixture(cfg, edits) {
	for (let edit in edits) {
		let packageConfig = cfg[edit.config];
		if (edit.method == 'add') {
			packageConfig[edit.name] = section(edit.name, edit.type, edit.values);
		} else if (edit.method == 'delete' && !edit.options) {
			delete packageConfig[edit.section];
		} else if (edit.method == 'delete') {
			for (let name in edit.options)
				delete packageConfig[edit.section][name];
		} else {
			for (let name in edit.values)
				packageConfig[edit.section][name] = edit.values[name];
		}
	}
}

let live = { physical: n => n == 'port0' };
let cfg = fixtures();
let top = discover(cfg, live);
assert(top.mode == 'dhcp' && top.canAp && top.wan['.name'] == 'internet' && top.bridge.name == 'switch-home',
	'discover WAN, bridge and DHCP section from renamed topology with isolated guest');
let unchanged = checkedInput({ mode: 'dhcp', ip: '192.168.18.1', mask: '255.255.255.0' }, top, {});
assert(!length(makeEdits(top, unchanged).edits), 'same subnet preserves the original CIDR representation');
assert(checkedInput({ mode: 'dhcp', ip: '192.168.0.1', mask: '255.0.255.0' }, top, {}).error == 'mask',
	'noncontiguous mask');
assert(checkedInput({ mode: 'dhcp', ip: '192.168.0.255', mask: '255.255.255.0' }, top, {}).error == 'address',
	'broadcast IPv4');
assert(checkedInput({ mode: 'dhcp', ip: '127.0.0.1', mask: '255.255.255.0' }, top, {}).error == 'address',
	'reserved IPv4');
assert(checkedInput({ mode: 'dhcp', ip: '172.26.0.55', mask: '255.255.255.0' }, top, {}).error == 'overlap',
	'guest subnet overlap');
assert(checkedInput({ mode: 'dhcp', ip: '192.0.2.1', mask: '255.255.255.0' }, top,
	{ internet: { 'ipv4-address': [{ address: '192.0.2.8', mask: 24 }] } }).error == 'overlap',
	'live WAN subnet overlap');
assert(checkedInput({ mode: 'pppoe', ip: '192.168.18.1', mask: '255.255.255.0', username: 'isp' }, top, {}).error == 'credentials',
	'partial PPPoE credentials');
let ppp = checkedInput({ mode: 'pppoe', ip: '192.168.18.1', mask: '255.255.255.0',
	username: 'user@isp', password: 'p  " # 換' }, top, {});
updateFixture(cfg, makeEdits(top, ppp).edits);
top = discover(cfg, live);
assert(top.mode == 'pppoe' && cfg.network.internet.ipv6 == '1' &&
	cfg.network.internet6.device == '@internet' && cfg.network.internet.password == 'p  " # 換',
	'PPPoE preserves exact credentials and connects explicit DHCPv6 to PPP');
assert(!checkedInput({ mode: 'pppoe', ip: '192.168.18.1', mask: '255.255.255.0' }, top, {}).error,
	'current PPPoE credentials can be reused without retrieving them');

let ap = checkedInput({ mode: 'ap', ip: '', mask: '' }, top, {});
let firewallBefore = sprintf('%J', cfg.firewall);
updateFixture(cfg, makeEdits(top, ap).edits);
assert(cfg.network.home_public.proto == 'dhcp' && !cfg.network.home_public.ipaddr &&
	cfg.network.internet.proto == 'none' && !cfg.network.internet.device &&
	cfg.network.internet6.proto == 'none' && cfg.dhcp.config_home.ra == 'disabled',
	'AP uses upstream DHCP and disables routed WAN and local IPv6 services');
assert(sprintf('%J', cfg.firewall) == firewallBefore && cfg.dhcp.config_guest.ignore == '0' &&
	index(cfg.network.bridge_main.ports, 'port0') >= 0, 'AP leaves firewall and isolated guest intact');
top = discover(cfg, live);
assert(top.mode == 'ap' && top.canAp && !top.error, 'identify app-managed AP');
let apStatic = checkedInput({ mode: 'ap', ip: '192.168.5.1', mask: '255.255.255.0' }, top, {});
updateFixture(cfg, makeEdits(top, apStatic).edits);
assert(cfg.network.home_public.proto == 'static' && cfg.network.home_public.ipaddr == '192.168.5.1',
	'AP may use a static management address');
top = discover(cfg, live);
updateFixture(cfg, makeEdits(top, unchanged).edits);
assert(cfg.network.internet.proto == 'dhcp' && cfg.network.internet.device == 'port0' &&
	cfg.network.internet6.proto == 'dhcpv6' && cfg.network.internet6.device == '@internet' &&
	cfg.dhcp.config_home.ra == 'server' && !cfg.dhcp.config_home.ignore &&
	!cfg.network.mtkw_netmode_ap && index(cfg.network.bridge_main.ports, 'port0') < 0,
	'return from AP restores uplink, DHCP, RA, WAN6 and bridge membership');

cfg = fixtures();
cfg.network.internet.device = 'port0.25';
cfg.network.internet6.device = '@internet';
top = discover(cfg, live);
assert(!top.error && !top.canAp && checkedInput({ mode: 'ap', ip: '' }, top, {}).error == 'unsafe_ap',
	'tagged upstream stays available for routed changes and AP is refused');
updateFixture(cfg, makeEdits(top, ppp).edits);
assert(cfg.network.internet.device == 'port0.25', 'routed mode retains configured VLAN device');
cfg = fixtures();
cfg.network.vlan_config = section('vlan_config', 'bridge-vlan', {
	device: 'switch-home', vlan: '20', ports: [ 'port1:t', 'port2:u*' ]
});
assert(!discover(cfg, live).canAp, 'bridge VLAN filtering bars AP');
cfg = fixtures();
cfg.network.visitors.device = 'switch-home.20';
assert(!discover(cfg, live).canAp, 'guest sharing the bridge bars AP');
cfg = fixtures();
cfg.network.uplink_backup = section('uplink_backup', 'interface', { proto: 'dhcp', device: 'port3' });
push(cfg.firewall.zb.network, 'uplink_backup');
assert(discover(cfg, live).error == 'topology', 'multiple WAN candidates are read-only');
cfg = fixtures();
cfg.policy = true;
assert(discover(cfg, live).error == 'topology', 'multi-WAN and policy routing package guard');
cfg = fixtures();
cfg.network.internet6.device = 'unrelated0';
assert(discover(cfg, live).error == 'topology', 'unrelated IPv6 uplink is ambiguous');
cfg = fixtures();
cfg.network.legacy = section('legacy', 'switch', { enable_vlan: '1' });
assert(discover(cfg, live).error == 'topology', 'legacy switch topology is read-only');
