class_name Main
extends Node3D
## Main game loop: procedural row world (grass/road/river/rail), traffic, log
## and train movement, coins, collisions, score, camera and game-state flow.
##
## World layout: rows are 1 cell deep along +Z (forward). The player starts at
## row 0 on grass and hops toward +Z; the camera trails behind at -Z.
## Rows are generated ahead of the player and recycled behind.

const CELL := 1.0
const SIDE_LIMIT := 11 ## player cannot hop past |x| = this
const GROUND_HALF := 16 ## visual ground half-width; vehicles wrap here
const ROWS_AHEAD := 24
const ROWS_BEHIND := 10 ## keep >= MAX_BACK + 2 so retreat rows always exist
const SAFE_ROWS := 6 ## obstacle-free grass runway at the start
const START_BEHIND := 3 ## grass rows generated behind the start line

## Camera trails the player at this offset, pitched down CAM_PITCH_DEG.
## Tuned against the original: chicken ~68% down the frame (angular height
## ~9.7 deg below the view axis) and a steep enough view that row sides read.
const CAM_OFFSET := Vector3(0, 8.2, -4.8)
const CAM_PITCH_DEG := 50.0
const CAM_YAW_DEG := 12.0
const CAM_X_CLAMP := 4.0

enum RowType { GRASS, ROAD, RIVER, RAIL }
enum State { MENU, PLAYING, DYING, GAME_OVER }

## Rows are generated in bands: a run of same-type rows
## separated by other bands, instead of independent per-row rolls. Bands stay
## short on purpose: long single-type fields read as empty dead time.
const BAND_WEIGHTS := { RowType.GRASS: 0.42, RowType.ROAD: 0.3, RowType.RIVER: 0.16, RowType.RAIL: 0.12 }

## Vehicle kinds: sedan, truck, bus, service (flashing beacons), race car.
## Half-lengths drive car collision; service & race carry their own speed.
const CAR_HALF := { 0: 0.9, 1: 1.5, 2: 1.7, 3: 1.05, 4: 0.95 }
const RACE_COLORS := [Color(0.9, 0.15, 0.12), Color(0.95, 0.55, 0.1), Color(0.2, 0.7, 0.25), Color(0.15, 0.4, 0.9)]

## Train: collision half-length (visual span ~7.3 cells), speed in cells/s.
## Deliberately far faster than traffic (3-6 cells/s): a rail row is a timing
## read against the warning lamps, not a steady flow to slip through.
const TRAIN_HALF := 3.7
const TRAIN_SPEED_MIN := 24.0
const TRAIN_SPEED_MAX := 28.0
const SPECIAL_SPEED_MIN := 10.0 ## service & race traffic: faster than row cars
const SPECIAL_SPEED_MAX := 13.0 ## ...but slower than trains
const SERVICE_ROW_CHANCE := 0.09 ## per road row: one lone service vehicle
const RACE_ROW_CHANCE := 0.04 ## ...and rarer race cars; never with traffic
const RAIL_WARN_TIME := 1.4 ## lamp blink window before the train reaches the edge
const RAIL_IDLE_MIN := 2.5
const RAIL_IDLE_MAX := 6.0

## Coin chance per grass cell (rolled after props): yellow ~0.8%, red ~0.08%.
const COIN_YELLOW_UNTIL := 0.228
const COIN_RED_UNTIL := 0.2288
const RED_COIN_BONUS := 10 ## red coin grants score on pickup, straight away

const CAR_COLORS := [
	Color(0.85, 0.2, 0.2), Color(0.2, 0.45, 0.85), Color(0.95, 0.75, 0.2),
	Color(0.3, 0.7, 0.35), Color(0.6, 0.35, 0.75), Color(0.9, 0.5, 0.2),
	Color(0.25, 0.75, 0.75), Color(0.85, 0.85, 0.9),
]

var rows: Dictionary = {} ## z (int) -> row dict
var max_generated := 0
var state: State = State.MENU
var score := 0
var best := 0
var wallet := 0 ## yellow coins collected, persisted across runs
var _bonus := 0 ## red-coin score bonus this run
var _band_type := RowType.GRASS
var _band_left := 0
var _rail_promised_z := -1 ## row z where this run guarantees its first rail
var _veh_time := 0.0 ## shared blink clock for service-vehicle beacons
var _win_fix_t := 0.0
var _win_fix_left := 20

var player: Player
var _dying_timer := 0.0

var _cfg := ConfigFile.new()

