import CPython
import PythonModules
#if !SWIFTPY_PYTHON_EXTENSION
internal import _apple_support
internal import encodings
internal import stdlib
internal import zlibmodule
internal import math
internal import _random
internal import _sha2
internal import _lsprof
internal import _struct
internal import binascii
internal import _csv
internal import array
internal import cmathmodule
internal import _md5
internal import _sha1
internal import _sha3
internal import _blake2
internal import _sqlite3
internal import unicodedata
internal import pyexpat
internal import select
internal import _socket
#if os(macOS)
internal import _posixsubprocess
internal import _scproxy
#endif
#endif

/// PythonModules' module type, for `initialize(modules:)`, without re-exporting the rest of it.
public typealias PythonModule = PythonModules.PythonModule

import Foundation

/// A minimal embedded CPython interpreter.
///
/// CPython is a process-wide singleton, so every entry point here is static,
/// mirroring the C API it wraps.
///
/// Two threads run Python: main, which holds the GIL whenever its run loop is
/// awake, and ``PythonActor``'s, which borrows it in between. The
/// `nonisolated` members expect the GIL held; see ``GIL``.
@MainActor
public enum PyRuntime {
    /// The stdlib always linked in: what the interpreter imports while starting,
    /// plus the C modules behind the pure-Python stdlib the package ships.
    public static var essentialModules: [PythonModule] {
        #if SWIFTPY_PYTHON_EXTENSION
        return []
        #else
        var modules: [PythonModule] = [
            .encodings, .appleSupport, .stdlib, .zlib, .math, .random, .sha2, .lsprof,
            .struct, .binascii, .csv, .array, .cmath, .md5, .sha1, .sha3, .blake2,
            .sqlite3, .unicodedata, .pyexpat, .select, .socket,
        ]
        #if os(macOS)
        modules += [.posixSubprocess, .scproxy]
        #endif
        return modules
        #endif
    }

    /// Modules from other packages, to set before the interpreter starts.
    public static var additionalModules: [PythonModule] = []

    /// The interpreter's version, e.g. `3.16.0a0 (heads/main, ...)`.
    public static var version: String { String(cString: Py_GetVersion()) }

    public static var isInitialized: Bool { Py_IsInitialized() != 0 }

    /// Starts the interpreter.
    ///
    /// The configuration is *isolated*: no `site` import, no environment
    /// variables, no signal handlers — only what an embedded interpreter needs.
    ///
    /// Call it on the main thread: main keeps the GIL it takes here for as long
    /// as its run loop is awake, and ``PythonActor`` runs while it sleeps.
    public static func initialize(modules: [PythonModule] = []) throws(PythonError) {
        guard !isInitialized else { return }

        let all = essentialModules + additionalModules + modules
        let searchPaths = all.flatMap(\.searchPaths)
        guard !searchPaths.isEmpty else {
            throw .ImportError("no stdlib bundled; run Swift/build.sh")
        }

        // The inittab is read during initialization, so C modules have to be
        // registered before it.
        for builtin in all.flatMap(\.builtins) {
            // CPython stores the name pointer as-is, so it has to outlive this
            // call: the copy is deliberately never freed.
            let name = strdup(builtin.name)
            guard PyImport_AppendInittab(name, builtin.initializer) == 0 else {
                throw .SystemError("could not register \(builtin.name)")
            }
        }

        // zoneinfo asks sysconfig for the tz database, and sysconfig has no
        // build data here; the isolated config ignores PYTHON* variables, but
        // os.environ still carries this one to zoneinfo.
        setenv("PYTHONTZPATH", "/usr/share/zoneinfo", 1)

        #if DEBUG
        // The isolated config ignores PYTHONMALLOC. The compile-time flag is for
        // installed builds, which get no launch environment (pyprompt/PyPrompt#252).
        #if SWIFTPY_PYTHONMALLOC_DEBUG
        let debugAllocator = true
        #else
        let debugAllocator = ProcessInfo.processInfo.environment["SWIFTPY_PYTHONMALLOC"] == "malloc_debug"
        #endif
        if debugAllocator {
            var preconfiguration = PyPreConfig()
            PyPreConfig_InitIsolatedConfig(&preconfiguration)
            preconfiguration.allocator = Int32(PYMEM_ALLOCATOR_MALLOC_DEBUG.rawValue)
            // Py_InitializeFromConfig keeps an existing preconfiguration.
            try check(Py_PreInitialize(&preconfiguration))
        }
        #endif

        var configuration = PyConfig()
        PyConfig_InitIsolatedConfig(&configuration)
        defer { PyConfig_Clear(&configuration) }

        // sys.path is set outright rather than computed from a prefix: the
        // stdlib is spread across one resource bundle per module, and
        // `encodings` has to be found before initialization finishes.
        for path in searchPaths {
            guard let wide = Py_DecodeLocale(path, nil) else {
                throw .ValueError("could not decode \(path)")
            }
            defer { PyMem_RawFree(wide) }
            try check(PyWideStringList_Append(&configuration.module_search_paths, wide))
        }
        configuration.module_search_paths_set = 1
        configuration.site_import = 0
        configuration.install_signal_handlers = 0
        // Never write __pycache__ next to the staged sources: they would end up
        // in the resource bundles as dead weight.
        configuration.write_bytecode = 0
        try check(Py_InitializeFromConfig(&configuration))

        // Built here rather than on first use, so `import _swiftpy` works from
        // Python code too and not only from the Swift side.
        _ = try helper("_compile_cell")

        // How long a waking main waits for a running cell to hand the GIL
        // over; the default 5 ms is a frame.
        try run("import sys; sys.setswitchinterval(\(GIL.switchInterval))")
        GIL.shareWithRunLoop()
    }

