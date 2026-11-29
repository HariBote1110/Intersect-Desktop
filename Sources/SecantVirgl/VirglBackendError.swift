import Foundation

/// Failures while opening the virglrenderer backend.
public enum VirglBackendError: Error, Equatable {
    /// A required library is not under the prefix's `lib` directory.
    case missingLibrary(path: String)
    /// The shim could not dlopen a library that exists.
    case libraryLoadFailed(String)
    /// EGL / ANGLE failed to start (display, config or context).
    case eglFailure(String)
    /// `virgl_renderer_init` returned a non-zero code.
    case initFailure(rc: Int32)
}
