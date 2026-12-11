// View state shared by every panel, and a canvas helper.
//
// Selection model: `selection` is a range of ticks {from, to} (by index), or null, which means "the latest tick"
// and follows the live session. The strip shows `stripCount` ticks ending at `stripEnd` (null = follow the
// newest). The timeline shows [t0, t1] in the program's microseconds, fitted to the selection unless the user has
// zoomed or panned it.

import { clamp } from "./format.js";

export class ViewState extends EventTarget {
	constructor() {
		super();
		this.session = null;
		this.selection = null;
		this.stripEnd = null;
		this.stripCount = 240;
		this.stripScale = "work";
		this.timeline = null;
		this.focus = null;
		this.highlightZone = null;
		this.dockTab = "zones";
	}

	get following() {
		return this.selection == null && this.stripEnd == null;
	}

	setSession(session) {
		if (this.session === session) return;
		this.session = session;
		this.selection = null;
		this.stripEnd = null;
		this.timeline = null;
		this.focus = null;
		this.changed();
	}

	select(from, to) {
		if (from == null) {
			this.selection = null;
		} else {
			if (to == null) to = from;
			this.selection = { from: Math.min(from, to), to: Math.max(from, to) };
		}
		this.timeline = null;
		this.focus = null;
		this.changed();
	}

	follow() {
		this.selection = null;
		this.stripEnd = null;
		this.timeline = null;
		this.focus = null;
		this.changed();
	}

	/** Ticks covered by the selection (the newest when nothing is selected). */
	selectedFrames() {
		const session = this.session;
		if (!session || !session.frames.length) return [];
		if (!this.selection) return [session.lastFrame];
		return session.range(this.selection.from, this.selection.to);
	}

	setTimeline(t0, t1) {
		if (!(t1 > t0)) return;
		this.timeline = { t0, t1 };
		this.changed();
	}

	setFocus(focus) {
		this.focus = focus;
		this.changed();
	}

	setDockTab(tab) {
		this.dockTab = tab;
		this.changed();
	}

	changed() {
		this.dispatchEvent(new Event("change"));
	}
}

/** Canvas sized to its element in CSS pixels, drawn at device resolution. */
export class CanvasSurface {
	constructor(canvas, onResize) {
		this.canvas = canvas;
		this.context = canvas.getContext("2d");
		this.width = 0;
		this.height = 0;
		this.onResize = onResize;
		this.observer = new ResizeObserver(() => this.measure(true));
		this.observer.observe(canvas);
		this.measure(false);
	}

	measure(notify) {
		const rect = this.canvas.getBoundingClientRect();
		const ratio = window.devicePixelRatio || 1;
		const width = Math.max(1, Math.round(rect.width));
		const height = Math.max(1, Math.round(rect.height));
		if (width === this.width && height === this.height && this.ratio === ratio) return;
		this.width = width;
		this.height = height;
		this.ratio = ratio;
		this.canvas.width = Math.round(width * ratio);
		this.canvas.height = Math.round(height * ratio);
		if (notify && this.onResize) this.onResize();
	}

	begin() {
		const context = this.context;
		context.setTransform(this.ratio, 0, 0, this.ratio, 0, 0);
		context.clearRect(0, 0, this.width, this.height);
		return context;
	}

	/** Mouse position in CSS pixels relative to the canvas. */
	local(event) {
		const rect = this.canvas.getBoundingClientRect();
		return { x: clamp(event.clientX - rect.left, 0, rect.width), y: clamp(event.clientY - rect.top, 0, rect.height) };
	}
}

/** One floating tooltip for the whole page. */
export const tooltip = {
	element: null,
	show(event, html) {
		if (!this.element) this.element = document.getElementById("tooltip");
		const element = this.element;
		element.innerHTML = html;
		element.hidden = false;
		const margin = 14;
		const width = element.offsetWidth;
		const height = element.offsetHeight;
		let x = event.clientX + margin;
		let y = event.clientY + margin;
		if (x + width > window.innerWidth - 4) x = event.clientX - width - margin;
		if (y + height > window.innerHeight - 4) y = event.clientY - height - margin;
		element.style.left = Math.max(4, x) + "px";
		element.style.top = Math.max(4, y) + "px";
	},
	hide() {
		if (!this.element) this.element = document.getElementById("tooltip");
		this.element.hidden = true;
	}
};
