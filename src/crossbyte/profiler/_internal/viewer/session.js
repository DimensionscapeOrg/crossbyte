// Runtime tab: what is being profiled, and where it came from.

import { escapeHtml, formatCount, formatMs } from "./format.js";

export const runtimeTab = {
	id: "runtime",
	title: "Runtime",

	mount(pane) {
		pane.innerHTML = "<div class=\"scroll system\"></div>";
	},

	update(pane, context) {
		const { session } = context;
		const host = pane.querySelector(".system");
		if (!session) {
			host.innerHTML = "<p class=\"empty\">Nothing is being profiled yet.</p>";
			return;
		}
		const last = session.lastFrame;
		const facts = [
			["Runtime", session.runtimeId],
			["Target", session.target || "-"],
			["Source", session.source === "live" ? "live" : "saved trace"],
			["Status", session.status],
			["Profiled since", session.startedAtMs ? new Date(session.startedAtMs).toLocaleString() : "-"],
			["Ticks kept here", formatCount(session.frames.length)],
			["Time a tick has", last && last.budgetUs ? formatMs(last.budgetUs) : "up to its host"]
		];
		host.innerHTML = "<dl class=\"stat-grid wide\">" + facts.map((fact) => "<div><dt>" + fact[0] + "</dt><dd>" + escapeHtml(fact[1]) + "</dd></div>").join("") + "</dl>";
	}
};
