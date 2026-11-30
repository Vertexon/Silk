/*
 * Silk — Pyodide bridge (runs in a headless WKWebView).
 *
 * Swift -> JS
 *   SpyderBridge.boot({ indexURLs, packages, dpi })
 *   SpyderBridge.execute({ id, code })
 *   SpyderBridge.refresh({ id })
 *   SpyderBridge.preview({ id, name })
 *   SpyderBridge.help({ id, symbol, source })
 *   SpyderBridge.complete({ id, source, line, column, triggerKind, expression, prefix })
 *   SpyderBridge.deleteVariable({ id, name })
 *   SpyderBridge.clearVariables({ id })
 *   SpyderBridge.listFiles({ id })
 *   SpyderBridge.writeFile({ id, name, base64 })
 *   SpyderBridge.readFile({ id, name })
 *   SpyderBridge.deleteFile({ id, name })
 *
 * JS -> Swift (window.webkit.messageHandlers.spyder, JSON-encoded string)
 *   { type: "status",  detail }
 *   { type: "stdout",  stream: "stdout" | "stderr", text }
 *   { type: "ready",   version, packages }
 *   { type: "result",  id, ok, error?, durationMs, variables, plots }
 *   { type: "workspace", id, variables }
 *   { type: "preview", id, preview }
 *   { type: "help",    id, help }
 *   { type: "completions", id, items }
 *   { type: "variableDeleted", id, name, removed }
 *   { type: "variablesCleared", id, count }
 *   { type: "files", id, files, error? }
 *   { type: "fileData", id, name, base64, size, error? }
 *   { type: "fileOperation", id, name, ok, size?, error? }
 *   { type: "failure", message }
 *   { type: "log",     message }
 */
