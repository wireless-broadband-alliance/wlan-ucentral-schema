import * as fs from 'fs';
import * as libubus from 'ubus';
import * as network_module from './network.uc';

let finger_config = global.uci.get_all("state", "fingerprint");
let finger_state = json(fs.readfile('/tmp/finger.state') || '{}');
let fingerprint;
let finger_wan = [];

/*
 * ufpd refreshes every plugin inline from its own event loop, so one stuck
 * dependency stops it answering at all and a caller inherits the 30 s ubus
 * default. This body runs during state.uc's import, outside
 * safe_global_assign() and its try/catch, so a throw here aborts the whole
 * state run. Bound the wait and fall back to an empty table, which is what
 * ufpd returns when it has nothing. 5 s clears a healthy call (about 2.1 s
 * while plugin_mdns retries) and stays far below the state interval.
 */
const FINGERPRINT_TIMEOUT = 5;

function fetch_fingerprint() {
	let conn, res;

	/* No finally in this ucode; the short lived process releases conn on exit. */
	try {
		conn = libubus.connect(null, FINGERPRINT_TIMEOUT);
		res = conn?.call("fingerprint", "fingerprint", {
			age: +(finger_config?.min_age || 0),
			raw: (finger_config?.mode == 'raw')
		});
		conn?.disconnect();
	} catch (e) {
		warn("fingerprint: ubus call failed: " + e.message + "\n");
	}

	return res || {};
}

/*
 * Telemetry consumers do not read fingerprints, and this call is not cheap:
 * ufpd's fingerprint method refreshes its plugins inline, and plugin_mdns
 * retries with a blocking one second sleep while a handled mDNS service has
 * no host (2.02 s measured on a lab AP that sees an unresolved _ipp._tcp
 * service). Leave fingerprint unset on a telemetry run: that also stops
 * save_state() from writing /tmp/finger.state, and keeps the .reported
 * stamps for the periodic state message, which is the one the controller
 * reads client names from.
 *
 * Raw mode is the exception: there the telemetry message carries the data
 * itself, because save_state() copies the whole table into
 * state.fingerprint, so a consumer of a raw telemetry stream would lose
 * what it already receives today. Keep fetching for that mode.
 *
 * Test the flag for truthiness rather than for false: this module body runs
 * while state.uc imports it, which happens before state.uc defaults
 * global.telemetry to false, so on a periodic run it is still unset here.
 */
let want_fingerprint = finger_config?.mode != 'polled' &&
	(!global.telemetry || finger_config?.mode == 'raw');
if (want_fingerprint)
	fingerprint = fetch_fingerprint();


if (!+finger_config?.allow_wan) 
	for (let k in global.uci.get("event", "config", "wan_port"))
		push(finger_wan, network_module.lookup_port(k, global.select_ports));

let now = time();
if (fingerprint) {
	for (let mac in fingerprint) {
		if (!finger_state[mac])
			finger_state[mac] = { reported: 0 };
		finger_state[mac].seen = now;
	}

	for (let mac, data in finger_state)
		if ((now - data.seen) > (+finger_config?.max_age || 600))
			delete finger_state[mac];
}

export function get_fingerprint_for_mac(mac, ports) {
	/*
	 * A telemetry run gathered no fingerprint data, so there is nothing to
	 * index below, and stamping .reported here would hide the client's
	 * fingerprint from the periodic state message for up to
	 * state.fingerprint.period seconds.
	 */
	if (global.telemetry)
		return null;
	if (finger_config?.mode != 'final')
		return null;
	if (!fingerprint[mac])
		return null;
	if (ports)
		for (let port in finger_wan)
			if (port in ports)
				return 0;
	if ((time() - finger_state[mac].reported || 0) < (+finger_config.period || 0))
		return null;
	finger_state[mac].reported = time();
	return fingerprint[mac];
};

export function save_state(state) {
	if (fingerprint) {
		switch(finger_config?.mode) {
		case 'raw':
			state.fingerprint = fingerprint;
			break;
		case 'final':
			fs.writefile('/tmp/finger.state', finger_state);
			break;
		}
	}
};
