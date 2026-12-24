extends Node
## Equivalence dumper of the binres gate (binres.sh, binres.py gate) for the macOS build of 植物大战僵尸杂交重制版.
## Injected as the first autoload into a throw-away dumper copy of a pack (the original pack = world A, the converted
## pack = world B), never into the shipped pack. The two worlds run as separate processes; binres.py compares the dumps.
## Every loaded root stays referenced for the whole run (_keep): without that, the .NET GC can collect a cached
## resource's managed object and a later cache hit reads it as empty, which makes the dump itself unreliable.
## Inactive unless PVZH_EQ_LIST is set. In _init it loads every res:// path of PVZH_EQ_LIST with the
## normal loader (so a .remap is followed exactly as the game would) and writes a canonical deep dump to
## PVZH_EQ_OUT/dump_<mode>.txt, one "key<TAB>value" line per fact, a "@@ <path>" line before each resource.
##   mode res  (default): uid / deps / uid-load identity, the resource tree (class, script, resource_path, scene unique
##             id, every PROPERTY_USAGE_STORAGE property, metadata, sub-resources with sharing (#n / REF #n), arrays and
##             dictionaries with their element typing, packed arrays by md5 of their bytes), and for a PackedScene the
##             SceneState (nodes, types, owners, groups, instance/placeholder, per-node properties, connections).
##   mode inst: PackedScene.instantiate() and dump of the node tree (class, name, script, owner, groups,
##             scene_file_path, every storage property, internal children too); then free.
## External resources (own file path) are dumped as "EXT <class> <path>" only; they are dumped in their own section.
## Leaves: exact (var_to_str plus var_to_bytes hex for numeric/vector types, strings c-escaped).

var _buf := PackedStringArray()
var _seen := {}
var _n := 0
var _keep := []      # every loaded root stays referenced for the whole run (no GC/refcount races)
var _gseen := {}     # non-file resource -> first "section|key" (detects sharing across files)
var _sec := ""
var _extra := {}    # script path -> PackedStringArray of property names assigned in text files (PVZH_EQ_PROPS)


func _init() -> void:
	var list_path := OS.get_environment("PVZH_EQ_LIST")
	if list_path == "":
		return
	var out := OS.get_environment("PVZH_EQ_OUT")
	var mode := OS.get_environment("PVZH_EQ_MODE")
	if mode == "":
		mode = "res"
	DirAccess.make_dir_recursive_absolute(out)
	var f := FileAccess.open(out.path_join("dump_%s.txt" % mode), FileAccess.WRITE)
	var paths := FileAccess.get_file_as_string(list_path).split("\n", false)
	var props_path := OS.get_environment("PVZH_EQ_PROPS")
	if props_path != "":
		for l in FileAccess.get_file_as_string(props_path).split("\n", false):
			var parts := l.split("\t")
			_extra[parts[0]] = parts[1].split(",", false) if parts.size() > 1 else PackedStringArray()
	var t0 := Time.get_ticks_msec()
	var i := 0
	for p in paths:
		i += 1
		_buf = PackedStringArray()
		_seen = {}
		_n = 0
		_sec = p
		_buf.append("@@ " + p)
		if mode == "inst":
			_dump_inst(p)
		else:
			_dump_res(p)
		f.store_string("\n".join(_buf) + "\n")
		if i % 250 == 0:
			f.flush()
			print("PVZH_EQ progress %d/%d %.1fs" % [i, paths.size(), (Time.get_ticks_msec() - t0) / 1000.0])
	f.store_line("@@END %d" % paths.size())
	f.close()
	print("PVZH_EQ done %d in %.1fs" % [paths.size(), (Time.get_ticks_msec() - t0) / 1000.0])
	var done := FileAccess.open(out.path_join("DONE_" + mode), FileAccess.WRITE)
	done.store_line(str(paths.size()))
	done.close()
	Engine.get_main_loop().quit()


func _line(k: String, v) -> void:
	_buf.append(k + "\t" + str(v))


func _md5b(b: PackedByteArray) -> String:
	if b.is_empty():
		return "empty"
	var h := HashingContext.new()
	h.start(HashingContext.HASH_MD5)
	h.update(b)
	return h.finish().hex_encode()


