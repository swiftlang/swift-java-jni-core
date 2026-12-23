//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2024 Apple Inc. and the Swift.org project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of Swift.org project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

#if canImport(Android)
import Android
#elseif os(Windows)
import ucrt
import WinSDK
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Darwin)
import Darwin
#endif

public typealias JavaVMPointer = UnsafeMutablePointer<JavaVM?>
typealias JNIEnvPointer = UnsafeMutablePointer<JNIEnv?>

extension FileManager {
  #if os(Windows)
  static let pathSeparator = ";"
  #else
  static let pathSeparator = ":"
  #endif
}

public final class JavaVirtualMachine: @unchecked Sendable {
  /// The JNI version that we depend on.
  static let jniVersion = JNI_VERSION_1_6

  /// Thread-local storage to detach from thread on exit
  private static let destroyTLS = ThreadLocalStorage { _ in
    try? JavaVirtualMachine.current?.detachCurrentThread()
  }

  /// The Java virtual machine instance.
  private let jvm: JavaVMPointer

  let classpath: [String]

  /// Whether to destroy the JVM on deinit.
  private let destroyOnDeinit: LockedState<Bool> // FIXME: we should require macOS 15 and then use Synchronization

  /// Adopt an existing JVM pointer.
  public init(adoptingJVM jvm: JavaVMPointer) {
    self.jvm = jvm
    self.classpath = [] // FIXME: bad...
    self.destroyOnDeinit = .init(initialState: false)
  }

  /// Initialize a new Java virtual machine instance.
  ///
  /// - Parameters:
  ///   - classpath: The directories, JAR files, and ZIP files in which the JVM
  ///     should look to find classes. This maps to the VM option
  ///     `-Djava.class.path=`.
  ///   - vmOptions: Options that should be passed along to the JVM, which will
  ///     be prefixed by the class-path argument described above.
  ///   - ignoreUnrecognized: Whether the JVM should ignore any VM options it
  ///     does not recognize.
  private init(
    classpath: [String] = [],
    vmOptions: [String] = [],
    ignoreUnrecognized: Bool = false
  ) throws(VMError) {
    self.classpath = classpath
    var jvm: JavaVMPointer? = nil
    var environment: JNIEnvPointer? = nil
    var vmArgs = JavaVMInitArgs()
    vmArgs.version = JavaVirtualMachine.jniVersion
    vmArgs.ignoreUnrecognized = jboolean(ignoreUnrecognized ? JNI_TRUE : JNI_FALSE)

    // Construct the complete list of VM options.
    var allVMOptions: [String] = []
    if !classpath.isEmpty {
      let fileManager = FileManager.default
      for path in classpath {
        if !fileManager.fileExists(atPath: path) {
          // FIXME: this should be configurable, a classpath missing a directory isn't reason to blow up
          print(
            "[warning][swift-java][JavaVirtualMachine] Missing classpath element: \(URL(fileURLWithPath: path).absoluteString)"
          ) // TODO: stderr
        }
      }
      let pathSeparatedClassPath = classpath.joined(separator: FileManager.pathSeparator)
      allVMOptions.append("-Djava.class.path=\(pathSeparatedClassPath)")
    }
    allVMOptions.append(contentsOf: vmOptions)

    // Convert the options
    let optionsBuffer = UnsafeMutableBufferPointer<JavaVMOption>.allocate(capacity: allVMOptions.count)
    defer {
      optionsBuffer.deallocate()
    }
    for (index, vmOption) in allVMOptions.enumerated() {
      let optionString = vmOption.utf8CString.withUnsafeBufferPointer { buffer in
        let cString = UnsafeMutableBufferPointer<CChar>.allocate(capacity: buffer.count + 1)
        _ = cString.initialize(from: buffer)
        cString[buffer.count] = 0
        return cString
      }
      optionsBuffer[index] = JavaVMOption(optionString: optionString.baseAddress, extraInfo: nil)
    }
    defer {
      for option in optionsBuffer {
        option.optionString.deallocate()
      }
    }
    vmArgs.options = optionsBuffer.baseAddress
    vmArgs.nOptions = jint(optionsBuffer.count)

    typealias CreateJavaVM = @convention(c) (_ pvm: UnsafeMutablePointer<JavaVMPointer?>?, _ penv: UnsafeMutablePointer<JNIEnvPointer?>?, _ args: UnsafeMutableRawPointer) -> jint
    guard let createJavaVM: CreateJavaVM = symbol(try loadLibJava(), "JNI_CreateJavaVM") else {
      throw VMError(.cannotLoadCreateJavaVM)
    }

    // Create the JVM instance.
    if let createError = VMError(fromJNIError: createJavaVM(&jvm, &environment, &vmArgs)) {
      throw createError
    }

    self.jvm = jvm!
    self.destroyOnDeinit = .init(initialState: true)
  }

