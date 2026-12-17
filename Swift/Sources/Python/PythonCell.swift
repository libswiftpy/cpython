import CPython

extension PyRuntime {
    /// Calls `function` with string arguments, returning a new reference.
    nonisolated static func call(
        _ function: PyRef,
        with arguments: [String]
    ) throws(PythonError) -> PyRef {
        guard let tuple = PyTuple_New(arguments.count) else {
            throw .SystemError("could not allocate an argument tuple")
        }
        defer { Py_DecRef(tuple) }

        for (index, argument) in arguments.enumerated() {
            guard let value = PyUnicode_FromString(argument) else {
                throw .SystemError("could not allocate a string")
            }
            // Steals the reference it is given.
            PyTuple_SetItem(tuple, index, value)
        }

        guard let result = PyObject_Call(function, tuple, nil) else {
            throw raisedError()
        }
        return result
    }

    /// `str()` of a raised exception, with its traceback, or `nil` when the
    /// helpers are not up yet — which is the one case that must not recurse.
    nonisolated static func formattedException(
        _ exception: PyRef
    ) -> String? {
        guard helpers != nil,
              let format = try? helper("_format_exception") else { return nil }
        defer { Py_DecRef(format) }

        guard let tuple = PyTuple_New(1) else { return nil }
        defer { Py_DecRef(tuple) }
        Py_IncRef(exception)
        PyTuple_SetItem(tuple, 0, exception)

        guard let text = PyObject_Call(format, tuple, nil) else {
            PyErr_Clear()
            return nil
        }
        defer { Py_DecRef(text) }

        return PyUnicode_AsUTF8(text).map(String.init(cString:))
    }

    nonisolated static func cacheSource(_ source: String, filename: String) throws(PythonError) {
        let cache = try helper("_cache_source")
        defer { Py_DecRef(cache) }
        let result = try call(cache, with: [source, filename])
        Py_DecRef(result)
    }

    /// The `_swiftpy` module, holding what is easier to write in Python than
    /// through the C API. Built on first use and kept until a finalize.
    private nonisolated(unsafe) static var helpers: PyRef?

    /// Before a finalize: the next interpreter builds its own.
    nonisolated static func dropHelpers() {
        Py_DecRef(helpers)
        helpers = nil
    }

    /// Returns a new reference to one of the helpers.
    nonisolated static func helper(_ name: String) throws(PythonError) -> PyRef {
        if helpers == nil {
            guard let module = PyImport_AddModule("_swiftpy"),
                  let namespace = PyModule_GetDict(module) else {
                throw .SystemError("could not make the _swiftpy module")
            }
            guard PyRun_StringFlags(helperSource, Py_file_input, namespace, namespace, nil) != nil else {
                throw raisedError()
            }
            Py_IncRef(module)
            helpers = module
        }

        guard let function = PyObject_GetAttrString(helpers, name) else {
            throw raisedError()
        }
        return function
    }

    private nonisolated static let helperSource = """
        import ast

        # As other notebooks do, only the last line's value shows, unless a `;`
        # ends it.
        def _compile_cell(source, filename):
            try:
                tree = ast.parse(source, filename)
                last = tree.body[-1] if tree.body else None
                if isinstance(last, ast.Expr) and not source.rstrip().endswith(';'):
                    hook = ast.parse('__import__("sys").displayhook()', mode='eval').body
                    hook.args.append(last.value)
                    last.value = ast.fix_missing_locations(ast.copy_location(hook, last.value))
                # 0x2000: a top-level await compiles to a coroutine.
                return compile(tree, filename, 'exec', 0x2000)
            except SyntaxError as error:
                # Returned for Swift to raise, so its traceback starts at the
                # cell rather than in this helper and ast.
                return error.with_traceback(None)

        # What a Swift-backed __await__ returns: an iterator that hands the
        # object to the driver, which sends the result of the work back in.
        def _awaitable(request):
            return (yield request)

        class _SwiftAwaitable:
            def __init__(self, seconds):
                self.seconds = seconds

            def __await__(self):
                return _awaitable(self)

        def sleep(seconds):
            return _SwiftAwaitable(seconds)

        # The def standing in front of a binding. CPython's own argument binding
        # does what pocketpy's py_bind does: keywords by name, defaults filled,
        # *args one tuple, **kwargs one dict, all handed on in declaration order.
        def _wrap(signature, raw, docstring, is_async=False):
            import ast
            name = signature[:signature.index('(')].strip()
            arguments = ast.parse('def ' + signature + ': pass').body[0].args
            names = [a.arg for a in arguments.posonlyargs + arguments.args]
            if arguments.vararg:
                names.append(arguments.vararg.arg)
            names += [a.arg for a in arguments.kwonlyargs]
            if arguments.kwarg:
                names.append(arguments.kwarg.arg)
            namespace = {'_raw': raw}
            exec('def ' + signature + ':\\n    return _raw(' + ', '.join(names) + ')', namespace)
            function = namespace[name]
            # Names in annotations (Any, View, ...) are not in this namespace,
            # so serve VALUE as FORWARDREF: inspect.signature would raise
            # NameError otherwise, which kills rlcompleter's completions.
            import annotationlib
            if annotate := function.__annotate__:
                def _annotate(format):
                    if format == annotationlib.Format.VALUE:
                        format = annotationlib.Format.FORWARDREF
                    return annotationlib.call_annotate_function(annotate, format)
                function.__annotate__ = _annotate
            function.__doc__ = docstring
            function._interface = signature
            function._is_async = is_async
            return function

        def _cache_source(source, filename):
            import linecache
            linecache.cache[filename] = (
                len(source),
                None,
                source.splitlines(keepends=True),
                filename,
            )

        def _format_exception(exception):
            import traceback
            return ''.join(traceback.format_exception(exception, colorize=True))
        """
}
