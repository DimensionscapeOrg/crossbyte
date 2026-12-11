// Bottom dock: tabbed detail views of the selection. Each tab mounts once (its toolbar keeps focus and state)
// and is updated when the data or the selection changes, at most a few times a second.

const UPDATE_MS = 200;

export class Dock {
	constructor(view, tabsElement, bodyElement, tabs) {
		this.view = view;
		this.tabsElement = tabsElement;
		this.bodyElement = bodyElement;
		this.tabs = tabs;
		this.mounted = new Map();
		this.lastUpdate = 0;
		this.pending = 0;
		tabsElement.addEventListener("click", (event) => {
			const button = event.target.closest("[data-tab]");
			if (button) this.view.setDockTab(button.dataset.tab);
		});
	}

	render(context) {
		if (!this.tabs.some((tab) => tab.id === this.view.dockTab)) this.view.dockTab = this.tabs[0].id;
		this.tabsElement.innerHTML = this.tabs.map((tab) => {
			const badge = tab.badge ? tab.badge(context) : "";
			return "<button type=\"button\" role=\"tab\" data-tab=\"" + tab.id + "\" aria-selected=\"" + (tab.id === this.view.dockTab) + "\">"
				+ tab.title + (badge ? "<span class=\"badge\">" + badge + "</span>" : "") + "</button>";
		}).join("");
		const now = performance.now();
		if (now - this.lastUpdate < UPDATE_MS) {
			if (!this.pending) this.pending = setTimeout(() => {
				this.pending = 0;
				this.update(context);
			}, UPDATE_MS);
			return;
		}
		this.update(context);
	}

	update(context) {
		this.lastUpdate = performance.now();
		const tab = this.tabs.find((entry) => entry.id === this.view.dockTab);
		let pane = this.mounted.get(tab.id);
		if (!pane) {
			pane = document.createElement("div");
			pane.className = "dock-pane";
			pane.dataset.tab = tab.id;
			this.bodyElement.appendChild(pane);
			tab.mount(pane, context);
			this.mounted.set(tab.id, pane);
		}
		for (const [id, element] of this.mounted) element.hidden = id !== tab.id;
		tab.update(pane, context);
	}
}

/** Builds a table head with sortable columns. `columns` = [{key, label, numeric}]. */
export function sortableHead(columns, sort) {
	return "<thead><tr>" + columns.map((column) => {
		const active = sort.key === column.key;
		return "<th data-sort=\"" + column.key + "\" class=\"" + (column.numeric ? "num " : "") + (active ? "sorted" : "") + "\">" + column.label
			+ (active ? (sort.desc ? " ▾" : " ▴") : "") + "</th>";
	}).join("") + "</tr></thead>";
}

/** Wires header clicks of a sortable table to `sort` and calls `refresh` after a change. */
export function bindSort(table, sort, refresh) {
	table.addEventListener("click", (event) => {
		const th = event.target.closest("th[data-sort]");
		if (!th) return;
		if (sort.key === th.dataset.sort) sort.desc = !sort.desc;
		else {
			sort.key = th.dataset.sort;
			sort.desc = true;
		}
		refresh();
	});
}