  public func destroyJVM() throws(VMError) {
    try self.detachCurrentThread()
    if let error = VMError(fromJNIError: jvm.pointee!.pointee.DestroyJavaVM(jvm)) {
      throw error
    }

    destroyOnDeinit.withLock { $0 = false } // we destroyed explicitly, disable destroy in deinit
  }

  deinit {
    if destroyOnDeinit.withLock({ $0 }) {
      do {
        try destroyJVM()
      } catch {
        fatalError("Failed to destroy the JVM: \(error)")
      }
    }
  }
}

extension JavaVirtualMachine: CustomStringConvertible {
  public var description: String {
    "\(Self.self)(\(jvm))"
  }
}

// ==== ------------------------------------------------------------------------
// MARK: Java thread management.

extension JavaVirtualMachine {
  /// Produce the JNI environment for the active thread, attaching this
  /// thread to the JVM if it isn't already.
  ///
  /// - Parameter
  ///   - asDaemon: Whether this thread should be treated as a daemon
  ///     thread in the Java Virtual Machine.
  public func environment(asDaemon: Bool = false) throws(VMError) -> JNIEnvironment {
    // Check whether this thread is already attached. If so, return the
    // corresponding environment.
    var environment: UnsafeMutableRawPointer? = nil
    let getEnvResult = jvm.pointee!.pointee.GetEnv(
      jvm,
      &environment,
      JavaVirtualMachine.jniVersion
    )
    if getEnvResult == JNI_OK, let environment {
      return environment.assumingMemoryBound(to: JNIEnv?.self)
    }

    var jniEnv = environment?.assumingMemoryBound(to: JNIEnv?.self)

    // Attach the current thread to the JVM.
    let attachResult: jint
    if asDaemon {
      attachResult = jvm.pointee!.pointee.AttachCurrentThreadAsDaemon(jvm, &jniEnv, nil)
    } else {
      attachResult = jvm.pointee!.pointee.AttachCurrentThread(jvm, &jniEnv, nil)
    }

    // If we failed to attach, report that.
    if let attachError = VMError(fromJNIError: attachResult) {
      // throw attachError
      fatalError("JVM Error: \(attachError)")
    }

    JavaVirtualMachine.destroyTLS.set(jniEnv!)

    return jniEnv!
  }

  /// Detach the current thread from the Java Virtual Machine. All Java
  /// threads waiting for this thread to die are notified.
  func detachCurrentThread() throws(VMError) {
    if let resultError = VMError(fromJNIError: jvm.pointee!.pointee.DetachCurrentThread(jvm)) {
      throw resultError
    }
  }
}
// ==== ------------------------------------------------------------------------
// MARK: Shared Java Virtual Machine management.

/// Cell holding the published shared JVM as a +1 retained pointer: written under
/// `JavaVirtualMachine.sharedJVM`'s lock, read lock-free by `JavaVirtualMachine.current`.
nonisolated(unsafe) private let publishedJVM: UnsafeMutablePointer<UnsafeMutableRawPointer?> = {
  let cell = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 1)
  cell.initialize(to: nil)
  return cell
}()

extension JavaVirtualMachine {
  /// The globally shared JavaVirtualMachine instance, behind a lock.
  ///
  /// TODO: If the use of the lock itself ends up being slow, we could
  /// use an atomic here instead because our access pattern is fairly
  /// simple.
  package static let sharedJVM: LockedState<JavaVirtualMachine?> = .init(initialState: nil)

  /// The shared Java Virtual Machine, if one has been set or adopted.
  ///
  /// Unlike ``shared(classpath:vmOptions:ignoreUnrecognized:replace:)``, this never
  /// looks for or creates a JVM, and it reads without taking a lock, so it is
  /// suitable for hot paths (every JNI call made through a higher-level library)
  /// and for checking whether a JVM is available at all.
  public static var current: JavaVirtualMachine? {
    guard let raw = _swiftjava_atomic_load_ptr(publishedJVM) else {
      return nil
    }
    return Unmanaged<JavaVirtualMachine>.fromOpaque(raw).takeUnretainedValue()
  }

