// Zones tab: every zone in the selection with its statistics. Click a row to highlight that zone in the timeline.

import { bindSort, sortableHead } from "./dock.js";
import { colorForZone, escapeHtml, formatCount, formatMs, percent, quantile } from "./format.js";

const COLUMNS = [
	{ key: "name", label: "Zone" },
	{ key: "calls", label: "Calls", numeric: true },
	{ key: "perFrame", label: "Per tick", numeric: true },
	{ key: "total", label: "Total", numeric: true },
	{ key: "avg", label: "Average", numeric: true },
	{ key: "p95", label: "95th", numeric: true },
	{ key: "max", label: "Max", numeric: true },
	{ key: "share", label: "Of the time", numeric: true }
];

export const zonesTab = {
	id: "zones",
	title: "Zones",
	sort: { key: "total", desc: true },
	filter: "",

	mount(pane, context) {
		pane.innerHTML = "<div class=\"toolbar\"><input type=\"search\" placeholder=\"Filter zones\" class=\"filter\">"
			+ "<span class=\"muted toolbar-note\"></span></div><div class=\"scroll\"><table class=\"grid\"></table></div>";
		const input = pane.querySelector(".filter");
		input.addEventListener("input", () => {
			this.filter = input.value.trim().toLowerCase();
			this.update(pane, this.context);
		});
		const table = pane.querySelector("table");
		bindSort(table, this.sort, () => this.update(pane, this.context));
		table.addEventListener("click", (event) => {
			const row = event.target.closest("tr[data-name]");
			if (!row) return;
			const view = this.context.view;
			view.highlightZone = view.highlightZone === row.dataset.name ? null : row.dataset.name;
			view.changed();
		});
	},

	update(pane, context) {
		this.context = context;
		const { session, frames, view } = context;
		const table = pane.querySelector("table");
		const note = pane.querySelector(".toolbar-note");
		if (!session) {
			table.innerHTML = "";
			return;
		}
		const byId = new Map();
		let wall = 0;
		let framesWithZones = 0;
		for (const frame of frames) {
			if (frame.durUs) wall += frame.durUs;
			if (!frame.zones) continue;
			framesWithZones++;
			for (const zone of frame.zones) {
				let row = byId.get(zone[0]);
				if (!row) {
					row = { id: zone[0], name: session.zoneName(zone[0]), durations: [] };
					byId.set(zone[0], row);
				}
				row.durations.push(zone[3]);
			}
		}
		const rows = [];
		for (const row of byId.values()) {
			if (this.filter && row.name.toLowerCase().indexOf(this.filter) < 0) continue;
			const sorted = row.durations.sort((a, b) => a - b);
			let total = 0;
			for (const value of sorted) total += value;
			rows.push({
				name: row.name,
				calls: sorted.length,
				perFrame: framesWithZones ? sorted.length / framesWithZones : 0,
				total,
				avg: total / sorted.length,
				p95: quantile(sorted, 0.95),
				max: sorted[sorted.length - 1],
				share: wall ? total / wall : 0
			});
		}
		const key = this.sort.key;
		rows.sort((a, b) => {
			const order = key === "name" ? a.name.localeCompare(b.name) : a[key] - b[key];
			return this.sort.desc ? -order : order;
		});
		note.textContent = framesWithZones + " ticks | " + rows.length + " zones";
		table.innerHTML = sortableHead(COLUMNS, this.sort) + "<tbody>" + rows.map((row) => "<tr data-name=\"" + escapeHtml(row.name) + "\" class=\"clickable"
			+ (view.highlightZone === row.name ? " active" : "") + "\">"
			+ "<td><span class=\"swatch\" style=\"background:" + colorForZone(row.name) + "\"></span>" + escapeHtml(row.name) + "</td>"
			+ "<td class=\"num\">" + formatCount(row.calls) + "</td><td class=\"num\">" + row.perFrame.toFixed(1) + "</td>"
			+ "<td class=\"num\">" + formatMs(row.total) + "</td><td class=\"num\">" + formatMs(row.avg, 3) + "</td>"
			+ "<td class=\"num\">" + formatMs(row.p95, 3) + "</td><td class=\"num\">" + formatMs(row.max, 3) + "</td>"
			+ "<td class=\"num\"><span class=\"meter\"><span style=\"width:" + Math.min(100, row.share * 100).toFixed(1) + "%\"></span></span>" + percent(row.share, 1) + "</td>"
			+ "</tr>").join("") + "</tbody>";
		if (!rows.length) table.innerHTML += "<tbody><tr><td class=\"empty\" colspan=\"8\">Nothing in the selection took long enough to measure.</td></tr></tbody>";
	}
};
