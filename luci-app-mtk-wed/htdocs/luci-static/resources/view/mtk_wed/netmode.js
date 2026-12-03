/* SPDX-License-Identifier: Apache-2.0 */
'use strict';
'require view';
'require rpc';
'require view.mtk_wed.ui as aui';

var getState = rpc.declare({ object: 'luci.mtk_netmode', method: 'getState' });
var apply = rpc.declare({ object: 'luci.mtk_netmode', method: 'apply',
	params: [ 'revision', 'mode', 'ip', 'mask', 'username', 'password', 'code' ] });
var confirm = rpc.declare({ object: 'luci.mtk_netmode', method: 'confirm', params: [ 'code' ] });
var rollback = rpc.declare({ object: 'luci.mtk_netmode', method: 'rollback', params: [ 'code' ] });

var modes = [
	[ 'ap', '↔', _('AP mode'), _('Bridge the uplink to the LAN. The upstream router provides DHCP.') ],
	[ 'dhcp', '⇄', _('DHCP router'), _('Obtain the WAN address automatically and provide NAT and DHCP.') ],
	[ 'pppoe', '⚿', _('PPPoE dial-up'), _('Connect with your broadband credentials and provide NAT and DHCP.') ]
];
var errors = {
	address: _('Enter a usable LAN IPv4 address.'),
	mask: _('Enter a contiguous IPv4 subnet mask between /1 and /30.'),
	credentials: _('Enter a complete PPPoE username and password.'),
	overlap: _('The LAN subnet overlaps another interface or the current WAN subnet.'),
	topology: _('The current WAN, LAN, or firewall topology requires manual configuration.'),
	unsafe_ap: _('This uplink cannot be added to the LAN bridge safely. Routing modes may still be available.'),
	busy: _('Another settings change is in progress. Refresh and try again.'),
	stale: _('The configuration changed. Refresh and review your settings again.'),
	reconnecting: _('Waiting for the LAN, uplink and network services. Try again after reconnecting.'),
	expired: _('This network transaction has ended. Refresh to see the current settings.'),
	code: _('The confirmation code is incorrect.'),
	apply_failed: _('The network change failed and the previous configuration was restored.'),
	rollback_unverified: _('The previous configuration could not be verified. Check the network settings in LuCI.'),
	denied: _('This account can view the network mode only.'),
	unavailable: _('Network mode status is unavailable. Refresh to try again.'),
	invalid: _('The network settings are invalid.'),
	mode: _('Select a network mode.')
};

function modeName(id) {
	var match = modes.find(function(item) { return item[0] === id; });
	return match ? match[2] : _('Unknown mode');
}

function input(name, id, props) {
	var attrs = Object.assign({ id: 'mtkw-netmode-' + id, type: 'text' }, props);
	var field = E('input', attrs);
	return { field: field, node: E('div', { 'class': 'mtn-field' }, [
		E('label', { 'for': attrs.id }, name), field
	]) };
}

function control(label, className, handler) {
	return E('button', { type: 'button', 'class': 'mtn-button ' + (className || ''), click: handler }, label);
}

function randomCode() {
	return Array.from(window.crypto.getRandomValues(new Uint8Array(16)), function(value) {
		return ('0' + value.toString(16)).slice(-2);
	}).join('');
}

function validate(mode, ip, mask, user, password, hasCredentials) {
	function ipv4(value) {
		var parts = value.split('.');
		if (parts.length !== 4 || parts.some(function(x) { return !/^(0|[1-9][0-9]{0,2})$/.test(x) || +x > 255; }))
			return null;
		return parts.reduce(function(sum, value) { return sum * 256 + Number(value); }, 0);
	}
	if (!mode)
		return 'mode';
	if (mode !== 'ap' || ip) {
		var number = ipv4(ip);
		var netmask = ipv4(mask);
		if (number == null || number < 0x01000000 || number >= 0xe0000000 ||
		    (number >>> 24) === 127 || (number >>> 16) === 0xa9fe)
			return 'address';
		if (netmask == null || netmask < 0x80000000 || netmask > 0xfffffffc)
			return 'mask';
		var hostMask = 0xffffffff - netmask;
		if (hostMask & (hostMask + 1))
			return 'mask';
		var host = number & hostMask;
		if (!host || host === hostMask)
			return 'address';
	}
	if (mode === 'pppoe' && (user || password || !hasCredentials) && (!user.trim() || !password))
		return 'credentials';
	return null;
}

