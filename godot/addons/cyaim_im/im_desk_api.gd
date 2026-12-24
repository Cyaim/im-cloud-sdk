class_name ImDeskApi
extends "im_api.gd"
## Customer service: the customer's calls and the agent's. Reached as `ImClient.desk`.


## `desk.request`. Asks for an agent. Returns the session already open, if there is one. Takes
## ImModels.DeskRequest, or nothing. Returns ImModels.DeskSession.
func request(request: Dictionary = {}, options: _Options = null) -> _Result:
	return await _call("desk.request", request, options, _Models.DeskRequest)


## `desk.accept`. Takes the session named, or the next one waiting. 1002 when nobody waits, 1205 at
## capacity. Takes ImModels.DeskAcceptRequest, or nothing. Returns ImModels.DeskSession.
func accept(request: Dictionary = {}, options: _Options = null) -> _Result:
	return await _call("desk.accept", request, options, _Models.DeskAcceptRequest)


## `desk.transfer`. Give exactly one of `toAgentId`, `toSkill` and `toQueue` (true). Takes
## ImModels.DeskTransferRequest. Returns nothing.
func transfer(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("desk.transfer", request, options, _Models.DeskTransferRequest)


## `desk.close`. Either side may. Closing a closed session succeeds. Takes ImModels.DeskCloseRequest.
## Returns nothing.
func close(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("desk.close", request, options, _Models.DeskCloseRequest)


## `desk.status`. Also the agent's heartbeat: call it on a timer. Takes ImModels.DeskStatusRequest. Returns
## nothing.
func status(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("desk.status", request, options, _Models.DeskStatusRequest)


## `desk.queue`. `avgFirstResponseSeconds` is missing when there is nothing to measure. Returns
## ImModels.DeskQueueView.
func queue(options: _Options = null) -> _Result:
	return await _call("desk.queue", {}, options)


## `desk.rate`. The customer's answer, `score` 1 to 5, once per session. Takes ImModels.DeskRateRequest.
## Returns nothing.
func rate(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("desk.rate", request, options, _Models.DeskRateRequest)


## `desk.canned`. `ownerMemberId` only filters. Without it the personal replies of every member are listed.
## Takes ImModels.DeskCannedRequest, or nothing. Returns Array[ImModels.DeskCannedReply].
func canned(request: Dictionary = {}, options: _Options = null) -> _Result:
	return await _call("desk.canned", request, options, _Models.DeskCannedRequest)


## `desk.suggest`. Up to three drafts for the agent. Nothing is sent to the customer. Takes
## ImModels.DeskSuggestRequest. Returns Array[String].
func suggest(request: Dictionary, options: _Options = null) -> _Result:
	return await _call("desk.suggest", request, options, _Models.DeskSuggestRequest)
