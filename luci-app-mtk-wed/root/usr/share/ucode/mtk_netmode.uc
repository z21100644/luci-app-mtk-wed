// SPDX-License-Identifier: Apache-2.0
'use strict';

const apRecord = 'mtkw_netmode_ap';
const dhcpOptions = [ 'ignore', 'ra', 'dhcpv6', 'ndp' ];
const apDhcp = { ignore: '1', ra: 'disabled', dhcpv6: 'disabled', ndp: 'disabled' };

function words(value) {
	if (type(value) == 'array')
		return value;
	return type(value) == 'string' && length(trim(value)) ? split(trim(value), /[[:space:]]+/) : [];
}

function sectionName(value) {
	return type(value) == 'string' && match(value, /^[A-Za-z0-9_]+$/);
}

function deviceName(value) {
	return type(value) == 'string' && match(value, /^[A-Za-z0-9_][A-Za-z0-9_.-]{0,14}$/);
}

function sections(config, kind) {
	return filter(values(config ?? {}), s => s['.type'] == kind);
}

function only(list) {
	return length(list) == 1 ? list[0] : null;
}

function ipv4(s) {
	if (type(s) != 'string' || !match(s, /^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$/))
		return null;
	let number = 0;
	for (let part in split(s, '.')) {
		if (int(part) > 255)
			return null;
		number = number * 256 + int(part);
	}
	return number;
}

function subnet(ipText, maskText) {
	let ip = ipv4(ipText);
	let mask = ipv4(maskText);
	if (ip == null || ip < 0x01000000 || ip >= 0xe0000000 ||
	    (ip & 0xff000000) == 0x7f000000 || (ip & 0xffff0000) == 0xa9fe0000)
		return { error: 'address' };
	if (mask == null || mask < 0x80000000 || mask > 0xfffffffc)
		return { error: 'mask' };
	let hostMask = 0xffffffff ^ mask;
	if (hostMask & (hostMask + 1))
		return { error: 'mask' };
	let start = ip & mask;
	if (ip == start || ip == start + hostMask)
		return { error: 'address' };
	return { start, end: start + hostMask };
}

function prefixMask(prefix) {
	let bits = int(prefix);
	if (bits < 0 || bits > 32)
		return null;
	let mask = bits == 0 ? 0 : (0xffffffff << (32 - bits)) & 0xffffffff;
	return sprintf('%d.%d.%d.%d', mask >> 24, (mask >> 16) & 255, (mask >> 8) & 255, mask & 255);
}

function addressOf(iface) {
	let list = words(iface.ipaddr);
	let parts = split(list[0] ?? '', '/');
	return { ip: parts[0], mask: parts[1] == null ? (iface.netmask ?? '') : prefixMask(parts[1]),
		single: length(list) <= 1 && length(parts) <= 2 };
}

function overlaps(range, ipText, maskText) {
	let ip = ipv4(ipText);
	let mask = ipv4(maskText);
	if (ip == null || mask == null)
		return false;
	let inverse = 0xffffffff ^ mask;
	if (inverse & (inverse + 1))
		return false;
	let start = ip & mask;
	return range.start <= start + inverse && start <= range.end;
}

function conflicts(range, interfaces, lan, runtime, wan, mode) {
	for (let entry in interfaces) {
		if (entry['.name'] == lan)
			continue;
		for (let cidr in words(entry.ipaddr)) {
			let pair = split(cidr, '/');
			if (overlaps(range, pair[0], pair[1] != null ? prefixMask(pair[1]) : entry.netmask))
				return true;
		}
	}
	if (mode == 'ap')
		return false;
	for (let address in runtime[wan]?.['ipv4-address'] ?? []) {
		if (overlaps(range, address.address, prefixMask(address.mask)))
			return true;
	}
	return false;
}