return view.extend({
	handleSaveApply: null,
	handleSave: null,
	handleReset: null,

	load: function() {
		return getState().catch(function() { return { error: 'unavailable' }; });
	},

	render: function(initial) {
		aui.ensureCss();
		if (!document.getElementById('mtkw-netmode-css')) {
			document.head.appendChild(E('link', {
				id: 'mtkw-netmode-css', rel: 'stylesheet',
				href: L.resource('view/mtk_wed/netmode.css')
			}));
		}

		var state = {};
		var draftMode;
		var routeIp;
		var routeMask;
		var editing = false;
		var savedDraft;
		var sending = false;
		var countdown;
		var polling = false;
		var deadline = 0;
		var draftVersion;
		var root;
		var message = E('span', { role: 'status', 'aria-live': 'polite' });
		var updated = E('span', { 'class': 'mtn-timestamp' });
		var phase = E('span', { 'class': 'mtn-timestamp' });
		var currentMode = E('span', { 'class': 'mtn-chip' });
		var linkState = E('span', { 'class': 'mtn-chip' });
		var statusValues = [ E('dd'), E('dd'), E('dd'), E('dd') ];
		var options = {};
		var hint = E('p', { 'class': 'mtn-hint' });
		var ip = input(_('LAN IP'), 'ip', { inputmode: 'decimal', maxlength: 15 });
		var mask = input(_('Subnet mask'), 'mask', { inputmode: 'decimal', maxlength: 15 });
		var username = input(_('PPPoE username'), 'username', { autocomplete: 'off', maxlength: 128 });
		var password = input(_('PPPoE password'), 'password', { type: 'password', autocomplete: 'new-password', maxlength: 128 });
		var proof = input(_('Confirmation code'), 'proof', { maxlength: 32, autocomplete: 'off', spellcheck: 'false' });
		var modalProof = input(_('Confirmation code'), 'modal-proof', { readonly: 'readonly' });
		var modalSummary = E('p');
		var modalAp = E('p', {}, _('In AP mode, the uplink becomes part of the LAN and uses the LAN firewall policy.'));
		var modalButton = control(_('Confirm apply'), 'mtn-primary', send);
		var modal = E('dialog', { 'class': 'mtn-dialog', 'aria-labelledby': 'mtkw-netmode-confirm-title' }, [
			E('h3', { id: 'mtkw-netmode-confirm-title' }, _('Confirm network mode change')),
			modalSummary,
			modalAp,
			E('p', {}, _('Copy this code before applying. After reconnecting, open Network Mode and enter the code to keep the change. Unconfirmed changes are rolled back after two minutes.')),
			modalProof.node,
			E('div', { 'class': 'mtn-buttons' }, [
				control(_('Cancel'), '', function() { modal.close(); }), modalButton
			])
		]);
		var keepButton = control(_('Keep settings'), 'mtn-primary', function() { resolve(confirm); });
		var undoButton = control(_('Roll back now'), 'mtn-danger', function() { resolve(rollback); });
		var pendingPanel = E('section', { 'class': 'mtn-panel mtn-pending', hidden: 'hidden' }, [
			E('h3', {}, _('Confirm the new connection')),
			phase,
			E('p', {}, _('If the management address changed, reconnect at the new address. For AP with automatic addressing, look up the address in the upstream DHCP leases.')),
			proof.node,
			E('div', { 'class': 'mtn-buttons' }, [ keepButton, undoButton ])
		]);
		var submit = control(_('Save and apply'), 'mtn-primary', openConfirmation);
		var save = control(_('Save'), '', function() {
			if (check()) {
				savedDraft = formDraft();
				display(_('Draft saved in this tab. The router is unchanged.'), 'success');
			}
		});
		var reset = control(_('Reset'), 'mtn-danger', function() { refresh(true); });
		var eye = control(_('Show password'), 'mtn-eye', function() {
			var visible = password.field.type === 'password';
			password.field.type = visible ? 'text' : 'password';
			eye.textContent = visible ? _('Hide password') : _('Show password');
			eye.setAttribute('aria-pressed', String(visible));
		});
		eye.setAttribute('aria-pressed', 'false');
		password.node.appendChild(eye);

		function display(text, tone) {
			message.textContent = text || '';
			message.className = tone || '';
		}

		function report(result) {
			display(errors[result.error] || errors.unavailable, 'error');
		}

		function pending() {
			return state.phase === 'pending' || state.phase === 'applying';
		}

		function updateCountdown() {
			if (!root || !root.isConnected) {
				window.clearInterval(countdown);
				countdown = null;
				return;
			}
			if (pending()) {
				var seconds = Math.max(0, Math.ceil((deadline - Date.now()) / 1000));
				phase.textContent = (state.targetIp || _('Automatic management address')) + ' · ' +
					_('Seconds remaining') + ' ' + seconds;
				if (seconds)
					return;
			}
			if (!polling && !sending) {
				polling = true;
				refresh(false).finally(function() { polling = false; });
			}
		}

		function redraw() {
			var isPending = pending();
			var needsPolling = isPending || state.phase === 'restoring';
			var disabled = sending || !state.canWrite || !state.configurable || isPending;
			var formDisabled = disabled || !draftMode;
			modes.forEach(function(item) {
				var option = options[item[0]];
				var selected = draftMode === item[0];
				option.node.disabled = disabled || (item[0] === 'ap' && !state.canAp);
				option.node.setAttribute('aria-pressed', String(selected));
				option.current.hidden = state.mode !== item[0];
				option.mark.textContent = selected ? '✓' : '';
			});
			ip.field.disabled = formDisabled;
			mask.field.disabled = formDisabled || (draftMode === 'ap' && !ip.field.value.trim());
			username.field.disabled = password.field.disabled = eye.disabled = formDisabled || draftMode !== 'pppoe';
			submit.disabled = save.disabled = formDisabled;
			reset.disabled = sending || isPending;
			keepButton.disabled = undoButton.disabled = sending || !state.canWrite;
			pendingPanel.hidden = !isPending || !state.canWrite;
			hint.textContent = draftMode === 'ap'
				? _('Leave LAN IP empty to obtain the management address from upstream DHCP.')
				: (draftMode === 'pppoe' && state.hasCredentials
					? _('Leave both PPPoE fields empty to reuse the saved credentials.')
					: _('The LAN IP is the gateway in router modes.'));
			if (state.configurable && !state.canAp)
				hint.textContent += ' ' + _('AP is unavailable for the detected bridge or uplink.');
			currentMode.textContent = modeName(state.mode);
			linkState.textContent = state.mode === 'ap' ? (state.up ? _('Bridge connected') : _('Bridge disconnected')) :
				(state.up ? _('WAN connected') : _('WAN disconnected'));
			linkState.classList.toggle('mtn-online', !!state.up);
			[ state.model, state.hostname, state.ip, state.mode === 'ap' ? _('Bridge mode') :
				[ state.wanIp, state.wanIp6 ].filter(Boolean).join(' · ') ].forEach(function(value, i) {
				statusValues[i].textContent = value || '—';
			});
			if (needsPolling && !countdown)
				countdown = window.setInterval(updateCountdown, 1000);
			if (isPending) {
				phase.textContent = (state.targetIp || _('Automatic management address')) + ' · ' +
					_('Seconds remaining') + ' ' + Math.max(0, Math.ceil((deadline - Date.now()) / 1000));
			}
			if (!needsPolling && countdown) {
				window.clearInterval(countdown);
				countdown = null;
			}
		}

		function receive(data, replace) {
			if (data.error) {
				report(data);
				return;
			}
			state = data;
			deadline = Date.now() + (data.seconds || 0) * 1000;
			if (replace || !editing) {
				var configured = data.configuredMode || data.mode;
				draftMode = modes.some(function(item) { return item[0] === configured; }) ? configured : null;
				draftVersion = data.revision;
				ip.field.value = data.configIp || '';
				mask.field.value = data.configMask || '';
				routeIp = data.returnIp || data.configIp || '';
				routeMask = data.returnMask || data.configMask || '';
				username.field.value = password.field.value = '';
				password.field.type = 'password';
				eye.textContent = _('Show password');
				eye.setAttribute('aria-pressed', 'false');
				editing = false;
				savedDraft = null;
			}
			updated.textContent = new Date().toLocaleTimeString();
			if (data.reason)
				report({ error: data.reason });
			else if (data.phase === 'rolled_back')
				display(_('Previous configuration restored.'), 'success');
			else if (data.phase === 'confirmed')
				display(_('Network settings confirmed.'), 'success');
			else if (!data.canWrite)
				report({ error: 'denied' });
			else if (replace)
				display('');
			redraw();
		}

		function refresh(replace) {
			return getState().then(function(result) {
				receive(result, replace);
			}).catch(function() { report({ error: 'unavailable' }); });
		}

		function edited() {
			editing = true;
			display(savedDraft === formDraft() ? _('Draft saved in this tab. The router is unchanged.') : _('Unsaved changes'));
			redraw();
		}

		function formDraft() {
			return JSON.stringify([ draftMode, ip.field.value.trim(), mask.field.value.trim() ]);
		}

		function choose(mode) {
			if (mode === draftMode)
				return;
			if (mode === 'ap') {
				routeIp = ip.field.value;
				routeMask = mask.field.value;
				ip.field.value = '';
			} else if (draftMode === 'ap') {
				ip.field.value = routeIp;
				mask.field.value = routeMask;
			}
			draftMode = mode;
			if (mode !== 'pppoe') {
				username.field.value = password.field.value = '';
				password.field.type = 'password';
				eye.textContent = _('Show password');
				eye.setAttribute('aria-pressed', 'false');
			}
			edited();
		}

		function check() {
			var error = validate(draftMode, ip.field.value.trim(), mask.field.value.trim(),
				username.field.value, password.field.value, state.hasCredentials);
			if (error) {
				report({ error: error });
				({ address: ip, mask: mask, credentials: username }[error] || ip).field.focus();
			}
			return !error;
		}

		function openConfirmation() {
			if (!check())
				return;
			modalProof.field.value = randomCode();
			modalSummary.textContent = modeName(state.mode) + ' → ' + modeName(draftMode) + ' · ' +
				(ip.field.value.trim() || _('Automatic management address'));
			modalAp.hidden = draftMode !== 'ap';
			modal.showModal();
			modalProof.field.select();
		}

		function send() {
			var code = modalProof.field.value;
			var mode = draftMode;
			var target = ip.field.value.trim();
			var nextProof = proof.field;
			modal.close();
			nextProof.value = code;
			sending = true;
			redraw();
			display(_('Applying network settings. The connection may drop.'));
			function track(seconds) {
				deadline = Date.now() + seconds * 1000;
				state.phase = 'pending';
				state.targetIp = target;
				username.field.value = password.field.value = '';
				editing = false;
				display(_('Reconnect and confirm the network settings.'), 'success');
			}
			apply(draftVersion, mode, target, mask.field.value.trim(), username.field.value, password.field.value, code)
				.then(function(result) {
					if (result.error)
						report(result);
					else if (result.result === 'unchanged')
						display(_('The router already uses these settings.'), 'success');
					else
						track(result.seconds);
				}).catch(function() { track(120); })
				.finally(function() {
					sending = false;
					modalProof.field.value = '';
					redraw();
				});
		}

		function resolve(action) {
			var code = proof.field.value.trim();
			if (!/^[a-f0-9]{32}$/.test(code)) {
				report({ error: 'code' });
				proof.field.focus();
				return;
			}
			sending = true;
			redraw();
			action(code).then(function(result) {
				if (result.error) {
					report(result);
					return;
				}
				proof.field.value = '';
				return refresh(true);
			}).catch(function() { report({ error: 'reconnecting' }); })
				.finally(function() { sending = false; redraw(); });
		}

		var cards = modes.map(function(item) {
			var mark = E('span', { 'class': 'mtn-mark', 'aria-hidden': 'true' });
			var current = E('span', { 'class': 'mtn-current', hidden: 'hidden' }, _('Current'));
			var card = E('button', {
				type: 'button', 'class': 'mtn-option', 'aria-pressed': 'false',
				click: function() { choose(item[0]); }
			}, [
				E('span', { 'class': 'mtn-glyph', 'aria-hidden': 'true' }, item[1]), mark,
				E('span', { 'class': 'mtn-choice-title' }, [ item[2], current ]),
				E('span', { 'class': 'mtn-choice-description' }, item[3])
			]);
			options[item[0]] = { node: card, mark: mark, current: current };
			return card;
		});

		[ ip, mask, username, password ].forEach(function(item) {
			item.field.addEventListener('input', function() {
				if (item === username || item === password)
					savedDraft = null;
				edited();
			});
		});
		var labels = [ _('Device model'), _('Hostname'), _('Management address (LAN)'), _('WAN address') ];
		root = E('div', { 'class': 'mtkw-page mtn' }, [
			E('header', { 'class': 'mtn-header' }, [
				E('h2', {}, _('Network Mode')),
				E('p', {}, _('Choose how this device connects to the upstream network.'))
			]),
			E('section', { 'class': 'mtn-panel' }, [
				E('div', { 'class': 'mtn-row' }, [
					E('h3', {}, _('Current status')),
					E('div', { 'class': 'mtn-buttons' }, [
						updated, control(_('Refresh now'), '', function() { refresh(false); })
					])
				]),
				E('div', { 'class': 'mtn-chips' }, [
					currentMode, linkState,
					E('a', { 'class': 'mtn-chip mtn-soc', href: L.url('admin', 'status', 'mtk_wed') },
						[ _('MediaTek SoC overview'), ' ›' ])
				]),
				E('dl', { 'class': 'mtn-metrics' }, labels.map(function(label, i) {
					return E('div', {}, [ E('dt', {}, label), statusValues[i] ]);
				}))
			]),
			E('section', { 'class': 'mtn-panel' }, [
				E('h3', {}, _('Quick switch')),
				E('p', {}, _('Choose a mode and confirm. Applying a change may briefly disconnect the network.')),
				E('div', { 'class': 'mtn-choices', role: 'group', 'aria-label': _('Network Mode') }, cards),
				E('div', { 'class': 'mtn-fields' }, [
					E('div', { 'class': 'mtn-field-grid' }, [ ip.node, mask.node, username.node, password.node ]),
					hint
				])
			]),
			pendingPanel,
			E('div', { 'class': 'mtn-actions' }, [
				message, E('div', { 'class': 'mtn-buttons' }, [ submit, save, reset ])
			]),
			modal
		]);
		receive(initial, true);
		redraw();
		return root;
	}
});
