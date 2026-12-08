import Cscproxy
import PythonModules

public extension PythonModule {
    /// The system's proxy settings, which urllib.request reads on macOS.
    static var scproxy: PythonModule {
        PythonModule(builtins: [
            Builtin("_scproxy", unsafeBitCast(CscproxyInitializer0(), to: PythonModuleInitializer.self))
        ])
    }
}