func _scr(s) -> String:
	if s == null:
		return "none"
	var rp: String = s.resource_path
	if rp != "" and not rp.contains("::"):
		return rp
	var src := ""
	if s is Script:
		src = s.source_code
	return "builtin:%s:%s" % [rp, src.md5_text()]


func _dump_res(p: String) -> void:
	var uid := ResourceLoader.get_resource_uid(p)
	_line("uid", ResourceUID.id_to_text(uid) if uid != ResourceUID.INVALID_ID else "none")
	_line("exists", ResourceLoader.exists(p))
	_line("deps", " | ".join(ResourceLoader.get_dependencies(p)))
	var r: Resource = ResourceLoader.load(p)
	if r == null:
		_line("load", "FAILED")
		return
	if uid != ResourceUID.INVALID_ID:
		_line("uid_path", ResourceUID.get_id_path(uid))
		_line("uid_load_same", ResourceLoader.load(ResourceUID.id_to_text(uid)) == r)
	_keep.append(r)
	_line("reload_same", ResourceLoader.load(p) == r)
	_val("$", r)
	if r is PackedScene:
		_state("S", r.get_state())


func _dump_inst(p: String) -> void:
	var r: Resource = ResourceLoader.load(p)
	if not (r is PackedScene):
		_line("inst", "not a scene")
		return
	if not r.can_instantiate():
		_line("inst", "cannot instantiate")
		return
	_keep.append(r)
	var n: Node = r.instantiate()
	if n == null:
		_line("inst", "FAILED")
		return
	_node("N", n, n)
	n.free()


func _state(k: String, st: SceneState) -> void:
	_line(k + ".nodes", st.get_node_count())
	for i in st.get_node_count():
		var nk := "%s.n%d" % [k, i]
		_line(nk + ".name", st.get_node_name(i))
		_line(nk + ".type", st.get_node_type(i))
		_line(nk + ".path", st.get_node_path(i))
		_line(nk + ".parent", st.get_node_path(i, true))
		_line(nk + ".owner", st.get_node_owner_path(i))
		_line(nk + ".index", st.get_node_index(i))
		_line(nk + ".placeholder", st.is_node_instance_placeholder(i))
		if st.is_node_instance_placeholder(i):
			_line(nk + ".placeholder_path", st.get_node_instance_placeholder(i))
		_val(nk + ".instance", st.get_node_instance(i))
		_line(nk + ".groups", ",".join(st.get_node_groups(i)))
		for j in st.get_node_property_count(i):
			_val("%s.p%d.%s" % [nk, j, st.get_node_property_name(i, j)], st.get_node_property_value(i, j))
	_line(k + ".conns", st.get_connection_count())
	for c in st.get_connection_count():
		var ck := "%s.c%d" % [k, c]
		_line(ck, "%s %s -> %s %s flags=%d unbinds=%d" % [st.get_connection_source(c), st.get_connection_signal(c),
				st.get_connection_target(c), st.get_connection_method(c), st.get_connection_flags(c),
				st.get_connection_unbinds(c)])
		_val(ck + ".binds", st.get_connection_binds(c))
	var base = st.get_base_scene_state()
	_line(k + ".base", "none" if base == null else "nodes=%d" % base.get_node_count())


func _node(k: String, n: Node, root: Node) -> void:
	_line(k, "NODE %s name=%s script=%s" % [n.get_class(), n.name, _scr(n.get_script())])
	_line(k + ".@owner", "none" if n.owner == null else str(n.owner.name) + (" (root)" if n.owner == root else ""))
	var g := PackedStringArray()
	for x in n.get_groups():
		g.append(str(x))
	_line(k + ".@groups", ",".join(g))
	_line(k + ".@scene_file", n.scene_file_path)
	for pi in n.get_property_list():
		if not (pi.usage & PROPERTY_USAGE_STORAGE):
			continue
		var nm: String = pi.name
		_val(k + "." + nm, n.get(nm))
	var ci := 0
	for c in n.get_children(true):
		_node("%s/%d:%s" % [k, ci, c.name], c, root)
		ci += 1


