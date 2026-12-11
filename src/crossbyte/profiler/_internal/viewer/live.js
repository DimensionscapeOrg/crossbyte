// The connection to the program that served this page: which runtimes it is profiling, and their ticks as they
// are recorded.
//
// GET <page>/runtimes -> [{id, startedAtMs}]
// GET <page>/trace?runtime=ID&after=TICK -> that runtime's ticks after TICK, as a trace

const POLL_MS = 250;
const RUNTIMES_MS = 1000;
// An answer this long was cut short: there is more to ask for at once.
const MORE_CHARS = 120000;

export class LiveSource extends EventTarget {
	constructor(store, available) {
		super();
		this.store = store;
		this.available = available;
		this.base = location.pathname.replace(/\/$/, "");
		this.paused = false;
		this.connected = false;
		this.runtimes = new Map();
	}

	start() {
		if (!this.available) return;
		this.refresh();
		setInterval(() => this.refresh(), RUNTIMES_MS);
		setInterval(() => this.poll(), POLL_MS);
	}

	setPaused(value) {
		this.paused = value;
		this.emit();
	}

	async refresh() {
		try {
			const listed = JSON.parse(await this.get("/runtimes"));
			const seen = new Map();
			for (const entry of listed) {
				const key = entry.id + "@" + entry.startedAtMs;
				seen.set(key, this.runtimes.get(key) || { id: entry.id, after: -1, inFlight: false });
			}
			this.runtimes = seen;
			this.connected = true;
			this.store.keepLive(new Set(seen.keys()));
		} catch (_error) {
			this.connected = false;
		}
		this.emit();
	}

	poll() {
		if (this.paused) return;
		for (const runtime of this.runtimes.values()) this.read(runtime);
	}

	async read(runtime) {
		if (runtime.inFlight) return;
		runtime.inFlight = true;
		let more = false;
		try {
			const text = await this.get("/trace?runtime=" + encodeURIComponent(runtime.id) + "&after=" + runtime.after);
			const session = this.store.ingestText(text, "live");
			if (session && session.lastFrame) runtime.after = session.lastFrame.index;
			more = text.length >= MORE_CHARS;
		} catch (_error) {}
		runtime.inFlight = false;
		if (more && !this.paused) setTimeout(() => this.read(runtime), 0);
	}

	async get(path) {
		const response = await fetch(this.base + path, { cache: "no-store" });
		if (!response.ok) throw new Error(path + " returned " + response.status);
		return response.text();
	}

	emit() {
		this.dispatchEvent(new Event("change"));
	}
}
