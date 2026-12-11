// The viewer: wires the store, the live connection and the panels together.

import { IDLE_COLOR, escapeHtml, formatCount, formatMs, phaseColor } from "./format.js";
import { Store, serializeSession } from "./store.js";
import { LiveSource } from "./live.js";
import { ViewState, tooltip } from "./view.js";
import { FrameStrip } from "./strip.js";
import { Timeline } from "./timeline.js";
import { Inspector } from "./inspector.js";
import { Dock } from "./dock.js";
import { zonesTab } from "./zones.js";
import { memoryTab } from "./memory.js";
import { runtimeTab } from "./session.js";

// A saved report has its traces in the page; a page the program serves asks it for them.
const saved = document.getElementById("trace");
const store = new Store();
const view = new ViewState();
const live = new LiveSource(store, !saved && location.protocol.startsWith("http"));
const $ = (id) => document.getElementById(id);

const strip = new FrameStrip(view, $("strip"), $("minimap"));
const timeline = new Timeline(view, $("timeline"), $("timeline-scroll"));
const inspector = new Inspector(view, $("inspector"));
const tabs = [zonesTab, memoryTab, runtimeTab];
const dock = new Dock(view, $("dock-tabs"), $("dock-body"), tabs);

restoreLayout();

let frameRequested = false;
function scheduleRender() {
	if (frameRequested) return;
	frameRequested = true;
	const run = () => {
		if (!frameRequested) return;
		frameRequested = false;
		renderAll();
	};
	requestAnimationFrame(run);
	// Browsers pause animation frames in hidden tabs; a timer keeps a background viewer current.
	setTimeout(run, 250);
}

store.addEventListener("change", () => {
	pickSession();
	scheduleRender();
});
view.addEventListener("change", scheduleRender);
live.addEventListener("change", scheduleRender);

function pickSession() {
	const sessions = store.sessions;
	if (!sessions.length) {
		view.setSession(null);
		return;
	}
	const current = view.session;
	const firstLive = sessions.find((session) => session.status === "live");
	// Follow a new live session when the one on screen has ended or is gone.
	if (!current || !sessions.includes(current) || (current.status !== "live" && firstLive && firstLive !== current && current.source === "live")) {
		view.setSession(firstLive || sessions[sessions.length - 1]);
	}
}

function renderAll() {
	const session = view.session;
	const frames = view.selectedFrames();
	renderHeader(session);
	strip.draw();
	timeline.draw();
	inspector.render();
	dock.render({ view, session, frames, visible: strip.windowFrames().frames, live });
	renderStatus(session, frames);
}

function renderHeader(session) {
	const select = $("session-select");
	const options = store.sessions.map((entry) => "<option value=\"" + entry.id + "\"" + (entry === session ? " selected" : "") + ">"
		+ escapeHtml(entry.runtimeId + (entry.status === "live" ? " | live" : entry.status === "ended" ? " | ended" : " | file")) + "</option>").join("");
	if (select.dataset.options !== options) {
		select.innerHTML = options || "<option>No sessions</option>";
		select.dataset.options = options;
	}
	select.disabled = !store.sessions.length;

	const pill = $("live-pill");
	let state = "offline";
	let text = live.available ? "Not connected" : "Saved trace";
	if (live.available && live.connected) {
		if (live.paused) {
			state = "paused";
			text = "Paused";
		} else if (session && session.status === "live") {
			state = "live";
			text = "Live " + liveRate(session);
		} else {
			state = "ready";
			text = "Nothing is being profiled";
		}
	}
	pill.className = "pill " + state;
	pill.querySelector(".pill-text").textContent = text;
	$("pause-button").textContent = live.paused ? "Resume" : "Pause";
	$("pause-button").hidden = !live.available;
	$("follow-button").disabled = view.following;

	const legend = session ? session.phases.map((phase, index) => swatch(phaseColor(index), phase.label)).join("") + swatch(IDLE_COLOR, "Waiting") : "";
	if ($("strip-phases").dataset.legend !== legend) {
		$("strip-phases").innerHTML = legend;
		$("strip-phases").dataset.legend = legend;
	}
	for (const button of document.querySelectorAll("#strip-scale [data-scale]")) button.setAttribute("aria-pressed", String(button.dataset.scale === view.stripScale));
	$("save-button").disabled = !session;
	$("remove-button").disabled = !session;
}

function swatch(color, label) {
	return "<span><i style=\"background:" + color + "\"></i>" + escapeHtml(label) + "</span>";
}

function liveRate(session) {
	const frames = session.frames.slice(-60).filter((frame) => frame.durUs);
	if (!frames.length) return "";
	const average = frames.reduce((sum, frame) => sum + frame.durUs, 0) / frames.length;
	return "· " + (1e6 / average).toFixed(0) + " ticks/s";
}

function renderStatus(session, frames) {
	const connection = !live.available ? "A saved trace: Open reads another."
		: !live.connected ? "The program is not answering."
		: live.runtimes.size + (live.runtimes.size === 1 ? " runtime" : " runtimes") + " being profiled";
	$("status-connection").textContent = connection;
	if (session && frames.length) {
		const total = frames.reduce((sum, frame) => sum + (frame.durUs || 0), 0);
		$("status-selection").textContent = (view.selection ? frames.length + " ticks selected" : "Following the newest tick") + " · " + formatMs(total, 1);
	} else {
		$("status-selection").textContent = "";
	}
	$("status-session").textContent = session ? formatCount(session.frames.length) + " ticks kept" : "";
}

