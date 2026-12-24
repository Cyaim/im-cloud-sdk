extends "support/test_case.gd"
## Godot's JSON has one number type and the server has two. TypeScript has no counterpart file.

const ImJson := preload("res://addons/cyaim_im/im_json.gd")
const ImDelivery := preload("res://addons/cyaim_im/im_delivery.gd")


func test_writes_whole_numbers_without_a_decimal_point() -> void:
	check_eq(ImJson.encode({"limit": 5.0, "seqs": [1.0, 2], "nested": {"a": -3.0}, "ratio": 0.5}),
			'{"limit":5,"seqs":[1,2],"nested":{"a":-3},"ratio":0.5}')
	check_eq(ImJson.encode({"seq": 9007199254740993}), '{"seq":9007199254740993}')
	check_eq(ImJson.encode({"on": true, "id": "123", "none": null}), '{"on":true,"id":"123","none":null}')


func test_reads_whole_numbers_as_int() -> void:
	check_eq(ImJson.decode('{"seq":41,"ratio":0.5,"list":[1],"id":"12"}'),
			{"seq": 41, "ratio": 0.5, "list": [1], "id": "12"})
	check_eq(ImJson.decode("{bad"), null)


func test_as_long_accepts_a_number_written_as_a_string() -> void:
	check_eq(ImJson.as_long("1234"), 1234)
	check_eq(ImJson.as_long(1234.0), 1234)
	check_eq(ImJson.as_long(null), 0)
	check_eq(ImJson.as_long("", 7), 7)
	check_eq(ImJson.as_long(INF, 7), 7)
	check_eq(ImJson.as_long("x", 7), 7)


func test_message_fields_the_sdk_computes_with_get_their_real_types() -> void:
	var id := "576460752303423488"
	var message := ImDelivery.normalize({"messageId": id, "seq": "12", "sendTime": "1755000000000", "x": 1})
	check_eq(message, {
		"messageId": id, "seq": 12, "sendTime": 1755000000000, "createTime": 0, "x": 1})
