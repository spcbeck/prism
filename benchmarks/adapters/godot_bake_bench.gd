extends SceneTree

func _init() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() < 2:
		push_error("Usage: godot --headless --script godot_bake_bench.gd -- <2d|3d> <out_path> [size]")
		quit(1)
		return

	var mode := args[0]
	var out_path := args[1]
	var size := int(args[2]) if args.size() >= 3 else (512 if mode == "2d" else 64)

	var noise := FastNoiseLite.new()
	noise.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	noise.fractal_type = FastNoiseLite.FRACTAL_FBM
	noise.fractal_octaves = 4
	noise.frequency = 0.03

	if mode == "2d":
		var img := noise.get_seamless_image(size, size, false, false, false, false)
		img.save_png(out_path)
	elif mode == "3d":
		var cols := int(ceil(sqrt(float(size))))
		var rows := int(ceil(float(size) / float(cols)))
		var sheet := Image.create(cols * size, rows * size, false, Image.FORMAT_RGBA8)
		for z in range(size):
			var r := z / cols
			var c := z % cols
			for y in range(size):
				for x in range(size):
					var v := noise.get_noise_3d(float(x), float(y), float(z)) * 0.5 + 0.5
					sheet.set_pixel(c * size + x, r * size + y, Color(v, v, v, 1.0))
		sheet.save_png(out_path)
	else:
		push_error("Unknown mode: " + mode)
		quit(1)
		return

	quit(0)
