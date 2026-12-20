using System;
using System.Collections;
using System.Collections.Generic;
using Godot;

namespace LogLudo
{
    /// <summary>
    /// Idiomatic C# wrapper for the LogLudo GDScript Autoload singleton (/root/LogLudo).
    /// Works seamlessly in Godot 4 .NET projects without duplicating any state or HTTP logic.
    /// </summary>
    public static class LogLudoClient
    {
        private static Node GetAutoload()
        {
            if (Engine.GetMainLoop() is SceneTree tree && tree.Root != null)
            {
                return tree.Root.GetNodeOrNull<Node>("LogLudo");
            }
            return null;
        }

        private static Variant ToGodotVariant(object value)
        {
            if (value == null) return default;
            if (value is Variant v) return v;
            if (value is string s) return s;
            if (value is bool b) return b;
            if (value is int i) return i;
            if (value is long l) return l;
            if (value is float f) return f;
            if (value is double d) return d;
            if (value is Vector2 v2) return v2;
            if (value is Vector3 v3) return v3;
            if (value is Color c) return c;
            if (value is GodotObject go) return go;

            if (value is IDictionary dict)
            {
                var gDict = new Godot.Collections.Dictionary();
                foreach (DictionaryEntry entry in dict)
                {
                    gDict[entry.Key?.ToString() ?? ""] = ToGodotVariant(entry.Value);
                }
                return gDict;
            }

            if (value is IEnumerable enumerable)
            {
                var gArr = new Godot.Collections.Array();
                foreach (var item in enumerable)
                {
                    gArr.Add(ToGodotVariant(item));
                }
                return gArr;
            }

            return value.ToString() ?? "";
        }

        private static Godot.Collections.Dictionary ToGodotDict(IDictionary<string, object> payload)
        {
            var gDict = new Godot.Collections.Dictionary();
            if (payload == null) return gDict;
            foreach (var kvp in payload)
            {
                gDict[kvp.Key] = ToGodotVariant(kvp.Value);
            }
            return gDict;
        }

        public static void Configure(IDictionary<string, object> options)
        {
            GetAutoload()?.Call("configure", ToGodotDict(options));
        }

        public static void Init(IDictionary<string, object> options = null)
        {
            var node = GetAutoload();
            if (node == null) return;
            if (options != null)
                node.Call("init", ToGodotDict(options));
            else
                node.Call("init");
        }

        public static void SendEvent(string eventName, IDictionary<string, object> payload = null)
        {
            GetAutoload()?.Call("send_event", eventName, ToGodotDict(payload));
        }

        public static void Flush(bool force = false)
        {
            GetAutoload()?.Call("flush", force);
        }

        public static void FlushOnSceneEntry(bool? autoEnable = null)
        {
            var node = GetAutoload();
            if (node == null) return;
            if (autoEnable.HasValue)
                node.Call("flush_on_scene_entry", autoEnable.Value);
            else
                node.Call("flush_on_scene_entry");
        }

        public static void EnterScene(string sceneName)
        {
            GetAutoload()?.Call("enter_scene", sceneName);
        }

        public static void FunnelStep(string stepId, IDictionary<string, object> payload = null)
        {
            GetAutoload()?.Call("funnel_step", stepId, ToGodotDict(payload));
        }

        public static void FunnelDropoff(string stepId, string reason = "abandoned", IDictionary<string, object> payload = null)
        {
            GetAutoload()?.Call("funnel_dropoff", stepId, reason, ToGodotDict(payload));
        }

        public static bool Experiment(string experimentName, bool defaultValue = false)
        {
            var node = GetAutoload();
            if (node == null) return defaultValue;
            return node.Call("experiment", experimentName, defaultValue).AsBool();
        }

        public static bool Experiment(string experimentName, double fallbackPercentage)
        {
            var node = GetAutoload();
            if (node == null) return false;
            return node.Call("experiment", experimentName, fallbackPercentage).AsBool();
        }

        public static bool IsExperimentsReady()
        {
            var node = GetAutoload();
            return node != null && node.Call("is_experiments_ready").AsBool();
        }

        public static void WhenExperimentsReady(Action callback, int timeoutMs = 500)
        {
            if (callback == null) return;
            var node = GetAutoload();
            if (node == null)
            {
                callback();
                return;
            }
            node.Call("when_experiments_ready", Callable.From(callback), timeoutMs);
        }

