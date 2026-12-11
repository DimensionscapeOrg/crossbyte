package crossbyte.profiler;

import crossbyte.profiler._internal.ProfilerViewer;

/**
 * What a `Profiler` has recorded, as a page that opens in any browser: the
 * viewer and the ticks in one file, with nothing to run or to fetch.
 *
 * ```haxe
 * import crossbyte.profiler.Profiler;
 * import crossbyte.profiler.ProfilerReport;
 *
 * var profiler = Profiler.start();
 * profiler.onSlowTick = seconds -> ProfilerReport.save(profiler, "slow-tick.html");
 * ```
 *
 * On the profiled runtime's own thread, as `Profiler.trace` is.
 */
class ProfilerReport {
	/** The page, as text. **/
	public static function html(profiler:Profiler):String {
		return ProfilerViewer.page(profiler.__trace(-1.0, 0));
	}

	#if (sys || nodejs)
	/**
	 * Writes the page to a file, over any that is there. It is written on
	 * this thread: a page of six hundred ticks is a few hundred kilobytes.
	 */
	public static function save(profiler:Profiler, path:String):Void {
		sys.io.File.saveContent(path, html(profiler));
	}
	#end
}