@onready var _score_label: Label = $UI/ScoreLabel
@onready var _best_label: Label = $UI/BestLabel
@onready var _coins_label: Label = $UI/CoinsLabel
@onready var _start_hint: Label = $UI/StartHint
@onready var _game_over_panel: Panel = $UI/GameOverPanel
@onready var _reason_label: Label = $UI/GameOverPanel/VBox/ReasonLabel
@onready var _final_score_label: Label = $UI/GameOverPanel/VBox/FinalScoreLabel
@onready var _final_best_label: Label = $UI/GameOverPanel/VBox/FinalBestLabel
@onready var _camera: Camera3D = $Camera3D
@onready var _light: DirectionalLight3D = $DirectionalLight3D


func _ready() -> void:
	_load_saved()
	_best_label.text = "BEST %d" % best
	_coins_label.text = "COINS %d" % wallet

	# Camera trails behind the player (-Z side), pitched down toward +Z.
	# Rotation is fixed; only the position follows the player, so the
	# player's screen placement (lower third) stays constant.
	_camera.position = CAM_OFFSET
	var pitch := deg_to_rad(CAM_PITCH_DEG)
	_camera.look_at(CAM_OFFSET + Vector3(0, -sin(pitch), cos(pitch)) * 10.0, Vector3.UP)
	# Yaw the view so rows run diagonally across the frame (the original's
	# isometric-ish read) while hops stay grid-aligned in world space.
	_camera.rotation.y += deg_to_rad(CAM_YAW_DEG)
	# The WM keeps re-tiling fresh windows into narrow strips; maximize so
	# the play area always fills the output.
	DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_MAXIMIZED)
	# Sun shines down-and-forward so shadows fall away from the camera.
	_light.position = Vector3(6, 14, -6)
	_light.look_at(Vector3(-4, 0, 4), Vector3.UP)

	player = Player.new()
	player.name = "Player"
	player.game = self
	add_child(player)
	player.died.connect(_on_player_died)
	player.can_control = true

	_reset_world()
	_follow_camera(0.0, true)


func _process(delta: float) -> void:
	# Hyprland may tile this XWayland window into a narrow strip after mapping;
	# re-assert maximize for the first 10 s if it does, then stay out of the way.
	_win_fix_t += delta
	if _win_fix_t >= 0.5 and _win_fix_left > 0:
		_win_fix_t = 0.0
		_win_fix_left -= 1
		if DisplayServer.window_get_size().x < 900:
			DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_MAXIMIZED)
	match state:
		State.MENU:
			_move_vehicles(delta)
		State.PLAYING:
			_ensure_rows()
			_move_vehicles(delta)
			_update_player_world(delta)
			if player.alive and not player.sinking:
				score = player.max_row + _bonus
				_score_label.text = str(score)
			_follow_camera(delta, false)
		State.DYING:
			_move_vehicles(delta)
			_follow_camera(delta, false)
			_dying_timer -= delta
			if _dying_timer <= 0.0:
				_show_game_over()
		State.GAME_OVER:
			_move_vehicles(delta)


func _unhandled_input(event: InputEvent) -> void:
	if state == State.MENU:
		if (event.is_action_pressed("move_up") or event.is_action_pressed("move_down")
				or event.is_action_pressed("move_left") or event.is_action_pressed("move_right")):
			state = State.PLAYING
			_start_hint.visible = false
	elif state == State.GAME_OVER:
		if event.is_action_pressed("restart") or event.is_action_pressed("ui_accept"):
			get_tree().reload_current_scene()


# ---------------------------------------------------------------- world setup

func _reset_world() -> void:
	for z in rows.keys():
		_despawn_row(z)
	rows.clear()
	max_generated = 0
	score = 0
	_bonus = 0
	_band_type = RowType.GRASS
	_band_left = 0
	_rail_promised_z = randi_range(8, 12)
	_score_label.text = "0"
	for z in range(-START_BEHIND, ROWS_AHEAD + 1):
		_spawn_row(z)
		max_generated = maxi(max_generated, z)


func _ensure_rows() -> void:
	var need := player.row + ROWS_AHEAD
	while max_generated < need:
		max_generated += 1
		_spawn_row(max_generated)
	var cutoff := player.row - ROWS_BEHIND
	for z in rows.keys():
		if z < cutoff:
			_despawn_row(z)


