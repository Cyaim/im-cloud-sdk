extends Node
## The main scene, so that `godot --headless --path godot --quit` parses every script of the addon and
## prints whatever is wrong with it.

const ADDON_DIR := "res://addons/cyaim_im"


func _ready() -> void:
	var loaded := 0
	for file in DirAccess.get_files_at(ADDON_DIR):
		# plugin.gd extends an editor class.
		if file.ends_with(".gd") and file != "plugin.gd" and load(ADDON_DIR.path_join(file)) != null:
			loaded += 1
	print("loaded %d scripts" % loaded)