// Header actions.
$("session-select").addEventListener("change", (event) => {
	const session = store.sessions.find((entry) => entry.id === event.target.value);
	if (session) view.setSession(session);
});
$("follow-button").addEventListener("click", () => view.follow());
$("strip-scale").addEventListener("click", (event) => {
	const button = event.target.closest("[data-scale]");
	if (!button) return;
	view.stripScale = button.dataset.scale;
	saveLayout();
	view.changed();
});
$("pause-button").addEventListener("click", () => live.setPaused(!live.paused));
$("open-button").addEventListener("click", () => $("file-input").click());
$("file-input").addEventListener("change", (event) => {
	for (const file of event.target.files) openFile(file);
	event.target.value = "";
});
$("save-button").addEventListener("click", () => {
	const session = view.session;
	if (!session) return;
	const blob = new Blob([serializeSession(session)], { type: "application/x-ndjson" });
	const link = document.createElement("a");
	link.href = URL.createObjectURL(blob);
	link.download = (session.runtimeId + "-" + new Date(session.startedAtMs || Date.now()).toISOString().replace(/[:.]/g, "-")) + ".trace.ndjson";
	document.body.appendChild(link);
	link.click();
	link.remove();
	setTimeout(() => URL.revokeObjectURL(link.href), 1000);
});
$("remove-button").addEventListener("click", () => {
	if (view.session) store.remove(view.session);
});

function openFile(file) {
	const reader = new FileReader();
	reader.onload = () => {
		const session = store.ingestText(String(reader.result || ""), "file");
		if (session) view.setSession(session);
	};
	reader.readAsText(file);
}

// Drop a trace file anywhere on the page.
window.addEventListener("dragover", (event) => event.preventDefault());
window.addEventListener("drop", (event) => {
	event.preventDefault();
	for (const file of event.dataTransfer.files) openFile(file);
});

// Keyboard.
window.addEventListener("keydown", (event) => {
	if (event.target.closest("input, select, textarea")) return;
	const session = view.session;
	const frames = view.selectedFrames();
	if (event.key === "ArrowLeft" || event.key === "ArrowRight") {
		if (!session || !frames.length) return;
		event.preventDefault();
		const step = event.key === "ArrowLeft" ? -1 : 1;
		const anchor = view.selection ? (step < 0 ? view.selection.from : view.selection.to) : frames[frames.length - 1].index;
		const position = Math.max(0, Math.min(session.frames.length - 1, session.position(anchor) + step));
		const target = session.frames[position].index;
		if (view.stripEnd == null) view.stripEnd = session.lastFrame.index;
		if (event.shiftKey && view.selection) view.select(Math.min(view.selection.from, target), Math.max(view.selection.to, target));
		else view.select(target, target);
	} else if (event.key === " ") {
		event.preventDefault();
		live.setPaused(!live.paused);
	} else if (event.key === "l" || event.key === "End") {
		view.follow();
	} else if (event.key === "f") {
		view.timeline = null;
		view.changed();
	} else if (event.key === "Escape") {
		view.focus = null;
		view.highlightZone = null;
		view.changed();
	} else if (/^[1-3]$/.test(event.key)) {
		view.setDockTab(tabs[Number(event.key) - 1].id);
	} else if (event.key === "?") {
		$("help").hidden = !$("help").hidden;
	}
});
$("help-button").addEventListener("click", () => {
	$("help").hidden = !$("help").hidden;
});
$("help").addEventListener("click", (event) => {
	if (event.target === $("help") || event.target.closest("[data-close]")) $("help").hidden = true;
});

// Dock splitter.
const splitter = $("splitter");
splitter.addEventListener("mousedown", (event) => {
	event.preventDefault();
	const startY = event.clientY;
	const start = $("dock").getBoundingClientRect().height;
	const move = (moveEvent) => setDockHeight(start - (moveEvent.clientY - startY));
	const up = () => {
		window.removeEventListener("mousemove", move);
		window.removeEventListener("mouseup", up);
		saveLayout();
	};
	window.addEventListener("mousemove", move);
	window.addEventListener("mouseup", up);
});

function setDockHeight(height) {
	const clamped = Math.max(120, Math.min(window.innerHeight - 260, height));
	document.documentElement.style.setProperty("--dock-height", clamped + "px");
}

function saveLayout() {
	try {
		localStorage.setItem("crossbyte.profiler.layout", JSON.stringify({
			dock: $("dock").getBoundingClientRect().height,
			tab: view.dockTab,
			scale: view.stripScale
		}));
	} catch (_error) {}
}

function restoreLayout() {
	try {
		const layout = JSON.parse(localStorage.getItem("crossbyte.profiler.layout") || "null");
		if (layout && layout.dock) setDockHeight(layout.dock);
		if (layout && layout.tab) view.dockTab = layout.tab;
		if (layout && (layout.scale === "work" || layout.scale === "frame")) view.stripScale = layout.scale;
	} catch (_error) {}
}
view.addEventListener("change", () => {
	if (view.dockTab !== restoreLayout.lastTab) {
		restoreLayout.lastTab = view.dockTab;
		saveLayout();
	}
});

window.addEventListener("blur", () => tooltip.hide());
if (saved) {
	const session = store.ingestText(saved.textContent, "file");
	if (session && session.frames.length) {
		// On the tick that did the most, which is likely what it was saved for.
		const slowest = session.frames.reduce((most, frame) => frame.workUs > most.workUs ? frame : most);
		view.select(slowest.index);
	}
}
live.start();
scheduleRender();