func _pick_row_type(z: int) -> int:
	if z <= SAFE_ROWS:
		return RowType.GRASS
	if z == _rail_promised_z:
		# One rail row guaranteed per run: random rolls alone kept trains out
		# of sight, so players reported them "never appearing".
		_band_type = RowType.RAIL
		_band_left = 0
		return RowType.RAIL
	if _band_left <= 0:
		_band_type = _roll_band_type()
		_band_left = _roll_band_length(_band_type)
	_band_left -= 1
	return _band_type


func _roll_band_type() -> int:
	# No two same-type bands back to back: chained grass bands were reading
	# as the long empty fields (runs up to 15 rows) the generator had before.
	var options: Array = [RowType.GRASS, RowType.ROAD, RowType.RIVER, RowType.RAIL]
	options.erase(_band_type)
	var total := 0.0
	for t in options:
		total += float(BAND_WEIGHTS[t])
	var r := randf() * total
	for t in options:
		r -= float(BAND_WEIGHTS[t])
		if r <= 0.0:
			return int(t)
	return int(options[0])


func _roll_band_length(type: int) -> int:
	match type:
		RowType.GRASS:
			return randi_range(2, 4)
		RowType.ROAD:
			return randi_range(1, 3)
		RowType.RIVER:
			return randi_range(1, 2)
	return 1


func _spawn_row(z: int) -> void:
	var type := _pick_row_type(z)
	var row := {
		"type": type,
		"z": z,
		"dir": 0,
		"speed": 0.0,
		"blocked": {},
		"cars": [],
		"logs": [],
		"coins": [],
		"nodes": [],
		"train": {},
		"lamps": [],
		"rail_phase": 0,
		"rail_timer": 0.0,
		"rail_blink": 0.0,
		"rail_dir": 1,
		"rail_speed": 0.0,
	}
	var ground := _make_box(Vector3(GROUND_HALF * 2.0, 0.25, 1.0), _row_color(type, z), Vector3(0, -0.125, z * CELL))
	row.nodes.append(ground)
	add_child(ground)
	rows[z] = row # register before decorating so props join this row

	match type:
		RowType.GRASS:
			_decorate_grass(row, z)
		RowType.ROAD:
			_make_road(row, z)
		RowType.RIVER:
			_make_river(row, z)
		RowType.RAIL:
			_make_rail(row, z)


func _row_color(type: int, z: int) -> Color:
	match type:
		RowType.GRASS:
			return Color(0.42, 0.72, 0.32).lightened(randf_range(-0.04, 0.04))
		RowType.ROAD:
			return Color(0.24, 0.24, 0.27)
		RowType.RIVER:
			return Color(0.25, 0.52, 0.85)
		RowType.RAIL:
			return Color(0.36, 0.34, 0.32) # gravel bed
	return Color.MAGENTA


func _decorate_grass(row: Dictionary, z: int) -> void:
	if z <= SAFE_ROWS:
		return # clean runway at the start
	var blocked: Dictionary = row.blocked
	for x in range(-SIDE_LIMIT - 2, SIDE_LIMIT + 3):
		var r := randf()
		if r < 0.09:
			_spawn_tree(row, x, z)
			blocked[x] = true
		elif r < 0.13:
			_spawn_rock(row, x, z)
			blocked[x] = true
		elif r < 0.22:
			_spawn_tuft(row, x, z)
		elif r < COIN_YELLOW_UNTIL:
			_spawn_coin(row, x, z, 0)
		elif r < COIN_RED_UNTIL:
			_spawn_coin(row, x, z, 1)


func _make_road(row: Dictionary, z: int) -> void:
	row.dir = 1 if randf() < 0.5 else -1
	row.speed = randf_range(3.0, 6.0) * _difficulty()
	# Special rows: at most one fast vehicle per row and the row stays empty
	# otherwise, so it never rides bumper-to-bumper with normal traffic -
	# cars have no mutual collision and one overtaking another looked broken.
	var roll := randf()
	var special := 0
	if roll < RACE_ROW_CHANCE:
		special = 4
	elif roll < RACE_ROW_CHANCE + SERVICE_ROW_CHANCE:
		special = 3
	if special != 0:
		var sx := randf_range(-GROUND_HALF * 0.6, GROUND_HALF * 0.6)
		_add_car(row, z, special, sx, randf_range(SPECIAL_SPEED_MIN, SPECIAL_SPEED_MAX))
		return
	var count := randi_range(2, 4)
	var slot := (GROUND_HALF * 2.0) / float(count)
	var prev_kind := -1
	var prev_x := 0.0
	var prev_half := 0.0
	for i in count:
		var kind: int
		var x: float
		if i > 0 and prev_kind >= 0 and randf() < 0.35:
			# Convoy: same vehicle close behind the previous one. Pairs of
			# cars with a gap after read better than an even sprinkle and
			# create real waiting gaps at the row edge.
			kind = prev_kind
			x = prev_x + prev_half + float(CAR_HALF[kind]) + 0.7
		else:
			kind = _roll_car_kind()
			x = -GROUND_HALF + slot * i + randf_range(0.0, slot * 0.4)
		_add_car(row, z, kind, x, row.speed)
		prev_kind = kind
		prev_x = x
		prev_half = float(CAR_HALF[kind])


