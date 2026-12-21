extends Node3D

@onready var track: TrackGenerator = $Track
@onready var terrain: TerrainGenerator = $Terrain
@onready var car: DriftCar = $Car
@onready var camera: ChaseCamera = $ChaseCamera
@onready var hud: CanvasLayer = $HUD

var _start_transform: Transform3D = Transform3D.IDENTITY
var _fall_limit: float = -35.0


func _ready() -> void:
	car.recovered.connect(_on_car_recovered)
	get_window().grab_focus()
	var track_info: Dictionary = track.generate()
	_start_transform = track_info.start_transform
	terrain.generate(track, _start_transform.origin)
	car.reset_to(_start_transform)

	camera.target = car
	hud.car = car


func _process(_delta: float) -> void:
	# The road and the land around it are generated as the car drives.
	track.update(car.global_position)
	terrain.update(car.global_position)
	if car.global_position.y < _fall_limit:
		car.reset_to(_road_transform_near(car.global_position))


func _unhandled_key_input(event: InputEvent) -> void:
	var key := event as InputEventKey
	if key == null or not key.pressed or key.echo:
		return
	if key.keycode == KEY_R or key.physical_keycode == KEY_R:
		get_tree().reload_current_scene()
		
func _input(event: InputEvent) -> void:
	if event is InputEventKey:
		print("key: ", event.as_text(), " pressed=", event.pressed)

func _on_car_recovered() -> void:
	car.place_at(_road_transform_near(car.global_position))


## A spot on the built road nearest [param point], facing along the road.
func _road_transform_near(point: Vector3) -> Transform3D:
	var best: int = 0
	var best_dist: float = INF
	for i in track.centerline.size():
		var d: float = point.distance_squared_to(track.centerline[i] + Vector3.UP * 1.25)
		if d < best_dist:
			best_dist = d
			best = i

	var pos: Vector3 = track.centerline[best] + Vector3.UP * 1.25
	return Transform3D(Basis.IDENTITY, pos).looking_at(pos + track.tangents[best], Vector3.UP)
