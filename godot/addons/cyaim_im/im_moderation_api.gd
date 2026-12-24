class_name ImModerationApi
extends "im_api.gd"
## Reports from users. Reached as `ImClient.moderation`.


## `moderation.report`. Without `messageId` the report is about the user. Takes
## ImModels.SubmitReportRequest. Returns ImModels.ReportReceipt.
func report(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("moderation.report", request, options, _Models.SubmitReportRequest)