func _add_car(row: Dictionary, z: int, kind: int, x: float, speed: float) -> void:
	var car := _make_car(kind, int(row.dir), z)
	car.position.x = x
	row.nodes.append(car)
	add_child(car)
	var beacons: Array = []
	if kind == 3:
		beacons = [car.get_node("BeaconL"), car.get_node("BeaconR")]
	row.cars.append({"node": car, "x": x, "half": float(CAR_HALF[kind]), "speed": speed, "beacons": beacons})


func _roll_car_kind() -> int:
	var r := randf()
	if r < 0.55:
		return 0 # sedan
	if r < 0.8:
		return 1 # truck
	return 2 # bus


## Builds one vehicle as a Node3D root (moved by _move_vehicles) with body,
## cabin/glass, wheels and head/tail lights. Built facing +X; flipped for dir < 0.
func _make_car(kind: int, dir: int, z: int) -> Node3D:
	var root := Node3D.new()
	root.position = Vector3(0, 0, z * CELL)
	if dir < 0:
		root.rotation.y = PI
	var color: Color = CAR_COLORS[randi() % CAR_COLORS.size()]
	var glass := _mat(Color(0.62, 0.8, 0.92))
	var wheel := _mat(Color(0.1, 0.1, 0.11))
	var headlight := _mat(Color(0.95, 0.95, 0.85))
	var taillight := _mat(Color(0.9, 0.15, 0.12))
	match kind:
		0: # sedan
			_car_part(root, Vector3(1.8, 0.5, 0.92), _mat(color), Vector3(0, 0.45, 0))
			_car_part(root, Vector3(0.95, 0.42, 0.84), glass, Vector3(-0.05, 0.9, 0))
			_car_part(root, Vector3(0.36, 0.36, 1.0), wheel, Vector3(-0.55, 0.18, 0))
			_car_part(root, Vector3(0.36, 0.36, 1.0), wheel, Vector3(0.55, 0.18, 0))
			_car_part(root, Vector3(0.06, 0.12, 0.16), headlight, Vector3(0.9, 0.5, 0.28))
			_car_part(root, Vector3(0.06, 0.12, 0.16), headlight, Vector3(0.9, 0.5, -0.28))
			_car_part(root, Vector3(0.06, 0.12, 0.16), taillight, Vector3(-0.9, 0.5, 0.28))
			_car_part(root, Vector3(0.06, 0.12, 0.16), taillight, Vector3(-0.9, 0.5, -0.28))
		1: # truck: container box + colored cab
			_car_part(root, Vector3(1.9, 0.95, 0.98), _mat(CAR_COLORS[randi() % CAR_COLORS.size()]), Vector3(-0.5, 0.62, 0))
			_car_part(root, Vector3(0.95, 0.72, 0.92), _mat(color), Vector3(1.0, 0.51, 0))
			_car_part(root, Vector3(0.36, 0.36, 1.0), wheel, Vector3(-1.1, 0.18, 0))
			_car_part(root, Vector3(0.36, 0.36, 1.0), wheel, Vector3(1.1, 0.18, 0))
			_car_part(root, Vector3(0.06, 0.14, 0.16), headlight, Vector3(1.48, 0.5, 0.3))
			_car_part(root, Vector3(0.06, 0.14, 0.16), headlight, Vector3(1.48, 0.5, -0.3))
			_car_part(root, Vector3(0.06, 0.14, 0.16), taillight, Vector3(-1.46, 0.5, 0.3))
			_car_part(root, Vector3(0.06, 0.14, 0.16), taillight, Vector3(-1.46, 0.5, -0.3))
		3: # service vehicle: police / ambulance / fire, flashing light bar
			var body_color: Color
			var roof := 0.75
			match randi() % 3:
				0:
					body_color = Color(0.92, 0.94, 0.96) # police white
				1:
					body_color = Color(0.96, 0.96, 0.92) # ambulance
					roof = 0.95
				_:
					body_color = Color(0.85, 0.2, 0.15) # fire engine red
			_car_part(root, Vector3(1.9, roof, 0.95), _mat(body_color), Vector3(0, roof * 0.5 + 0.1, 0))
			_car_part(root, Vector3(0.8, 0.34, 0.86), glass, Vector3(0.3, roof + 0.18, 0))
			_car_part(root, Vector3(0.34, 0.34, 0.98), wheel, Vector3(-0.6, 0.17, 0))
			_car_part(root, Vector3(0.34, 0.34, 0.98), wheel, Vector3(0.6, 0.17, 0))
			_car_part(root, Vector3(0.3, 0.14, 0.34), _mat(Color(0.95, 0.12, 0.1)), Vector3(-0.22, roof + 0.42, 0), "BeaconL")
			_car_part(root, Vector3(0.3, 0.14, 0.34), _mat(Color(0.15, 0.35, 0.95)), Vector3(0.22, roof + 0.42, 0), "BeaconR")
		4: # race car: low body, rear spoiler, rare bright colours
			var race_color: Color = RACE_COLORS[randi() % RACE_COLORS.size()]
			_car_part(root, Vector3(1.9, 0.34, 0.9), _mat(race_color), Vector3(0, 0.32, 0))
			_car_part(root, Vector3(0.6, 0.22, 0.62), glass, Vector3(-0.15, 0.56, 0))
			_car_part(root, Vector3(0.5, 0.06, 1.0), _mat(Color(0.95, 0.95, 0.95)), Vector3(-0.95, 0.66, 0))
			_car_part(root, Vector3(0.06, 0.2, 0.06), _mat(Color(0.2, 0.2, 0.22)), Vector3(-0.95, 0.52, 0.3))
			_car_part(root, Vector3(0.06, 0.2, 0.06), _mat(Color(0.2, 0.2, 0.22)), Vector3(-0.95, 0.52, -0.3))
			_car_part(root, Vector3(0.32, 0.32, 0.96), wheel, Vector3(-0.6, 0.16, 0))
			_car_part(root, Vector3(0.32, 0.32, 0.96), wheel, Vector3(0.6, 0.16, 0))
		_: # bus
			_car_part(root, Vector3(3.4, 1.05, 0.95), _mat(Color(0.92, 0.76, 0.2)), Vector3(0, 0.68, 0))
			_car_part(root, Vector3(3.0, 0.32, 0.99), glass, Vector3(0, 0.95, 0))
			_car_part(root, Vector3(0.36, 0.36, 1.0), wheel, Vector3(-1.25, 0.18, 0))
			_car_part(root, Vector3(0.36, 0.36, 1.0), wheel, Vector3(1.25, 0.18, 0))
			_car_part(root, Vector3(0.06, 0.16, 0.18), headlight, Vector3(1.71, 0.55, 0.3))
			_car_part(root, Vector3(0.06, 0.16, 0.18), headlight, Vector3(1.71, 0.55, -0.3))
			_car_part(root, Vector3(0.06, 0.16, 0.18), taillight, Vector3(-1.71, 0.55, 0.3))
			_car_part(root, Vector3(0.06, 0.16, 0.18), taillight, Vector3(-1.71, 0.55, -0.3))
	return root


