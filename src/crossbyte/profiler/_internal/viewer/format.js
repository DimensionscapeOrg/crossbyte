// Formatting, colours and small numeric helpers shared by every view.

// The parts of a tick, coloured by their order in the trace.
const PHASE_COLORS = ["#14b8a6", "#8b8fd8", "#f97316", "#38bdf8", "#fdba74", "#ef4444"];

export const IDLE_COLOR = "#24364f";

const phaseByLabel = new Map();

export function phaseColor(index) {
	return PHASE_COLORS[index % PHASE_COLORS.length];
}

/** Learns the parts of a tick, whose zones go by their labels. */
export function setPhases(phases) {
	phaseByLabel.clear();
	phases.forEach((phase, index) => phaseByLabel.set(phase.label, phaseColor(index)));
}

export function formatMs(us, digits = 2) {
	if (us == null || !Number.isFinite(us)) return "-";
	return (us / 1000).toFixed(digits) + " ms";
}

export function formatMsShort(us) {
	if (us == null || !Number.isFinite(us)) return "-";
	const ms = us / 1000;
	if (ms >= 100) return ms.toFixed(0) + " ms";
	if (ms >= 10) return ms.toFixed(1) + " ms";
	if (ms >= 1) return ms.toFixed(2) + " ms";
	return (us).toFixed(0) + " µs";
}

export function formatBytes(value) {
	const units = ["B", "KB", "MB", "GB"];
	let amount = Number(value) || 0;
	const negative = amount < 0;
	amount = Math.abs(amount);
	let unit = 0;
	while (amount >= 1024 && unit < units.length - 1) {
		amount /= 1024;
		unit++;
	}
	return (negative ? "-" : "") + amount.toFixed(unit === 0 ? 0 : 1) + " " + units[unit];
}

export function formatCount(value) {
	if (value == null || !Number.isFinite(value)) return "-";
	if (Math.abs(value) >= 1e6) return (value / 1e6).toFixed(2) + "M";
	if (Math.abs(value) >= 1e4) return (value / 1e3).toFixed(1) + "k";
	return Number.isInteger(value) ? String(value) : value.toFixed(1);
}

export function percent(part, whole, digits = 1) {
	return whole > 0 ? (part * 100 / whole).toFixed(digits) + "%" : "-";
}

export function escapeHtml(value) {
	return String(value == null ? "" : value)
		.replace(/&/g, "&amp;")
		.replace(/</g, "&lt;")
		.replace(/>/g, "&gt;")
		.replace(/"/g, "&quot;");
}

/** Value at fraction `p` (0..1) of an ascending array. */
export function quantile(sorted, p) {
	if (!sorted.length) return null;
	const index = Math.min(sorted.length - 1, Math.max(0, Math.round(p * (sorted.length - 1))));
	return sorted[index];
}

export function summarize(values) {
	const sorted = values.filter((value) => Number.isFinite(value)).sort((a, b) => a - b);
	if (!sorted.length) return null;
	let total = 0;
	for (const value of sorted) total += value;
	return {
		count: sorted.length,
		total,
		avg: total / sorted.length,
		min: sorted[0],
		p50: quantile(sorted, 0.5),
		p95: quantile(sorted, 0.95),
		max: sorted[sorted.length - 1]
	};
}

const ZONE_HUES = [196, 262, 330, 48, 150, 222, 290, 82];

/** A part of a tick keeps its colour; other zones get a stable colour from their name. */
export function colorForZone(name) {
	return phaseByLabel.get(name) || "hsl(" + ZONE_HUES[hash(name) % ZONE_HUES.length] + ", 55%, 58%)";
}

export function hash(text) {
	let value = 0;
	for (let index = 0; index < text.length; index++) value = (value * 31 + text.charCodeAt(index)) | 0;
	return Math.abs(value);
}

export function clamp(value, min, max) {
	return value < min ? min : value > max ? max : value;
}

/** Fits `text` into `maxWidth` pixels with an ellipsis. */
export function fitText(context, text, maxWidth) {
	if (maxWidth <= 8) return "";
	if (context.measureText(text).width <= maxWidth) return text;
	let low = 0;
	let high = text.length;
	while (low < high) {
		const mid = (low + high + 1) >> 1;
		if (context.measureText(text.slice(0, mid) + "…").width <= maxWidth) low = mid;
		else high = mid - 1;
	}
	return low > 0 ? text.slice(0, low) + "…" : "";
}
