extends Node
## Converter autoload for the macOS build of 植物大战僵尸杂交重制版 (Godot .NET, export template only); see binres.sh.
## It is added ONLY to a throw-away converter copy of the app's pack, never to the shipped pack.
##
## Inactive unless PVZH_CONVERT_LIST is set. Then, in _init (C# runtime up, no game autoload _ready yet):
##   0. orders the listed res:// paths dependency first (post-order walk of ResourceLoader.get_dependencies, restricted
##      to listed paths), so every listed resource is normally loaded by this script as a root before anything else
##      can pull it into the cache as a dependency;
##   for every path in that order
##   1. if the path is already in the resource cache (something loaded it implicitly, e.g. a C# setter calling
##      GD.Load), status "cached": it is NOT converted (see "Why" below);
##   2. loads the text resource (.tres / .tscn) with the normal loader and keeps it referenced until the end of the run;
##   3. saves it with ResourceSaver to PVZH_CONVERT_OUT/bin/<path>.res (.scn for PackedScene), Godot's binary format;
##   4. stamps the binary file with the text file's own uid (ResourceSaver.set_uid; the template's saver writes none);
##   5. reloads the binary copy (CACHE_MODE_IGNORE, also kept) and compares it structurally with the text instance.
##      A C# property that is null after loading the text (which does not mention it) comes back as an empty container or
##      object, because the saver writes it as nil and setting nil creates one. Such a property is taken out of the binary
##      (_forget) and the comparison repeated, so that it stays null there too;
##      This is only a pre-filter (resources whose C# setters make the result depend on property order fail here);
##      the authority is binres.sh's two-process gate (eq_dump.gd + binres.py gate).
## and writes PVZH_CONVERT_OUT/report.tsv: path, status, class, load ms, save ms, detail; then quits the engine.
## status: ok | cached | load_failed | save_failed | uid_failed | verify_failed.
##
## Why every loaded resource stays referenced: a Godot C# resource whose last native reference goes away keeps a weak
## GC handle while it stays in ResourceCache. If the .NET GC collects the managed object before the native object is
## released, a later cache hit returns the native object with a dead handle ("Handle is not initialized" on stderr);
## its exported C# properties then read as empty and ResourceSaver writes an empty resource (the 0.32.1 prototype lost
## ZombieSnorkle.tres / WallnutShooter.tres / WallnutSquash.tres AdobeAnimateData and three state machine / component
## set references this way, while its own verify, comparing the same dead object, passed). Keeping every root alive
## keeps everything reachable from it alive; loading dependencies first and refusing cache hits means the instance
## that is saved is always one this script loaded itself and still holds.

var _keep := []        # every resource this script loaded (text roots and binary reloads), for the whole run
var _untyped := 0
var _nil_property := RegEx.create_from_string("\\.([A-Za-z_][A-Za-z0-9_]*): type Nil vs ")


func _init() -> void:
	var list_path := OS.get_environment("PVZH_CONVERT_LIST")
	if list_path == "":
		return
	var out := OS.get_environment("PVZH_CONVERT_OUT")
	DirAccess.make_dir_recursive_absolute(out)
	var listed := FileAccess.get_file_as_string(list_path).split("\n", false)
	var paths := _dependency_order(listed)
	var report := FileAccess.open(out.path_join("report.tsv"), FileAccess.WRITE)
	var t_all := Time.get_ticks_msec()
	var n_ok := 0
	var i := 0
	for p in paths:
		i += 1
		var row := _convert_one(p, out)
		if row[0] == "ok":
			n_ok += 1
		report.store_line("\t".join(PackedStringArray([p] + row)))
		if i % 250 == 0:
			report.flush()
			print("PVZH_CONVERT progress %d/%d ok=%d %.1fs" % [i, paths.size(), n_ok, (Time.get_ticks_msec() - t_all) / 1000.0])
	report.close()
	print("PVZH_CONVERT done %d/%d ok in %.1fs, %d resources held" % [n_ok, paths.size(),
			(Time.get_ticks_msec() - t_all) / 1000.0, _keep.size()])
	var done := FileAccess.open(out.path_join("DONE"), FileAccess.WRITE)
	done.store_line("%d %d" % [n_ok, paths.size()])
	done.close()
	Engine.get_main_loop().quit()


