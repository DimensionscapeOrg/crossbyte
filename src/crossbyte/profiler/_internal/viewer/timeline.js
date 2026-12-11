// Timeline: the selected ticks laid out in real time. Zones are drawn where they ran, nested by depth; the ticks
// themselves and what was counted in each (timers, socket events, heap) share the same time axis. Wheel zooms
// around the cursor, dragging pans, clicking a zone focuses it, double-click fits the selection.

import { clamp, colorForZone, escapeHtml, fitText, formatBytes, formatCount, formatMs, formatMsShort, percent } from "./format.js";
import { CanvasSurface, tooltip } from "./view.js";

const GUTTER = 112;
const RULER = 22;
const FRAME_LANE = 24;
const ZONE_ROW = 19;
const COUNTER_LANE = 30;
const LANE_GAP = 6;

const COUNTER_COLORS = ["#14b8a6", "#8b8fd8", "#38bdf8", "#fbbf24", "#f97316"];

function countersOf(session) {
	const counters = session.counters.map((label, index) => ({
		label, color: COUNTER_COLORS[index % COUNTER_COLORS.length], value: (frame) => frame.counts[index] || 0, format: formatCount
	}));
	counters.push({ label: "Heap", color: "#a78bfa", value: (frame) => frame.heap, format: formatBytes });
	return counters;
}

export class Timeline {
	constructor(view, canvas, scroller) {
		this.view = view;
		this.canvas = canvas;
		this.scroller = scroller;
		this.surface = new CanvasSurface(canvas, () => this.draw());
		this.hits = [];
		this.lanes = null;
		this.pan = null;
		this.bind();
	}

	/** Time window in app microseconds: the user's zoom, or the selection fitted with a small margin. */
	window() {
		if (this.view.timeline) return this.view.timeline;
		const frames = this.view.selectedFrames().filter((frame) => frame.startUs != null && frame.endUs != null);
		if (!frames.length) return null;
		const t0 = frames[0].startUs;
		const t1 = frames[frames.length - 1].endUs;
		const margin = (t1 - t0) * 0.02;
		return { t0: t0 - margin, t1: t1 + margin };
	}

	visibleFrames(t0, t1) {
		const session = this.view.session;
		if (!session) return [];
		const frames = session.frames;
		let low = 0;
		let high = frames.length;
		while (low < high) {
			const mid = (low + high) >> 1;
			if (frames[mid].tsUs == null || frames[mid].tsUs < t0) low = mid + 1;
			else high = mid;
		}
		const result = [];
		for (let index = Math.max(0, low - 1); index < frames.length; index++) {
			const frame = frames[index];
			if (frame.startUs == null) continue;
			if (frame.startUs > t1) break;
			if (frame.endUs >= t0) result.push(frame);
		}
		return result;
	}