  /// Store `javaVM` as the shared instance. Must be called with `sharedJVM` locked.
  ///
  /// The published pointer holds its own retain. Replacing or forgetting the
  /// shared instance releases the previous one, so callers must not replace the
  /// JVM while other threads are still using the old instance (the same
  /// requirement `destroyJVM()` already has).
  private static func publish(_ javaVM: JavaVirtualMachine?, into state: inout JavaVirtualMachine?) {
    if state === javaVM {
      return
    }
    state = javaVM
    let new = javaVM.map { Unmanaged.passRetained($0).toOpaque() }
    if let old = _swiftjava_atomic_exchange_ptr(publishedJVM, new) {
      Unmanaged<JavaVirtualMachine>.fromOpaque(old).release()
    }
  }

  /// Set the shared Java Virtual Machine instance.
  ///
  /// This is used by higher-level modules (e.g. SwiftJava) to register
  /// a JVM that was created or adopted externally.
  public static func setSharedJVM(_ jvm: JavaVirtualMachine) {
    sharedJVM.withLock { publish(jvm, into: &$0) }
  }

  /// Access the shared Java Virtual Machine instance.
  ///
  /// If there is no shared Java Virtual Machine, create one with the given
  /// arguments. Note that this function makes no attempt to try to augment
  /// an existing virtual machine instance with the options given, so it is
  /// up to clients to ensure that consistent arguments are provided to all
  /// calls.
  ///
  /// - Parameters:
  ///   - classpath: The directories, JAR files, and ZIP files in which the JVM
  ///     should look to find classes. This maps to the VM option
  ///     `-Djava.class.path=`.
  ///   - vmOptions: Options that should be passed along to the JVM, which will
  ///     be prefixed by the class-path argument described above.
  ///   - ignoreUnrecognized: Whether the JVM should ignore any VM options it
  ///     does not recognize.
  ///   - replace: replace the existing shared JVM instance
  public static func shared(
    classpath: [String] = [],
    vmOptions: [String] = [],
    ignoreUnrecognized: Bool = false,
    replace: Bool = false
  ) throws(VMError) -> JavaVirtualMachine {
    precondition(
      !classpath.contains(where: { $0.contains(FileManager.pathSeparator) }),
      "Classpath element must not contain `\(FileManager.pathSeparator)`! Split the path into elements! Was: \(classpath)"
    )

    // Fast path: an existing instance is returned as-is (options are not re-applied, as below).
    if !replace, let existing = current {
      return existing
    }

    return try sharedJVM.withLock { (sharedJVMPointer: inout JavaVirtualMachine?) throws(VMError) in
      // If we already have a JavaVirtualMachine instance, return it.
      if replace {
        print("[swift-java] Replace JVM instance!")
        try sharedJVMPointer?.destroyJVM()
        publish(nil, into: &sharedJVMPointer)
      } else {
        if let existingInstance = sharedJVMPointer {
          // FIXME: this isn't ideal; we silently ignored that we may have requested a different classpath or options
          return existingInstance
        }
      }

      typealias GetCreatedJavaVMs = @convention(c) (_ pvm: UnsafeMutablePointer<JavaVMPointer?>, _ count: Int32, _ num: UnsafeMutablePointer<Int32>) -> jint
      guard let getCreatedJavaVMs: GetCreatedJavaVMs = symbol(try loadLibJava(), "JNI_GetCreatedJavaVMs") else {
        throw VMError(.cannotLoadGetCreatedJavaVMs)
      }

      while true {
        var wasExistingVM: Bool = false
        while true {
          // Query the JVM itself to determine whether there is a JVM
          // instance that we don't yet know about.
          var jvm: JavaVMPointer? = nil
          var numJVMs: jsize = 0
          if getCreatedJavaVMs(&jvm, 1, &numJVMs) == JNI_OK, numJVMs >= 1 {
            // Adopt this JVM into a new instance of the JavaVirtualMachine
            // wrapper.
            let javaVirtualMachine = JavaVirtualMachine(adoptingJVM: jvm!)
            publish(javaVirtualMachine, into: &sharedJVMPointer)
            return javaVirtualMachine
          }

          precondition(
            !wasExistingVM,
            "JVM reports that an instance of the JVM was already created, but we didn't see it."
          )

          // Create a new instance of the JVM.
          let javaVirtualMachine: JavaVirtualMachine
          do {
            javaVirtualMachine = try JavaVirtualMachine(
              classpath: classpath,
              vmOptions: vmOptions,
              ignoreUnrecognized: ignoreUnrecognized
            )
          } catch .existingVM {
            // We raced with code outside of this JavaVirtualMachine instance
            // that created a VM while we were trying to do the same. Go
            // through the loop again to pick up the underlying JVM pointer.
            wasExistingVM = true
            continue
          } catch let error as VMError {
            throw error
          } catch {
            fatalError("Unexpected non-VMError from JavaVirtualMachine.init: \(error)")
          }

          publish(javaVirtualMachine, into: &sharedJVMPointer)
          return javaVirtualMachine
        }
      }
    }
  }

