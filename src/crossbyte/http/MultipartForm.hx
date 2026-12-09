package crossbyte.http;

import crossbyte._internal.Utf8;
import crossbyte._internal.http.MultipartParser;
import crossbyte.io.ByteArray;

/**
	A `multipart/form-data` body read whole: a form's fields and files, from
	a body already held, such as `HTTPRequestHandler.requestBody`.

	```haxe
	// Given handler:crossbyte.http.HTTPRequestHandler, in a route.
	try {
	    var form = MultipartForm.parse(handler.requestBody, handler.getHeader("content-type"));
	    var title:Null<String> = form.get("title");
	    var photo:Null<MultipartPart> = form.getFile("photo");
	    handler.respond(200, "text/plain", 'got $title, ${photo == null ? 0 : photo.size} bytes');
	} catch (error:MultipartError) {
	    handler.respond(error.status, "text/plain", error.message);
	}
	```

	Each part's bytes are copied out of the body, so a form read this way
	takes twice its body while both are held. For uploads larger than a form
	should be, read the body as it arrives with `MultipartReader`.
**/
class MultipartForm {
	/** Parts a body may have, by default: `1000`. */
	public static inline var DEFAULT_MAX_PARTS:Int = 1000;

	/** Bytes a part's header block may take, by default: 8 KB. */
	public static inline var DEFAULT_MAX_HEADER_SIZE:Int = 8 * 1024;

	/** Every part, in the order the body gave them. */
	public final parts:Array<MultipartPart>;

	@:noCompletion private function new(parts:Array<MultipartPart>) {
		this.parts = parts;
	}

	/**
		Reads a `multipart/form-data` body.

		@param body The body, read from its start whatever its `position`.
		@param contentType The request's `Content-Type`, which names the
		       boundary.
		@param maxParts Parts the body may have, or `0` and below for no limit.
		@param maxHeaderSize Bytes a part's header block may take, or `0` and
		       below for no limit.
		@throws MultipartError The body is not `multipart/form-data` (`415`),
		        is not well formed (`400`), or is past a limit (`413`).
	**/
	public static function parse(body:ByteArray, contentType:Null<String>, maxParts:Int = DEFAULT_MAX_PARTS,
			maxHeaderSize:Int = DEFAULT_MAX_HEADER_SIZE):MultipartForm {
		var parser:MultipartParser = new MultipartParser(MultipartParser.boundaryOf(contentType), maxParts, maxHeaderSize, 0);
		var parts:Array<MultipartPart> = [];
		parser.partBegun = part -> {
			part.data = new ByteArray();
			parts.push(part);
		};
		parser.partData = (part, data, offset, length) -> part.data.writeBytes(data, offset, length);
		parser.partEnded = part -> part.data.position = 0;
		if (body != null && body.length > 0) {
			parser.feed(body, 0, body.length);
		}
		if (parser.error == null && !parser.complete) {
			parser.fail(new MultipartError("The multipart/form-data body ended before its closing boundary.", 400));
		}
		if (parser.error != null) {
			throw parser.error;
		}
		return new MultipartForm(parts);
	}

	/** The text of the first field `name` that is not a file, read as UTF-8, or null. */
	public function get(name:String):Null<String> {
		for (part in parts) {
			if (part.name == name && !part.isFile) {
				return __text(part);
			}
		}
		return null;
	}

	/** The text of every field `name` that is not a file, in order. */
	public function getAll(name:String):Array<String> {
		var found:Array<String> = [];
		for (part in parts) {
			if (part.name == name && !part.isFile) {
				found.push(__text(part));
			}
		}
		return found;
	}

	/** The first file sent as `name`, or null. */
	public function getFile(name:String):Null<MultipartPart> {
		for (part in parts) {
			if (part.name == name && part.isFile) {
				return part;
			}
		}
		return null;
	}

	/** Every file sent as `name`, in order: an `<input type="file" multiple>`. */
	public function getFiles(name:String):Array<MultipartPart> {
		var found:Array<MultipartPart> = [];
		for (part in parts) {
			if (part.name == name && part.isFile) {
				found.push(part);
			}
		}
		return found;
	}

	@:noCompletion private static inline function __text(part:MultipartPart):String {
		var data:ByteArray = part.data;
		return data.length == 0 ? "" : Utf8.stringOf((data : haxe.io.Bytes), 0, data.length);
	}
}