	draw() {
		const session = this.view.session;
		const win = this.window();
		const width = this.surface.width;
		this.hits = [];
		if (!session || !win) {
			const context = this.surface.begin();
			context.fillStyle = "#56667d";
			context.font = "13px Inter, system-ui, sans-serif";
			context.fillText(session ? "Waiting for ticks…" : "Nothing is being profiled. Call Profiler.start() in the program, or open a trace.", GUTTER, 40);
			return;
		}
		const frames = this.visibleFrames(win.t0, win.t1);
		let maxDepth = 0;
		for (const frame of frames) {
			if (!frame.zones) continue;
			for (const zone of frame.zones) maxDepth = Math.max(maxDepth, zone[1]);
		}
		const counters = countersOf(session).filter((counter) => frames.some((frame) => {
			const value = counter.value(frame);
			return value != null && value !== 0;
		}));
		const zoneTop = RULER + FRAME_LANE + LANE_GAP;
		const zoneHeight = (maxDepth + 1) * ZONE_ROW;
		const counterTop = zoneTop + zoneHeight + LANE_GAP * 2;
		const contentHeight = counterTop + counters.length * (COUNTER_LANE + LANE_GAP) + 4;
		const wanted = Math.max(contentHeight, this.scroller.clientHeight);
		if (Math.abs(parseFloat(this.canvas.style.height || "0") - wanted) > 0.5) {
			this.canvas.style.height = wanted + "px";
			this.surface.measure(false);
		}
		const context = this.surface.begin();
		const height = this.surface.height;
		const span = win.t1 - win.t0;
		const plotWidth = width - GUTTER;
		const xOf = (t) => GUTTER + (t - win.t0) / span * plotWidth;
		this.lanes = { win, zoneTop, zoneHeight, counterTop, counters, xOf };

		context.fillStyle = "#0b1422";
		context.fillRect(GUTTER, 0, plotWidth, height);
		this.drawRuler(context, win, xOf, height);

		// Frames lane.
		context.font = "10px Inter, system-ui, sans-serif";
		context.textBaseline = "middle";
		for (const frame of frames) {
			const x0 = Math.max(GUTTER, xOf(frame.startUs));
			const x1 = Math.min(width, xOf(frame.endUs));
			if (x1 <= x0) continue;
			const over = frame.over ? "#7f1d1d" : frame.budgetUs && frame.workUs > frame.budgetUs / 2 ? "#78350f" : "#134e4a";
			context.fillStyle = over;
			context.fillRect(x0, RULER + 2, Math.max(1, x1 - x0 - 1), FRAME_LANE - 4);
			if (x1 - x0 > 46) {
				context.fillStyle = "#e6edf5";
				context.fillText(fitText(context, "#" + frame.index + "  " + formatMsShort(frame.workUs) + " of " + formatMsShort(frame.durUs), x1 - x0 - 8), x0 + 4, RULER + FRAME_LANE / 2);
			}
			this.hits.push({ kind: "frame", frame, x0, x1, y0: RULER, y1: RULER + FRAME_LANE });
		}

		// Zones.
		const highlight = this.view.highlightZone;
		const focus = this.view.focus;
		// Zones narrower than a pixel become one-pixel marks, at most one per pixel column and depth, so activity
		// stays visible when many frames are in view.
		const marked = new Set();
		for (const frame of frames) {
			frame.zones.forEach((zone, position) => {
				const start = frame.startUs + zone[2];
				const x0 = xOf(start);
				const x1 = xOf(start + zone[3]);
				if (x1 < GUTTER || x0 > width) return;
				if (x1 - x0 < 1) {
					const column = Math.floor(x0);
					const key = column * 64 + zone[1];
					if (marked.has(key)) return;
					marked.add(key);
				}
				const left = Math.max(GUTTER, x0);
				const w = Math.max(1, Math.min(width, x1) - left);
				const y = zoneTop + zone[1] * ZONE_ROW;
				const name = session.zoneName(zone[0]);
				context.globalAlpha = highlight && highlight !== name ? 0.28 : 1;
				context.fillStyle = colorForZone(name);
				context.fillRect(left, y, w, ZONE_ROW - 2);
				context.globalAlpha = 1;
				if (focus && focus.frameIndex === frame.index && focus.position === position) {
					context.strokeStyle = "#f8fbff";
					context.lineWidth = 2;
					context.strokeRect(left + 1, y + 1, w - 2, ZONE_ROW - 4);
					context.lineWidth = 1;
				}
				if (w > 34) {
					context.fillStyle = "#0b1422";
					context.fillText(fitText(context, name + "  " + formatMsShort(zone[3]), w - 8), left + 4, y + ZONE_ROW / 2 - 1);
				}
				this.hits.push({ kind: "zone", frame, position, zone, name, x0: left, x1: left + w, y0: y, y1: y + ZONE_ROW - 2 });
			});
		}

		// Counter tracks.
		counters.forEach((counter, lane) => {
			const top = counterTop + lane * (COUNTER_LANE + LANE_GAP);
			let max = 0;
			for (const frame of frames) max = Math.max(max, counter.value(frame) || 0);
			context.fillStyle = "#0e1a2b";
			context.fillRect(GUTTER, top, plotWidth, COUNTER_LANE);
			if (max <= 0) return;
			context.fillStyle = counter.color;
			context.globalAlpha = 0.85;
			for (const frame of frames) {
				const value = counter.value(frame);
				if (value == null) continue;
				const x0 = Math.max(GUTTER, xOf(frame.startUs));
				const x1 = Math.min(width, xOf(frame.endUs));
				if (x1 <= x0) continue;
				const h = Math.max(1, value / max * (COUNTER_LANE - 3));
				context.fillRect(x0, top + COUNTER_LANE - h, Math.max(1, x1 - x0 - (x1 - x0 > 3 ? 1 : 0)), h);
				this.hits.push({ kind: "counter", counter, frame, value, x0, x1, y0: top, y1: top + COUNTER_LANE });
			}
			context.globalAlpha = 1;
			context.fillStyle = "#7b8ba1";
			context.textAlign = "right";
			context.fillText(counter.format(max), width - 6, top + 8);
			context.textAlign = "left";
		});

		// Lane labels in the gutter.
		context.fillStyle = "#0f1b2d";
		context.fillRect(0, 0, GUTTER, height);
		context.fillStyle = "#9fb0c6";
		context.font = "600 11px Inter, system-ui, sans-serif";
		context.fillText("Ticks", 12, RULER + FRAME_LANE / 2);
		context.fillText("Zones", 12, zoneTop + ZONE_ROW / 2);
		if (!frames.some((frame) => frame.zones && frame.zones.length)) {
			context.fillStyle = "#56667d";
			context.font = "11px Inter, system-ui, sans-serif";
			context.fillText("No zones in view", GUTTER + 8, zoneTop + ZONE_ROW / 2);
		}
		context.font = "11px Inter, system-ui, sans-serif";
		counters.forEach((counter, lane) => {
			const top = counterTop + lane * (COUNTER_LANE + LANE_GAP);
			context.fillStyle = counter.color;
			context.fillRect(12, top + COUNTER_LANE / 2 - 4, 8, 8);
			context.fillStyle = "#9fb0c6";
			context.fillText(counter.label, 26, top + COUNTER_LANE / 2);
		});
	}