  /// "Forget" the shared JavaVirtualMachine instance.
  ///
  /// This will allow the shared JavaVirtualMachine instance to be deallocated.
  public static func forgetShared() {
    sharedJVM.withLock { sharedJVMPointer in
      publish(nil, into: &sharedJVMPointer)
    }
  }

  /// Set the shared JavaVirtualMachine instance.
  ///
  /// This is used by `JNI_OnLoad` to register the JVM instance
  /// when loaded as a dynamic library by Java.
  public static func setShared(_ javaVM: JavaVirtualMachine) {
    sharedJVM.withLock { publish(javaVM, into: &$0) }
  }
}

extension JavaVirtualMachine {
  /// Describes an error that occurred when interacting with JNI.
  public struct VMError: Error {
    /// The specific kind of error that occurred.
    public let code: Code

    /// The source file where the error was created.
    public let file: String

    /// The source line where the error was created.
    public let line: UInt

    public init(_ code: Code, file: String = #fileID, line: UInt = #line) {
      self.code = code
      self.file = file
      self.line = line
    }

    init?(fromJNIError error: jint, file: String = #fileID, line: UInt = #line) {
      guard error != JNI_OK else { return nil }
      self.code = Code(rawValue: error)
      self.file = file
      self.line = line
    }

    /// The kinds of errors that can occur when interacting with JNI.
    public struct Code: RawRepresentable, Equatable, Hashable, Sendable {
      public let rawValue: Int32

      public init(rawValue: Int32) {
        self.rawValue = rawValue
      }

      /// Thread is detached from the VM.                       (JNI_EDETACHED)
      public static var threadDetached: Code { Code(rawValue: JNI_EDETACHED) }

      /// JNI version mismatch error.                          (JNI_EVERSION)
      public static var jniVersion: Code { Code(rawValue: JNI_EVERSION) }

      /// Out of memory.                                        (JNI_ENOMEM)
      public static var outOfMemory: Code { Code(rawValue: JNI_ENOMEM) }

      /// There is already a Java Virtual Machine.             (JNI_EEXIST)
      public static var existingVM: Code { Code(rawValue: JNI_EEXIST) }

      /// Invalid arguments.                                    (JNI_EINVAL)
      public static var invalidArguments: Code { Code(rawValue: JNI_EINVAL) }

      /// Cannot locate a `JAVA_HOME`.
      public static var javaHomeNotFound: Code { Code(rawValue: -100) }

      /// Cannot find `libjvm`.
      public static var libjvmNotFound: Code { Code(rawValue: -101) }

      /// Cannot `dlopen` `libjvm`.
      public static var libjvmNotLoaded: Code { Code(rawValue: -102) }

      /// Cannot load `JNI_GetCreatedJavaVMs` from `libjvm`.
      public static var cannotLoadGetCreatedJavaVMs: Code { Code(rawValue: -103) }

      /// Cannot load `JNI_CreateJavaVM` from `libjvm`.
      public static var cannotLoadCreateJavaVM: Code { Code(rawValue: -104) }
    }
  }
}

/// Pattern matching operator to enable switching on ``JavaVirtualMachine.VMError`` codes.
public func ~= (code: JavaVirtualMachine.VMError.Code, error: any Error) -> Bool {
  guard let error = error as? JavaVirtualMachine.VMError else {
    return false
  }
  return error.code == code
}

