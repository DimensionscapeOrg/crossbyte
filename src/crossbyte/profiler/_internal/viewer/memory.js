// Memory tab: how much of the heap was in use across the selection.

import { formatBytes } from "./format.js";
import { CanvasSurface, tooltip } from "./view.js";

export const memoryTab = {
	id: "memory",
	title: "Memory",

	mount(pane) {
		pane.innerHTML = "<div class=\"toolbar\"><span class=\"muted toolbar-note\"></span></div><div class=\"scroll\"><canvas class=\"heap-chart\"></canvas></div>";
		const canvas = pane.querySelector("canvas");
		this.surface = new CanvasSurface(canvas, () => this.context && this.update(pane, this.context));
		canvas.addEventListener("mousemove", (event) => {
			if (!this.points || !this.points.length) return;
			const x = this.surface.local(event).x;
			const point = this.points.reduce((best, entry) => Math.abs(entry.x - x) < Math.abs(best.x - x) ? entry : best, this.points[0]);
			tooltip.show(event, "<div class=\"tip-title\">Tick " + point.frame.index + " <span>" + formatBytes(point.frame.heap) + "</span></div>");
		});
		canvas.addEventListener("mouseleave", () => tooltip.hide());
	},

	update(pane, context) {
		this.context = context;
		const frames = (context.frames.length > 1 ? context.frames : context.visible).filter((frame) => frame.heap != null);
		const surface = this.surface;
		surface.measure(false);
		const draw = surface.begin();
		this.points = [];
		const note = pane.querySelector(".toolbar-note");
		if (!frames.length) {
			note.textContent = "This program's target does not say how much of its heap is in use.";
			return;
		}
		let max = 1;
		for (const frame of frames) max = Math.max(max, frame.heap);
		note.textContent = "Heap in use, at most " + formatBytes(max) + (context.frames.length > 1 ? " in the selection" : " in the ticks shown");
		const step = frames.length > 1 ? (surface.width - 24) / (frames.length - 1) : 0;
		draw.strokeStyle = "#a78bfa";
		draw.lineWidth = 1.5;
		draw.beginPath();
		frames.forEach((frame, position) => {
			const x = 12 + position * step;
			const y = 8 + (1 - frame.heap / max) * (surface.height - 16);
			if (position) draw.lineTo(x, y);
			else draw.moveTo(x, y);
			this.points.push({ x, frame });
		});
		draw.stroke();
	}
};