func _car_part(parent: Node3D, size: Vector3, material: Material, at: Vector3, part_name := "") -> void:
	var mi := MeshInstance3D.new()
	if part_name != "":
		mi.name = part_name
	var mesh := BoxMesh.new()
	mesh.size = size
	mi.mesh = mesh
	mi.material_override = material
	mi.position = at
	parent.add_child(mi)


func _make_river(row: Dictionary, z: int) -> void:
	row.dir = 1 if randf() < 0.5 else -1
	row.speed = randf_range(1.6, 2.8) * _difficulty()
	var count := randi_range(3, 4)
	var slot := (GROUND_HALF * 2.0) / float(count)
	for i in count:
		var len := randf_range(2.2, 3.4)
		var x := -GROUND_HALF + slot * i + randf_range(0.0, slot * 0.4)
		var log := _make_box(Vector3(len, 0.26, 0.7), Color(0.5, 0.33, 0.18), Vector3(x, 0.13, z * CELL))
		row.nodes.append(log)
		add_child(log)
		row.logs.append({"node": log, "x": x, "half": len * 0.5})


## Rail row: gravel bed (ground), sleepers, two rails, and a striped crossing
## Four crossing masts: an outer pair beyond SIDE_LIMIT and an inner pair
## near mid-field so the blink reads from the player's depth, not just the
## frame edge. Inner posts are thin and purely visual. Train cycle is
## driven by _update_rail.
func _make_rail(row: Dictionary, z: int) -> void:
	for i in 13:
		var sleeper := _make_box(Vector3(0.3, 0.06, 0.9), Color(0.35, 0.25, 0.15), Vector3(-15.0 + i * 2.5, 0.03, z * CELL))
		row.nodes.append(sleeper)
		add_child(sleeper)
	for dz in [-0.3, 0.3]:
		var rail := _make_box(Vector3(GROUND_HALF * 2.0, 0.06, 0.09), Color(0.72, 0.72, 0.76), Vector3(0, 0.06, z * CELL + dz))
		row.nodes.append(rail)
		add_child(rail)
	for sx in [-12.5, -9.5, 9.5, 12.5]:
		var post := _make_box(Vector3(0.1, 0.6, 0.1), Color(0.3, 0.3, 0.32), Vector3(sx, 0.3, z * CELL))
		row.nodes.append(post)
		add_child(post)
		# red/white striped mast, like the crossing posts in the original
		for i in 4:
			var stripe := _make_box(Vector3(0.12, 0.3, 0.12), Color(0.9, 0.15, 0.12) if i % 2 == 0 else Color(0.92, 0.92, 0.92), Vector3(sx, 0.75 + i * 0.3, z * CELL))
			row.nodes.append(stripe)
			add_child(stripe)
		var lamp := _make_box(Vector3(0.24, 0.24, 0.24), Color(0.9, 0.12, 0.1), Vector3(sx, 2.0, z * CELL))
		lamp.visible = false
		row.nodes.append(lamp)
		row.lamps.append(lamp)
		add_child(lamp)
	row.rail_dir = 1 if randf() < 0.5 else -1
	row.rail_speed = randf_range(TRAIN_SPEED_MIN, TRAIN_SPEED_MAX)
	row.rail_phase = 0
	row.rail_timer = randf_range(RAIL_IDLE_MIN, RAIL_IDLE_MAX)


