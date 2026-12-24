extends Node
## macOS port of 植物大战僵尸杂交重制版: three things between the game and the system.
##
## 1. The display may sleep while the game is in the background. Godot keeps it awake as long as the app runs, also when it
##    is covered, minimised or paused.
## 2. The game's own fullscreen setting follows the window. The game stores it only from the check box in its options, so
##    entering fullscreen with the green button (or leaving it with the title bar) was forgotten at the next start. It is
##    stored through the game's own function once the window has settled.
## 3. The end. Once the game has saved and every node has left the tree, the engine only gives its memory back. Godot 4.8 takes
##    the C# side apart there while .NET's finalizer thread may still be using it, and crashes now and then ("quit
##    unexpectedly"; seen when quitting while 0.35 loads its resources). Nothing is written any more at that point (there is
##    no pipeline cache with Metal), so the process ends there. Not in fullscreen, where the engine closes the window first,
##    not when the game wants to be started again (mods), and not while a movie is written.

const SETTLE := 1.0 # seconds without a size change: the fullscreen animation is over

var _timer: Timer

func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_timer = Timer.new()
	_timer.one_shot = true
	_timer.wait_time = SETTLE
	_timer.ignore_time_scale = true
	_timer.timeout.connect(_on_settled)
	add_child(_timer)
	get_window().size_changed.connect(_timer.start)
	get_tree().root.tree_exited.connect(_on_tree_gone)

func _notification(what: int) -> void:
	if what == NOTIFICATION_APPLICATION_FOCUS_OUT:
		DisplayServer.screen_set_keep_on(false)
	elif what == NOTIFICATION_APPLICATION_FOCUS_IN:
		DisplayServer.screen_set_keep_on(true)

func _is_fullscreen() -> bool:
	return DisplayServer.window_get_mode() in [DisplayServer.WINDOW_MODE_FULLSCREEN, DisplayServer.WINDOW_MODE_EXCLUSIVE_FULLSCREEN]

func _on_settled() -> void:
	var now := _is_fullscreen()
	# Options that are open right now: the game sets the check box only when it opens them. (Without a signal, or the game
	# would switch the mode again.)
	for box: CheckBox in get_tree().root.find_children("FullScreenCheckBox", "CheckBox", true, false):
		box.set_pressed_no_signal(now)
	var saves := get_node_or_null("/root/GameSaveManager")
	# Not before the game has read its settings: storing one would replace all the others with the defaults.
	if saves == null or saves.get("_storageInitialized") == false or not saves.has_method("GetConfigValue"):
		return
	if saves.call("GetConfigValue", "FullScreen") != now:
		saves.call("SetConfigValue", "FullScreen", now)

func _on_tree_gone() -> void:
	if not _is_fullscreen() and not OS.is_restart_on_exit_set() and Engine.get_write_movie_path() == "":
		OS.kill(OS.get_process_id())
