package crossbyte.http;

import crossbyte.io.ByteArray;
import haxe.ds.StringMap;

/**
	One part of a `multipart/form-data` body: a form's field, or a file, with
	the headers it came with.

	From a `MultipartReader` its bytes arrive through `onData` as they come,
	and `data` is null; from `MultipartForm` they are in `data`, whole.

	`filename` is what the client says the file was called, nothing more. It
	may name a directory, climb with `..`, or be empty, which is how a browser
	sends a file input left empty: never use it as a path unchecked.
**/
@:allow(crossbyte._internal.http.MultipartParser)
@:allow(crossbyte.http.MultipartForm)
class MultipartPart {
	/**
		The form field the part is for: `name` of its `Content-Disposition`,
		or null for a part without one, which no form sends.
	**/
	public final name:Null<String>;

	/**
		The name the client gives the file, `filename` of its
		`Content-Disposition`, or null for a part that is not a file.
	**/
	public final filename:Null<String>;

	/** Its `Content-Type`, or `text/plain` for a part that gives none, as RFC 7578 has it. */
	public final contentType:String;

	/** Whether the part is a file: whether it has a `filename`, empty or not. */
	public var isFile(get, never):Bool;

	/** Bytes of it read so far, all of them once it has ended. */
	public var size(default, null):Int = 0;

	/** Its bytes, from `MultipartForm`; null from a `MultipartReader`, which passes them on as they come. */
	public var data(default, null):Null<ByteArray> = null;

	/**
		Called with each piece of the part as it arrives, `length` bytes of
		`data` from `offset`. Answer `true` for more, or `false` to stop the
		body until `MultipartReader.resume`.

		`data` is only for this call: read it where it lies, leave its
		position alone, and copy what is kept past the call.

		Set it from `MultipartReader.onPart`. A part it is not set for is
		passed over.
	**/
	public var onData:Null<(data:ByteArray, offset:Int, length:Int) -> Bool> = null;

	/** Called once every byte of the part has been given to `onData`, before the next part begins. */
	public var onEnd:Null<Void->Void> = null;

	@:noCompletion private final __headers:StringMap<String>;

	@:noCompletion private function new(headers:StringMap<String>, name:Null<String>, filename:Null<String>, contentType:String) {
		__headers = headers;
		this.name = name;
		this.filename = filename;
		this.contentType = contentType;
	}

	/**
		The part's header `name`, matched without regard to case, or null.
		A header sent more than once is answered once, its values joined with
		`", "`.
	**/
	public function getHeader(name:String):Null<String> {
		if (name == null) {
			return null;
		}
		var value:Null<String> = __headers.get(crossbyte._internal.http.HttpSyntax.lowerAscii(name));
		#if js
		if (value == null) {
			return null;
		}
		#end
		return value;
	}

	/** Every header of the part, by lower-case name, in a map of the caller's own. */
	public function getAllHeaders():StringMap<String> {
		var all:StringMap<String> = new StringMap();
		for (name => value in __headers) {
			all.set(name, value);
		}
		return all;
	}

	@:noCompletion private inline function get_isFile():Bool {
		return filename != null;
	}
}
