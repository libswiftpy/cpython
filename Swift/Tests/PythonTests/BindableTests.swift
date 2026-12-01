import Testing
@testable import Python
import CPython

/// Counted in `deinit`, to see when Python lets a bound object go.
private nonisolated(unsafe) var livingThings = 0

@MainActor
final class Thing: PythonBindable {
    public var _pythonCache = PythonBindingCache()

    var number: Int

    init(number: Int) {
        self.number = number
        livingThings += 1
    }

    deinit { livingThings -= 1 }

    @MainActor static let pyType: PyType = .make("Thing", module: cpy.newmodule("thing_module")) { type in
        type.function("doubled(self) -> int") { object, _ in
            PyAPI.return { try Thing.cast(object).number * 2 }
        }
    }
}

/// Swift's reference to a `Thing`, which `rebound_module.kept()` hands back.
@MainActor
private enum Kept {
    static var thing: Thing?
}

/// Binds `__new__` the way the `@Scriptable` macro does.
@MainActor
final class Counted: PythonBindable {
    public var _pythonCache = PythonBindingCache()

    @MainActor static let pyType: PyType = .make("Counted") { type in
        type.function("__new__(cls, *args, **kwargs)") {
            __new__(PyArguments(method: $0, $1))
        }
    }
}

@Suite(.serialized)
@MainActor
struct BindableTests {
    init() throws { try PyRuntime.initialize() }

    @Test func roundTripsThroughPython() throws {
        let thing = Thing(number: 21)
        let object = try thing.toPython()

        #expect(Thing(object.reference) === thing)
        #expect(object.typeName == "Thing")
    }

    /// The cache is what makes one Swift object one Python object. Without it
    /// each conversion makes a new wrapper, so `is` fails and anything Python
    /// put on the object is lost.
    @Test func oneSwiftObjectIsOnePythonObject() throws {
        let thing = Thing(number: 1)

        cpy.main.first = try thing.toPython()
        cpy.main.second = try thing.toPython()

        #expect(try PyRuntime.evaluate("first is second") == "True")
    }

    @Test func aBoundMethodReadsTheSwiftValue() throws {
        let thing = Thing(number: 21)
        cpy.main.doubling = try thing.toPython()

        #expect(try PyRuntime.evaluate("doubling.doubled()") == "42")
    }

    @Test func pythonKeepsTheSwiftObjectAlive() throws {
        let before = livingThings
        do {
            let thing = Thing(number: 1)
            cpy.main.held = try thing.toPython()
        }
        // Only Python holds it now.
        #expect(livingThings == before + 1)

        try PyRuntime.run("del held")
        #expect(livingThings == before)
    }

    /// Main runs Python, which drops a bound object's Python half on another
    /// thread, then asks for the object again before main sleeps: it has to
    /// get a new Python object, not the freed one.
    @Test func droppedOnAnotherThreadThenReturnedOnMain() throws {
        let module = try #require(cpy.newmodule("rebound_module"))
        module.def("kept() -> Thing") { _, _ in
            PyAPI.return { Kept.thing }
        }
        let before = livingThings
        do {
            let thing = Thing(number: 21)
            Kept.thing = thing
            cpy.main.dropped = try thing.toPython()
        }

        try PyRuntime.run("""
        import rebound_module, threading
        def drop():
            global dropped
            del dropped
        dropping = threading.Thread(target=drop)
        dropping.start()
        dropping.join()
        again = rebound_module.kept()
        doubled = again.doubled()
        """)
        #expect(try PyRuntime.evaluate("doubled") == "42")

        try PyRuntime.run("del again")
        Kept.thing = nil
        #expect(livingThings == before)
    }

    /// An instance Python built itself carries no Swift value, so converting it
    /// has to answer nil rather than dereference nothing.
    @Test func anEmptyInstanceDoesNotConvert() throws {
        _ = Thing.pyType
        try PyRuntime.run("import thing_module; empty = thing_module.Thing()")

        let empty = try #require(cpy.main.empty)
        #expect(Thing(empty.reference) == nil)
        #expect(throws: PythonError.self) { try Thing.cast(empty.reference) }
    }

    /// `Path()` from Python: the macro binds `__new__`, and Python calls it
    /// with the class, not with an instance.
    @Test func pythonCanConstructABoundType() throws {
        let module = try #require(cpy.newmodule("construct_module"))
        module[dynamicMember: "Counted"] = Counted.pyType.object

        try PyRuntime.run("""
        import construct_module
        made = construct_module.Counted()
        name = type(made).__name__
        """)
        #expect(try PyRuntime.evaluate("name") == "Counted")

        // The instance Python built carries no Swift value yet, so it does not
        // read back as one.
        let made: Python.PyObject = try #require(cpy.main.made)
        #expect(Counted(made.reference) == nil)
    }

    /// Errors raised in C print the C name, which isn't `builtins.Counted`.
    @Test func aTypeMadeWithoutAModuleHasABareCName() throws {
        let type = UnsafeMutableRawPointer(Counted.pyType.reference).assumingMemoryBound(to: PyTypeObject.self)
        #expect(String(cString: type.pointee.tp_name) == "Counted")
        #expect(String(cString: UnsafeMutableRawPointer(Thing.pyType.reference)
            .assumingMemoryBound(to: PyTypeObject.self).pointee.tp_name) == "Thing")
    }

    /// A Python subclass reaches the bound `__new__` with itself as the class,
    /// and must get an instance of itself, not of the base.
    @Test func aPythonSubclassIsItsOwnType() throws {
        let module = try #require(cpy.newmodule("subclass_module"))
        module[dynamicMember: "Counted"] = Counted.pyType.object

        try PyRuntime.run("""
        import subclass_module
        class Sub(subclass_module.Counted):
            def __init__(self):
                super().__init__()
                self.tag = 'sub'
        sub = Sub()
        """)
        #expect(try PyRuntime.evaluate("type(sub).__name__") == "Sub")
        #expect(try PyRuntime.evaluate("sub.tag") == "sub")
    }
}