        public static void TrackPath(Node target, int maxLength = 60, string plane = "")
        {
            if (target == null) return;
            GetAutoload()?.Call("track_path", target, maxLength, plane);
        }

        public static void EnterUIScreen(string screenName)
        {
            GetAutoload()?.Call("enter_ui_screen", screenName);
        }

        public static void ExitUIScreen(string screenName = "")
        {
            GetAutoload()?.Call("exit_ui_screen", screenName);
        }

        public static void TrackUI(string elementId, IDictionary<string, object> options = null)
        {
            GetAutoload()?.Call("track_ui", elementId, ToGodotDict(options));
        }

        public static void TrackUIControl(Control control, string elementId = "", InputEvent inputEvent = null, string interaction = "click", IDictionary<string, object> options = null)
        {
            if (control == null) return;
            GetAutoload()?.Call("track_ui_control", control, elementId, inputEvent, interaction, ToGodotDict(options));
        }

        public static void TrackUIImpression(string elementId, IDictionary<string, object> options = null)
        {
            GetAutoload()?.Call("track_ui_impression", elementId, ToGodotDict(options));
        }

        public static void BindUIButton(BaseButton button, string elementId = "", string screenName = "")
        {
            if (button == null) return;
            GetAutoload()?.Call("bind_ui_button", button, elementId, screenName);
        }

        public static void TrackUIMiss(string screenName, Vector2 pointerPos, IEnumerable<Control> controls, float maxMargin = 0.5f, string inputType = "mouse")
        {
            var gArr = new Godot.Collections.Array();
            if (controls != null)
            {
                foreach (var c in controls)
                {
                    if (c != null) gArr.Add(c);
                }
            }
            GetAutoload()?.Call("track_ui_miss", screenName, pointerPos, gArr, maxMargin, inputType);
        }

        public static void SamplePath(string key, float x, float y, int maxLength = 60)
        {
            GetAutoload()?.Call("sample_path", key, x, y, maxLength);
        }

        public static void StopTrackingPath(Node target)
        {
            if (target == null) return;
            GetAutoload()?.Call("stop_tracking_path", target);
        }

        public static string StartLink(string scope = "default")
        {
            var node = GetAutoload();
            return node != null ? node.Call("start_link", scope).AsString() : "";
        }

        public static string GetLink(string scope = "default")
        {
            var node = GetAutoload();
            if (node == null) return null;
            var res = node.Call("get_link", scope);
            return res.VariantType == Variant.Type.Nil ? null : res.AsString();
        }

        public static void ClearLink(string scope = "default")
        {
            GetAutoload()?.Call("clear_link", scope);
        }

        public static void AggregateAdd(string name, object value, string aggType = "sum")
        {
            GetAutoload()?.Call("aggregate_add", name, ToGodotVariant(value), aggType);
        }

        public static Variant AggregatePop(string name)
        {
            var node = GetAutoload();
            return node != null ? node.Call("aggregate_pop", name) : default;
        }

        public static Godot.Collections.Dictionary AggregateGetAll(bool pop = false)
        {
            var node = GetAutoload();
            return node != null ? node.Call("aggregate_get_all", pop).AsGodotDictionary() : new Godot.Collections.Dictionary();
        }

        public static void HandleError(string message, string stackTrace = "", string severity = "error", IDictionary<string, object> extra = null)
        {
            GetAutoload()?.Call("handle_error", message, stackTrace, severity, ToGodotDict(extra));
        }

        public static void HandleException(Exception ex, string severity = "fatal_crash")
        {
            if (ex == null) return;
            HandleError(ex.Message, ex.StackTrace ?? "", severity);
        }

        /// <summary>
        /// Executes custom telemetry code inside a try/catch guard so unexpected runtime exceptions
        /// never interrupt gameplay.
        /// </summary>
        public static void SafeRun(Action action)
        {
            if (action == null) return;
            try
            {
                action();
            }
            catch (Exception)
            {
                // Telemetry failures must never crash gameplay.
            }
        }

        public static bool CaptureScene(string sceneNameOverride = "")
        {
            var node = GetAutoload();
            return node != null && node.Call("capture_scene", sceneNameOverride).AsBool();
        }

        public static bool CaptureAllScenes()
        {
            var node = GetAutoload();
            return node != null && node.Call("capture_all_scenes").AsBool();
        }
    }
}
