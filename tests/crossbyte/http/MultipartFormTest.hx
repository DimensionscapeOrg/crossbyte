package crossbyte.http;

import crossbyte.io.ByteArray;
import utest.Assert;

/**
	`MultipartForm`: a `multipart/form-data` body read whole, as browsers send
	one, and each way one can be refused.
**/
class MultipartFormTest extends utest.Test {
	/** Fields and files come out with their names, types and bytes, as a browser sends them. **/
	public function testFieldsAndFilesComeOutAsABrowserSendsThem():Void {
		var body:ByteArray = MultipartFormTest.body("----WebKitFormBoundaryx7z", [
			['Content-Disposition: form-data; name="title"', "A day out"],
			['Content-Disposition: form-data; name="tag"', "sea"],
			['Content-Disposition: form-data; name="tag"', "sun"],
			['Content-Disposition: form-data; name="photo"; filename="beach.jpg"', "Content-Type: image/jpeg", "\x01\x02\r\n--\r\x03"],
			['Content-Disposition: form-data; name="photo"; filename="dunes.jpg"', "Content-Type: image/jpeg", "dunes"],
			['Content-Disposition: form-data; name="empty"; filename=""', "Content-Type: application/octet-stream", ""]
		]);
		var form:MultipartForm = MultipartForm.parse(body, "multipart/form-data; boundary=----WebKitFormBoundaryx7z");

		Assert.equals(6, form.parts.length);
		Assert.equals("A day out", form.get("title"));
		Assert.same(["sea", "sun"], form.getAll("tag"));
		Assert.isNull(form.get("photo"), "a file was read as a field");
		Assert.isNull(form.get("missing"));

		var photo:MultipartPart = form.getFile("photo");
		Assert.equals("beach.jpg", photo.filename);
		Assert.equals("image/jpeg", photo.contentType);
		Assert.equals("image/jpeg", photo.getHeader("CONTENT-TYPE"));
		Assert.equals(8, photo.size);
		Assert.equals("\x01\x02\r\n--\r\x03", text(photo.data));
		Assert.equals(2, form.getFiles("photo").length);
		Assert.equals("dunes", text(form.getFiles("photo")[1].data));

		var title:MultipartPart = form.parts[0];
		Assert.isFalse(title.isFile);
		Assert.equals("text/plain", title.contentType, "a part with no Content-Type is text/plain");

		var empty:MultipartPart = form.getFile("empty");
		Assert.isTrue(empty.isFile, "an empty filename is still a file input");
		Assert.equals("", empty.filename);
		Assert.equals(0, empty.size);
	}

	/** A quoted name keeps a backslash as it is, and unescapes only a quote or a backslash. **/
	public function testQuotedNamesKeepTheirBackslashes():Void {
		var body:ByteArray = MultipartFormTest.body("b", [
			['Content-Disposition: form-data; name="a\\"b"; filename="C:\\temp\\x.txt"', "1"],
			['content-disposition: FORM-DATA; NAME=plain; filename="semi;colon.txt"', "2"]
		]);
		var form:MultipartForm = MultipartForm.parse(body, 'Multipart/Form-Data; charset=utf-8; boundary="b"');
		Assert.equals('a"b', form.parts[0].name);
		Assert.equals("C:\\temp\\x.txt", form.parts[0].filename);
		Assert.equals("plain", form.parts[1].name);
		Assert.equals("semi;colon.txt", form.parts[1].filename);
	}

	/** A field's text is read as UTF-8, and so are its headers. **/
	public function testTextIsReadAsUtf8():Void {
		var body:ByteArray = MultipartFormTest.body("b", [['Content-Disposition: form-data; name="名前"', "héllo ✓"]], true);
		var form:MultipartForm = MultipartForm.parse(body, "multipart/form-data; boundary=b");
		Assert.equals("héllo ✓", form.get("名前"));
	}

	/** A preamble, an epilogue, a line end before the first boundary, and padding after a boundary are all passed over. **/
	public function testWhatSurroundsThePartsIsPassedOver():Void {
		var wire:String = "This is the preamble.\r\n--b  \t\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\nvalue\r\n--b--\r\nThis is the epilogue.";
		Assert.equals("value", MultipartForm.parse(bytes(wire), "multipart/form-data; boundary=b").get("x"));

		var leading:String = "\r\n--b\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\nv\r\n--b--";
		Assert.equals("v", MultipartForm.parse(bytes(leading), "multipart/form-data; boundary=b").get("x"));
	}

	/** A form with nothing in it, which is how a browser sends one, has no parts. **/
	public function testAnEmptyFormHasNoParts():Void {
		Assert.equals(0, MultipartForm.parse(bytes("--b--\r\n"), "multipart/form-data; boundary=b").parts.length);
	}

