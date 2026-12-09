package crossbyte.http;

/**
	Why a `multipart/form-data` body could not be read, and the status it
	answers: `400` for a body that is not well formed, `413` for one past a
	limit (`maxParts`, `maxHeaderSize`, `maxPartSize`), and `415` for a body
	that is not `multipart/form-data` at all.

	`MultipartForm.parse` throws it; `MultipartReader.onAbort` is given it,
	once the server has answered with its status.
**/
class MultipartError extends crossbyte.errors.Error {
	/** The status the request is answered with: `400`, `413` or `415`. */
	public final status:Int;

	/**
		@param message What was wrong with the body.
		@param status The status it answers.
	**/
	public function new(message:String, status:Int) {
		super(message);
		this.status = status;
		name = "MultipartError";
	}
}