function discover(config, live) {
	let interfaces = sections(config.network, 'interface');
	let devices = sections(config.network, 'device');
	let zones = sections(config.firewall, 'zone');
	let forwards = sections(config.firewall, 'forwarding');
	let natZones = filter(zones, z => z.masq == '1' && z.enabled != '0' &&
		z.family != 'ipv6' && !length(words(z.masq_src)) && !length(words(z.masq_dest)));
	let wanZone = only(natZones);
	if (!wanZone || !wanZone.name)
		return { error: 'topology' };

	let lanZone = only(filter(zones, z => z.input == 'ACCEPT' && z.enabled != '0' && z != wanZone &&
		length(filter(forwards, f => f.src == z.name && f.dest == wanZone.name && f.enabled != '0' &&
			f.family != 'ipv6')) > 0));
	let lanName = lanZone ? only(words(lanZone.network)) : null;
	let lan = config.network[lanName ?? ''];
	let dhcp = only(filter(sections(config.dhcp, 'dhcp'), d => d.interface == lanName));
	if (!lan || lan['.type'] != 'interface' || !dhcp || !sectionName(lanName) ||
	    !sectionName(dhcp['.name']) || !deviceName(lan.device) || lan.ifname)
		return { error: 'topology' };

	let taggedBase = match(lan.device, /^(.+)\.[0-9]+$/)?.[1];
	let bridge = only(filter(devices, d => (d.name == lan.device || d.name == taggedBase) && d.type == 'bridge'));
	if (!bridge || !sectionName(bridge['.name']))
		return { error: 'topology' };
	let rootBridge = bridge.name;

	let members = words(wanZone.network);
	let record = config.network[apRecord];
	let routed = filter(interfaces, n => (n.proto == 'dhcp' || n.proto == 'pppoe') &&
		index(members, n['.name']) >= 0);
	let wan = record ? config.network[record.wan ?? ''] : only(routed);
	if (!wan || wan['.type'] != 'interface' || !sectionName(wan['.name']) ||
	    index(members, wan['.name']) < 0 || wan.ifname || wan.disabled == '1' ||
	    (record ? length(routed) != 0 : wan.auto == '0'))
		return { error: 'topology', lan };

	let wanName = wan['.name'];
	let otherWan = filter(members, name => name != wanName);
	let wan6 = length(otherWan) == 1 ? config.network[otherWan[0]] : null;
	let uplink = record ? record.uplink : wan.device;
	if (!deviceName(uplink) || uplink == rootBridge || index(uplink, rootBridge + '.') == 0 ||
	    uplink == lan.device || length(otherWan) > 1 ||
	    (length(otherWan) == 1 && (!wan6 || !sectionName(wan6['.name']) ||
	     wan6['.type'] != 'interface' || wan6.ifname ||
	     (record ? wan6.proto != 'none' || wan6.device ||
	      (record.wan6_device != '@' + wanName && record.wan6_device != uplink) :
	      wan6.proto != 'dhcpv6' || (wan6.device != '@' + wanName && wan6.device != uplink)))))
		return { error: 'topology', lan, wan };

	let lanAddress = addressOf(lan);
	let ports = words(bridge.ports);
	let info = { lan, wan, wan6, bridge, dhcp, interfaces, lanAddress, ports, uplink, record,
		lanZone: lanZone.name, wanZone: wanZone.name,
		mode: record ? 'ap' : wan.proto };
	let aliases = [ uplink, '@' + wanName ];
	if (wan6)
		push(aliases, '@' + wan6['.name']);
	let otherInterfaces = filter(interfaces, n => n != lan && n != wan && n != wan6);
	let alternateWan = length(filter(otherInterfaces, n => n.disabled != '1' && n.auto != '0' &&
		n.defaultroute != '0' && (n.proto == 'dhcp' || n.proto == 'pppoe' || !!n.gateway))) > 0;
	let conflictingUplink = length(filter(otherInterfaces, n =>
		index(aliases, n.device) >= 0 || (type(n.device) == 'string' &&
		index(n.device, uplink + '.') == 0))) > 0;

	if (config.policy || alternateWan || conflictingUplink || !lanAddress.single || lan.disabled == '1' ||
	    lan.auto == '0' || (!record && (lan.proto != 'static' || dhcp.ignore == '1')) ||
	    length(filter(sections(config.network, 'switch'), s => s.enable_vlan != '0')) ||
	    length(filter(otherInterfaces, n => n.proto == 'dhcpv6' &&
		(n.device == '@' + wanName || n.device == uplink))) ||
	    (!record && index(ports, uplink) >= 0))
		return { ...info, error: 'topology' };

	if (record && (record['.type'] != 'mtkw_netmode' || record.lan != lanName ||
	    record.bridge != bridge.name || record.dhcp != dhcp['.name'] ||
	    wan.proto != 'none' || wan.device || (wan6?.['.name'] ?? '') != (record.wan6 ?? '') ||
	    (lan.proto != 'dhcp' && lan.proto != 'static') ||
	    sprintf('%J', ports) != record.ap_ports ||
	    length(filter(dhcpOptions, k => dhcp[k] != apDhcp[k]))))
		return { ...info, error: 'topology' };

	let vlan = length(filter(sections(config.network, 'bridge-vlan'), v => v.device == rootBridge ||
		length(filter(words(v.ports), p => split(p, ':')[0] == uplink)))) > 0;
	let sharedBridge = length(filter(otherInterfaces, n =>
		n.device == lan.device || n.device == rootBridge || n.device == '@' + lanName ||
		(type(n.device) == 'string' && index(n.device, rootBridge + '.') == 0))) > 0;
	let dependentDevice = length(filter(devices, d => d != bridge &&
		(d.ifname == uplink || d.name == uplink && d.type && d.type != 'ethernet' ||
			index(words(d.ports), uplink) >= 0))) > 0;
	let specialRoute = length(filter(values(config.network), s =>
		index([ 'route', 'route6' ], s['.type']) >= 0 &&
		(s.interface == wanName || (wan6 && s.interface == wan6['.name'])))) > 0;
	let sharedZone = length(filter(zones, z => z != wanZone && z != lanZone &&
		(length(filter(words(z.network), n => index(members, n) >= 0 || n == lanName)) ||
		 index(words(z.device), uplink) >= 0))) > 0;

	info.canAp = !vlan && bridge.vlan_filtering != '1' && lan.device == rootBridge &&
		!sharedBridge && !dependentDevice && !specialRoute && !sharedZone && !lan.gateway &&
		!length(filter(otherInterfaces, n => index(words(n.ifname), uplink) >= 0)) &&
		index(uplink, '.') < 0 && live.physical(uplink) && length(ports) > 0 &&
		index([ 'relay', 'hybrid' ], dhcp.ra) < 0 &&
		index([ 'relay', 'hybrid' ], dhcp.dhcpv6) < 0 && index([ 'relay', 'hybrid' ], dhcp.ndp) < 0;
	if (record && !info.canAp)
		return { ...info, error: 'unsafe_ap' };
	return info;
}