## One train as a Node3D root facing +X (flipped for dir < 0): blue body with
## dark window band, yellow doors and stripe, nose cab, dark bogies.
func _make_train(dir: int, z: int) -> Node3D:
	var root := Node3D.new()
	root.position = Vector3(0, 0, z * CELL)
	if dir < 0:
		root.rotation.y = PI
	var body := _mat(Color(0.45, 0.65, 0.9))
	var glass := _mat(Color(0.16, 0.22, 0.32))
	var yellow := _mat(Color(0.95, 0.8, 0.15))
	var dark := _mat(Color(0.15, 0.15, 0.17))
	_car_part(root, Vector3(6.6, 1.0, 0.95), body, Vector3(-0.35, 0.7, 0))
	_car_part(root, Vector3(5.6, 0.3, 0.99), glass, Vector3(-0.35, 0.95, 0))
	_car_part(root, Vector3(6.6, 0.14, 0.99), yellow, Vector3(-0.35, 0.42, 0))
	for dx in [-2.4, -0.4, 1.6]:
		_car_part(root, Vector3(0.35, 0.72, 0.99), yellow, Vector3(dx, 0.66, 0))
	_car_part(root, Vector3(0.8, 0.62, 0.9), body, Vector3(3.25, 0.6, 0))
	_car_part(root, Vector3(0.5, 0.34, 0.9), glass, Vector3(3.15, 0.95, 0))
	_car_part(root, Vector3(0.06, 0.12, 0.5), _mat(Color(0.95, 0.95, 0.85)), Vector3(3.66, 0.6, 0))
	_car_part(root, Vector3(1.4, 0.28, 0.9), dark, Vector3(-2.65, 0.14, 0))
	_car_part(root, Vector3(1.4, 0.28, 0.9), dark, Vector3(1.95, 0.14, 0))
	return root


func _spawn_coin(row: Dictionary, x: int, z: int, kind: int) -> void:
	var coin := MeshInstance3D.new()
	var mesh := CylinderMesh.new()
	mesh.top_radius = 0.16
	mesh.bottom_radius = 0.16
	mesh.height = 0.07
	coin.mesh = mesh
	coin.material_override = _mat(Color(0.98, 0.8, 0.15) if kind == 0 else Color(0.9, 0.15, 0.12))
	coin.position = Vector3(x * CELL, 0.4, z * CELL)
	coin.rotation.x = PI * 0.5 # upright disc, faces the camera
	row.nodes.append(coin)
	row.coins.append({"node": coin, "x": x, "z": z, "kind": kind, "taken": false})
	add_child(coin)