func _val(k: String, v) -> void:
	var t := typeof(v)
	if t == TYPE_OBJECT:
		if v == null or not is_instance_valid(v):
			_line(k, "null")
		elif v is Resource:
			_res(k, v)
		elif v is Node:
			_line(k, "NODEREF %s %s" % [v.get_class(), v.name])
		else:
			_line(k, "OBJ " + v.get_class())
	elif t == TYPE_ARRAY:
		_line(k, "ARRAY n=%d" % v.size())
		_line(k + ".@typed", "%d/%s/%s" % [v.get_typed_builtin(), v.get_typed_class_name(), _scr(v.get_typed_script())])
		for i in v.size():
			_val("%s[%d]" % [k, i], v[i])
	elif t == TYPE_DICTIONARY:
		_line(k, "DICT n=%d" % v.size())
		_line(k + ".@typed", "%d/%s/%s;%d/%s/%s" % [v.get_typed_key_builtin(), v.get_typed_key_class_name(),
				_scr(v.get_typed_key_script()), v.get_typed_value_builtin(), v.get_typed_value_class_name(),
				_scr(v.get_typed_value_script())])
		var i := 0
		for key in v:
			_val("%s{%d}k" % [k, i], key)
			_val("%s{%d}v" % [k, i], v[key])
			i += 1
	else:
		_line(k, _leaf(v, t))


func _leaf(v, t: int) -> String:
	match t:
		TYPE_NIL:
			return "nil"
		TYPE_BOOL, TYPE_INT:
			return "%s %s" % [type_string(t), var_to_str(v)]
		TYPE_STRING, TYPE_STRING_NAME, TYPE_NODE_PATH:
			var s := str(v)
			if s.length() > 400:
				return "%s len=%d md5=%s \"%s\"" % [type_string(t), s.length(), s.md5_text(), s.left(80).c_escape()]
			return "%s \"%s\"" % [type_string(t), s.c_escape()]
		TYPE_CALLABLE, TYPE_SIGNAL, TYPE_RID:
			return type_string(t)
	if t >= TYPE_PACKED_BYTE_ARRAY and t <= TYPE_PACKED_VECTOR4_ARRAY:
		return "%s n=%d md5=%s %s" % [type_string(t), v.size(), _md5b(var_to_bytes(v)),
				var_to_str(v).left(100).c_escape()]
	return "%s %s #%s" % [type_string(t), var_to_str(v).left(200).c_escape(), var_to_bytes(v).hex_encode()]


func _res(k: String, r: Resource) -> void:
	var rp := r.resource_path
	if k != "$" and rp != "" and not rp.contains("::"):
		_line(k, "EXT %s %s" % [r.get_class(), rp])
		return
	if k != "$":
		var first = _gseen.get(r)
		if first == null:
			_gseen[r] = _sec + "|" + k
		elif not first.begins_with(_sec + "|"):
			_line(k + ".@gshared", first)
	if _seen.has(r):
		_line(k, "REF #%d" % _seen[r])
		return
	_seen[r] = _n
	_n += 1
	_line(k, "RES #%d %s script=%s" % [_seen[r], r.get_class(), _scr(r.get_script())])
	_line(k + ".@path", rp)
	_line(k + ".@sid", r.resource_scene_unique_id)
	for m in r.get_meta_list():
		_val(k + ".@meta." + str(m), r.get_meta(m))
	var stored := {}
	for pi in r.get_property_list():
		if not (pi.usage & PROPERTY_USAGE_STORAGE):
			continue
		var nm: String = pi.name
		stored[nm] = true
		if nm == "resource_path" or nm == "resource_scene_unique_id" or nm == "script":
			continue
		_val(k + "." + nm, r.get(nm))
	# Members the text files assign that are not storage properties (e.g. non-exported C# members): ResourceSaver
	# does not write them, so read them back too.
	var scr = r.get_script()
	if scr != null and _extra.has(scr.resource_path):
		for nm in _extra[scr.resource_path]:
			if not stored.has(nm):
				_val(k + ".@extra." + nm, r.get(nm))