// ==== ------------------------------------------------------------------------
// MARK: Utilities for loading libjvm and JNI entry point symbols.

#if os(Windows)
private typealias DylibType = HMODULE

private func symbol<T>(_ handle: DylibType, _ name: String) -> T? {
  guard let result = GetProcAddress(handle, name) else {
    return nil
  }
  return unsafeBitCast(result, to: T.self)
}
#else
private typealias DylibType = UnsafeMutableRawPointer

private func symbol<T>(_ handle: DylibType, _ name: String) -> T? {
  guard let result = dlsym(handle, name) else {
    return nil
  }
  return unsafeBitCast(result, to: T.self)
}
#endif

/// The Java installation folder for the system, found either with `JAVA_HOME` environment or by checking standard locations
func systemJavaHome() -> String? {
  // always defer to JAVA_HOME when it is set in the environment
  if let javaHome = ProcessInfo.processInfo.environment["JAVA_HOME"] {
    return javaHome
  }

  // if JAVA_HOME is unset, hunt around some standard locations
  var defaultJavaPaths: [String] = []

  #if os(macOS)
  #if arch(x86_64)
  defaultJavaPaths += ["/usr/local/opt/java"] // macOS Homebrew x86
  #else
  defaultJavaPaths += ["/opt/homebrew/opt/java"] // macOS Homebrew
  #endif
  defaultJavaPaths += ["/System/Library/Frameworks/JavaVM.framework/Home"] // macOS legacy path
  #endif

  #if os(Linux)
  defaultJavaPaths += [
    "/usr/lib/jvm/default-java", // Ubuntu/Debian
    "/usr/lib/jvm/default", // Arch
    "/usr/lib/jvm/java", // rhel-ubi9, amazonlinux2
  ]
  #endif

  if let javaHome = defaultJavaPaths.first(where: {
    FileManager.default.fileExists(atPath: $0)
  }) {
    return javaHome
  }

  return nil
}

/// Located the shared library that includes the `JNI_GetCreatedJavaVMs` and `JNI_CreateJavaVM` entry points to the `JNINativeInterface` function table
private func loadLibJava() throws(JavaVirtualMachine.VMError) -> DylibType {
  #if os(Android)
  for libname in ["libart.so", "libdvm.so", "libnativehelper.so"] {
    if let lib = dlopen(libname, RTLD_NOW) {
      return lib
    }
  }
  #endif

  guard let javaHome = systemJavaHome() else {
    throw JavaVirtualMachine.VMError(.javaHomeNotFound)
  }

  let javaHomeURL = URL(fileURLWithPath: javaHome, isDirectory: true)

  // look through some standard locations relative to JAVA_HOME
  let libjvmPaths: [URL]

  #if os(Windows)
  libjvmPaths = [
    URL(fileURLWithPath: "bin\\server\\jvm.dll", relativeTo: javaHomeURL),
    URL(fileURLWithPath: "bin\\jvm.dll", relativeTo: javaHomeURL),
    URL(fileURLWithPath: "bin\\client\\jvm.dll", relativeTo: javaHomeURL), // older JDKs
  ]
  #else
  #if canImport(Darwin)
  let ext = "dylib" // macOS, etc.
  #else
  let ext = "so" // Linux, Android, etc.
  #endif
  libjvmPaths = [
    URL(fileURLWithPath: "jre/lib/server/libjvm.\(ext)", relativeTo: javaHomeURL),
    URL(fileURLWithPath: "lib/server/libjvm.\(ext)", relativeTo: javaHomeURL),
    URL(fileURLWithPath: "lib/libjvm.\(ext)", relativeTo: javaHomeURL),
    URL(fileURLWithPath: "libexec/openjdk.jdk/Contents/Home/lib/server/libjvm.\(ext)", relativeTo: javaHomeURL),
  ]
  #endif

  guard
    let libjvmPath = libjvmPaths.first(where: {
      FileManager.default.isReadableFile(atPath: $0.path)
    })
  else {
    throw JavaVirtualMachine.VMError(.libjvmNotFound)
  }

  #if os(Windows)
  let dylib = LoadLibraryA(libjvmPath.path)
  #else
  let dylib = dlopen(libjvmPath.path, RTLD_NOW)
  #endif

  guard let dylib else {
    throw JavaVirtualMachine.VMError(.libjvmNotLoaded)
  }

  return dylib
}
