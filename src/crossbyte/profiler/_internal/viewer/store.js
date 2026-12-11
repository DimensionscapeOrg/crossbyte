// Sessions and ticks. Every record the viewer reads, live or from a file, goes through `Store.ingestText`.
//
// A session is one profiler's run, begun by a `runtime/session_start` record, which names the parts of a tick
// and the zones. Each `tick/frame` record after it is one tick: how long it was, what each part took, what was
// counted, and the zones in it.

import { setPhases } from "./format.js";

const MAX_FRAMES = 20000;

let nextSessionId = 1;

export class Session {
	constructor(runtimeId, source) {
		this.id = "s" + nextSessionId++;
		this.runtimeId = runtimeId || "runtime";
		this.source = source;
		this.status = source === "live" ? "live" : "loaded";
		this.startedAtMs = null;
		this.target = "";
		this.phases = [];
		this.counters = [];
		this.zoneNames = [];
		this.header = "";
		this.frames = [];
		this.frameMap = new Map();
	}

	get lastFrame() {
		return this.frames.length ? this.frames[this.frames.length - 1] : null;
	}

	frame(index) {
		return this.frameMap.get(index) || null;
	}

	/** Position of tick `index` in `frames`, or of the nearest one after it. */
	position(index) {
		let low = 0;
		let high = this.frames.length;
		while (low < high) {
			const mid = (low + high) >> 1;
			if (this.frames[mid].index < index) low = mid + 1;
			else high = mid;
		}
		return low;
	}

	/** Ticks with index in [from, to], inclusive. */
	range(from, to) {
		if (from > to) [from, to] = [to, from];
		return this.frames.slice(this.position(from), this.position(to + 1));
	}

	add(frame) {
		const last = this.lastFrame;
		this.frameMap.set(frame.index, frame);
		if (!last || last.index < frame.index) this.frames.push(frame);
		else this.frames.splice(this.position(frame.index), 0, frame);
		if (this.frames.length > MAX_FRAMES) {
			for (const removed of this.frames.splice(0, this.frames.length - MAX_FRAMES)) this.frameMap.delete(removed.index);
		}
	}

	zoneName(id) {
		return this.zoneNames[id - 1] || ("zone " + id);
	}

	/** Takes a `session_start`, which comes again with more names in it as zones are met. */
	describe(payload, line) {
		this.header = line;
		this.target = payload.target || "";
		this.phases = (payload.phases || []).map((entry) => ({ key: entry[0], label: entry[1] }));
		this.counters = payload.counters || [];
		this.zoneNames = payload.names || [];
		setPhases(this.phases);
	}
}

export class Frame {
	constructor(record, line) {
		const payload = record.payload || {};
		this.index = Number(record.frame);
		this.line = line;
		this.tsUs = Number(record.tsUs);
		this.durUs = Number(payload.durUs) || 0;
		this.budgetUs = Number(payload.budgetUs) || 0;
		this.phases = payload.phases || [];
		this.counts = payload.counts || [];
		this.heap = payload.heap != null ? Number(payload.heap) : null;
		this.zones = payload.zones || [];
		this.dropped = Number(payload.dropped) || 0;
		this.workUs = this.phases.reduce((sum, value) => sum + value, 0);
	}

	get startUs() {
		return this.tsUs - this.durUs;
	}

	get endUs() {
		return this.tsUs;
	}

	get idleUs() {
		return Math.max(0, this.durUs - this.workUs);
	}

	/** Whether its work took more than the tick it had. */
	get over() {
		return this.budgetUs > 0 && this.workUs > this.budgetUs;
	}
}

export class Store extends EventTarget {
	constructor() {
		super();
		this.sessions = [];
	}

	/** Reads NDJSON text. `source` is "live" or "file". Returns the session it was of. */
	ingestText(text, source) {
		let session = null;
		for (const raw of String(text || "").split("\n")) {
			const line = raw.trim();
			if (!line) continue;
			let record;
			try {
				record = JSON.parse(line);
			} catch (_error) {
				continue;
			}
			if (!record || typeof record !== "object") continue;
			if (record.stream === "runtime" && record.kind === "session_start") {
				session = this.begin(record, source, line);
			} else if (session && record.stream === "tick" && record.kind === "frame" && Number.isFinite(Number(record.frame))) {
				if (!session.frame(Number(record.frame))) session.add(new Frame(record, line));
			}
		}
		if (session) this.changed();
		return session;
	}

	begin(record, source, line) {
		const payload = record.payload || {};
		const runtimeId = String(record.runtimeId);
		const startedAtMs = Number(payload.startedAtMs) || 0;
		let session = this.sessions.find((entry) => entry.source === source && entry.runtimeId === runtimeId && entry.startedAtMs === startedAtMs);
		if (!session) {
			session = new Session(runtimeId, source);
			session.startedAtMs = startedAtMs;
			this.sessions.push(session);
		}
		session.describe(payload, line);
		return session;
	}

	/** Marks the live sessions that are no longer served as ended, given the keys of those that are. */
	keepLive(keys) {
		let changed = false;
		for (const session of this.sessions) {
			if (session.source !== "live") continue;
			const status = keys.has(session.runtimeId + "@" + session.startedAtMs) ? "live" : "ended";
			if (session.status !== status) {
				session.status = status;
				changed = true;
			}
		}
		if (changed) this.changed();
	}

	remove(session) {
		this.sessions = this.sessions.filter((entry) => entry !== session);
		this.changed();
	}

	changed() {
		this.dispatchEvent(new Event("change"));
	}
}

/** A session as NDJSON, as the profiler gave it, so it loads back the same way. */
export function serializeSession(session) {
	return [session.header, ...session.frames.map((frame) => frame.line)].join("\n") + "\n";
}