## Listed paths in post order of their dependency graph (dependencies before dependents; list order otherwise).
func _dependency_order(listed: PackedStringArray) -> PackedStringArray:
	var want := {}
	for p in listed:
		want[p] = true
	var state := {}                     # path -> 1 visiting, 2 done
	var order := PackedStringArray()
	for root in listed:
		if state.has(root):
			continue
		var stack := [[root, _listed_deps(root, want), 0]]
		state[root] = 1
		while not stack.is_empty():
			var top: Array = stack.back()
			var deps: PackedStringArray = top[1]
			if top[2] < deps.size():
				var d: String = deps[top[2]]
				top[2] += 1
				if not state.has(d):
					state[d] = 1
					stack.append([d, _listed_deps(d, want), 0])
				continue
			state[top[0]] = 2
			order.append(top[0])
			stack.pop_back()
	return order


func _listed_deps(p: String, want: Dictionary) -> PackedStringArray:
	var r := PackedStringArray()
	for d in ResourceLoader.get_dependencies(p):
		var dp: String = d.get_slice("::", d.get_slice_count("::") - 1)
		if dp.begins_with("uid://"):
			var id := ResourceUID.text_to_id(dp)
			dp = ResourceUID.get_id_path(id) if ResourceUID.has_id(id) else ""
		if want.has(dp):
			r.append(dp)
	return r


func _header_uid(p: String) -> int:
	var f := FileAccess.open(p, FileAccess.READ)
	if f == null:
		return ResourceUID.INVALID_ID
	var line := f.get_line()
	var k := line.find(" uid=\"")
	if k < 0:
		return ResourceUID.INVALID_ID
	var s := line.substr(k + 6)
	return ResourceUID.text_to_id(s.substr(0, s.find("\"")))


func _convert_one(p: String, out: String) -> Array:
	if ResourceLoader.has_cached(p):
		return ["cached", "", "", "", "already in the resource cache before its own load"]
	var t0 := Time.get_ticks_usec()
	var res: Resource = ResourceLoader.load(p, "", ResourceLoader.CACHE_MODE_REUSE)
	var t1 := Time.get_ticks_usec()
	if res == null:
		return ["load_failed", "", "%.2f" % ((t1 - t0) / 1000.0), "", ""]
	_keep.append(res)
	var cls := res.get_class()
	var scr: Script = res.get_script()
	if scr != null and scr.resource_path != "":
		cls += ":" + scr.resource_path.get_file()
	var ext := ".scn" if res is PackedScene else ".res"
	var dst := out.path_join("bin").path_join(p.trim_prefix("res://")) + ext
	DirAccess.make_dir_recursive_absolute(dst.get_base_dir())
	var err := ResourceSaver.save(res, dst, ResourceSaver.FLAG_NONE)
	var t2 := Time.get_ticks_usec()
	var lms := "%.2f" % ((t1 - t0) / 1000.0)
	var sms := "%.2f" % ((t2 - t1) / 1000.0)
	if err != OK:
		return ["save_failed", cls, lms, sms, error_string(err)]
	var uid := _header_uid(p)
	if uid != ResourceUID.INVALID_ID:
		err = ResourceSaver.set_uid(dst, uid)
		# In the 4.7 release template set_uid writes the stamped copy to <dst>.uidren and returns OK, but the
		# final rename onto <dst> does not happen for a path outside res://; finish it here.
		if err == OK and FileAccess.file_exists(dst + ".uidren"):
			DirAccess.remove_absolute(dst)
			err = DirAccess.rename_absolute(dst + ".uidren", dst)
		if err != OK:
			return ["uid_failed", cls, lms, sms, error_string(err)]
	var note := "uid=%d" % uid
	var forgotten := PackedStringArray()
	while true:
		var back: Resource = ResourceLoader.load(dst, "", ResourceLoader.CACHE_MODE_IGNORE)
		if back == null:
			return ["verify_failed", cls, lms, sms, "binary reload failed"]
		_keep.append(back)
		_untyped = 0
		var why := _diff(res, back, "", {})
		if why == "":
			break
		var nil := _nil_property.search(why)
		if nil == null or forgotten.size() >= 16 or not _forget(dst, nil.get_string(1)):
			return ["verify_failed", cls, lms, sms, why.c_escape().left(300)]
		forgotten.append(nil.get_string(1))
	if not forgotten.is_empty():
		note += " null=" + ",".join(forgotten)
	if _untyped > 0:
		note += " untyped_containers=%d" % _untyped
	return ["ok", cls, lms, sms, note]