(function () {
  "use strict";

  if (window.SpyderBridge) { return; }

  const bridge = {};
  window.SpyderBridge = bridge;

  const state = {
    pyodide: null,
    runtime: null,
    booting: false,
    booted: false,
    running: false,
    scriptURL: null,
    packages: [],
    dpi: 120,
  };

  // MARK: Swift transport

  function post(payload) {
    try {
      // Send pre-serialized JSON so Swift decodes directly with JSONDecoder
      // without WebKit NSDictionary boxing + JSONSerialization re-encoding.
      window.webkit.messageHandlers.spyder.postMessage(JSON.stringify(payload));
    } catch (error) {
      console.error("[silk] message handler unavailable", error);
    }
  }

  function status(detail) {
    post({ type: "status", phase: "boot", detail: String(detail || "") });
  }

  function describeError(error) {
    if (!error) { return "Unknown error."; }
    if (typeof error === "string") { return error; }
    if (error.message) { return String(error.message); }
    return String(error);
  }

  function toPlainJS(proxy, depth) {
    try {
      const converted = proxy.toJs({ dict_converter: Object.fromEntries, depth: depth });
      if (converted instanceof Map) {
        return Object.fromEntries(converted);
      }
      return converted;
    } finally {
      proxy.destroy();
    }
  }

  // MARK: Streaming stdout / stderr

  function makeWriter(stream) {
    const decoder = new TextDecoder("utf-8");
    let pending = "";

    function flushPending() {
      if (!pending) { return; }
      post({ type: "stdout", stream: stream, text: pending });
      pending = "";
    }

    return {
      isatty: false,
      write(buffer) {
        pending += decoder.decode(buffer, { stream: true });
        if (pending.length >= 4096 || pending.indexOf("\n") !== -1) {
          flushPending();
        }
        // Emscripten expects the number of bytes consumed.
        return buffer.length;
      },
      flush() {
        const tail = decoder.decode();
        if (tail) { pending += tail; }
        flushPending();
      },
    };
  }

  let stdoutWriter = null;
  let stderrWriter = null;

  function flushOutputStreams() {
    if (stdoutWriter) { stdoutWriter.flush(); }
    if (stderrWriter) { stderrWriter.flush(); }
  }

  // MARK: Interactive input

  // Bridges Python's stdin to a native text prompt. window.prompt blocks the
  // page's JavaScript until WKWebView's UI delegate answers, which is what lets
  // Pyodide's synchronous input() receive a real line instead of EOF.
  function nativeInput(promptText) {
    flushOutputStreams();

    let response = null;
    try {
      response = window.prompt(String(promptText || ""), "");
    } catch (error) {
      console.error("[silk] native prompt failed", error);
      return null;
    }

    if (response === null || response === undefined) {
      return null;
    }

    const value = String(response);
    // Echo the entered line so the console reads like a terminal transcript.
    post({ type: "stdout", stream: "stdout", text: value + "\n" });
    return value;
  }

  // MARK: Isolated Python runtime module (`_silk_runtime`)

  // Executed in its own module namespace (`sys.modules["_silk_runtime"]`) so
  // user globals in `__main__` remain completely clean.
  const PYTHON_RUNTIME_SOURCE = String.raw`
import ast
import base64
import builtins
import importlib
import importlib.util
import inspect
import io
import keyword
import os
import pkgutil
import sys
import types

_MAX_PLOTS = 10
_PLOTS = []
_USER_GLOBALS = {}
_ORIGINAL_INPUT = builtins.input
_IMPORT_CACHE_KEY = None
_IMPORT_CACHE_NS = {}


def _input(prompt=""):
    """Replacement for builtins.input() that asks the host app for a line.
    Cancelling the native panel raises EOFError, exactly like Ctrl-D."""
    if prompt:
        sys.stdout.write(str(prompt))
        sys.stdout.flush()
    try:
        value = _native_input(str(prompt))
    except Exception as error:
        raise EOFError("input() is unavailable: " + str(error))
    if value is None:
        raise EOFError("EOF when reading a line")
    return str(value)


def _png_size(payload):
    if len(payload) < 24 or payload[:8] != b"\x89PNG\r\n\x1a\n":
        return (0, 0)
    return (int.from_bytes(payload[16:20], "big"), int.from_bytes(payload[20:24], "big"))


def _push_plot(item):
    if len(_PLOTS) < _MAX_PLOTS:
        _PLOTS.append(item)


def _capture_figure(fig):
    buffer = io.BytesIO()
    fig.savefig(
        buffer,
        format="png",
        dpi=_dpi,
        bbox_inches="tight",
        pad_inches=0.08,
        facecolor=fig.get_facecolor(),
    )
    raw = buffer.getvalue()
    buffer.close()
    width, height = _png_size(raw)
    return {
        "png": base64.b64encode(raw).decode("ascii"),
        "width": width,
        "height": height,
        "figure": int(getattr(fig, "number", 0) or 0),
    }


def _show(*args, **kwargs):
    """Replacement for plt.show(): rasterize every open figure instead of
    asking a GUI backend to display it."""
    import matplotlib.pyplot as plt

    for number in list(plt.get_fignums()):
        try:
            _push_plot(_capture_figure(plt.figure(number)))
        except Exception:
            pass
    plt.close("all")


def install(user_globals):
    global _USER_GLOBALS
    _USER_GLOBALS = user_globals
    builtins.input = _input

    # Matplotlib must render off-screen: the webagg backend wants a DOM canvas per
    # figure, while AGG writes straight into a BytesIO buffer we can base64.
    try:
        import matplotlib

        matplotlib.use("AGG", force=True)
        import matplotlib.pyplot as plt

        plt.show = _show
    except ImportError:
        pass
    try:
        import numpy  # noqa: F401
    except ImportError:
        pass


def take_plots():
    """Captures figures the user never called show() on, then drains the queue."""
    try:
        import matplotlib.pyplot as plt
    except ImportError:
        items = list(_PLOTS)
        _PLOTS.clear()
        return items

    for number in list(plt.get_fignums()):
        try:
            _push_plot(_capture_figure(plt.figure(number)))
        except Exception:
            pass
    plt.close("all")
    items = list(_PLOTS)
    _PLOTS.clear()
    return items


def _kind(value):
    np = sys.modules.get("numpy")
    module = type(value).__module__
    name = type(value).__name__
    if np is not None and isinstance(value, np.ndarray):
        return "array"
    if module.startswith("pandas"):
        if name == "DataFrame":
            return "dataframe"
        if name == "Series":
            return "series"
    if isinstance(value, (list, tuple, set, frozenset, range)):
        return "list"
    if isinstance(value, dict):
        return "dictionary"
    if isinstance(value, str):
        return "string"
    if isinstance(value, bool) or (np is not None and isinstance(value, np.bool_)):
        return "boolean"
    if isinstance(value, (int, float, complex)) or (np is not None and isinstance(value, np.number)):
        return "number"
    if callable(value):
        return "function"
    return "object"


def _shape(value):
    shape = getattr(value, "shape", None)
    if shape is not None:
        try:
            dimensions = [int(item) for item in shape]
        except Exception:
            dimensions = []
        if dimensions:
            return "x".join(str(item) for item in dimensions)
        return "scalar"
    if isinstance(value, (list, tuple, set, frozenset, dict, str, bytes, bytearray)):
        return "len " + str(len(value))
    return "-"


def _summary(value):
    if callable(value):
        name = getattr(value, "__name__", None)
        if name:
            return "def " + str(name) + "()"
    try:
        text = repr(value)
    except Exception as error:
        return "<unreadable: " + type(error).__name__ + ">"
    text = " ".join(text.split())
    if len(text) > 170:
        text = text[:169] + "..."
    return text


def _type_name(value):
    cls = type(value)
    if cls.__module__ in ("builtins", "__main__"):
        return cls.__name__
    return cls.__module__ + "." + cls.__name__


def _cell(value):
    try:
        # NumPy 2 reprs scalars as np.int64(1); show the bare value.
        if type(value).__module__.split(".")[0] == "numpy" and hasattr(value, "item"):
            value = value.item()
        text = repr(value)
    except Exception as error:
        return "<" + type(error).__name__ + ">"
    text = " ".join(text.split())
    if len(text) > 60:
        text = text[:59] + "..."
    return text


def inspect_variable(name):
    namespace = _USER_GLOBALS
    if name not in namespace:
        return {
            "name": name,
            "kind": "object",
            "columns": [],
            "rows": [],
            "totalRows": 0,
            "totalColumns": 0,
            "note": "",
            "repr": "",
            "error": "Variable '" + name + "' is no longer defined.",
        }

    value = namespace[name]
    kind = _kind(value)
    rendered = _summary(value)
    max_rows = 100
    max_columns = 10
    columns = []
    rows = []
    note = ""
    total_rows = 1
    total_columns = 1

    try:
        if kind == "array":
            dtype = "dtype " + str(value.dtype)
            if value.ndim == 0:
                columns = ["Name", "Value"]
                rows = [[name, _cell(value)]]
                note = dtype
            elif value.ndim == 1:
                total_rows = int(value.shape[0])
                columns = ["Index", "Value"]
                for index in range(min(total_rows, max_rows)):
                    rows.append([str(index), _cell(value[index])])
                note = dtype
            else:
                matrix = value.reshape(-1, value.shape[-1]) if value.ndim > 2 else value
                total_rows = int(matrix.shape[0])
                total_columns = int(matrix.shape[1])
                shown = min(total_columns, max_columns)
                columns = ["Index"] + [str(index) for index in range(shown)]
                for row_index in range(min(total_rows, max_rows)):
                    row = [str(row_index)]
                    for column_index in range(shown):
                        row.append(_cell(matrix[row_index, column_index]))
                    rows.append(row)
                note = dtype
                if value.ndim > 2:
                    note += " · N-D array flattened to 2-D"
                if total_columns > shown:
                    note += " · " + str(shown) + " of " + str(total_columns) + " columns"

        elif kind == "dataframe":
            total_rows = int(len(value))
            total_columns = int(len(value.columns))
            shown = min(total_columns, max_columns)
            columns = ["Index"] + [str(column) for column in list(value.columns)[:shown]]
            for row_index in range(min(total_rows, max_rows)):
                row = [str(value.index[row_index])]
                for column_index in range(shown):
                    row.append(_cell(value.iloc[row_index, column_index]))
                rows.append(row)
            note = "dtypes: " + ", ".join(str(item) for item in list(value.dtypes)[:shown])
            if total_columns > shown:
                note += " · " + str(shown) + " of " + str(total_columns) + " columns"

        elif kind == "series":
            total_rows = int(len(value))
            columns = ["Index", "Value"]
            for row_index in range(min(total_rows, max_rows)):
                rows.append([str(value.index[row_index]), _cell(value.iloc[row_index])])
            note = "dtype " + str(value.dtype)

        elif kind == "dictionary":
            items = list(value.items())
            total_rows = len(items)
            total_columns = 2
            columns = ["Key", "Value"]
            for key, item in items[:max_rows]:
                rows.append([_cell(key), _cell(item)])
            note = "dict · " + str(len(items)) + " entries"

        elif kind == "list":
            items = list(value)
            total_rows = len(items)
            columns = ["Index", "Value"]
            for index, item in enumerate(items[:max_rows]):
                rows.append([str(index), _cell(item)])
            note = type(value).__name__ + " · " + str(len(items)) + " items"

        elif kind == "string":
            lines = value.splitlines() or [""]
            total_rows = len(lines)
            columns = ["Line", "Text"]
            for index, line in enumerate(lines[:max_rows]):
                rows.append([str(index + 1), line[:200]])
            note = "str · " + str(len(value)) + " characters"

        else:
            columns = ["Name", "Value"]
            rows = [[name, rendered]]
            note = _type_name(value)
    except Exception as error:
        return {
            "name": name,
            "kind": kind,
            "columns": [],
            "rows": [],
            "totalRows": 0,
            "totalColumns": 0,
            "note": "",
            "repr": rendered,
            "error": type(error).__name__ + ": " + str(error),
        }

    if total_rows > max_rows:
        note += " · showing " + str(max_rows) + " of " + str(total_rows) + " rows"

    return {
        "name": name,
        "kind": kind,
        "columns": columns,
        "rows": rows,
        "totalRows": total_rows,
        "totalColumns": total_columns,
        "note": note,
        "repr": rendered,
        "error": "",
    }


def _resolve_dotted(name, namespace):
    parts = name.split(".")
    if not parts or parts[0] not in namespace:
        return None
    obj = namespace[parts[0]]
    for attr in parts[1:]:
        try:
            obj = getattr(obj, attr)
        except Exception:
            return None
    return obj


def _is_safe_doc_module(module_name):
    if not module_name:
        return False
    root = module_name.split(".")[0]
    if root in sys.modules:
        return True
    try:
        spec = importlib.util.find_spec(root)
    except Exception:
        return False
    if spec is None:
        return False
    origin = getattr(spec, "origin", None) or ""
    cwd = os.getcwd()
    # Skip importing local scripts from the user's working directory during Docs
    # lookup to avoid unintended side effects before execution.
    if origin and cwd and os.path.abspath(origin).startswith(os.path.abspath(cwd) + os.sep):
        return False
    return True


def _extract_import_nodes(source_text):
    try:
        tree = ast.parse(source_text)
        return [node for node in tree.body if isinstance(node, (ast.Import, ast.ImportFrom))]
    except Exception:
        pass

    # Fallback for incomplete/mid-typing buffers where full ast.parse fails.
    nodes = []
    for raw_line in source_text.splitlines():
        stripped = raw_line.strip()
        if not (stripped.startswith("import ") or stripped.startswith("from ")):
            continue
        try:
            mini = ast.parse(stripped)
            for node in mini.body:
                if isinstance(node, (ast.Import, ast.ImportFrom)):
                    nodes.append(node)
        except Exception:
            continue
    return nodes


def _import_namespace(source_text):
    """Builds a namespace from the file's top-level import statements using
    importlib so Docs and code completion resolve aliases before execution."""
    global _IMPORT_CACHE_KEY, _IMPORT_CACHE_NS
    if not source_text:
        return {}

    import_lines = tuple(
        line.strip()
        for line in source_text.splitlines()
        if line.lstrip().startswith(("import ", "from "))
    )
    if not import_lines:
        return {}
    if import_lines == _IMPORT_CACHE_KEY:
        return _IMPORT_CACHE_NS

    staging = {}
    for node in _extract_import_nodes(source_text):
        if isinstance(node, ast.Import):
            for alias in node.names:
                if not _is_safe_doc_module(alias.name):
                    continue
                try:
                    mod = importlib.import_module(alias.name)
                    if alias.asname:
                        staging[alias.asname] = mod
                    else:
                        root_name = alias.name.split(".")[0]
                        staging[root_name] = importlib.import_module(root_name)
                except Exception:
                    continue
        elif isinstance(node, ast.ImportFrom):
            if node.level or not node.module or not _is_safe_doc_module(node.module):
                continue
            try:
                mod = importlib.import_module(node.module)
                for alias in node.names:
                    if alias.name == "*":
                        continue
                    bound = alias.asname or alias.name
                    if hasattr(mod, alias.name):
                        staging[bound] = getattr(mod, alias.name)
            except Exception:
                continue

    _IMPORT_CACHE_KEY = import_lines
    _IMPORT_CACHE_NS = staging
    return staging


def help_symbol(name, source_text=""):
    target = _resolve_dotted(name, _USER_GLOBALS)

    if target is None:
        imported = _import_namespace(source_text)
        if imported:
            target = _resolve_dotted(name, imported)

    if target is None and "." not in name and hasattr(builtins, name):
        target = getattr(builtins, name)

    if target is _input:
        target = _ORIGINAL_INPUT

    if target is None:
        return {
            "symbol": name,
            "title": name,
            "signature": name,
            "module": "",
            "doc": "",
            "error": "No object named '" + name + "' is defined in the session or the file's imports.",
        }

    module = getattr(target, "__module__", "") or ""
    if not module:
        module = type(target).__module__

    try:
        signature = name + str(inspect.signature(target))
    except Exception:
        signature = name

    doc = ""
    try:
        doc = inspect.getdoc(target) or ""
    except Exception:
        doc = ""
    if not doc:
        doc = getattr(target, "__doc__", "") or ""
    doc = doc.strip()
    if len(doc) > 4000:
        doc = doc[:3999] + "…"

    title = getattr(target, "__name__", None) or type(target).__name__
    return {
        "symbol": name,
        "title": str(title),
        "signature": signature,
        "module": str(module),
        "doc": doc,
        "error": "",
    }


def delete_variable(name):
    if name in _USER_GLOBALS:
        del _USER_GLOBALS[name]
        return True
    return False


def list_files():
    root = os.getcwd()
    files = []
    try:
        names = sorted(os.listdir(root))
    except Exception:
        names = []
    for name in names:
        if name.startswith("."):
            continue
        path = os.path.join(root, name)
        if not os.path.isfile(path):
            continue
        try:
            size = os.path.getsize(path)
        except Exception:
            size = 0
        files.append({"name": name, "size": int(size)})
    return {"directory": root, "files": files}


def cwd():
    return os.getcwd()


def clear_workspace():
    removed = 0
    for name in list(_USER_GLOBALS.keys()):
        if name.startswith("_"):
            continue
        _USER_GLOBALS.pop(name, None)
        removed += 1
    return removed


def workspace():
    variables = []
    for name, value in list(_USER_GLOBALS.items()):
        if name.startswith("_"):
            continue
        if isinstance(value, types.ModuleType):
            continue
        try:
            variables.append({
                "name": name,
                "type": _type_name(value),
                "shape": _shape(value),
                "summary": _summary(value),
                "kind": _kind(value),
            })
        except Exception:
            continue
        if len(variables) >= 300:
            break
    variables.sort(key=lambda item: item["name"].lower())
    return {"variables": variables, "count": len(variables)}


# MARK: Spyder-style code completion


def _allows_completion_name(name, prefix):
    if not name:
        return False
    if name.startswith("__"):
        return prefix.startswith("_")
    if name.startswith("_"):
        return prefix.startswith("_")
    return True


def _completion_match_tier(name, prefix):
    if not prefix:
        return 0
    if prefix.startswith("__") and not name.startswith("__"):
        return None
    if prefix.startswith("_") and not name.startswith("_"):
        return None
    if name.startswith(prefix):
        return 0
    low_name = name.lower()
    low_prefix = prefix.lower()
    if low_name.startswith(low_prefix):
        return 1
    # Subsequence match (Spyder/fuzzy style)
    pi = 0
    plen = len(low_prefix)
    for ch in low_name:
        if ch == low_prefix[pi]:
            pi += 1
            if pi == plen:
                return 2
    if low_prefix in low_name:
        return 3
    return None


def _completion_kind(obj):
    if obj is _input:
        return "builtin"
    if isinstance(obj, types.ModuleType):
        return "module"
    if isinstance(obj, type):
        return "class"
    if isinstance(obj, (property,)):
        return "property"
    if isinstance(obj, (types.MethodType, types.BuiltinMethodType)):
        return "method"
    if isinstance(obj, types.BuiltinFunctionType):
        return "builtin"
    if isinstance(obj, types.FunctionType) or callable(obj):
        return "function"
    return "variable"


def _completion_detail(obj, kind):
    if kind == "module":
        return "module"
    if kind == "class":
        return "class"
    if kind in ("function", "method", "builtin"):
        return kind
    if kind == "property":
        return "property"
    shape = _shape(obj)
    tname = _type_name(obj).split(".")[-1]
    if shape and shape != "-":
        return tname + " (" + shape + ")"
    return tname


def _brief_doc(obj):
    if obj is _input:
        obj = _ORIGINAL_INPUT
    try:
        raw = inspect.getdoc(obj) or ""
    except Exception:
        raw = ""
    if not raw:
        return ""
    first_para = raw.strip().split("\n\n")[0]
    compact = " ".join(first_para.split())
    if len(compact) > 800:
        compact = compact[:799] + "\u2026"
    return compact


def _brief_signature(name, obj):
    if obj is _input:
        obj = _ORIGINAL_INPUT
    if not callable(obj):
        return ""
    try:
        sig = name + str(inspect.signature(obj))
    except Exception:
        return ""
    if len(sig) > 4000:
        sig = sig[:3999] + "\u2026"
    return sig


def _safe_getattr(target, attr):
    # Use getattr_static first so @property getters are never executed during completion.
    try:
        static_val = inspect.getattr_static(target, attr)
        if isinstance(static_val, property):
            return static_val
    except Exception:
        pass
    try:
        return getattr(target, attr)
    except Exception:
        return None


def _infer_static_target(expression, source_text, namespace):
    expr = expression.strip()
    if not expr:
        return None
    if expr[0] in ("\"", "'") or (len(expr) >= 2 and expr[0] in "fFrRbBuU" and expr[1] in ("\"", "'")):
        return str
    if expr.startswith("[") and expr.endswith("]"):
        return list
    if expr.startswith("{") and expr.endswith("}"):
        return dict
    if expr.startswith("(") and expr.endswith(")"):
        return tuple

    # Scan backwards for simple assignments of expr = ... before execution.
    if "." not in expr and expr.isidentifier() and source_text:
        np_mod = sys.modules.get("numpy")
        pd_mod = sys.modules.get("pandas")
        plt_mod = sys.modules.get("matplotlib.pyplot")
        for raw_line in reversed(source_text.splitlines()):
            line = raw_line.strip()
            if not line or line.startswith("#"):
                continue
            # Match fig, ax = plt.subplots(...)
            if "=" in line and not line.startswith(("if ", "elif ", "while ", "assert ", "return ")):
                lhs, _, rhs = line.partition("=")
                if rhs.startswith("="):
                    continue
                lhs_parts = [p.strip() for p in lhs.split(",")]
                if expr not in lhs_parts:
                    continue
                rhs_s = rhs.strip()
                if rhs_s.startswith(("\"", "'", "f\"", "f'", "r\"", "r'", "str(")):
                    return str
                if rhs_s.startswith(("[", "list(")):
                    return list
                if rhs_s.startswith(("{", "dict(")):
                    return dict
                if rhs_s.startswith(("tuple(",)):
                    return tuple
                if rhs_s.startswith(("set(",)):
                    return set
                if np_mod is not None and any(
                    tok in rhs_s for tok in (".array(", ".zeros(", ".ones(", ".linspace(", ".arange(", ".empty(", ".eye(", ".full(", ".random.")
                ):
                    return np_mod.ndarray
                if pd_mod is not None:
                    if ".DataFrame(" in rhs_s or ".read_csv(" in rhs_s:
                        return getattr(pd_mod, "DataFrame", None)
                    if ".Series(" in rhs_s:
                        return getattr(pd_mod, "Series", None)
                if plt_mod is not None and ".subplots(" in rhs_s and len(lhs_parts) == 2:
                    try:
                        import matplotlib.figure as _mf
                        import matplotlib.axes as _ma
                        return _mf.Figure if lhs_parts[0] == expr else _ma.Axes
                    except Exception:
                        pass
                # Match x = MyClass(...) where MyClass is in namespace
                if "(" in rhs_s:
                    ctor = rhs_s.split("(", 1)[0].strip()
                    resolved = _resolve_dotted(ctor, namespace)
                    if isinstance(resolved, type):
                        return resolved
                break
    return None


def _resolve_expression(expression, source_text):
    target = _resolve_dotted(expression, _USER_GLOBALS)
    if target is not None:
        return target
    imported = _import_namespace(source_text)
    if imported:
        target = _resolve_dotted(expression, imported)
        if target is not None:
            return target
    if "." not in expression and hasattr(builtins, expression):
        return getattr(builtins, expression)
    combined = {}
    if imported:
        combined.update(imported)
    combined.update(_USER_GLOBALS)
    return _infer_static_target(expression, source_text, combined)


def _complete_attributes(expression, prefix, source_text):
    target = _resolve_expression(expression, source_text)
    if target is None:
        return []
    try:
        raw_names = dir(target)
    except Exception:
        return []

    candidates = []
    for name in raw_names:
        if not _allows_completion_name(name, prefix):
            continue
        tier = _completion_match_tier(name, prefix)
        if tier is None:
            continue
        urank = 2 if name.startswith("__") else (1 if name.startswith("_") else 0)
        candidates.append((tier, urank, len(name), name.lower(), name))

    candidates.sort()
    items = []
    is_class_or_instance = not isinstance(target, types.ModuleType)

    for idx, (_, _, _, _, name) in enumerate(candidates[:80]):
        member = _safe_getattr(target, name)
        kind = _completion_kind(member)
        if is_class_or_instance and kind == "function":
            kind = "method"
        detail = _completion_detail(member, kind)
        sig = _brief_signature(name, member) if idx < 60 else ""
        doc = _brief_doc(member) if idx < 60 else ""
        items.append({
            "label": name,
            "insertText": name,
            "kind": kind,
            "detail": detail,
            "signature": sig,
            "doc": doc,
            "priority": 1,
        })
    return items


def _complete_import_modules(parent_module, prefix):
    names = set()
    if parent_module:
        if _is_safe_doc_module(parent_module):
            try:
                mod = importlib.import_module(parent_module)
                mod_path = getattr(mod, "__path__", None)
                if mod_path is not None:
                    for info in pkgutil.iter_modules(mod_path):
                        names.add(info.name)
            except Exception:
                pass
    else:
        stdlib = getattr(sys, "stdlib_module_names", ())
        for name in stdlib:
            if not name.startswith("_"):
                names.add(name)
        for name in list(sys.modules.keys()):
            root = name.split(".")[0]
            if root and not root.startswith("_"):
                names.add(root)
        for known in ("numpy", "matplotlib", "scipy", "pandas", "sympy", "micropip"):
            names.add(known)
        try:
            for fname in os.listdir(os.getcwd()):
                if fname.endswith(".py") and not fname.startswith("_"):
                    names.add(fname[:-3])
        except Exception:
            pass

    scored = []
    for name in names:
        if not _allows_completion_name(name, prefix):
            continue
        tier = _completion_match_tier(name, prefix)
        if tier is None:
            continue
        scored.append((tier, len(name), name.lower(), name))
    scored.sort()
    return [
        {
            "label": name,
            "insertText": name,
            "kind": "module",
            "detail": "module",
            "signature": "",
            "doc": "",
            "priority": 1,
        }
        for (_, _, _, name) in scored[:80]
    ]


def _complete_from_import(module_name, prefix):
    if not _is_safe_doc_module(module_name):
        return []
    try:
        mod = importlib.import_module(module_name)
    except Exception:
        return []

    names = set(dir(mod))
    mod_path = getattr(mod, "__path__", None)
    if mod_path is not None:
        try:
            for info in pkgutil.iter_modules(mod_path):
                names.add(info.name)
        except Exception:
            pass

    scored = []
    for name in names:
        if not _allows_completion_name(name, prefix):
            continue
        tier = _completion_match_tier(name, prefix)
        if tier is None:
            continue
        urank = 2 if name.startswith("__") else (1 if name.startswith("_") else 0)
        scored.append((tier, urank, len(name), name.lower(), name))
    scored.sort()

    items = []
    for idx, (_, _, _, _, name) in enumerate(scored[:80]):
        member = _safe_getattr(mod, name)
        kind = "module" if member is None else _completion_kind(member)
        detail = "module" if member is None else _completion_detail(member, kind)
        sig = _brief_signature(name, member) if (member is not None and idx < 60) else ""
        doc = _brief_doc(member) if (member is not None and idx < 60) else ""
        items.append({
            "label": name,
            "insertText": name,
            "kind": kind,
            "detail": detail,
            "signature": sig,
            "doc": doc,
            "priority": 1,
        })
    return items


def _complete_call_arguments(expression, prefix, source_text):
    items = []
    target = _resolve_expression(expression, source_text)
    if target is not None:
        if target is _input:
            target = _ORIGINAL_INPUT
        full_sig = _brief_signature(expression, target)
        doc = _brief_doc(target)
        try:
            sig = inspect.signature(target)
            for param_name, param in sig.parameters.items():
                if param.kind not in (
                    inspect.Parameter.POSITIONAL_OR_KEYWORD,
                    inspect.Parameter.KEYWORD_ONLY,
                ):
                    continue
                if param_name in ("self", "cls"):
                    continue
                label = param_name + "="
                if _completion_match_tier(label, prefix) is None:
                    continue
                if param.default is not inspect.Parameter.empty:
                    default_repr = repr(param.default)
                    if len(default_repr) > 28:
                        default_repr = default_repr[:27] + "\u2026"
                    detail = "default=" + default_repr
                else:
                    detail = "param"
                items.append({
                    "label": label,
                    "insertText": label,
                    "kind": "parameter",
                    "detail": detail,
                    "signature": full_sig,
                    "doc": doc,
                    "priority": 0,
                })
        except Exception:
            pass
    # Also include live identifier matches (user may be passing a positional variable).
    items.extend(_complete_identifiers(prefix, source_text))
    return items[:80]


def _complete_identifiers(prefix, source_text):
    combined = {}
    imported = _import_namespace(source_text)
    for name, value in imported.items():
        combined[name] = (value, 2)
    for name, value in list(_USER_GLOBALS.items()):
        combined[name] = (value, 1)

    scored = []
    for name, (value, priority) in combined.items():
        if not _allows_completion_name(name, prefix):
            continue
        tier = _completion_match_tier(name, prefix)
        if tier is None:
            continue
        scored.append((tier, priority, len(name), name.lower(), name, value))

    for name in dir(builtins):
        if name in combined or not _allows_completion_name(name, prefix):
            continue
        tier = _completion_match_tier(name, prefix)
        if tier is None:
            continue
        scored.append((tier, 3, len(name), name.lower(), name, getattr(builtins, name, None)))

    scored.sort(key=lambda row: (row[0], row[1], row[2], row[3]))
    items = []
    for idx, (_, priority, _, _, name, value) in enumerate(scored[:60]):
        kind = _completion_kind(value)
        if priority == 3 and kind == "function":
            kind = "builtin"
        detail = _completion_detail(value, kind)
        sig = _brief_signature(name, value) if idx < 45 else ""
        doc = _brief_doc(value) if idx < 45 else ""
        items.append({
            "label": name,
            "insertText": name,
            "kind": kind,
            "detail": detail,
            "signature": sig,
            "doc": doc,
            "priority": priority,
        })

    for kw in keyword.kwlist:
        if _completion_match_tier(kw, prefix) is not None:
            kind = "constant" if kw in ("True", "False", "None") else "keyword"
            items.append({
                "label": kw,
                "insertText": kw,
                "kind": kind,
                "detail": kind,
                "signature": "",
                "doc": "",
                "priority": 4,
            })
    return items[:80]


def complete(source_text, line, column, trigger_kind, expression="", prefix=""):
    try:
        if trigger_kind == "attribute":
            return _complete_attributes(expression, prefix, source_text)
        if trigger_kind == "importModule":
            return _complete_import_modules(expression, prefix)
        if trigger_kind == "fromImport":
            return _complete_from_import(expression, prefix)
        if trigger_kind == "callArgument":
            return _complete_call_arguments(expression, prefix, source_text)
        return _complete_identifiers(prefix, source_text)
    except Exception:
        return []
`;

  const PYTHON_BOOTSTRAP_LOADER = String.raw`
import sys as _silk_sys
import types as _silk_types

_silk_mod = _silk_types.ModuleType("_silk_runtime")
_silk_mod.__dict__["_native_input"] = _silk_native_input
_silk_mod.__dict__["_dpi"] = _silk_dpi
exec(compile(_silk_runtime_source, "<silk-runtime>", "exec"), _silk_mod.__dict__)
_silk_sys.modules["_silk_runtime"] = _silk_mod

del _silk_sys, _silk_types, _silk_native_input, _silk_dpi, _silk_runtime_source
_silk_mod.install(globals())
del _silk_mod
`;

  // MARK: Boot

  function loadRuntimeScript(indexURL) {
    return new Promise(function (resolve, reject) {
      if (state.scriptURL === indexURL && typeof window.loadPyodide === "function") {
        resolve();
        return;
      }
      const script = document.createElement("script");
      script.src = indexURL + "pyodide.js";
      script.async = true;
      script.onload = function () {
        state.scriptURL = indexURL;
        resolve();
      };
      script.onerror = function () {
        reject(new Error("Unable to load " + script.src));
      };
      document.head.appendChild(script);
    });
  }

  async function boot(configuration) {
    if (state.booted) {
      post({ type: "ready", version: state.pyodide.version, packages: state.packages });
      return;
    }
    if (state.booting) { return; }

    state.booting = true;
    state.dpi = Number(configuration && configuration.dpi) || 120;

    const indexURLs = Array.isArray(configuration && configuration.indexURLs)
      ? configuration.indexURLs
      : [];
    const packages = Array.isArray(configuration && configuration.packages)
      ? configuration.packages
      : ["numpy", "matplotlib"];

    let lastError = null;

    for (let index = 0; index < indexURLs.length; index += 1) {
      const indexURL = indexURLs[index];
      try {
        status(index === 0 ? "Starting the Python runtime..." : "Retrying with the web runtime...");
        await loadRuntimeScript(indexURL);

        const pyodide = await loadPyodide({ indexURL: indexURL });
        state.pyodide = pyodide;

        stdoutWriter = makeWriter("stdout");
        stderrWriter = makeWriter("stderr");
        pyodide.setStdout(stdoutWriter);
        pyodide.setStderr(stderrWriter);
        pyodide.setStdin({
          stdin: function () {
            const value = nativeInput("");
            return value === null ? null : value + "\n";
          },
          isatty: false,
        });

        status("Installing " + packages.join(", ") + "...");
        await pyodide.loadPackage(packages, {
          messageCallback: function (message) { status(message); },
          errorCallback: function (message) { console.warn("[silk] package", message); },
        });

        status("Configuring Matplotlib...");
        pyodide.globals.set("_silk_native_input", nativeInput);
        pyodide.globals.set("_silk_dpi", state.dpi);
        pyodide.globals.set("_silk_runtime_source", PYTHON_RUNTIME_SOURCE);
        await pyodide.runPythonAsync(PYTHON_BOOTSTRAP_LOADER);

        if (state.runtime) {
          try { state.runtime.destroy(); } catch (error) { /* ignore */ }
        }
        state.runtime = pyodide.pyimport("_silk_runtime");

        state.booted = true;
        state.booting = false;
        state.packages = packages;
        post({ type: "ready", version: pyodide.version, packages: packages });
        return;
      } catch (error) {
        lastError = error;
        if (state.runtime) {
          try { state.runtime.destroy(); } catch (destroyError) { /* ignore */ }
          state.runtime = null;
        }
        state.pyodide = null;
        console.error("[silk] boot attempt failed", indexURL, error);
      }
    }

    state.booting = false;
    post({
      type: "failure",
      message: "Pyodide could not start. " + describeError(lastError),
    });
  }

  // MARK: Workspace

  function readWorkspace() {
    if (!state.runtime) { return { variables: [], count: 0 }; }
    const proxy = state.runtime.workspace();
    return toPlainJS(proxy, 4) || { variables: [], count: 0 };
  }

  // MARK: Execution

  async function execute(request) {
    const id = String((request && request.id) || "");
    const code = String((request && request.code) || "");

    if (!state.pyodide || !state.runtime || !state.booted) {
      post({
        type: "result",
        id: id,
        ok: false,
        durationMs: 0,
        variables: [],
        plots: [],
        error: "Python is not ready yet.",
      });
      return;
    }

    if (state.running) {
      post({
        type: "result",
        id: id,
        ok: false,
        durationMs: 0,
        variables: [],
        plots: [],
        error: "A cell is already running.",
      });
      return;
    }

    state.running = true;
    const startedAt = performance.now();
    let errorText = null;

    // Auto-load known Pyodide packages (e.g. scipy, pandas, sympy) on demand.
    try {
      await state.pyodide.loadPackagesFromImports(code, {
        messageCallback: function (message) {
          if (message) {
            post({ type: "log", message: String(message) });
          }
        },
      });
    } catch (error) {
      console.warn("[silk] loadPackagesFromImports skipped", error);
    }

    try {
      await state.pyodide.runPythonAsync(code, { filename: "<silk-cell>" });
    } catch (error) {
      errorText = describeError(error);
    }

    flushOutputStreams();

    let plots = [];
    try {
      const plotsProxy = state.runtime.take_plots();
      plots = toPlainJS(plotsProxy, 3) || [];
    } catch (error) {
      console.error("[silk] plot capture failed", error);
    }

    let workspace = { variables: [] };
    try {
      workspace = readWorkspace();
    } catch (error) {
      console.error("[silk] workspace snapshot failed", error);
    }

    state.running = false;
    const payload = {
      type: "result",
      id: id,
      ok: errorText === null,
      durationMs: Math.round(performance.now() - startedAt),
      variables: workspace.variables || [],
      count: workspace.count || 0,
      plots: plots || [],
    };
    if (errorText !== null) { payload.error = errorText; }
    post(payload);
  }

  function refresh(request) {
    const id = String((request && request.id) || "");
    if (!state.runtime || !state.booted) { return; }

    let variables = [];
    try {
      variables = readWorkspace().variables || [];
    } catch (error) {
      console.error("[silk] workspace refresh failed", error);
    }
    post({ type: "workspace", id: id, variables: variables });
  }

  // MARK: Variable inspection

  const IDENTIFIER_PATTERN = /^[A-Za-z_][A-Za-z0-9_]*$/;
  const DOTTED_PATTERN = /^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$/;

  function previewVariable(request) {
    const id = String((request && request.id) || "");
    const name = String((request && request.name) || "");

    if (!state.runtime || !state.booted) {
      post({ type: "preview", id: id, preview: { name: name, error: "Python is not ready yet." } });
      return;
    }
    if (!IDENTIFIER_PATTERN.test(name)) {
      post({ type: "preview", id: id, preview: { name: name, error: "Invalid variable name." } });
      return;
    }

    try {
      const proxy = state.runtime.inspect_variable(name);
      const payload = toPlainJS(proxy, 5) || { name: name, error: "Empty preview." };
      post({ type: "preview", id: id, preview: payload });
    } catch (error) {
      post({ type: "preview", id: id, preview: { name: name, error: describeError(error) } });
    }
  }

  function documentSymbol(request) {
    const id = String((request && request.id) || "");
    const symbol = String((request && request.symbol) || "");
    const source = String((request && request.source) || "");

    if (!state.runtime || !state.booted) {
      post({ type: "help", id: id, help: { symbol: symbol, error: "Python is not ready yet." } });
      return;
    }
    if (!DOTTED_PATTERN.test(symbol)) {
      post({ type: "help", id: id, help: { symbol: symbol, error: "Invalid symbol name." } });
      return;
    }

    try {
      const proxy = state.runtime.help_symbol(symbol, source);
      const payload = toPlainJS(proxy, 3) || { symbol: symbol, error: "Empty result." };
      post({ type: "help", id: id, help: payload });
    } catch (error) {
      post({ type: "help", id: id, help: { symbol: symbol, error: describeError(error) } });
    }
  }

  function completeCode(request) {
    const id = String((request && request.id) || "");
    if (!state.runtime || !state.booted || state.running) {
      post({ type: "completions", id: id, items: [] });
      return;
    }

    const source = String((request && request.source) || "");
    const line = Number((request && request.line) || 1);
    const column = Number((request && request.column) || 1);
    const triggerKind = String((request && request.triggerKind) || "identifier");
    const expression = String((request && request.expression) || "");
    const prefix = String((request && request.prefix) || "");

    try {
      const proxy = state.runtime.complete(source, line, column, triggerKind, expression, prefix);
      const items = toPlainJS(proxy, 3) || [];
      post({ type: "completions", id: id, items: Array.isArray(items) ? items : [] });
    } catch (error) {
      console.warn("[silk] completion failed", error);
      post({ type: "completions", id: id, items: [] });
    }
  }

  function deleteVariable(request) {
    const id = String((request && request.id) || "");
    const name = String((request && request.name) || "");
    let removed = false;

    if (state.runtime && state.booted && IDENTIFIER_PATTERN.test(name)) {
      try {
        removed = Boolean(state.runtime.delete_variable(name));
      } catch (error) {
        console.error("[silk] delete failed", error);
      }
    }

    post({ type: "variableDeleted", id: id, name: name, removed: removed });
    refresh({ id: id });
  }

  // MARK: Workspace files

  function workspaceDirectory() {
    try {
      return String(state.runtime.cwd());
    } catch (error) {
      return "/home/pyodide";
    }
  }

  function sanitizeFileName(value) {
    const raw = String(value || "");
    if (!raw || raw.indexOf("\u0000") !== -1) { return null; }
    const name = raw.split("/").pop().split("\\").pop();
    if (!name || name === "." || name === "..") { return null; }
    return name;
  }

  function base64ToBytes(base64) {
    const binary = atob(String(base64 || ""));
    const bytes = new Uint8Array(binary.length);
    for (let index = 0; index < binary.length; index += 1) {
      bytes[index] = binary.charCodeAt(index);
    }
    return bytes;
  }

  function bytesToBase64(bytes) {
    let binary = "";
    const chunk = 0x8000;
    for (let index = 0; index < bytes.length; index += chunk) {
      binary += String.fromCharCode.apply(null, bytes.subarray(index, index + chunk));
    }
    return btoa(binary);
  }

  function listFiles(request) {
    const id = String((request && request.id) || "");

    if (!state.runtime || !state.booted) {
      post({ type: "files", id: id, files: [], error: "Python is not ready yet." });
      return;
    }

    try {
      const proxy = state.runtime.list_files();
      const payload = toPlainJS(proxy, 3);
      post({ type: "files", id: id, files: (payload && payload.files) || [] });
    } catch (error) {
      post({ type: "files", id: id, files: [], error: describeError(error) });
    }
  }

  function writeFile(request) {
    const id = String((request && request.id) || "");
    const name = sanitizeFileName(request && request.name);
    const pyodide = state.pyodide;

    if (!pyodide || !state.runtime || !state.booted) {
      post({ type: "fileOperation", id: id, name: name || "", ok: false, error: "Python is not ready yet." });
      return;
    }
    if (!name) {
      post({ type: "fileOperation", id: id, name: "", ok: false, error: "Invalid file name." });
      return;
    }

    try {
      const bytes = base64ToBytes(request && request.base64);
      pyodide.FS.writeFile(workspaceDirectory() + "/" + name, bytes);
      post({ type: "fileOperation", id: id, name: name, ok: true, size: bytes.length });
    } catch (error) {
      post({ type: "fileOperation", id: id, name: name, ok: false, error: describeError(error) });
    }
  }

  function readFile(request) {
    const id = String((request && request.id) || "");
    const name = sanitizeFileName(request && request.name);
    const pyodide = state.pyodide;

    if (!pyodide || !state.runtime || !state.booted) {
      post({ type: "fileData", id: id, name: name || "", base64: "", size: 0, error: "Python is not ready yet." });
      return;
    }
    if (!name) {
      post({ type: "fileData", id: id, name: "", base64: "", size: 0, error: "Invalid file name." });
      return;
    }

    try {
      const bytes = pyodide.FS.readFile(workspaceDirectory() + "/" + name);
      post({ type: "fileData", id: id, name: name, base64: bytesToBase64(bytes), size: bytes.length });
    } catch (error) {
      post({ type: "fileData", id: id, name: name, base64: "", size: 0, error: describeError(error) });
    }
  }

  function deleteFile(request) {
    const id = String((request && request.id) || "");
    const name = sanitizeFileName(request && request.name);
    const pyodide = state.pyodide;

    if (!pyodide || !state.runtime || !state.booted) {
      post({ type: "fileOperation", id: id, name: name || "", ok: false, error: "Python is not ready yet." });
      return;
    }
    if (!name) {
      post({ type: "fileOperation", id: id, name: "", ok: false, error: "Invalid file name." });
      return;
    }

    try {
      pyodide.FS.unlink(workspaceDirectory() + "/" + name);
      post({ type: "fileOperation", id: id, name: name, ok: true });
    } catch (error) {
      post({ type: "fileOperation", id: id, name: name, ok: false, error: describeError(error) });
    }
  }

  function clearVariables(request) {
    const id = String((request && request.id) || "");
    let removed = 0;

    if (state.runtime && state.booted) {
      try {
        removed = Number(state.runtime.clear_workspace()) || 0;
      } catch (error) {
        console.error("[silk] clear workspace failed", error);
      }
      post({ type: "variablesCleared", id: id, count: removed });
      refresh({ id: id });
    } else {
      post({ type: "variablesCleared", id: id, count: 0 });
    }
  }

  // MARK: Public surface

  bridge.boot = function (configuration) {
    boot(configuration);
  };

  bridge.execute = function (request) {
    execute(request);
  };

  bridge.refresh = function (request) {
    refresh(request);
  };

  bridge.preview = function (request) {
    previewVariable(request);
  };

  bridge.help = function (request) {
    documentSymbol(request);
  };

  bridge.complete = function (request) {
    completeCode(request);
  };

  bridge.deleteVariable = function (request) {
    deleteVariable(request);
  };

  bridge.clearVariables = function (request) {
    clearVariables(request);
  };

  bridge.listFiles = function (request) {
    listFiles(request);
  };

  bridge.writeFile = function (request) {
    writeFile(request);
  };

  bridge.readFile = function (request) {
    readFile(request);
  };

  bridge.deleteFile = function (request) {
    deleteFile(request);
  };

  bridge.isReady = function () {
    return state.booted;
  };

  window.addEventListener("error", function (event) {
    post({ type: "log", message: "JavaScript error: " + describeError(event.error || event.message) });
  });

  window.addEventListener("unhandledrejection", function (event) {
    post({ type: "log", message: "JavaScript rejection: " + describeError(event.reason) });
  });

  // Signal that the bridge object exists even before Pyodide loads.
  post({ type: "status", phase: "bridge", detail: "Bridge ready" });
})();
