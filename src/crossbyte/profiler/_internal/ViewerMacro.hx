package crossbyte.profiler._internal;

#if macro
import haxe.io.Bytes;
import haxe.io.Path;
import haxe.macro.Context;
import haxe.macro.Expr.Field;
import sys.io.File;

/**
	Builds the profiler's viewer, from the sources in `viewer/`, into one page
	with nothing to fetch, and keeps it in the program as a resource.

	Run as `ProfilerViewer` is typed, so a program that never shows the viewer
	does not carry it.
**/
class ViewerMacro {
	private static final SCRIPTS:Array<String> = [
		"format", "store", "view", "live", "strip", "timeline", "inspector", "dock", "zones", "memory", "session", "main"
	];

	public static function embed(resource:String):Array<Field> {
		var folder:String = Path.join([Path.directory(Context.getPosInfos(Context.currentPos()).file), "viewer"]);

		// The scripts are modules that import one another, and a page with no
		// files beside it has nowhere to import from: they go in as one, each
		// after those it uses, their imports and exports taken out. So no two
		// of them may use a name at their top level for different things.
		var script:StringBuf = new StringBuf();
		var imports:EReg = ~/^import [^;]*;\n/gm;
		var exports:EReg = ~/^export /gm;
		for (name in SCRIPTS) {
			script.add(exports.replace(imports.replace(read(folder, name + ".js"), ""), ""));
			script.add("\n");
		}

		var page:String = read(folder, "viewer.html");
		page = StringTools.replace(page, "/*viewer.css*/", read(folder, "viewer.css"));
		page = StringTools.replace(page, "/*viewer.js*/", script.toString());
		Context.addResource(resource, Bytes.ofString(page));
		return null;
	}

	private static function read(folder:String, name:String):String {
		var path:String = Path.join([folder, name]);
		Context.registerModuleDependency(Context.getLocalModule(), path);
		return StringTools.replace(File.getContent(path), "\r\n", "\n");
	}
}
#end