## Makes the binary resource file not mention a property: its name in the file's string table gets another first letter, a name
## that no class has, and setting that does nothing. The length stays the same, so nothing else in the file moves. If the file
## uses the name with a real value somewhere, the comparison that follows finds it and the resource stays text.
func _forget(path: String, property: String) -> bool:
	var f := FileAccess.open(path, FileAccess.READ_WRITE)
	if f == null or f.get_buffer(4).get_string_from_ascii() != "RSRC" or f.get_32() != 0:
		return false
	f.get_buffer(4 * 4)                 # 64 bit reals, version (2), format
	f.get_buffer(f.get_32())            # type
	f.get_64()                          # import data
	var flags := f.get_32()
	f.get_64()                          # uid
	if flags & 8:                       # FORMAT_FLAG_HAS_SCRIPT_CLASS
		f.get_buffer(f.get_32())
	f.get_buffer(11 * 4)                # reserved
	for i in f.get_32():
		var length := f.get_32()
		var at := f.get_position()
		if f.get_buffer(length).get_string_from_utf8() == property:
			f.seek(at)
			f.store_8(45)               # "-"
			return true
	return false


func _is_external(r: Resource) -> bool:
	var rp := r.resource_path
	return rp != "" and not rp.contains("::") and not rp.begins_with("local://")


## Structural comparison of the text-loaded and the binary-loaded value. External resources must be the same
## path (they come from the cache); the root and built-in resources are compared property by property (storage
## properties). Typed containers that come back untyped are counted in _untyped, not reported as a difference.
func _diff(a: Variant, b: Variant, where: String, seen: Dictionary) -> String:
	if typeof(a) != typeof(b):
		return "%s: type %s vs %s" % [where, type_string(typeof(a)), type_string(typeof(b))]
	match typeof(a):
		TYPE_OBJECT:
			if a == null or b == null:
				return "" if a == b else "%s: null vs object" % where
			if not (a is Resource) or not (b is Resource):
				return "" if a == b else "%s: object differs" % where
			if where != "" and (_is_external(a) or _is_external(b)):
				if a.resource_path != b.resource_path:
					return "%s: ext %s vs %s" % [where, a.resource_path, b.resource_path]
				return ""
			if seen.has(a):
				return ""
			seen[a] = true
			if a.get_class() != b.get_class() or a.get_script() != b.get_script():
				return "%s: class %s vs %s" % [where, a.get_class(), b.get_class()]
			for pi in a.get_property_list():
				if not (pi.usage & PROPERTY_USAGE_STORAGE):
					continue
				var n: String = pi.name
				if n == "resource_path" or n == "resource_scene_unique_id":
					continue
				var w := _diff(a.get(n), b.get(n), where + "." + n, seen)
				if w != "":
					return w
			return ""
		TYPE_ARRAY:
			if a.size() != b.size():
				return "%s: size %d vs %d" % [where, a.size(), b.size()]
			if a.is_typed() != b.is_typed() or a.get_typed_builtin() != b.get_typed_builtin():
				_untyped += 1
			for k in a.size():
				var w := _diff(a[k], b[k], "%s[%d]" % [where, k], seen)
				if w != "":
					return w
			return ""
		TYPE_DICTIONARY:
			if a.size() != b.size() or a.keys() != b.keys():
				return "%s: dict keys differ" % where
			if a.is_typed() != b.is_typed():
				_untyped += 1
			for k in a:
				var w := _diff(a[k], b[k], "%s{%s}" % [where, str(k)], seen)
				if w != "":
					return w
			return ""
		_:
			if a == b or (typeof(a) == TYPE_FLOAT and is_nan(a) and is_nan(b)):
				return ""
			return "%s: %s vs %s" % [where, var_to_str(a).left(80), var_to_str(b).left(80)]