    /// Joins the interpreter that loaded this code as an extension module, in
    /// place of ``initialize(modules:)``: the C modules and `sys.path` are its own.
    /// Call it on the main thread, holding the GIL. The process stays the
    /// Python's own until ``shareWithRunLoop()``.
    public static func attach() throws(PythonError) {
        guard isInitialized else { throw .RuntimeError("no running Python to attach to") }
        guard !isAttached else { return }
        _ = try helper("_compile_cell")
        isAttached = true
    }

    /// Whether ``attach()`` joined a Python that was running already.
    public private(set) static var isAttached = false

    /// For a host that runs the main run loop on an attached Python: main
    /// shares the GIL with ``PythonActor`` from now on, as after ``initialize(modules:)``.
    public static func shareWithRunLoop() throws(PythonError) {
        try run("import sys; sys.setswitchinterval(\(GIL.switchInterval))")
        GIL.shareWithRunLoop()
    }

    /// Adds a directory to `sys.path`.
    public nonisolated static func addSearchPath(_ path: String) throws(PythonError) {
        try run("import sys; sys.path.append(\(pythonLiteral(path)))")
    }

    private nonisolated static func pythonLiteral(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "\\", with: "\\\\")
                  .replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    /// Runs a block of Python source in `__main__`. Expects the GIL held.
    public nonisolated static func run(_ source: String) throws(PythonError) {
        // The interpreter prints and clears the traceback itself, so there is
        // nothing left to report beyond the failure.
        guard PyRun_SimpleStringFlags(source, nil) == 0 else {
            throw .RuntimeError("execution failed")
        }
    }

    /// Evaluates a Python expression and returns `str()` of its result.
    public nonisolated static func evaluate(_ expression: String) throws(PythonError) -> String {
        guard let main = PyImport_AddModule("__main__"),
              let globals = PyModule_GetDict(main) else {
            throw .SystemError("__main__ is missing")
        }

        guard let result = PyRun_StringFlags(expression, Py_eval_input, globals, globals, nil) else {
            throw raisedError()
        }
        defer { Py_DecRef(result) }

        guard let text = PyObject_Str(result) else { throw raisedError() }
        defer { Py_DecRef(text) }

        guard let utf8 = PyUnicode_AsUTF8(text) else { throw raisedError() }
        return String(cString: utf8)
    }

    /// Shuts the interpreter down; ``initialize(modules:)`` can start it again.
    @discardableResult
    public static func finalize() -> Bool {
        guard isInitialized else { return true }
        GIL.stopSharing()
        dropHelpers()
        return Py_FinalizeEx() == 0
    }

    // MARK: - Errors

    private nonisolated static func check(_ status: PyStatus) throws(PythonError) {
        guard PyStatus_Exception(status) != 0 else { return }
        let message = status.err_msg.map(String.init(cString:)) ?? "unknown failure"
        throw .SystemError(message)
    }

    /// Consumes the currently raised exception, if any.
    nonisolated static func raisedError() -> PythonError {
        guard let exception = PyErr_GetRaisedException() else {
            return .SystemError("failed without raising")
        }
        defer { Py_DecRef(exception) }

        let type = typeName(of: exception)
        let traceback = formattedException(exception)

        guard let text = PyObject_Str(exception), let utf8 = PyUnicode_AsUTF8(text) else {
            return PythonError(type: type, value: "", traceback: traceback)
        }
        defer { Py_DecRef(text) }
        return PythonError(type: type, value: String(cString: utf8), traceback: traceback)
    }

    /// `type(exception).__name__`, or a fallback when even that fails.
    nonisolated static func typeName(of exception: PyRef) -> String {
        guard let type = PyObject_GetAttrString(exception, "__class__") else {
            PyErr_Clear()
            return "Exception"
        }
        defer { Py_DecRef(type) }

        guard let name = PyObject_GetAttrString(type, "__name__"),
              let utf8 = PyUnicode_AsUTF8(name) else {
            PyErr_Clear()
            return "Exception"
        }
        defer { Py_DecRef(name) }
        return String(cString: utf8)
    }
}