func _spawn_tree(row: Dictionary, x: int, z: int) -> void:
	var trunk := _make_box(Vector3(0.24, 0.6, 0.24), Color(0.42, 0.28, 0.15), Vector3(x * CELL, 0.3, z * CELL))
	var canopy := _make_box(Vector3(0.75, 0.75, 0.75), Color(0.2, 0.5, 0.22).lightened(randf_range(-0.05, 0.05)), Vector3(x * CELL, 0.95, z * CELL))
	row.nodes.append(trunk)
	row.nodes.append(canopy)
	add_child(trunk)
	add_child(canopy)


func _spawn_rock(row: Dictionary, x: int, z: int) -> void:
	var rock := _make_box(Vector3(0.5, 0.35, 0.5), Color(0.55, 0.55, 0.58), Vector3(x * CELL, 0.17, z * CELL))
	row.nodes.append(rock)
	add_child(rock)


func _spawn_tuft(row: Dictionary, x: int, z: int) -> void:
	var tuft := _make_box(Vector3(0.16, 0.22, 0.16), Color(0.3, 0.6, 0.25), Vector3(x * CELL, 0.11, z * CELL + randf_range(-0.3, 0.3)))
	row.nodes.append(tuft)
	add_child(tuft)


func _despawn_row(z: int) -> void:
	var row: Dictionary = rows.get(z, {})
	if row.is_empty():
		return
	for node in row.nodes:
		node.queue_free()
	rows.erase(z)


func _make_box(size: Vector3, color: Color, at: Vector3) -> MeshInstance3D:
	var mi := MeshInstance3D.new()
	var mesh := BoxMesh.new()
	mesh.size = size
	mi.mesh = mesh
	mi.material_override = _mat(color)
	mi.position = at
	return mi


func _mat(color: Color) -> StandardMaterial3D:
	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.roughness = 1.0
	return mat


func _difficulty() -> float:
	return 1.0 + minf(float(score), 400.0) / 400.0 * 0.8


# ---------------------------------------------------------------- per-frame world

func _move_vehicles(delta: float) -> void:
	_veh_time += delta
	for z in rows:
		var row: Dictionary = rows[z]
		if row.type == RowType.RAIL:
			_update_rail(row, delta)
		for coin in row.coins:
			if not coin.taken:
				coin.node.rotation.y += delta * 4.0
		if row.cars.is_empty() and row.logs.is_empty():
			continue
		var dx := float(row.dir) * float(row.speed) * delta
		for car in row.cars:
			var sp: float = float(car.speed)
			if sp <= 0.0:
				sp = float(row.speed)
			car.x += float(row.dir) * sp * delta
			if car.x > GROUND_HALF:
				car.x -= GROUND_HALF * 2.0
			elif car.x < -GROUND_HALF:
				car.x += GROUND_HALF * 2.0
			car.node.position.x = car.x
			var beacons: Array = car.beacons
			if not beacons.is_empty():
				var blink_on := fmod(_veh_time, 0.3) < 0.15
				var bl: Node3D = beacons[0]
				var br: Node3D = beacons[1]
				bl.visible = blink_on
				br.visible = not blink_on
		for log in row.logs:
			log.x += dx
			if log.x > GROUND_HALF:
				log.x -= GROUND_HALF * 2.0
			elif log.x < -GROUND_HALF:
				log.x += GROUND_HALF * 2.0
			log.node.position.x = log.x