function checkedInput(args, top, runtime) {
	let mode = args.mode;
	if (index([ 'ap', 'dhcp', 'pppoe' ], mode) < 0)
		return { error: 'mode' };
	if (mode == 'ap' && !top.canAp)
		return { error: 'unsafe_ap' };
	if (mode == 'pppoe' && top.wan.ipv6 == '0' && top.wan6 &&
	    top.wan6.disabled != '1' && top.wan6.auto != '0')
		return { error: 'topology' };

	let ip = type(args.ip) == 'string' ? trim(args.ip) : '';
	let mask = type(args.mask) == 'string' ? trim(args.mask) : '';
	if (ip != '' || mode != 'ap') {
		let range = subnet(ip, mask);
		if (range.error)
			return range;
		if (conflicts(range, top.interfaces, top.lan['.name'], runtime, top.wan['.name'], mode))
			return { error: 'overlap' };
	} else {
		mask = '';
	}

	let user = args.username ?? '';
	let pass = args.password ?? '';
	if (mode == 'pppoe' && (user != '' || pass != '' || !top.wan.username || !top.wan.password)) {
		if (type(user) != 'string' || type(pass) != 'string' || !length(trim(user)) ||
		    !length(pass) || length(user) > 128 || length(pass) > 128 ||
		    match(user, /[[:cntrl:]]/) || match(pass, /[[:cntrl:]]/))
			return { error: 'credentials' };
		return { mode, ip, mask, user, pass };
	}
	return { mode, ip, mask };
}

