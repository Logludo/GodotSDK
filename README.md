# LogLudo Godot SDK (Godot 4.x)

Lightweight, privacy-first telemetry, SceneLytics™ spatial heatmaps, progression funnels, and A/B experiments for Godot 4.x (GDScript + C# interop).

## Why LogLudo?
* **Zero PII by design:** No IP addresses, no device fingerprinting, and no persistent user IDs. Events rely on anonymous session context (`days_since_install`, `session_count`, `active_mask`, and sticky A/B buckets `1–10`), keeping your game GDPR, CCPA, and COPPA exempt out of the box.
* **100% Pure GDScript + C# Wrapper:** No native GDExtension binaries or platform-specific C++ toolchains to compile. Works across Windows, macOS, Linux, Web (HTML5), Android, and iOS.
* **2D & 3D SceneLytics™:** Track `Node2D` and `Node3D` movement breadcrumbs, causal `link_id` chains, and press `Ctrl+Shift+F9` / `Ctrl+Shift+F10` in debug runs to upload tiled 2D or top-down 3D scene captures.

## Installation

1. Copy `addons/logludo/` into your Godot project's `res://addons/logludo/` folder (or install from the Godot AssetLib).
2. In Godot, go to **Project → Project Settings → Plugins** and enable **LogLudo Analytics** (this registers the `LogLudo` autoload automatically).
3. Set your Game ID in **Project → Project Settings → LogLudo → Game Id** (enable *Advanced Settings*) or call:

```gdscript
func _ready() -> void:
	LogLudo.configure({ "game_id": "YOUR_GAME_ID_HERE" })
```

4. Or connect your GitHub repo on **Dashboard → Integration** and let Autolytics install and instrument your game automatically.

## Documentation

Check out the [Official Godot SDK Documentation](https://docs.logludo.com/godot/)!