## Rail cycle: idle -> warning (lamps blink) -> train sweeps across -> idle.
## Warning starts RAIL_WARN_TIME before the train reaches the walkable edge,
## so a player standing on the row has ~2s of visible telegraph to clear it.
func _update_rail(row: Dictionary, delta: float) -> void:
	match int(row.rail_phase):
		0: # idle countdown
			row.rail_timer -= delta
			if row.rail_timer <= 0.0:
				row.rail_phase = 1
				row.rail_timer = RAIL_WARN_TIME
				row.rail_blink = 0.0
		1: # warning: blink the lamps
			row.rail_timer -= delta
			row.rail_blink += delta
			var on := fmod(row.rail_blink, 0.24) < 0.12
			for lamp in row.lamps:
				lamp.visible = bool(on)
			if row.rail_timer <= 0.0:
				row.rail_phase = 2
				var start_x := -float(row.rail_dir) * (GROUND_HALF + 9.0)
				var train := _make_train(int(row.rail_dir), int(row.z))
				train.position.x = start_x
				add_child(train)
				row.train = {"node": train, "x": start_x}
		2: # run: sweep until fully off the world, then rest
			var train: Dictionary = row.train
			if train.is_empty():
				row.rail_phase = 0
				row.rail_timer = randf_range(RAIL_IDLE_MIN, RAIL_IDLE_MAX)
				return
			train.x += float(row.rail_dir) * float(row.rail_speed) * delta
			train.node.position.x = float(train.x)
			# Trains start at +-25, so the free threshold must sit beyond that
			# or the train dies on its first tick, invisible (it did before).
			if absf(float(train.x)) > GROUND_HALF + 12.0:
				train.node.queue_free()
				row.train = {}
				row.rail_phase = 0
				row.rail_timer = randf_range(RAIL_IDLE_MIN, RAIL_IDLE_MAX)
				for lamp in row.lamps:
					lamp.visible = false


func _update_player_world(delta: float) -> void:
	if not player.alive or player.sinking:
		return
	var row: Dictionary = rows.get(player.row, {})
	if row.is_empty():
		return

	# Traffic: same-row overlap kills (also mid-hop, like the original).
	if row.type == RowType.ROAD:
		for car in row.cars:
			if absf(car.x - player.pos_x) < car.half + Player.BODY_HALF:
				player.die_splat()
				return

	# Rail: a sweeping train kills; the lamps only telegraph it.
	if row.type == RowType.RAIL:
		var train: Dictionary = row.train
		if not train.is_empty() and absf(float(train.x) - player.pos_x) < TRAIN_HALF + Player.BODY_HALF:
			player.die_splat()
			return

	# Water: stand on a log or sink.
	if row.type == RowType.RIVER and not player.hopping:
		var log: Dictionary = _log_under(row, player.pos_x)
		if not log.is_empty():
			player.ride(float(row.dir) * float(row.speed) * delta)
			if absf(player.pos_x) > SIDE_LIMIT + 2.0:
				player.die_splat() # carried off the world edge
				return
		else:
			player.drown()

	# Coins: collected by standing on (or hopping through) their cell.
	var cell_x := int(round(player.pos_x))
	for coin in row.coins:
		if not coin.taken and absf(float(coin.x) - float(cell_x)) < 0.5:
			coin.taken = true
			coin.node.visible = false
			if int(coin.kind) == 0:
				wallet += 1
				_coins_label.text = "COINS %d" % wallet
				_save()
			else:
				_bonus += RED_COIN_BONUS


func _log_under(row: Dictionary, x: float) -> Dictionary:
	for log in row.logs:
		if absf(log.x - x) <= log.half:
			return log
	return {}


func is_cell_blocked(x: int, z: int) -> bool:
	var row: Dictionary = rows.get(z, {})
	if row.is_empty():
		return true # never walk into ungenerated void
	return bool(row.blocked.get(x, false))


# ---------------------------------------------------------------- camera / flow

func _follow_camera(delta: float, snap: bool) -> void:
	var target := Vector3(
		clampf(player.pos_x * CELL, -CAM_X_CLAMP, CAM_X_CLAMP),
		CAM_OFFSET.y,
		player.row * CELL + CAM_OFFSET.z)
	if snap:
		_camera.global_position = target
	else:
		_camera.global_position = _camera.global_position.lerp(target, 1.0 - exp(-6.0 * delta))


func _on_player_died(reason: String) -> void:
	if state != State.PLAYING:
		return
	state = State.DYING
	_dying_timer = 0.8
	if score > best:
		best = score
		_save()
	_best_label.text = "BEST %d" % best
	_reason_label.text = reason


func _show_game_over() -> void:
	state = State.GAME_OVER
	_final_score_label.text = "SCORE  %d" % score
	_final_best_label.text = "BEST  %d" % best
	_game_over_panel.visible = true


func _load_saved() -> void:
	if _cfg.load("user://crossy.save") == OK:
		best = int(_cfg.get_value("score", "best", 0))
		wallet = int(_cfg.get_value("score", "coins", 0))


func _save() -> void:
	_cfg.set_value("score", "best", best)
	_cfg.set_value("score", "coins", wallet)
	_cfg.save("user://crossy.save")