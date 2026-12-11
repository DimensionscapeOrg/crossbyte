// Inspector: what the selection means. A focused zone shows that zone across the selection; otherwise the
// selection's work, how it splits into the parts of a tick, what was counted, and memory.

import { IDLE_COLOR, colorForZone, escapeHtml, formatBytes, formatCount, formatMs, formatMsShort, percent, phaseColor, summarize } from "./format.js";

export class Inspector {
	constructor(view, element) {
		this.view = view;
		this.element = element;
		element.addEventListener("click", (event) => {
			const action = event.target.closest("[data-action]");
			if (!action) return;
			if (action.dataset.action === "clear-focus") this.view.setFocus(null);
			if (action.dataset.action === "highlight") {
				const name = action.dataset.name;
				this.view.highlightZone = this.view.highlightZone === name ? null : name;
				this.view.changed();
			}
		});
	}

	render() {
		const session = this.view.session;
		if (!session) {
			this.element.innerHTML = "<div class=\"empty\">Nothing is being profiled yet.</div>";
			return;
		}
		const frames = this.view.selectedFrames();
		const focus = this.view.focus ? this.focusedZone(session) : null;
		this.element.innerHTML = focus ? this.zoneCard(frames, focus) : this.selectionCard(session, frames);
	}

	focusedZone(session) {
		const frame = session.frame(this.view.focus.frameIndex);
		const zone = frame ? frame.zones[this.view.focus.position] : null;
		return zone ? { frame, zone, name: session.zoneName(zone[0]) } : null;
	}

	zoneCard(frames, focus) {
		const durations = [];
		for (const frame of frames) {
			for (const zone of frame.zones) if (zone[0] === focus.zone[0]) durations.push(zone[3]);
		}
		const stats = summarize(durations);
		const highlighted = this.view.highlightZone === focus.name;
		return "<section class=\"card\">"
			+ "<div class=\"card-kicker\">Zone</div>"
			+ "<h2 class=\"card-title\"><span class=\"swatch\" style=\"background:" + colorForZone(focus.name) + "\"></span>" + escapeHtml(focus.name) + "</h2>"
			+ "<div class=\"big\">" + formatMs(focus.zone[3], 3) + "</div>"
			+ "<div class=\"muted\">Tick " + focus.frame.index + " | " + percent(focus.zone[3], focus.frame.workUs) + " of its work</div>"
			+ (stats ? "<h3>Across the selection</h3>" + statGrid([
				["Calls", formatCount(stats.count)], ["Total", formatMs(stats.total)],
				["Average", formatMs(stats.avg, 3)], ["Median", formatMs(stats.p50, 3)],
				["95th", formatMs(stats.p95, 3)], ["Max", formatMs(stats.max, 3)]
			]) : "")
			+ "<div class=\"card-actions\"><button type=\"button\" data-action=\"highlight\" data-name=\"" + escapeHtml(focus.name) + "\">"
			+ (highlighted ? "Stop highlighting" : "Highlight in timeline") + "</button>"
			+ "<button type=\"button\" data-action=\"clear-focus\">Back to selection</button></div>"
			+ "</section>";
	}

	selectionCard(session, frames) {
		if (!frames.length) return "<section class=\"card\"><div class=\"empty\">Waiting for ticks…</div></section>";
		const first = frames[0];
		const last = frames[frames.length - 1];
		const many = frames.length > 1;
		const work = summarize(frames.map((frame) => frame.workUs));
		const totals = session.phases.map(() => 0);
		let wall = 0;
		let idle = 0;
		let over = 0;
		let dropped = 0;
		for (const frame of frames) {
			wall += frame.durUs;
			idle += frame.idleUs;
			dropped += frame.dropped;
			if (frame.over) over++;
			frame.phases.forEach((value, index) => totals[index] += value);
		}
		let html = "<section class=\"card\">"
			+ "<div class=\"card-kicker\">" + (this.view.selection ? "Selection" : "Latest tick") + "</div>"
			+ "<h2 class=\"card-title\">" + (many ? "Ticks " + first.index + " to " + last.index : "Tick " + first.index) + "</h2>"
			+ "<div class=\"big\">" + formatMs(work.avg) + " <small>of work" + (many ? ", avg" : "") + "</small></div>"
			+ "<div class=\"muted\">" + percent(work.total, wall) + " busy"
			+ (last.budgetUs ? " | " + formatMsShort(last.budgetUs) + " to a tick" : "")
			+ (many ? " | " + frames.length + " ticks in " + formatMs(wall, 0) : "") + "</div>";
		if (over) html += "<p class=\"warn note\">" + (many ? over + " of them took" : "It took") + " longer than a tick has.</p>";
		if (many) html += statGrid([["Median", formatMs(work.p50)], ["95th", formatMs(work.p95)], ["Min", formatMs(work.min)], ["Max", formatMs(work.max)]]);

		const rows = session.phases.map((phase, index) => ({ label: phase.label, color: phaseColor(index), us: totals[index] }));
		rows.push({ label: "Waiting", color: IDLE_COLOR, us: idle });
		const sum = rows.reduce((value, row) => value + row.us, 0) || 1;
		const shown = rows.filter((row) => row.us > 0);
		html += "<h3>Where the time went</h3><div class=\"phase-bar\">"
			+ shown.map((row) => "<span style=\"flex:" + row.us + ";background:" + row.color + "\" title=\"" + escapeHtml(row.label) + "\"></span>").join("")
			+ "</div><table class=\"phase-table\">"
			+ shown.map((row) => "<tr><td><span class=\"swatch\" style=\"background:" + row.color + "\"></span>" + escapeHtml(row.label) + "</td><td>"
				+ formatMs(row.us / frames.length, 3) + "</td><td>" + percent(row.us, sum) + "</td></tr>").join("")
			+ "</table>";
		if (dropped) html += "<p class=\"warn note\">" + formatCount(dropped) + " zones were left out: a tick keeps 512.</p>";
		html += "</section>";

		const counts = session.counters.map((label, index) => [label, frames.reduce((value, frame) => value + (frame.counts[index] || 0), 0)]).filter((row) => row[1] > 0);
		if (counts.length) {
			html += "<section class=\"card\"><div class=\"card-kicker\">What ran</div>"
				+ statGrid(counts.map((row) => [escapeHtml(row[0]), formatCount(row[1]) + (many ? " <small class=\"muted\">" + formatCount(row[1] / frames.length) + " a tick</small>" : "")])) + "</section>";
		}
		if (last.heap != null) {
			const heap = [["Heap", formatBytes(last.heap)]];
			if (many && first.heap != null) heap.push(["Change", (last.heap >= first.heap ? "+" : "") + formatBytes(last.heap - first.heap)]);
			html += "<section class=\"card\"><div class=\"card-kicker\">Memory</div>" + statGrid(heap) + "</section>";
		}
		return html;
	}
}

function statGrid(rows) {
	return "<dl class=\"stat-grid\">" + rows.map((row) => "<div><dt>" + row[0] + "</dt><dd>" + row[1] + "</dd></div>").join("") + "</dl>";
}