	/** Each way a body can be wrong is refused with the status it answers. **/
	public function testEachWrongBodyIsRefusedWithItsStatus():Void {
		var part:String = "Content-Disposition: form-data; name=\"x\"\r\n\r\nv";
		var type:String = "multipart/form-data; boundary=b";
		refused(415, "--b\r\n" + part + "\r\n--b--", "application/json");
		refused(415, "--b\r\n" + part + "\r\n--b--", null);
		refused(400, "--b\r\n" + part + "\r\n--b--", "multipart/form-data");
		refused(400, "--b\r\n" + part + "\r\n--b--", "multipart/form-data; boundary=" + StringTools.lpad("", "x", 71));
		refused(400, "--b\r\n" + part + "\r\n--b--", "multipart/form-data; boundary=\"a b \"");
		refused(400, "--b\r\n" + part + "\r\n--b--", "multipart/form-data; boundary=a{b");
		refused(400, "--b\r\n" + part + "\r\n--b", type, "the closing boundary is missing");
		refused(400, "--b\r\n" + part, type, "the body stops inside a part");
		refused(400, "", type, "an empty body has no boundary at all");
		refused(400, "no boundary here", type);
		refused(400, "--b\r\nContent-Disposition: form-data\n\r\nv\r\n--b--", type, "a bare LF ends a header line");
		refused(400, "--b\r\nContent-Disposition: form-data;\r\n name=\"x\"\r\n\r\nv\r\n--b--", type, "a header is folded");
		refused(400, "--b\r\nno colon\r\n\r\nv\r\n--b--", type);
		refused(400, "--bx\r\n" + part + "\r\n--b--", type, "a boundary runs on into other text");
		refused(400, "--b-x\r\n" + part + "\r\n--b--", type);
	}

	/** Past a limit the body is refused `413`. **/
	public function testALimitPassedIsRefused413():Void {
		var three:ByteArray = body("b", [
			['Content-Disposition: form-data; name="a"', "1"],
			['Content-Disposition: form-data; name="b"', "2"],
			['Content-Disposition: form-data; name="c"', "3"]
		]);
		Assert.equals(3, MultipartForm.parse(three, "multipart/form-data; boundary=b", 3).parts.length);
		try {
			MultipartForm.parse(three, "multipart/form-data; boundary=b", 2);
			Assert.fail("a third part was read past a limit of two");
		} catch (error:MultipartError) {
			Assert.equals(413, error.status);
		}

		var long:ByteArray = body("b", [['Content-Disposition: form-data; name="' + StringTools.lpad("", "n", 200) + '"', "1"]]);
		Assert.equals(1, MultipartForm.parse(long, "multipart/form-data; boundary=b", 10, 0).parts.length, "no limit refused it");
		try {
			MultipartForm.parse(long, "multipart/form-data; boundary=b", 10, 128);
			Assert.fail("a header block past its limit was read");
		} catch (error:MultipartError) {
			Assert.equals(413, error.status);
		}
	}

	/** The body is read from its start, wherever its position was left. **/
	public function testTheBodyIsReadFromItsStart():Void {
		var body:ByteArray = bytes("--b\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\nv\r\n--b--");
		body.position = body.length;
		Assert.equals("v", MultipartForm.parse(body, "multipart/form-data; boundary=b").get("x"));
	}

	private static function refused(status:Int, wire:String, contentType:Null<String>, ?why:String):Void {
		try {
			MultipartForm.parse(bytes(wire), contentType);
			Assert.fail("read, not refused: " + (why != null ? why : wire));
		} catch (error:MultipartError) {
			Assert.equals(status, error.status, (why != null ? why : wire) + ": " + error.message);
		}
	}

	/**
		A body of `parts`, each its header lines then its data, between
		`boundary`s. With `utf8` its text is sent as UTF-8; otherwise each
		character is one byte, for data that is not text.
	**/
	public static function body(boundary:String, parts:Array<Array<String>>, utf8:Bool = false):ByteArray {
		var wire:StringBuf = new StringBuf();
		for (part in parts) {
			wire.add("--" + boundary + "\r\n");
			for (i in 0...part.length - 1) {
				wire.add(part[i] + "\r\n");
			}
			wire.add("\r\n");
			wire.add(part[part.length - 1]);
			wire.add("\r\n");
		}
		wire.add("--" + boundary + "--\r\n");
		if (utf8) {
			var out:ByteArray = new ByteArray();
			out.writeUtfBytes(wire.toString());
			out.position = 0;
			return out;
		}
		return bytes(wire.toString());
	}

	/** `text` a byte to a character. */
	public static function bytes(text:String):ByteArray {
		var out:ByteArray = new ByteArray();
		for (i in 0...text.length) {
			out.writeByte(text.charCodeAt(i));
		}
		out.position = 0;
		return out;
	}

	/** `data` a character to a byte. */
	public static function text(data:ByteArray, offset:Int = 0, ?length:Int):String {
		var end:Int = length == null ? data.length : offset + length;
		var out:StringBuf = new StringBuf();
		for (i in offset...end) {
			out.addChar(data[i]);
		}
		return out.toString();
	}
}