	drawRuler(context, win, xOf, height) {
		const span = win.t1 - win.t0;
		const plotWidth = this.surface.width - GUTTER;
		const rough = span / Math.max(1, plotWidth / 110);
		const magnitude = Math.pow(10, Math.floor(Math.log10(rough)));
		const step = [1, 2, 5, 10].map((factor) => factor * magnitude).find((value) => value >= rough) || magnitude * 10;
		const origin = win.t0;
		context.fillStyle = "#0f1b2d";
		context.fillRect(GUTTER, 0, plotWidth, RULER);
		context.font = "10px Inter, system-ui, sans-serif";
		context.textBaseline = "middle";
		const first = Math.ceil(win.t0 / step) * step;
		for (let t = first; t <= win.t1; t += step) {
			const x = Math.round(xOf(t)) + 0.5;
			context.strokeStyle = "rgba(159,176,198,0.10)";
			context.beginPath();
			context.moveTo(x, RULER);
			context.lineTo(x, height);
			context.stroke();
			context.fillStyle = "#7b8ba1";
			context.fillText(formatMsShort(t - origin), x + 3, RULER / 2);
		}
		context.fillStyle = "#56667d";
		context.textAlign = "right";
		context.fillText("span " + formatMsShort(span), this.surface.width - 6, RULER / 2);
		context.textAlign = "left";
	}

