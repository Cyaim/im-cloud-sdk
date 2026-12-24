class_name ImMediaApi
extends "im_api.gd"
## Uploads and downloads. Reached as `ImClient.media`.


## `media.uploadTicket`. Where to upload a file. Put its `objectKey` in the message, never a URL. Takes
## ImModels.UploadTicketRequest. Returns ImModels.MediaUploadTicket.
func upload_ticket(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("media.uploadTicket", request, options, _Models.UploadTicketRequest)


## `media.downloadUrl`. A link to a stored object that works for a short time. Takes
## ImModels.DownloadUrlRequest. Returns String.
func download_url(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("media.downloadUrl", request, options, _Models.DownloadUrlRequest)