function makeEdits(top, draft) {
	let edits = [];
	let ap = draft.mode == 'ap';
	let lanName = top.lan['.name'];
	let wanName = top.wan['.name'];
	let bridgeId = top.bridge['.name'];
	let dhcpId = top.dhcp['.name'];
	let wan6Name = top.wan6?.['.name'];
	let automatic = ap && !draft.ip;

	function patch(packageName, section, changes) {
		let patchSet = {};
		let remove = [];
		for (let key in changes) {
			if (sprintf('%J', changes[key]) == sprintf('%J', section[key]))
				continue;
			if (changes[key] == null)
				push(remove, key);
			else
				patchSet[key] = changes[key];
		}
		if (length(patchSet))
			push(edits, { method: 'set', config: packageName, section: section['.name'], values: patchSet });
		if (length(remove))
			push(edits, { method: 'delete', config: packageName, section: section['.name'], options: remove });
	}

	let lanValues = { proto: automatic ? 'dhcp' : 'static',
		ipaddr: automatic ? null : draft.ip, netmask: automatic ? null : draft.mask };
	if (!automatic && top.lan.proto == 'static' && draft.ip == top.lanAddress.ip &&
	    draft.mask == top.lanAddress.mask) {
		delete lanValues.ipaddr;
		delete lanValues.netmask;
	}
	if (ap && !top.record) {
		let apPorts = [ ...top.ports, top.uplink ];
		let previousDhcp = {};
		for (let key in dhcpOptions)
			previousDhcp[key] = top.dhcp[key];
		let record = { wan: wanName, lan: lanName, bridge: top.bridge.name, dhcp: dhcpId,
			uplink: top.uplink, previous_ip: top.lanAddress.ip, previous_mask: top.lanAddress.mask,
			dhcp_values: sprintf('%J', previousDhcp), ap_ports: sprintf('%J', apPorts) };
		if (wan6Name) {
			record.wan6 = wan6Name;
			record.wan6_device = top.wan6.device;
		}
		push(edits, { method: 'add', config: 'network', type: 'mtkw_netmode', name: apRecord, values: record });
		patch('network', top.bridge, { ports: apPorts });
		patch('network', top.wan, { proto: 'none', device: null });
		if (wan6Name)
			patch('network', top.wan6, { proto: 'none', device: null });
		patch('dhcp', top.dhcp, apDhcp);
	}
	if (!ap) {
		let wanValues = { proto: draft.mode, device: top.uplink };
		if (draft.mode == 'pppoe' && wan6Name && top.wan6.disabled != '1' && top.wan6.auto != '0') {
			wanValues.ipv6 = '1';
			patch('network', top.wan6, { proto: 'dhcpv6', device: '@' + wanName });
		} else if (top.record && wan6Name) {
			patch('network', top.wan6, { proto: 'dhcpv6', device: top.record.wan6_device });
		}
		if (draft.user) {
			wanValues.username = draft.user;
			wanValues.password = draft.pass;
		}
		patch('network', top.wan, wanValues);
		if (top.record) {
			let saved = json(top.record.dhcp_values);
			let dhcpValues = {};
			for (let key in dhcpOptions)
				dhcpValues[key] = saved[key];
			patch('dhcp', top.dhcp, dhcpValues);
			patch('network', top.bridge, { ports: filter(top.ports, port => port != top.uplink) });
			push(edits, { method: 'delete', config: 'network', section: apRecord });
		}
	}
	patch('network', top.lan, lanValues);
	return { edits, lan: lanName, device: top.lan.device, mode: draft.mode, ip: draft.ip,
		wan: wanName, uplink: top.uplink, lanZone: top.lanZone, wanZone: top.wanZone,
		previous: { mode: top.mode, ip: top.lan.proto == 'static' ? top.lanAddress.ip : '' } };
}

export { discover, checkedInput, makeEdits };
