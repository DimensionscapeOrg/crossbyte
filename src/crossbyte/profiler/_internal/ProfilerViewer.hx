package crossbyte.profiler._internal;

/** The profiler's viewer, as one page. **/
@:build(crossbyte.profiler._internal.ViewerMacro.embed("crossbyte.profiler.viewer"))
class ProfilerViewer {
	/**
		The viewer, showing `trace` where it is given one, and otherwise asking
		whatever serves it.
	**/
	public static function page(?trace:String):String {
		var page:String = haxe.Resource.getString("crossbyte.profiler.viewer");
		if (trace == null) {
			return page;
		}
		// A "<" is only ever inside a JSON string here, so writing every one
		// as an escape leaves the records as they were, and leaves nothing a
		// page could take for the end of the script or the start of another.
		var held:String = '<script type="application/x-ndjson" id="trace">\n' + StringTools.replace(trace, "<", "\\u003c") + "</script>";
		return StringTools.replace(page, "<!--trace-->", held);
	}
}