	hitAt(point) {
		for (let index = this.hits.length - 1; index >= 0; index--) {
			const hit = this.hits[index];
			if (point.x >= hit.x0 && point.x <= hit.x1 && point.y >= hit.y0 && point.y <= hit.y1) return hit;
		}
		return null;
	}

	describe(hit) {
		if (hit.kind === "zone") {
			const share = hit.frame.workUs ? percent(hit.zone[3], hit.frame.workUs) + " of its work" : "";
			return "<div class=\"tip-title\">" + escapeHtml(hit.name) + " <span>" + formatMs(hit.zone[3], 3) + "</span></div>"
				+ "<div class=\"tip-row muted\">Tick " + hit.frame.index + (share ? " | " + share : "") + "</div>";
		}
		if (hit.kind === "frame") {
			return "<div class=\"tip-title\">Tick " + hit.frame.index + " <span>" + formatMs(hit.frame.workUs) + " of work in " + formatMs(hit.frame.durUs) + "</span></div>";
		}
		return "<div class=\"tip-title\">" + hit.counter.label + " <span>" + hit.counter.format(hit.value) + "</span></div>"
			+ "<div class=\"tip-row muted\">Tick " + hit.frame.index + "</div>";
	}

	bind() {
		const canvas = this.canvas;
		canvas.addEventListener("wheel", (event) => {
			const win = this.window();
			if (!win || !this.lanes) return;
			event.preventDefault();
			const point = this.surface.local(event);
			const plotWidth = this.surface.width - GUTTER;
			const fraction = clamp((point.x - GUTTER) / plotWidth, 0, 1);
			const span = win.t1 - win.t0;
			if (event.shiftKey || Math.abs(event.deltaX) > Math.abs(event.deltaY)) {
				const shift = (event.deltaX || event.deltaY) / plotWidth * span;
				this.view.setTimeline(win.t0 + shift, win.t1 + shift);
				return;
			}
			const factor = event.deltaY > 0 ? 1.25 : 1 / 1.25;
			const next = clamp(span * factor, 20, 6e7);
			const cursor = win.t0 + fraction * span;
			this.view.setTimeline(cursor - fraction * next, cursor + (1 - fraction) * next);
		}, { passive: false });
		canvas.addEventListener("mousedown", (event) => {
			if (event.button !== 0) return;
			const win = this.window();
			if (!win) return;
			this.pan = { x: event.clientX, t0: win.t0, t1: win.t1, moved: false };
		});
		window.addEventListener("mousemove", (event) => {
			if (!this.pan) return;
			const dx = event.clientX - this.pan.x;
			if (Math.abs(dx) > 3) this.pan.moved = true;
			if (!this.pan.moved) return;
			const span = this.pan.t1 - this.pan.t0;
			const shift = -dx / (this.surface.width - GUTTER) * span;
			this.view.setTimeline(this.pan.t0 + shift, this.pan.t1 + shift);
		});
		window.addEventListener("mouseup", (event) => {
			if (!this.pan) return;
			const moved = this.pan.moved;
			this.pan = null;
			if (moved || event.target !== canvas) return;
			const hit = this.hitAt(this.surface.local(event));
			if (!hit) {
				this.view.setFocus(null);
				return;
			}
			if (hit.kind === "zone") this.view.setFocus({ frameIndex: hit.frame.index, position: hit.position });
			else if (hit.kind === "frame") this.view.select(hit.frame.index, hit.frame.index);
		});
		canvas.addEventListener("dblclick", () => {
			this.view.timeline = null;
			this.view.changed();
		});
		canvas.addEventListener("mousemove", (event) => {
			if (this.pan && this.pan.moved) return;
			const hit = this.hitAt(this.surface.local(event));
			canvas.style.cursor = hit && hit.kind !== "counter" ? "pointer" : "grab";
			if (hit) tooltip.show(event, this.describe(hit));
			else tooltip.hide();
		});
		canvas.addEventListener("mouseleave", () => tooltip.hide());
	}
}
