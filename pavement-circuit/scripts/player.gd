class_name Player
extends Node3D
## Grid-hopping player ("chicken"). Movement is cell-based: the player is always
## at integer rows, and its x is a float only while riding a log.
## The world (Main) owns terrain, traffic and logs; this script owns input,
## hopping, facing and death animations.

signal died(reason: String)

const CELL := 1.0
const HOP_TIME := 0.13
const HOP_HEIGHT := 0.32
const MAX_BACK := 8 ## rows the player may retreat behind its furthest row
const BODY_HALF := 0.28 ## approximate half-width used for car collision

## Injected by Main; used for walkability queries.
var game: Node = null

var pos_x := 0.0 ## continuous world x in cells
var row := 0 ## integer z row
var max_row := 0
var facing := Vector2.UP
var hopping := false
var alive := true
var can_control := false
var sinking := false

var _hop_from := Vector3.ZERO
var _hop_to := Vector3.ZERO
var _hop_t := 0.0
var _body: Node3D


func _ready() -> void:
	_build_body()
	position = Vector3.ZERO


func _physics_process(delta: float) -> void:
	if sinking:
		position.y -= delta * 1.6
		_body.rotation.x = minf(_body.rotation.x + delta * 2.0, 0.9)
		if position.y <= -0.9:
			_emit_died("GLUB GLUB...")
		return
	if not alive:
		return
	if hopping:
		_hop_t += delta / HOP_TIME
		var t := minf(_hop_t, 1.0)
		var flat := _hop_from.lerp(_hop_to, t)
		flat.y = sin(t * PI) * HOP_HEIGHT
		position = flat
		if _hop_t >= 1.0:
			hopping = false
			pos_x = _hop_to.x / CELL
			row = int(round(_hop_to.z / CELL))
			max_row = maxi(max_row, row)
			_body.scale = Vector3(1.15, 0.8, 1.15)
	else:
		_body.scale = _body.scale.lerp(Vector3.ONE, minf(delta * 10.0, 1.0))


func _unhandled_input(event: InputEvent) -> void:
	if not can_control or not alive or sinking:
		return
	var dir := Vector2i.ZERO
	if event.is_action_pressed("move_up"):
		dir = Vector2i(0, 1)
	elif event.is_action_pressed("move_down"):
		dir = Vector2i(0, -1)
	# The camera looks along +Z, and Godot is right-handed, so screen-right
	# is world -X. Horizontal signs are swapped to match what the player sees.
	elif event.is_action_pressed("move_left"):
		dir = Vector2i(1, 0)
	elif event.is_action_pressed("move_right"):
		dir = Vector2i(-1, 0)
	if dir != Vector2i.ZERO:
		try_hop(dir)


func try_hop(dir: Vector2i) -> void:
	if hopping or not alive or sinking or not can_control:
		return
	var target := Vector2i(int(round(pos_x)) + dir.x, row + dir.y)
	facing = Vector2(dir)
	_body.rotation.y = atan2(-facing.x, -facing.y)
	if not _walkable(target):
		# Blocked: small lean into the obstacle, no movement.
		_body.scale = Vector3(0.9, 1.1, 0.9)
		return
	hopping = true
	_hop_t = 0.0
	_hop_from = position
	_hop_to = Vector3(target.x * CELL, 0.0, target.y * CELL)


## Called by Main while the player rides a log.
func ride(dx: float) -> void:
	pos_x += dx
	position.x = pos_x * CELL


func drown() -> void:
	if sinking or not alive:
		return
	sinking = true
	hopping = false


func die_splat() -> void:
	if not alive:
		return
	hopping = false
	_body.scale = Vector3(1.4, 0.25, 1.4)
	_emit_died("SPLAT!")


func _walkable(target: Vector2i) -> bool:
	if absi(target.x) > Main.SIDE_LIMIT:
		return false
	if target.y < max_row - MAX_BACK:
		return false
	if game != null and game.is_cell_blocked(target.x, target.y):
		return false
	return true


func _emit_died(reason: String) -> void:
	if not alive:
		return
	alive = false
	can_control = false
	sinking = false
	died.emit(reason)


func _build_body() -> void:
	_body = Node3D.new()
	_body.name = "Body"
	add_child(_body)

	var mat_yellow := _flat_material(Color(1.0, 0.84, 0.24))
	var mat_white := _flat_material(Color(0.96, 0.96, 0.96))
	var mat_orange := _flat_material(Color(0.95, 0.55, 0.15))
	var mat_red := _flat_material(Color(0.9, 0.25, 0.2))

	# The body is built facing -Z; the facing rotation below turns it.
	_body.add_child(_box(Vector3(0.52, 0.44, 0.56), mat_yellow, Vector3(0, 0.42, 0)))
	_body.add_child(_box(Vector3(0.34, 0.3, 0.3), mat_white, Vector3(0, 0.78, -0.12)))
	_body.add_child(_box(Vector3(0.12, 0.1, 0.16), mat_orange, Vector3(0, 0.74, -0.32)))
	_body.add_child(_box(Vector3(0.1, 0.12, 0.18), mat_red, Vector3(0, 0.98, -0.1)))
	_body.add_child(_box(Vector3(0.2, 0.16, 0.14), mat_white, Vector3(0, 0.6, 0.3)))
	_body.rotation.y = atan2(-facing.x, -facing.y)


func _box(size: Vector3, material: Material, at: Vector3) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = size
	mi.mesh = mesh
	mi.material_override = material
	mi.position = at
	return mi


func _flat_material(color: Color) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.roughness = 1.0
	return mat
